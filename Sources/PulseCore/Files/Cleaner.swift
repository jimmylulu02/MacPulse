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

    /// 测试用：算完大小、删除之前调用（模拟「算大小的这段时间里这个位置被换掉」）。
    nonisolated(unsafe) static var afterSizingForTesting: ((URL) -> Void)?

    /// 这个路径本身（不跟随符号链接）的卷 + inode + 类型。
    private static func entryIdentity(_ url: URL) -> (UInt64, UInt64, UInt16)? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return (UInt64(bitPattern: Int64(st.st_dev)), UInt64(st.st_ino), UInt16(st.st_mode) & UInt16(S_IFMT))
    }

    static func remove(_ urls: [URL], mode: RemovalMode, home: URL,
                       stillValid: (@Sendable (URL) -> Bool)? = nil) -> RemovalResult {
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

                let identity = entryIdentity(entry)
                let bytes = FileTree.allocatedSize(at: entry)
                afterSizingForTesting?(entry)
                do {
                    // Size calculation can take time. Check the deletion path again immediately before use.
                    guard FileTree.entryURL(url).path == entry.path else {
                        throw RemovalError(reason: tr("文件路径已变化", "The file path changed"))
                    }
                    if let reason = refusalReason(forEntry: entry, home: canonicalHome, applications: applications) {
                        throw RemovalError(reason: reason)
                    }
                    // 算大小期间同一个路径上换成了别的东西（卷、inode、类型任何一样不同）：不删
                    let changed = tr("文件在扫描后已更改，请重新扫描", "The file changed after the scan. Scan again.")
                    guard let identity, let current = entryIdentity(entry), current == identity else {
                        throw RemovalError(reason: changed)
                    }
                    // 调用方的核对（例如扫描时记下的身份）放在最后、紧挨着删
                    if let stillValid, !stillValid(url) { throw RemovalError(reason: changed) }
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
    /// 压缩时每次读多少（整份日志不进内存）。
    static let rotationChunkBytes = 64 * 1024

    /// 调用方已经锁住 log（flock）。directory、log 是已核对过的目录和日志文件描述符。
    ///
    /// 旧版本的 MacPulse 写日志时不加锁：从开始读到清空之间它可能又追加了几行。所以存档写完、落盘后，
    /// 清空前的最后一刻再核对一次：大小、修改时间、最后一段内容都和压缩时读到的一样才清空，
    /// 否则删掉这份存档、日志原样保留（下次再轮换）。存档用 F_FULLFSYNC 写到盘上，再同步目录，断电也不丢。
    /// beforeTruncate 只给测试用：模拟在核对之前有人追加。
    static func rotateLogIfNeeded(directory: Int32, log: Int32, limit: Int, beforeTruncate: (() -> Void)? = nil) {
        var before = stat()
        guard fstat(log, &before) == 0, before.st_size >= limit, before.st_nlink == 1 else { return }
        // 用目录描述符重新只读打开，并确认还是同一个文件
        let reader = openat(directory, "removals.log", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard reader >= 0 else { return }
        defer { close(reader) }
        var opened = stat()
        guard fstat(reader, &opened) == 0, opened.st_dev == before.st_dev, opened.st_ino == before.st_ino else { return }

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
            // 一段一段读、一段一段压缩写出；记下最后读到的一段，清空前对照
            let length = Int(before.st_size)
            var tail: [UInt8] = []
            var saved = gzip(from: reader, length: length, to: output, tail: &tail)
            if saved, fcntl(output, F_FULLFSYNC) != 0 { saved = fsync(output) == 0 }
            close(output)
            // 存档的目录项也落盘
            if saved { saved = fsync(directory) == 0 }
            beforeTruncate?()
            // 清空前最后一刻再核对：日志还是读的时候那样（没人追加、没人改过）
            guard saved, unchanged(log: log, reader: reader, since: before, tail: tail) else {
                unlinkat(directory, name, 0)
                return
            }
            _ = ftruncate(log, 0)
            return
        }
    }

    /// 日志和压缩时一样：同一个文件、大小和修改时间（纳秒）都没变、最后一段内容一样。
    private static func unchanged(log: Int32, reader: Int32, since before: stat, tail: [UInt8]) -> Bool {
        var now = stat()
        guard fstat(log, &now) == 0, now.st_dev == before.st_dev, now.st_ino == before.st_ino,
              now.st_size == before.st_size,
              now.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec, now.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
        else { return false }
        guard !tail.isEmpty else { return now.st_size == 0 }
        var check = [UInt8](repeating: 0, count: tail.count)
        let offset = off_t(before.st_size) - off_t(tail.count)
        let count = check.withUnsafeMutableBytes { pread(reader, $0.baseAddress!, $0.count, offset) }
        return count == tail.count && check == tail
    }

    /// 把 reader 的前 length 字节压缩成 gzip（访达双击即可解开，也可以用 zcat 看）写进 output，每次读 rotationChunkBytes。
    /// tail 返回读到的最后一段（最多 4 KB）。
    static func gzip(from reader: Int32, length: Int, to output: Int32, tail: inout [UInt8]) -> Bool {
        var stream = z_stream()
        guard deflateInit2_(&stream, 9, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return false }
        defer { deflateEnd(&stream) }
        var input = [UInt8](repeating: 0, count: rotationChunkBytes)
        var buffer = [UInt8](repeating: 0, count: rotationChunkBytes)

        func writeAll(_ count: Int) -> Bool {
            var written = 0
            while written < count {
                let n = buffer.withUnsafeBytes { write(output, $0.baseAddress! + written, count - written) }
                guard n > 0 else { return false }
                written += n
            }
            return true
        }

        var offset = 0
        var finished = false
        while !finished {
            let want = min(input.count, length - offset)
            var got = 0
            while got < want {
                let n = input.withUnsafeMutableBytes { pread(reader, $0.baseAddress! + got, want - got, off_t(offset + got)) }
                guard n > 0 else { return false }
                got += n
            }
            offset += got
            if got > 0 { tail = Array(input[max(0, got - 4096)..<got]) }
            let flush = offset >= length ? Z_FINISH : Z_NO_FLUSH
            var result = Z_OK
            let ok = input.withUnsafeMutableBufferPointer { source -> Bool in
                stream.next_in = source.baseAddress
                stream.avail_in = uInt(got)
                repeat {
                    let produced = buffer.withUnsafeMutableBufferPointer { target -> Int in
                        stream.next_out = target.baseAddress
                        stream.avail_out = uInt(target.count)
                        result = deflate(&stream, flush)
                        return target.count - Int(stream.avail_out)
                    }
                    guard result != Z_STREAM_ERROR, writeAll(produced) else { return false }
                } while stream.avail_out == 0 || (flush == Z_FINISH && result != Z_STREAM_END)
                return true
            }
            guard ok else { return false }
            finished = flush == Z_FINISH
            if finished && result != Z_STREAM_END { return false }
        }
        return true
    }
}
