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

/// 先去掉测试加的 ACL（拒绝删除的条目会挡住删目录），再删。哪一步失败都记成测试问题，不悄悄吞掉。
private func removeFolder(_ dir: URL) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/chmod")
    process.arguments = ["-N", dir.path]
    do {
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "chmod -N 没能去掉 \(dir.path) 的 ACL")
    } catch {
        Issue.record(error, "没能运行 chmod -N")
    }
    do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error, "没能删掉 \(dir.path)") }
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
    var cleaned = false
    // 加 ACL 失败提前退出时也要删掉目录
    defer { if !cleaned { removeFolder(dir) } }
    try chmodACL("everyone deny delete", dir.path)
    removeFolder(dir)
    cleaned = true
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

/// 打包前的检查脚本：找到标记要拒绝，没找到放行，读不了文件也拒绝。
/// 标记后面跟着大量可打印内容：如果脚本改回 strings | grep -q 的写法（会因 SIGPIPE 把「找到」当成「没找到」），这里会失败。
@Test func theReleaseCheckRefusesABinaryWithTheDrill() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let script = root.appendingPathComponent("scripts/check_no_drill.sh").path
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-drillcheck-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    func run(_ file: String, locale: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script, file]
        // 中文、UTF-8 环境下 Bash 3.2 会把紧贴变量名的全角字符当成变量名的一部分：几种环境都要跑
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": locale]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    let filler = String(repeating: "printable filler line for strings output\n", count: 60_000)
    var withDrill = Data([0, 1, 2])
    withDrill.append(Data("MACPULSE_QUIT_DRILL".utf8))
    withDrill.append(contentsOf: [0])
    withDrill.append(Data(filler.utf8))
    let bad = dir.appendingPathComponent("with-drill")
    try withDrill.write(to: bad)
    let good = dir.appendingPathComponent("without-drill")
    try Data(filler.utf8).write(to: good)
    // 调试用的「动画放慢」开关也不能进正式版
    var withSlowMotion = Data([0, 1, 2])
    withSlowMotion.append(Data("MACPULSE_SLOW_MOTION".utf8))
    withSlowMotion.append(contentsOf: [0])
    withSlowMotion.append(Data(filler.utf8))
    let slow = dir.appendingPathComponent("with-slow-motion")
    try withSlowMotion.write(to: slow)

    for locale in ["C", "en_US.UTF-8", "zh_CN.UTF-8"] {
        #expect(try run(bad.path, locale: locale) == 1, "\(locale)")
        #expect(try run(slow.path, locale: locale) == 1, "\(locale)")
        #expect(try run(good.path, locale: locale) == 0, "\(locale)")
        #expect(try run(dir.appendingPathComponent("missing").path, locale: locale) == 2, "\(locale)")
    }
}
