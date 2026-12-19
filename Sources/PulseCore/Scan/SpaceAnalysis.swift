import Foundation

final class SpaceAnalysis {
    private static let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
    ]
    private static let displayKeys = keys.union([.isPackageKey])

    private let lock = NSLock()
    /// 扫描过的每个目录的递归大小（按路径查）。省内存的存法，见 DirectorySizeTable。
    private var directorySizes = DirectorySizeTable()
    private var generation: UInt64 = 0

    func analyze(_ input: URL, progress: ProgressHandler?) -> FolderNode {
        let url = FileTree.entryURL(input)
        let values = try? url.resourceValues(forKeys: Self.displayKeys)
        let root = Self.node(at: url, values: values, isPackage: values?.isPackage == true)
        guard root.isDirectory, !Task.isCancelled else { return root }

        let (cachedSizes, startedAt) = lock.withLock {
            (directorySizes.size(atPath: url.path) == nil ? nil : directorySizes, generation)
        }
        if let cachedSizes, let cached = buildFromCache(root, sizes: cachedSizes) {
            return cached
        }

        let (result, measuredSizes) = measureTree(root, progress: progress)
        guard !Task.isCancelled else { return result }
        lock.withLock {
            guard generation == startedAt else { return }
            directorySizes.merge(measuredSizes)
            directorySizes.trim()
        }
        return result
    }

    func invalidate(_ input: URL) {
        let path = FileTree.entryURL(input).path
        lock.withLock {
            generation &+= 1
            directorySizes.invalidate(path: path)
        }
    }

    /// 测试用：缓存里记了多少个目录。
    var cachedDirectoryCount: Int { lock.withLock { directorySizes.count } }

    private func buildFromCache(_ root: FolderNode, sizes: DirectorySizeTable) -> FolderNode? {
        guard let rootID = sizes.existingID(forPath: root.url.path), let size = sizes.size(of: rootID) else { return nil }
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
                guard let cachedSize = sizes.size(parent: rootID, name: child.name) else { return nil }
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
        let id: DirectorySizeTable.ID
        let depth: Int
        var size: UInt64 = 0
        var isPackage = false
    }

    private func measureTree(_ root: FolderNode, progress: ProgressHandler?) -> (FolderNode, DirectorySizeTable) {
        var result = root
        var sizes = DirectorySizeTable()
        let rootID = sizes.id(forPath: root.url.path)
        var directories = [OpenDirectory(url: root.url, id: rootID, depth: 0)]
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
            sizes.setSize(directory.size, of: directory.id)
            directories[directories.count - 1].size += directory.size
            if directory.depth == 1 && !root.isPackage {
                result.children.append(FolderNode(url: directory.url, name: directory.url.lastPathComponent,
                                                  size: directory.size, isDirectory: true,
                                                  isPackage: directory.isPackage, children: []))
            }
        }

        if let iterator {
            // 枚举器每一项都会留下自动释放的 URL 和属性值；逐项清掉，扫描几十万个文件时内存不会一路涨上去
            while !Task.isCancelled {
                let more = autoreleasepool { () -> Bool in
                    guard let url = iterator.nextObject() as? URL else { return false }
                    let depth = iterator.level
                    while directories.count > 1 && directories[directories.count - 1].depth >= depth {
                        closeDirectory()
                    }
                    let values = try? url.resourceValues(forKeys: Self.keys)
                    if values?.isDirectory == true && values?.isSymbolicLink != true {
                        let parent = directories[directories.count - 1].id
                        let id = sizes.insert(parent: parent, name: url.lastPathComponent)
                        var directory = OpenDirectory(url: url, id: id, depth: depth)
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
                    return true
                }
                if !more { break }
            }
        }
        while directories.count > 1 { closeDirectory() }
        result.size = directories[0].size
        result.children.sort(by: Self.largerFirst)
        sizes.setSize(result.size, of: rootID)
        return (result, sizes)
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
