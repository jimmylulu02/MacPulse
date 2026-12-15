import Darwin
import Foundation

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
}
