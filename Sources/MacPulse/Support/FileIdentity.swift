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
                changed.append(RemovalFailure(url: url, reason: L("扫描后这个文件被替换或改动过，请重新扫描", "This file was replaced or changed after the scan. Scan again.")))
            }
        }
        return (keep, changed)
    }

    /// 后台核对身份后再删除；核对和删除都不在主线程。
    static func verifiedRemove(_ urls: [URL], expected: [String: FileIdentity], mode: RemovalMode) async -> RemovalResult {
        await Task.detached(priority: .userInitiated) { () -> RemovalResult in
            let (keep, changed) = partition(urls, expected: expected)
            let r = keep.isEmpty ? RemovalResult(removed: [], freedBytes: 0, failures: [])
                : await Cleaner.remove(keep, mode: mode)
            return r.adding(failures: changed)
        }.value
    }
}

extension RemovalResult {
    func adding(failures extra: [RemovalFailure]) -> RemovalResult {
        RemovalResult(removed: removed, freedBytes: freedBytes, failures: extra + failures)
    }
}
