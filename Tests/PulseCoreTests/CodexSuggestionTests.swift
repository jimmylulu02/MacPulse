import Darwin
import Foundation
import Testing
@testable import PulseCore

// 合并前最后一次复核的建议：检查期间只改所属组或只改 ACL 也要发现；日期目录名忽略开头的 0。

private func tempFolder() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-sugg-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
    return dir
}

private func chmodACL(_ rule: String, _ path: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/chmod")
    process.arguments = ["+a", rule, path]
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
}

/// 先去掉测试加的 ACL（拒绝删除的条目会挡住删目录），再删。
private func removeFolder(_ dir: URL) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/chmod")
    process.arguments = ["-N", dir.path]
    try? process.run()
    process.waitUntilExit()
    try? FileManager.default.removeItem(at: dir)
}

@Test func anACLOnlyChangeIsNoticed() throws {
    let dir = try tempFolder()
    defer { removeFolder(dir) }
    let before = AIQuotaReader.aclSnapshot(dir.path)
    #expect(before == [])
    #expect(AIQuotaReader.aclUnchanged(dir.path, since: before))
    // 只加一条 ACL，权限位不变
    var info = stat()
    try #require(lstat(dir.path, &info) == 0)
    try chmodACL("everyone deny delete", dir.path)
    #expect(AIQuotaReader.metadataUnchanged(dir.path, since: info))   // 权限位、所有者都没变……
    #expect(!AIQuotaReader.aclUnchanged(dir.path, since: before))     // ……但 ACL 变了，能发现
    #expect(!AIQuotaReader.aclUnchanged(dir.path, since: nil))        // 先前读不出来的不算一样
    // ACL 没再变时，前后两次读到的二进制形式一样（不会误判）
    let withACL = AIQuotaReader.aclSnapshot(dir.path)
    #expect(withACL != nil && withACL != [])
    #expect(AIQuotaReader.aclUnchanged(dir.path, since: withACL))
}

@Test func theTestFolderIsReallyRemoved() throws {
    let dir = try tempFolder()
    try chmodACL("everyone deny delete", dir.path)
    removeFolder(dir)
    #expect(!FileManager.default.fileExists(atPath: dir.path))
}

@Test func aGroupOnlyChangeIsNoticed() throws {
    let dir = try tempFolder()
    defer { removeFolder(dir) }
    var info = stat()
    try #require(lstat(dir.path, &info) == 0)
    // 换成自己所在的另一个组（everyone，gid 12）
    let other: gid_t = info.st_gid == 12 ? 20 : 12
    try #require(chown(dir.path, uid_t.max, other) == 0)   // uid 传 -1 表示不改所有者
    #expect(!AIQuotaReader.metadataUnchanged(dir.path, since: info))
}

@Test func datedFolderNamesIgnoreLeadingZeros() {
    #expect(AIQuotaReader.newestFirst(["01", "9", "10", "009", "2026", "00"]) == ["2026", "10", "9", "009", "01", "00"])
}

@Test func newResultsAndSavedHistoryUseTheSameRule() {
    // 同一个数，新测出的结果和读回的历史记录判断必须一致
    for value in [0, 1, 999_999_999_999_999, 1e15, 2e15, -0.5, -1] as [Double] {
        let json = #"{"dl_throughput":\#(value),"ul_throughput":1}"#
        let parsed = SpeedTest.parse(json: Data(json.utf8), date: Date(timeIntervalSince1970: 0))
        #expect((parsed != nil) == SpeedTest.isValidReading(value), "\(value)")
    }
}
