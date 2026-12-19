import Darwin
import Foundation
import UniformTypeIdentifiers

enum LargeFileScan {
    private static let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey,
        .contentModificationDateKey, .contentAccessDateKey,
    ]
    private static let rootKeys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
    private static let diskImageExtensions: Set<String> = ["dmg", "iso", "sparseimage", "sparsebundle", "img"]
    private static let archiveExtensions: Set<String> = ["zip", "gz", "tar", "7z", "rar", "bz2", "xz", "tgz"]
    private static let videoExtensions: Set<String> = [
        "mov", "mp4", "m4v", "avi", "mkv", "webm", "mpg", "mpeg", "wmv", "flv", "3gp", "m2ts", "mts", "ogv",
    ]
    private static let audioExtensions: Set<String> = [
        "mp3", "m4a", "m4b", "aac", "wav", "aif", "aiff", "flac", "ogg", "oga", "opus", "caf", "alac", "wma", "mid", "midi",
    ]
    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "tif", "tiff", "bmp", "svg", "ico", "avif", "dng", "cr2", "nef", "arw", "psd",
    ]
    private static let documentExtensions: Set<String> = [
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp",
        "pages", "numbers", "key", "pdf", "rtf", "txt", "md", "csv",
    ]
    private static let datalessFlag: UInt32 = 0x4000_0000 // SF_DATALESS in <sys/stat.h>

    static func scan(roots: [URL], minimumSize: UInt64, excluded: [URL],
                     progress: ProgressHandler?) -> [LargeFile] {
        let exclusions = excluded.filter(\.isFileURL).map(FileTree.entryURL)
        let excludedPaths = Set(exclusions.map(\.path))
        let excludedNames = Set(exclusions.map(\.lastPathComponent))
        var results: [LargeFile] = []
        var includedPaths: Set<String> = []
        var filesVisited = 0
        var bytesFound: UInt64 = 0

        for root in roots where root.isFileURL {
            guard !Task.isCancelled else { break }
            let url = FileTree.entryURL(root)
            guard !exclusions.contains(where: { FileTree.contains(url, in: $0, includingSelf: true) }),
                  let values = try? url.resourceValues(forKeys: rootKeys),
                  values.isDirectory == true, values.isPackage != true, values.isSymbolicLink != true,
                  let iterator = FileManager.default.enumerator(
                      at: url, includingPropertiesForKeys: Array(keys),
                      options: [.skipsPackageDescendants], errorHandler: { _, _ in true }
                  ) else { continue }
            // 逐项清掉枚举器留下的自动释放对象，扫描整个主目录时内存不会一路涨上去
            while !Task.isCancelled {
                let more = autoreleasepool { () -> Bool in
                    guard let entry = iterator.nextObject() as? URL else { return false }
                    let path = entry.path
                    if excludedNames.contains(entry.lastPathComponent),
                       excludedPaths.contains(FileTree.entryURL(entry).path) {
                        iterator.skipDescendants()
                        return true
                    }
                    guard let attributes = try? entry.resourceValues(forKeys: keys),
                          attributes.isRegularFile == true, attributes.isSymbolicLink != true else { return true }
                    filesVisited += 1
                    if let size = attributes.totalFileAllocatedSize, size >= 0, UInt64(size) >= minimumSize,
                       isMaterializedFile(entry), includedPaths.insert(path).inserted {
                        bytesFound += UInt64(size)
                        results.append(LargeFile(url: entry, size: UInt64(size), modified: attributes.contentModificationDate,
                                                 lastOpened: attributes.contentAccessDate, kind: kind(for: entry)))
                    }
                    if filesVisited.isMultiple(of: 2_000) {
                        progress?(ScanProgress(phase: tr("正在查找大文件", "Finding large files"), currentPath: path,
                                               fractionCompleted: nil, bytesFound: bytesFound))
                    }
                    return true
                }
                if !more { break }
            }
        }
        return results.sorted { $0.size == $1.size ? $0.url.path < $1.url.path : $0.size > $1.size }
    }

    private static func isMaterializedFile(_ url: URL) -> Bool {
        var info = stat()
        return url.withUnsafeFileSystemRepresentation { path in
            guard let path, lstat(path, &info) == 0 else { return false }
            return info.st_mode & S_IFMT == S_IFREG && info.st_flags & datalessFlag == 0
        }
    }

    private static func kind(for url: URL) -> FileKind {
        let ext = url.pathExtension.lowercased()
        let type = ext.isEmpty ? nil : UTType(filenameExtension: ext)
        if diskImageExtensions.contains(ext) || type?.conforms(to: .diskImage) == true { return .diskImage }
        if archiveExtensions.contains(ext) || type?.conforms(to: .archive) == true { return .archive }
        if videoExtensions.contains(ext) || type?.conforms(to: .movie) == true ||
            type?.conforms(to: .video) == true { return .video }
        if audioExtensions.contains(ext) || type?.conforms(to: .audio) == true { return .audio }
        if imageExtensions.contains(ext) || type?.conforms(to: .image) == true { return .image }
        if documentExtensions.contains(ext) || type?.conforms(to: .text) == true ||
            type?.conforms(to: .spreadsheet) == true || type?.conforms(to: .presentation) == true {
            return .document
        }
        return .other
    }
}
