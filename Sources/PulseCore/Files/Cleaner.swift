import Darwin
import Foundation
import zlib

enum CleanerImplementation {
    private static let removalLock = NSLock()
    private static let protectedSystemPaths = [
        "/", "/System", "/Library", "/Applications", "/Users", "/usr", "/bin", "/sbin",
        "/private", "/etc", "/var", "/opt", "/Volumes", "/private/etc", "/private/var",
    ].map { URL(fileURLWithPath: $0) }
    private static let protectedHomePaths = [
        "Library", "Library/Caches", "Library/Logs", "Library/Application Support", "Library/Preferences",
        "Library/Containers", "Library/Group Containers", "Library/LaunchAgents", "Library/Keychains",
        "Library/Developer", "Library/Developer/Xcode", "Library/Mobile Documents", "Desktop",
        "Documents", "Downloads", "Pictures", "Music", "Movies", "Public", "Applications",
        ".Trash", ".ssh", ".gnupg",
    ]
    private static let protectedSystemContents = [
        "/System", "/usr", "/bin", "/sbin", "/private/etc", "/cores", "/dev",
    ].map { URL(fileURLWithPath: $0) }
    private static let protectedHomeContents = ["Library/Keychains", ".ssh", ".gnupg"]

    private static var protectedReason: String { tr("这是受保护的系统或用户目录", "This is a protected system or user folder") }
    private static var outsideReason: String { tr("不在允许清理的范围内", "Outside the locations MacPulse may clean") }

    static func refusalReason(
        for url: URL,
        home: URL,
        applications: URL = URL(fileURLWithPath: "/Applications")
    ) -> String? {
        guard url.isFileURL, home.isFileURL else { return outsideReason }
        if let reason = irregularPathReason(url) { return reason }
        let home = FileTree.resolvedURL(home)
        let applications = FileTree.resolvedURL(applications)
        return refusalReason(forEntry: FileTree.entryURL(url), home: home, applications: applications)
    }

    /// 含「..」「.」或空字节的路径一律拒绝：词法折叠「..」和系统按符号链接解析的结果可能不同，
    /// 空字节会让 C 函数截断路径、和名单比对的不是同一个东西。扫描结果里不会出现这种路径。
    static func irregularPathReason(_ url: URL) -> String? {
        let path = url.path
        if path.utf8.contains(0) || url.pathComponents.contains(where: { $0 == ".." || $0 == "." }) {
            return tr("路径不规范，已拒绝", "Irregular path, refused")
        }
        return nil
    }

    private static func refusalReason(forEntry url: URL, home: URL, applications: URL) -> String? {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else {
            return errno == ENOENT || errno == ENOTDIR ? tr("文件不存在", "File not found") : tr("无法检查文件", "Could not inspect the file")
        }

        let path = url.pathComponents
        let homeIsCaseSensitive = caseSensitiveNames(at: home)
        let systemIsCaseSensitive = caseSensitiveNames(at: applications)
        let protectedHome = [home] + protectedHomePaths.map { home.appendingPathComponent($0) }
        if (protectedSystemPaths + [applications]).contains(where: {
            path.count == $0.pathComponents.count && hasPrefix(path, $0, caseSensitive: systemIsCaseSensitive ?? false)
        }) || protectedHome.contains(where: {
            path.count == $0.pathComponents.count && hasPrefix(path, $0, caseSensitive: homeIsCaseSensitive ?? false)
        }) {
            return protectedReason
        }

        if protectedSystemContents.contains(where: {
            path.count > $0.pathComponents.count && hasPrefix(path, $0, caseSensitive: systemIsCaseSensitive ?? false)
        }) || protectedHomeContents.contains(where: {
            let directory = home.appendingPathComponent($0)
            return path.count > directory.pathComponents.count
                && hasPrefix(path, directory, caseSensitive: homeIsCaseSensitive ?? false)
        }) {
            return protectedReason
        }

        let inHome = path.count > home.pathComponents.count
            && hasPrefix(path, home, caseSensitive: homeIsCaseSensitive ?? true)
        let homeApps = home.appendingPathComponent("Applications")
        let isHomeApp = path.count == homeApps.pathComponents.count + 1
            && hasPrefix(path, homeApps, caseSensitive: homeIsCaseSensitive ?? true)
        let appDepth = path.count - applications.pathComponents.count
        let isGlobalApp = (1...2).contains(appDepth)
            && hasPrefix(path, applications, caseSensitive: systemIsCaseSensitive ?? true)
        if url.pathExtension.lowercased() == "app", (isHomeApp || isGlobalApp),
           metadata.st_mode & S_IFMT == S_IFDIR {
            let bundleID = Bundle(url: url)?.bundleIdentifier
            if bundleID?.lowercased().hasPrefix("com.apple.") == true {
                return tr("系统自带应用不能删除", "Apps included with macOS cannot be removed")
            }
            if let bundleID, !bundleID.isEmpty { return nil }
        }
        return inHome ? nil : outsideReason
    }

