import Darwin
import Foundation
import Testing
@testable import PulseCore

// 第 5 轮审查后的补充：agy 所在卷、Codex 日志遍历顺序、可取消命令的收尾、外部数字的范围。

private let followUpNow = Date(timeIntervalSince1970: 1_797_240_000)

private func followUpHome() throws -> URL {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("mp-r5-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    return home
}

@Test func agyMustLiveOnALocalVolumeThatHonoursOwnership() {
    // 本机磁盘上的普通目录认归属；不存在的路径读不出卷信息，按不安全处理
    #expect(AIQuotaReader.volumeHonoursOwnership("/"))
    #expect(AIQuotaReader.volumeHonoursOwnership(NSTemporaryDirectory()))
    #expect(AIQuotaReader.volumeHonoursOwnership(FileManager.default.homeDirectoryForCurrentUser.path))
    #expect(!AIQuotaReader.volumeHonoursOwnership("/no/such/place/\(UUID().uuidString)"))
}

@Test func datedFoldersAreWalkedBeforeOtherNames() {
    let names = ["archive", "2025", "2026", "rollout-a.jsonl", ".hidden", "12", "v2"]
    #expect(AIQuotaReader.newestFirst(names) == ["2026", "2025", "12", "v2", "rollout-a.jsonl", "archive", ".hidden"])
}

@Test func aBigNonDatedFolderDoesNotUseUpTheCodexBudget() async throws {
    let home = try followUpHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let sessions = home.appendingPathComponent(".codex/sessions", isDirectory: true)
    let line = #"{"timestamp":"2026-12-14T05:59:03Z","payload":{"rate_limits":{"primary":{"used_percent":25,"window_minutes":300,"resets_at":1797248046}}}}"#
    // 名字按字母排在年份前面的大目录
    let archive = sessions.appendingPathComponent("archive", isDirectory: true)
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
    for index in 0..<10 { try Data("x".utf8).write(to: archive.appendingPathComponent("note-\(index).txt")) }
    let newest = sessions.appendingPathComponent("2026/12/14/rollout-2026-12-14T08-59-03-new.jsonl")
    try FileManager.default.createDirectory(at: newest.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(line.utf8).write(to: newest)
    try FileManager.default.setAttributes([.modificationDate: followUpNow], ofItemAtPath: newest.path)

    var reader = AIQuotaReader(home: home)
    reader.codexEntryLimit = 5   // 2026、12、14、日志：4 项就够；archive 排在后面
    #expect(try await reader.codex(now: followUpNow).get().windows.first?.remainingFraction == 0.75)
}

@Test func cancellableCommandStopsReadingSoonAfterItExits() async {
    // 命令马上结束，后台进程还往管道里写 3 秒：可取消的命令只多读约 1 秒
    let script = "(i=0; while [ $i -lt 30 ]; do echo tick; sleep 0.1; i=$((i+1)); done) & echo done; exit 0"
    let started = Date()
    let result = await SystemCommand(executable: "/bin/sh", arguments: ["-c", script])
        .run(timeout: 20, terminateOnCancel: true)
    #expect(result.succeeded)
    #expect(result.output.contains("done"))   // 后台的 tick 可能先打出来
    #expect(Date().timeIntervalSince(started) < 2.5)
}

@Test func outsideNumbersStayInASaneRange() {
    #expect(SpeedTest.number(NSNumber(value: 5e8)) == 5e8)
    #expect(SpeedTest.number(NSNumber(value: 1e16)) == nil)
    #expect(SpeedTest.number(NSNumber(value: -1e300)) == nil)
    #expect(SpeedTest.number(NSNumber(value: true)) == nil)
    let huge = #"{"dl_throughput":1e300,"ul_throughput":1000}"#
    #expect(SpeedTest.parse(json: Data(huge.utf8), date: followUpNow) == nil)
    let latency = #"{"dl_throughput":1000,"ul_throughput":1000,"base_rtt":1e300,"responsiveness":1e200}"#
    let parsed = SpeedTest.parse(json: Data(latency.utf8), date: followUpNow)
    #expect(parsed?.idleLatencyMilliseconds == nil && parsed?.responsivenessRPM == nil)

    #expect(WiFiInfo.positive(866) == 866)
    #expect(WiFiInfo.positive(.infinity) == nil)
    #expect(WiFiInfo.positive(2e6) == nil)
    #expect(WiFiInfo.positive(0) == nil)
}

@Test func datedFolderNamesCompareAsNumbers() {
    #expect(AIQuotaReader.newestFirst(["9", "10", "2026", "999"]) == ["2026", "999", "10", "9"])
}

@Test func negativeSpeedReadingsAreRejected() {
    let negative = #"{"dl_throughput":-5,"ul_throughput":1000}"#
    #expect(SpeedTest.parse(json: Data(negative.utf8), date: followUpNow) == nil)
    let odd = #"{"dl_throughput":1000,"ul_throughput":1000,"base_rtt":-3,"responsiveness":-1}"#
    let parsed = SpeedTest.parse(json: Data(odd.utf8), date: followUpNow)
    #expect(parsed != nil && parsed?.idleLatencyMilliseconds == nil && parsed?.responsivenessRPM == nil)
}

@Test func homeVolumeIsMountedByRootOrTheUser() {
    var info = statfs()
    #expect(statfs(FileManager.default.homeDirectoryForCurrentUser.path, &info) == 0)
    #expect(info.f_owner == 0 || info.f_owner == getuid())
    #expect(AIQuotaReader.volumeHonoursOwnership(FileManager.default.homeDirectoryForCurrentUser.path))
}
