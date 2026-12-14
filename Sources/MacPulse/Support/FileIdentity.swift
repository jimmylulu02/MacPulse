import Foundation
import PulseCore

/// 文件身份：所在卷 + inode。扫描后记下，删除前核对，防止「扫描完之后同名位置换成了另一个文件」时删错。
struct FileIdentity: Hashable, Sendable {
    let device: UInt64
    let inode: UInt64

    /// 不跟随符号链接，读的是这个路径本身。
    static func of(_ url: URL) -> FileIdentity? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return FileIdentity(device: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino))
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
            if let want = expected[url.path], let now = of(url), want == now {
                keep.append(url)
            } else if of(url) == nil {
                changed.append(RemovalFailure(url: url, reason: L("文件已不存在", "File not found")))
            } else {
                changed.append(RemovalFailure(url: url, reason: L("扫描后这个位置换成了别的文件，请重新扫描", "This file was replaced after the scan. Scan again.")))
            }
        }
        return (keep, changed)
    }
}

extension RemovalResult {
    func adding(failures extra: [RemovalFailure]) -> RemovalResult {
        RemovalResult(removed: removed, freedBytes: freedBytes, failures: extra + failures)
    }
}
