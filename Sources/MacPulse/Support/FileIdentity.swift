import Foundation
import PulseCore

/// 文件身份：所在卷 + inode + 类型；普通文件再加大小和修改时间。
/// 扫描后记下，删除前（在后台线程）核对，防止「扫描完之后这个位置换成了别的文件 / 被原地改写」时删错。
struct FileIdentity: Hashable, Sendable {
    let device: UInt64
    let inode: UInt64
    let type: UInt16
    let size: Int64?
    let modifiedSeconds: Int?
    let modifiedNanoseconds: Int?

    /// 不跟随符号链接，读的是这个路径本身。可能在慢速网络卷上阻塞，只在后台线程调用。
    static func of(_ url: URL) -> FileIdentity? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        let type = UInt16(st.st_mode) & UInt16(S_IFMT)
        let regular = type == UInt16(S_IFREG)
        return FileIdentity(
            device: UInt64(bitPattern: Int64(st.st_dev)),
            inode: UInt64(st.st_ino),
            type: type,
            size: regular ? Int64(st.st_size) : nil,
            modifiedSeconds: regular ? Int(st.st_mtimespec.tv_sec) : nil,
            modifiedNanoseconds: regular ? Int(st.st_mtimespec.tv_nsec) : nil)
    }

    static func snapshot(_ urls: [URL]) -> [String: FileIdentity] {
        var map: [String: FileIdentity] = [:]
        for url in urls { if let id = of(url) { map[url.path] = id } }
        return map
    }

    /// 扫描结束后记身份：普通文件的修改时间要和扫描时读到的一致，否则说明扫描途中被改过，
    /// 不记它（删除时会被当成「已改动」拒绝，提示重新扫描）。
    static func snapshot(_ items: [(url: URL, scannedModified: Date?)]) -> [String: FileIdentity] {
        var map: [String: FileIdentity] = [:]
        for item in items {
            guard let id = of(item.url) else { continue }
            if let scanned = item.scannedModified, let date = id.modifiedDate,
               abs(scanned.timeIntervalSince(date)) > 0.001 { continue }
            map[item.url.path] = id
        }
        return map
    }

    /// 前后两次记的身份都一样的才保留：两次之间（扫描途中）变过的一律不认。
    static func stable(before: [String: FileIdentity], after: [String: FileIdentity]) -> [String: FileIdentity] {
        after.filter { before[$0.key] == $0.value }
    }

    var modifiedDate: Date? {
        guard let s = modifiedSeconds, let ns = modifiedNanoseconds else { return nil }
        return Date(timeIntervalSince1970: Double(s) + Double(ns) / 1_000_000_000)
    }

    /// 把身份已变化（或扫描时没记到）的目标挑出来，作为失败项返回，其余照常删除。
    static func partition(_ urls: [URL], expected: [String: FileIdentity]) -> (keep: [URL], changed: [RemovalFailure]) {
        var keep: [URL] = []
        var changed: [RemovalFailure] = []
        for url in urls {
            let now = of(url)
            if let want = expected[url.path], let now, want == now {
                keep.append(url)
            } else if now == nil {
                changed.append(RemovalFailure(url: url, reason: L("文件已不存在", "File not found")))
            } else {
                changed.append(RemovalFailure(url: url, reason: L("文件在扫描后已更改，请重新扫描", "The file changed after the scan. Scan again.")))
            }
        }
        return (keep, changed)
    }

    /// 在后台逐项删除：每一项都紧挨着删除前再核对一次身份（前面的大目录删得慢时，后面的文件也可能被改写）。
    static func verifiedRemove(_ urls: [URL], expected: [String: FileIdentity], mode: RemovalMode) async -> RemovalResult {
        await Task.detached(priority: .userInitiated) { () -> RemovalResult in
            var removed: [URL] = []
            var freed: UInt64 = 0
            var failures: [RemovalFailure] = []
            for url in urls {
                let (keep, changed) = partition([url], expected: expected)
                failures += changed
                guard !keep.isEmpty else { continue }
                // 前面核对过一次；Cleaner 算大小（大目录要好一阵）之后、紧挨着删之前再核对一次
                let r = await Cleaner.remove(keep, mode: mode, stillValid: { url in
                    guard let want = expected[url.path], let now = FileIdentity.of(url) else { return false }
                    return want == now
                })
                removed += r.removed
                freed += r.freedBytes
                failures += r.failures
            }
            return RemovalResult(removed: removed, freedBytes: freed, failures: failures)
        }.value
    }
}

extension RemovalResult {
    func adding(failures extra: [RemovalFailure]) -> RemovalResult {
        RemovalResult(removed: removed, freedBytes: freedBytes, failures: extra + failures)
    }
}
