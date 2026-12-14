import Foundation

final class SpaceAnalysis {
    private static let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
    ]
    private static let displayKeys = keys.union([.isPackageKey])

    private let lock = NSLock()
    private var directorySizes: [String: UInt64] = [:]
    private var generation: UInt64 = 0

    func analyze(_ input: URL, progress: ProgressHandler?) -> FolderNode {
        let url = FileTree.entryURL(input)
        let values = try? url.resourceValues(forKeys: Self.displayKeys)
        let root = Self.node(at: url, values: values, isPackage: values?.isPackage == true)
        guard root.isDirectory, !Task.isCancelled else { return root }

        let (cachedSizes, startedAt) = lock.withLock {
            (directorySizes[url.path] == nil ? nil : directorySizes, generation)
        }
        if let cachedSizes, let cached = buildFromCache(root, sizes: cachedSizes) {
            return cached
        }

        let (result, measuredSizes) = measureTree(root, progress: progress)
        guard !Task.isCancelled else { return result }
        lock.withLock {
            guard generation == startedAt else { return }
            directorySizes.merge(measuredSizes) { _, measured in measured }
        }
        return result
    }

    func invalidate(_ input: URL) {
        var path = FileTree.entryURL(input).path
        lock.withLock {
            generation &+= 1
            while !path.isEmpty {
                directorySizes.removeValue(forKey: path)
                if path == "/" { break }
                path = (path as NSString).deletingLastPathComponent
            }
        }
    }

    private func buildFromCache(_ root: FolderNode, sizes: [String: UInt64]) -> FolderNode? {
        guard let size = sizes[root.url.path] else { return nil }
        var result = root
        result.size = size
        guard !root.isPackage,
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: root.url, includingPropertiesForKeys: Array(Self.displayKeys), options: []
              ) else { return result }
        for url in entries {
            guard !Task.isCancelled else { break }
            let values = try? url.resourceValues(forKeys: Self.displayKeys)
            var child = Self.node(at: url, values: values, isPackage: values?.isPackage == true)
            if child.isDirectory {
                let key = Self.childPath(child.name, in: root.url.path)
                guard let cachedSize = sizes[key] else { return nil }
                child.size = cachedSize
            }
            result.children.append(child)
        }
        result.children.sort(by: Self.largerFirst)
        result.size = result.children.reduce(0) { $0 + $1.size }
        return result
    }

    private struct OpenDirectory {
        let url: URL
        let path: String
        let depth: Int
        var size: UInt64 = 0
        var isPackage = false
    }

    private func measureTree(_ root: FolderNode, progress: ProgressHandler?) -> (FolderNode, [String: UInt64]) {
        var result = root
        var sizes: [String: UInt64] = [:]
        var directories = [OpenDirectory(url: root.url, path: root.url.path, depth: 0)]
        var filesVisited = 0
        var bytesFound: UInt64 = 0
        let iterator = FileManager.default.enumerator(
            at: root.url, includingPropertiesForKeys: Array(Self.keys), options: [],
            errorHandler: { _, _ in true }
        )

        // The enumerator visits each directory before its descendants. Closing a
        // directory records its complete size and adds it to its parent once.
        func closeDirectory() {
            let directory = directories.removeLast()
            sizes[directory.path] = directory.size
            directories[directories.count - 1].size += directory.size
            if directory.depth == 1 && !root.isPackage {
                result.children.append(FolderNode(url: directory.url, name: directory.url.lastPathComponent,
                                                  size: directory.size, isDirectory: true,
                                                  isPackage: directory.isPackage, children: []))
            }
        }

        if let iterator {
            while !Task.isCancelled, let url = iterator.nextObject() as? URL {
                let depth = iterator.level
                while directories.count > 1 && directories[directories.count - 1].depth >= depth {
                    closeDirectory()
                }
                let values = try? url.resourceValues(forKeys: Self.keys)
                if values?.isDirectory == true && values?.isSymbolicLink != true {
                    let parent = directories[directories.count - 1].path
                    let path = Self.childPath(url.lastPathComponent, in: parent)
                    var directory = OpenDirectory(url: url, path: path, depth: depth)
                    if depth == 1 && !root.isPackage {
                        directory.isPackage = (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
                    }
                    directories.append(directory)
                } else {
                    let child = Self.node(at: url, values: values, isPackage: false)
                    directories[directories.count - 1].size += child.size
                    if depth == 1 && !root.isPackage {
                        result.children.append(child)
                    }
                    if let values, values.isSymbolicLink != true {
                        filesVisited += 1
                        bytesFound += child.size
                        if filesVisited.isMultiple(of: 2_000) {
                            progress?(ScanProgress(phase: tr("正在统计磁盘空间", "Measuring disk space"), currentPath: url.path,
                                                   fractionCompleted: nil, bytesFound: bytesFound))
                        }
                    }
                }
            }
        }
        while directories.count > 1 { closeDirectory() }
        result.size = directories[0].size
        result.children.sort(by: Self.largerFirst)
        sizes[root.url.path] = result.size
        return (result, sizes)
    }

    // Foundation may return an alternative path for an entry in /var or /tmp.
    // Use names relative to the canonical root when storing directory sizes.
    private static func childPath(_ name: String, in parent: String) -> String {
        parent == "/" ? "/" + name : parent + "/" + name
    }

    private static func node(at url: URL, values: URLResourceValues?, isPackage: Bool) -> FolderNode {
        let isLink = values?.isSymbolicLink == true
        let isDirectory = !isLink && values?.isDirectory == true
        let size = isLink || isDirectory ? 0 : values.map(FileTree.allocatedBytes) ?? 0
        return FolderNode(url: url, name: url.lastPathComponent, size: size, isDirectory: isDirectory,
                          isPackage: isDirectory && isPackage, children: [])
    }

    private static func largerFirst(_ left: FolderNode, _ right: FolderNode) -> Bool {
        left.size == right.size ? left.url.path < right.url.path : left.size > right.size
    }
}