    private static func caseSensitiveNames(at url: URL) -> Bool? {
        if let value = try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]) {
            return value.volumeSupportsCaseSensitiveNames
        }
        return nil
    }

    private static func hasPrefix(_ path: [String], _ root: URL, caseSensitive: Bool) -> Bool {
        path.starts(with: root.pathComponents, by: { lhs, rhs in
            caseSensitive ? lhs == rhs : lhs.caseInsensitiveCompare(rhs) == .orderedSame
        })
    }

    static func remove(_ urls: [URL], mode: RemovalMode, home: URL) -> RemovalResult {
        removalLock.withLock {
            let canonicalHome = FileTree.resolvedURL(home)
            let applications = FileTree.resolvedURL(URL(fileURLWithPath: "/Applications"))
            var result = RemovalResult(removed: [], freedBytes: 0, failures: [])
            var records: [LogEntry] = []
            for url in urls {
                let entry = FileTree.entryURL(url)
                let reason = url.isFileURL && home.isFileURL
                    ? (irregularPathReason(url) ?? refusalReason(forEntry: entry, home: canonicalHome, applications: applications))
                    : outsideReason
                if let reason {
                    result.failures.append(RemovalFailure(url: url, reason: reason))
                    records.append(LogEntry(path: url.path, bytes: 0, result: tr("失败", "failed"), reason: reason))
                    continue
                }

                let bytes = FileTree.allocatedSize(at: entry)
                do {
                    // Size calculation can take time. Check the deletion path again immediately before use.
                    guard FileTree.entryURL(url).path == entry.path else {
                        throw RemovalError(reason: tr("文件路径已变化", "The file path changed"))
                    }
                    if let reason = refusalReason(forEntry: entry, home: canonicalHome, applications: applications) {
                        throw RemovalError(reason: reason)
                    }
                    switch mode {
                    case .moveToTrash:
                        try FileManager.default.trashItem(at: entry, resultingItemURL: nil)
                    case .deletePermanently:
                        try FileManager.default.removeItem(at: entry)
                    }
                    result.removed.append(url)
                    result.freedBytes += bytes
                    records.append(LogEntry(path: url.path, bytes: bytes, result: tr("成功", "succeeded"), reason: nil))
                } catch {
                    let reason = (error as? RemovalError)?.reason ?? removalReason(for: error, mode: mode)
                    result.failures.append(RemovalFailure(url: url, reason: reason))
                    records.append(LogEntry(path: url.path, bytes: bytes, result: tr("失败", "failed"), reason: reason))
                }
            }
            if home.isFileURL { appendLog(records, mode: mode, home: canonicalHome) }
            return result
        }
    }

    private struct RemovalError: Error {
        let reason: String
    }

    private static func removalReason(for error: Error, mode: RemovalMode) -> String {
        switch (error as NSError).code {
        case NSFileNoSuchFileError, NSFileReadNoSuchFileError: return tr("文件不存在", "File not found")
        case NSFileWriteNoPermissionError, NSFileReadNoPermissionError: return tr("没有权限删除此文件", "No permission to remove this file")
        default: return mode == .moveToTrash ? tr("无法将文件移到废纸篓", "Could not move the file to the Trash") : tr("无法删除文件", "Could not delete the file")
        }
    }

    private struct LogEntry {
        let path: String
        let bytes: UInt64
        let result: String
        let reason: String?
    }

    private static func appendLog(_ records: [LogEntry], mode: RemovalMode, home: URL) {
        // Open each component from the home directory so a link cannot redirect audit writes.
        var directory = open(home.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { return }
        defer { close(directory) }
        for component in ["Library", "Logs", "MacPulse"] {
            if mkdirat(directory, component, 0o700) != 0 && errno != EEXIST { return }
            let child = openat(directory, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard child >= 0 else { return }
            close(directory)
            directory = child
        }
        let log = openat(directory, "removals.log",
                         O_WRONLY | O_CREAT | O_APPEND | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard log >= 0 else { return }
        let handle = FileHandle(fileDescriptor: log, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(log, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1
        else { return }
        // 几个 MacPulse 同时清理时排队写；关掉文件时自动放开
        _ = flock(log, LOCK_EX)
        rotateLogIfNeeded(directory: directory, log: log, limit: logRotationBytes)

        let timestamp = ISO8601DateFormatter().string(from: Date())
        let modeName = mode == .moveToTrash ? "moveToTrash" : "deletePermanently"
        let entries = records.isEmpty ? [LogEntry(path: "", bytes: 0, result: tr("无目标", "no targets"), reason: nil)] : records
        var data = Data()
        for entry in entries {
            var fields: [String: Any] = [
                "time": timestamp, "mode": modeName, "path": entry.path, "bytes": entry.bytes, "result": entry.result,
            ]
            if let reason = entry.reason { fields["reason"] = reason }
            if let line = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes]) {
                data.append(line)
                data.append(0x0A)
            }
        }
        try? handle.write(contentsOf: data)
    }

    /// 删除记录超过 1 MiB 就整份压缩存成 removals-<时间>.log.gz（同一目录），再从空文件接着记。
    /// 一行都不丢：旧记录只是换成压缩包（JSON 行压缩后约小 9 倍），哪一步失败都保持原样继续追加。
    static let logRotationBytes = 1 << 20

    /// 调用方已经锁住 log（flock）。directory、log 是已核对过的目录和日志文件描述符。
    static func rotateLogIfNeeded(directory: Int32, log: Int32, limit: Int) {
        var before = stat()
        guard fstat(log, &before) == 0, before.st_size >= limit else { return }
        // 用目录描述符重新只读打开，并确认还是同一个文件
        let reader = openat(directory, "removals.log", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard reader >= 0 else { return }
        defer { close(reader) }
        var opened = stat()
        guard fstat(reader, &opened) == 0, opened.st_dev == before.st_dev, opened.st_ino == before.st_ino else { return }
        var contents = [UInt8](repeating: 0, count: Int(before.st_size))
        var offset = 0
        while offset < contents.count {
            let count = contents.withUnsafeMutableBytes { pread(reader, $0.baseAddress! + offset, $0.count - offset, off_t(offset)) }
            guard count > 0 else { return }
            offset += count
        }
        guard let archive = gzip(contents) else { return }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        for attempt in 0..<100 {
            let name = attempt == 0 ? "removals-\(stamp).log.gz" : "removals-\(stamp)-\(attempt).log.gz"
            let output = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            if output < 0 {
                if errno == EEXIST { continue }
                return
            }
            var written = 0
            while written < archive.count {
                let count = archive.withUnsafeBytes { write(output, $0.baseAddress! + written, $0.count - written) }
                guard count > 0 else { break }
                written += count
            }
            let saved = written == archive.count && fsync(output) == 0
            close(output)
            // 存档没写完整，或者读完之后又有人写进了日志：删掉这份存档，日志原样保留
            var after = stat()
            guard saved, fstat(log, &after) == 0, after.st_size == before.st_size else {
                unlinkat(directory, name, 0)
                return
            }
            _ = ftruncate(log, 0)
            return
        }
    }

    /// gzip 格式（访达双击即可解开，也可以用 zcat 看）。
    static func gzip(_ input: [UInt8]) -> [UInt8]? {
        var stream = z_stream()
        // windowBits 15 + 16：写 gzip 头和校验
        guard deflateInit2_(&stream, 9, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { deflateEnd(&stream) }
        var output = [UInt8](repeating: 0, count: Int(deflateBound(&stream, uLong(input.count))) + 32)
        var input = input
        let result = input.withUnsafeMutableBufferPointer { source in
            output.withUnsafeMutableBufferPointer { target in
                stream.next_in = source.baseAddress
                stream.avail_in = uInt(source.count)
                stream.next_out = target.baseAddress
                stream.avail_out = uInt(target.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard result == Z_STREAM_END else { return nil }
        return Array(output.prefix(Int(stream.total_out)))
    }
}
