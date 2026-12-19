import Darwin
import Foundation

enum FileTree {
    private static let sizeKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
    ]

    static func allocatedBytes(_ values: URLResourceValues) -> UInt64 {
        UInt64(max(0, values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0))
    }

    static func allocatedSize(at url: URL, isCancelled: () -> Bool = { false }) -> UInt64 {
        guard !isCancelled(),
              let values = try? url.resourceValues(forKeys: sizeKeys),
              values.isSymbolicLink != true else { return 0 }
        guard values.isDirectory == true else { return allocatedBytes(values) }
        guard let entries = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: Array(sizeKeys),
            options: [],
            errorHandler: { _, _ in true }
        ) else { return 0 }

        var size: UInt64 = 0
        // 逐项清掉枚举器留下的自动释放对象（读取应用列表时每个应用包都要整个走一遍）
        while true {
            let more = autoreleasepool { () -> Bool in
                guard let entry = entries.nextObject() else { return false }
                if isCancelled() { return false }
                guard let entry = entry as? URL,
                      let metadata = try? entry.resourceValues(forKeys: sizeKeys) else { return true }
                if metadata.isSymbolicLink == true {
                    entries.skipDescendants()
                } else if metadata.isDirectory != true {
                    size += allocatedBytes(metadata)
                }
                return true
            }
            if !more { break }
        }
        return size
    }

    static func entryURL(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        guard standardized.path != "/" else { return standardized }
        return resolvedURL(standardized.deletingLastPathComponent())
            .appendingPathComponent(standardized.lastPathComponent)
    }

    static func resolvedURL(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        guard let path = realpath(standardized.path, nil) else {
            return standardized.resolvingSymlinksInPath()
        }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }

    static func contains(_ url: URL, in directory: URL, includingSelf: Bool = false) -> Bool {
        let path = url.standardizedFileURL.pathComponents
        let root = directory.standardizedFileURL.pathComponents
        return (includingSelf ? path.count >= root.count : path.count > root.count)
            && path.starts(with: root)
    }
}
