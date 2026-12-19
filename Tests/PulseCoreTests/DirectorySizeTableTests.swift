import Foundation
import Testing
@testable import PulseCore

/// 空间透镜的目录大小缓存换成了省内存的存法，查到的结果必须和原来的「完整路径 → 大小」字典一模一样。
@Suite struct DirectorySizeTableTests {
    /// 原来的做法：键是完整路径。
    private struct Reference {
        var sizes: [String: UInt64] = [:]

        mutating func invalidate(_ input: String) {
            var path = input
            while !path.isEmpty {
                sizes.removeValue(forKey: path)
                if path == "/" { break }
                path = (path as NSString).deletingLastPathComponent
            }
        }
    }

    private static func childPath(_ name: String, in parent: String) -> String {
        parent == "/" ? "/" + name : parent + "/" + name
    }

    @Test func matchesFullPathDictionaryUnderRandomScansAndInvalidations() {
        var generator = SystemRandomNumberGenerator()
        // 名字里有大小写、空格、中文、组合字符和它的预组合写法、开尔文符号（和 K 规范等价）
        let names = ["a", "A", "Library", "Caches", "node_modules", "很长的中文目录名字超过十五个字节",
                     "caf\u{E9}", "cafe\u{301}", "\u{212A}", "K", "with space", ".hidden", "x"]
        var table = DirectorySizeTable()
        var reference = Reference()
        for round in 0..<300 {
            // 随机挑一个根目录，量出它下面一棵随机的树，并进缓存（和 SpaceAnalysis 的流程一样）
            let depth = Int.random(in: 0...3, using: &generator)
            var root = "/"
            for _ in 0..<depth { root = Self.childPath(names.randomElement(using: &generator)!, in: root) }
            var local = DirectorySizeTable()
            var measured: [String: UInt64] = [:]
            let rootID = local.id(forPath: root)
            var open: [(String, DirectorySizeTable.ID)] = [(root, rootID)]
            for _ in 0..<Int.random(in: 0...20, using: &generator) {
                let (parentPath, parentID) = open.randomElement(using: &generator)!
                let name = names.randomElement(using: &generator)!
                let path = Self.childPath(name, in: parentPath)
                let id = local.insert(parent: parentID, name: name)
                let size = UInt64.random(in: 0...1_000_000, using: &generator)
                local.setSize(size, of: id)
                measured[path] = size
                open.append((path, id))
            }
            let rootSize = UInt64(round)
            local.setSize(rootSize, of: rootID)
            measured[root] = rootSize
            table.merge(local)
            table.trim()
            reference.sizes.merge(measured) { _, new in new }

            if Bool.random(using: &generator) {
                var target = "/"
                for _ in 0..<Int.random(in: 0...4, using: &generator) {
                    target = Self.childPath(names.randomElement(using: &generator)!, in: target)
                }
                table.invalidate(path: target)
                reference.invalidate(target)
            }

            // 每个可能的路径都查一遍：整条路径查、按「上级 + 名字」查，结果都要和字典一样
            var probes = ["/"]
            for first in names {
                let one = Self.childPath(first, in: "/")
                probes.append(one)
                for second in names.prefix(6) { probes.append(Self.childPath(second, in: one)) }
            }
            for path in probes {
                #expect(table.size(atPath: path) == reference.sizes[path], "round \(round) path \(path)")
            }
            for parent in probes.prefix(20) {
                guard let parentID = table.existingID(forPath: parent) else { continue }
                for name in names {
                    #expect(table.size(parent: parentID, name: name) == reference.sizes[Self.childPath(name, in: parent)])
                }
            }
        }
    }

    @Test func canonicallyEquivalentNamesShareOneEntryLikeStringKeys() {
        var table = DirectorySizeTable()
        let id = table.id(forPath: "/Users/caf\u{E9}")
        table.setSize(42, of: id)
        #expect(table.size(atPath: "/Users/cafe\u{301}") == 42)
        #expect(table.size(atPath: "/Users/cafe") == nil)
        let kelvin = table.id(forPath: "/\u{212A}")
        table.setSize(7, of: kelvin)
        #expect(table.size(atPath: "/K") == 7)
        #expect(table.size(atPath: "/k") == nil)
    }

    @Test func storesManyDirectoriesCompactly() {
        // 原来每个目录约 230 字节（完整路径字符串 + 字典槽位）；新的存法每个目录不到 60 字节
        var table = DirectorySizeTable()
        var parents: [DirectorySizeTable.ID] = [table.id(forPath: "/Users/someone")]
        for index in 0..<50_000 {
            let id = table.insert(parent: parents[index / 8], name: "folder-\(index)")
            table.setSize(UInt64(index), of: id)
            parents.append(id)
        }
        table.trim()
        #expect(table.count == 50_002)
        #expect(table.approximateBytes < 60 * 50_002)
        #expect(table.size(atPath: "/Users/someone/folder-0/folder-8") == 8)
    }
}
