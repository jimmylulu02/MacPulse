import Foundation
import Testing
@testable import PulseCore

private let quotaNow = Date(timeIntervalSince1970: 1_797_230_000)
private let codexPrimaryReset = Date(timeIntervalSince1970: 1_797_248_046)
private let codexWeeklyReset = Date(timeIntervalSince1970: 1_797_695_194)
private let ordinaryCodexLine = #"{"type":"event_msg","payload":{"type":"task_complete"}}"#

private func codexLine(usedPercent: Int = 44) -> String {
    #"""
    {"timestamp":"2026-12-14T05:59:03.512Z","ordinal":12,"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{},"last_token_usage":{},"last_usage_includes_reasoning":true,"model_context_window":272000},"rate_limits":{"limit_id":"codex","limit_name":null,"primary":{"used_percent":\#(usedPercent),"window_minutes":300,"resets_at":1797248046},"secondary":{"used_percent":45.0,"window_minutes":10080,"resets_at":1797695194},"credits":{"has_credits":true,"unlimited":false,"balance":"727.59"},"individual_limit":null,"spend_control_reached":null,"plan_type":"plus","rate_limit_reached_type":null}}}
    """#
}

private let geminiUsage = #"""
    {
      "conversation_id": "", "status": "SUCCESS", "response": "...", "duration_seconds": 0,
      "num_turns": 0, "usage": {"input_tokens": 0, "output_tokens": 0},
      "command": {"name": "usage", "data": {"groups": [
        {"name": "Gemini Models", "buckets": [
          {"id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly",
           "remaining_fraction": 0.8693323731422424, "reset_time": "2026-12-19T22:51:12Z"},
          {"id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h",
           "remaining_fraction": 0.8216074109077454, "reset_time": "2026-12-14T07:36:27Z"}
        ]},
        {"name": "Claude and GPT models", "buckets": [
          {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"},
          {"id": "3p-5h", "window": "5h", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"}
        ]}
      ]}}
    }
    """#

private let speedOutput = #"""
    {"base_rtt":14.496543884277344,"dl_throughput":645865856,"ul_throughput":181241536,
     "responsiveness":1370.331787109375,"interface_name":"en7","end_date":"2026-12-14 01:09:14.779",
     "test_endpoint":"uschi5-edge-fx-010.aaplimg.com","other":{"interface-type":{"wired":185}}}
    """#

private func makeQuotaTestHome() throws -> URL {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    return home
}

private func writeCodexLog(_ content: String, to url: URL, modifiedAt: Date) throws {
    try Data(content.utf8).write(to: url)
    try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
}

@Test func codexRateLimitsReadBothWindowsAndTimestamp() throws {
    let quota = try #require(AIQuotaReader.parseCodexRateLimits(jsonLine: codexLine(), now: quotaNow))
    #expect(quota.provider == .codex)
    #expect(quota.plan == "plus")
    #expect(abs(quota.asOf.timeIntervalSince1970 - 1_797_227_943.512) < 1e-6)
    #expect(quota.windows.map(\.kind) == [.fiveHour, .weekly])
    let fiveHour = try #require(quota.windows.first)
    let weekly = try #require(quota.windows.last)
    #expect(abs(fiveHour.remainingFraction - 0.56) < 1e-12)
    #expect(abs(weekly.remainingFraction - 0.55) < 1e-12)
    #expect(fiveHour.resetsAt == codexPrimaryReset)
    #expect(weekly.resetsAt == codexWeeklyReset)
}

@Test func codexRateLimitsRestoreAnExpiredWindow() throws {
    let quota = try #require(AIQuotaReader.parseCodexRateLimits(
        jsonLine: codexLine(), now: codexPrimaryReset.addingTimeInterval(1)
    ))
    #expect(quota.windows.first == QuotaWindow(kind: .fiveHour, remainingFraction: 1, resetsAt: nil))
    #expect(quota.windows.last?.resetsAt == codexWeeklyReset)
}

@Test(arguments: [#"{"payload":{"rate_limits":null}}"#, ordinaryCodexLine, "{"])
func codexRateLimitsRejectMissingNullAndMalformedRecords(line: String) {
    #expect(AIQuotaReader.parseCodexRateLimits(jsonLine: line, now: quotaNow) == nil)
}

@Test func codexRateLimitsUseQueryTimeForAnInvalidTimestamp() throws {
    let line = codexLine().replacingOccurrences(of: "2026-12-14T05:59:03.512Z", with: "2026-12-14T05:59:03.512Zx")
    let quota = try #require(AIQuotaReader.parseCodexRateLimits(jsonLine: line, now: quotaNow))
    #expect(quota.asOf == quotaNow)
}

@Test func codexRateLimitsKeepTheFirstWindowOfEachKind() throws {
    let line = #"""
        {"timestamp":"2026-12-14T05:59:03Z","payload":{"rate_limits":{
          "primary":{"used_percent":-10,"window_minutes":720,"resets_at":1797248046},
          "secondary":{"used_percent":25,"window_minutes":300,"resets_at":1797248046}
        }}}
        """#
    let quota = try #require(AIQuotaReader.parseCodexRateLimits(jsonLine: line, now: quotaNow))
    #expect(quota.asOf == Date(timeIntervalSince1970: 1_797_227_943))
    #expect(quota.plan == nil)
    #expect(quota.windows == [QuotaWindow(kind: .fiveHour, remainingFraction: 1, resetsAt: codexPrimaryReset)])
}

@Test func codexReaderPrefersNewestFileAndLastUsableLine() async throws {
    let home = try makeQuotaTestHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let sessions = home.appendingPathComponent(".codex/sessions/2026/12/14", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let newest = [ordinaryCodexLine, codexLine(usedPercent: 50), codexLine(usedPercent: 25),
                  #"{"payload":{"rate_limits":null}}"#, ordinaryCodexLine, ""].joined(separator: "\n")
    try writeCodexLog(newest, to: sessions.appendingPathComponent("rollout-a.jsonl"), modifiedAt: quotaNow)
    try writeCodexLog(codexLine(usedPercent: 75), to: sessions.appendingPathComponent("rollout-z.jsonl"),
                      modifiedAt: quotaNow.addingTimeInterval(-60))

    let quota = try await AIQuotaReader(home: home).codex(now: quotaNow).get()
    #expect(quota.windows.first?.remainingFraction == 0.75)
}

@Test func codexReaderDistinguishesMissingInstallationFromMissingData() async throws {
    let home = try makeQuotaTestHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let reader = AIQuotaReader(home: home)
    let missingInstallation = await reader.codex(now: quotaNow)
    #expect(missingInstallation == .failure(.notInstalled))

    let sessions = home.appendingPathComponent(".codex/sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try writeCodexLog(ordinaryCodexLine, to: sessions.appendingPathComponent("rollout-a.jsonl"), modifiedAt: quotaNow)
    let missingData = await reader.codex(now: quotaNow)
    #expect(missingData == .failure(.noData))
}

@Test func codexReaderSkipsOldFilesAndStopsAfterThirtyRecentFiles() async throws {
    let home = try makeQuotaTestHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let reader = AIQuotaReader(home: home)
    let sessions = home.appendingPathComponent(".codex/sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let quotaFile = sessions.appendingPathComponent("rollout-quota.jsonl")
    try writeCodexLog(codexLine(), to: quotaFile, modifiedAt: quotaNow.addingTimeInterval(-31 * 86_400))
    let oldOnly = await reader.codex(now: quotaNow)
    #expect(oldOnly == .failure(.noData))

    try FileManager.default.setAttributes([.modificationDate: quotaNow.addingTimeInterval(-60)],
                                          ofItemAtPath: quotaFile.path)
    for index in 0..<30 {
        let file = sessions.appendingPathComponent("rollout-\(index).jsonl")
        try writeCodexLog(ordinaryCodexLine, to: file, modifiedAt: quotaNow.addingTimeInterval(-Double(index)))
    }
    let outsideFileLimit = await reader.codex(now: quotaNow)
    #expect(outsideFileLimit == .failure(.noData))
    try FileManager.default.removeItem(at: sessions.appendingPathComponent("rollout-0.jsonl"))
    let insideFileLimit = try await reader.codex(now: quotaNow).get()
    #expect(insideFileLimit.plan == "plus")
}

@Test func codexReaderIgnoresThePrefixAndPartialLineInALargeLog() async throws {
    let home = try makeQuotaTestHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let sessions = home.appendingPathComponent(".codex/sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let file = sessions.appendingPathComponent("rollout-large.jsonl")

    // 读取起点正好落在一条坏行中看似有效的 JSON 前。
    let fragment = codexLine(usedPercent: 50)
    let padding = String(repeating: "x", count: 4 * 1_024 * 1_024 - fragment.utf8.count - 2)
    let content = "\(codexLine())\nx\(fragment)\n\(padding)\n"
    try writeCodexLog(content, to: file, modifiedAt: quotaNow)
    let reader = AIQuotaReader(home: home)
    let outsideTail = await reader.codex(now: quotaNow)
    #expect(outsideTail == .failure(.noData))

    try writeCodexLog(content + codexLine(usedPercent: 25), to: file, modifiedAt: quotaNow)
    let quota = try await reader.codex(now: quotaNow).get()
    #expect(quota.windows.first?.remainingFraction == 0.75)
}

@Test func geminiUsageReadsTheGeminiGroupInWindowOrder() throws {
    let data = Data(geminiUsage.replacingOccurrences(of: "Gemini Models", with: "gEMINI Models").utf8)
    let quota = try #require(AIQuotaReader.parseAgyUsage(json: data, now: quotaNow))
    #expect(quota.provider == .gemini)
    #expect(quota.plan == nil)
    #expect(quota.asOf == quotaNow)
    #expect(quota.windows == [
        QuotaWindow(kind: .fiveHour, remainingFraction: 0.8216074109077454,
                    resetsAt: Date(timeIntervalSince1970: 1_797_233_787)),
        QuotaWindow(kind: .weekly, remainingFraction: 0.8693323731422424,
                    resetsAt: Date(timeIntervalSince1970: 1_797_720_672)),
    ])
}

@Test func geminiUsageRequiresASuccessfulObjectWithAGeminiGroup() {
    let failed = geminiUsage.replacingOccurrences(of: "SUCCESS", with: "FAILED")
    let missingGroup = geminiUsage.replacingOccurrences(of: "Gemini Models", with: "Other Models")
    #expect(AIQuotaReader.parseAgyUsage(json: Data(failed.utf8), now: quotaNow) == nil)
    #expect(AIQuotaReader.parseAgyUsage(json: Data(missingGroup.utf8), now: quotaNow) == nil)
    #expect(AIQuotaReader.parseAgyUsage(json: Data("[\(geminiUsage)]".utf8), now: quotaNow) == nil)
}

@Test func geminiUsageHandlesSentinelAndExpiredResetTimes() throws {
    let modified = geminiUsage
        .replacingOccurrences(of: "2026-12-14T07:36:27Z", with: "1970-01-01T00:00:00Z")
        .replacingOccurrences(of: "2026-12-19T22:51:12Z", with: "2026-12-14T06:00:00.125Z")
    let quota = try #require(AIQuotaReader.parseAgyUsage(json: Data(modified.utf8), now: quotaNow))
    #expect(quota.windows.first?.resetsAt == nil)
    #expect(quota.windows.first?.remainingFraction == 0.8216074109077454)
    #expect(quota.windows.last == QuotaWindow(kind: .weekly, remainingFraction: 1, resetsAt: nil))
}

@Test func geminiReaderReportsMissingExecutable() async throws {
    let home = try makeQuotaTestHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let result = await AIQuotaReader(home: home).gemini(now: quotaNow)
    #expect(result == .failure(.notInstalled))
}

@Test func geminiReaderExtractsJSONFromLocalStubOutput() async throws {
    let home = try makeQuotaTestHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let bin = home.appendingPathComponent(".gemini/bin", isDirectory: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let stub = bin.appendingPathComponent("agy")
    let script = #"""
        #!/bin/sh
        [ "$#" -eq 2 ] && [ "$1" = usage ] && [ "$2" = --json ] || exit 2
        printf 'starting\n' >&2
        /bin/cat <<'JSON'
        \#(geminiUsage)
        JSON
        printf '\ndone\n' >&2
        """#
    try Data(script.utf8).write(to: stub)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
    // 替身没有 Google 的签名：临时签名，并让读取器只认这个测试标识
    try adHocSignForTesting(stub, identifier: "agy-test-stub")
    var reader = AIQuotaReader(home: home)
    reader.agyRequirement = #"identifier "agy-test-stub""#

    let quota = try await reader.gemini(now: quotaNow).get()
    #expect(quota.provider == .gemini)
    #expect(quota.windows.map(\.kind) == [.fiveHour, .weekly])
}

@Test func speedTestParsesThroughputLatencyAndInterface() throws {
    let result = try #require(SpeedTest.parse(json: Data(speedOutput.utf8), date: quotaNow))
    #expect(result.downloadBitsPerSecond == 645_865_856)
    #expect(result.uploadBitsPerSecond == 181_241_536)
    #expect(result.responsivenessRPM == 1370.331787109375)
    #expect(result.idleLatencyMilliseconds == 14.496543884277344)
    #expect(result.interfaceName == "en7")
    #expect(result.connection == .wired)
    #expect(result.date == quotaNow)
}

@Test func speedTestUsesTheInterfaceTypeWithTheHighestCount() {
    let wifi = speedOutput.replacingOccurrences(of: #"{"wired":185}"#, with: #"{"wifi":10}"#)
    let cellular = speedOutput.replacingOccurrences(of: #"{"wired":185}"#,
                                                     with: #"{"wifi":10,"wired":1,"cellular":20}"#)
    let other = speedOutput.replacingOccurrences(of: #"{"wired":185}"#, with: #"{"wifi":10,"tunnel":20}"#)
    #expect(SpeedTest.parse(json: Data(wifi.utf8), date: quotaNow)?.connection == .wifi)
    #expect(SpeedTest.parse(json: Data(cellular.utf8), date: quotaNow)?.connection == .cellular)
    #expect(SpeedTest.parse(json: Data(other.utf8), date: quotaNow)?.connection == .other)
}

@Test(arguments: [#"{"ul_throughput":1}"#, #"{"dl_throughput":1}"#,
                  #"{"dl_throughput":1,"ul_throughput":2,"error_code":12}"#, "{"])
func speedTestRejectsIncompleteOrFailedOutput(output: String) {
    #expect(SpeedTest.parse(json: Data(output.utf8), date: quotaNow) == nil)
}

@Test func wifiSignalUsesRSSIAndSignalToNoiseBoundaries() {
    #expect(WiFiInfo.signal(rssi: -55, noise: nil) == .excellent)
    #expect(WiFiInfo.signal(rssi: -56, noise: nil) == .good)
    #expect(WiFiInfo.signal(rssi: -67, noise: nil) == .good)
    #expect(WiFiInfo.signal(rssi: -68, noise: nil) == .fair)
    #expect(WiFiInfo.signal(rssi: -75, noise: nil) == .fair)
    #expect(WiFiInfo.signal(rssi: -76, noise: nil) == .poor)
    #expect(WiFiInfo.signal(rssi: -55, noise: -95) == .excellent)
    #expect(WiFiInfo.signal(rssi: -55, noise: -80) == .good)
    #expect(WiFiInfo.signal(rssi: -55, noise: -70) == .fair)
    #expect(WiFiInfo.signal(rssi: -55, noise: -69) == .poor)
    #expect(WiFiInfo.signal(rssi: -75, noise: -115) == .fair)
}

/// 这台 Mac 上真实出现过：11 月的旧会话文件 12 月 17 日被追加了一行别的内容，修改时间最新，
/// 里面的额度却是 11 月 24 日的；真正最新的额度在 12 月 15 日的文件里。
@Test func codexReaderTakesTheNewestRecordNotTheNewestFile() async throws {
    let home = try makeQuotaTestHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let sessions = home.appendingPathComponent(".codex/sessions/2026", isDirectory: true)
    let old = codexRecord(at: "2026-11-24T00:59:43.029Z", used: 90, weeklyUsed: 0)
    try writeCodexLog([old, ordinaryCodexLine].joined(separator: "\n"),
                      to: try codexFile(sessions, "11/23/rollout-old.jsonl"), modifiedAt: quotaNow)
    try writeCodexLog(codexRecord(at: "2026-12-13T20:36:48.315Z", used: 25, weeklyUsed: 83),
                      to: try codexFile(sessions, "12/15/rollout-new.jsonl"), modifiedAt: quotaNow.addingTimeInterval(-3_600))

    let quota = try await AIQuotaReader(home: home).codex(now: quotaNow).get()
    #expect(abs(try #require(quota.windows.last).remainingFraction - 0.17) < 1e-9)   // 本周：面板上出错的就是这一项
    #expect(quota.windows.first?.remainingFraction == 0.75)
    #expect(abs(quota.asOf.timeIntervalSince1970 - 1_797_194_208.315) < 1e-6)
}

/// 修改时间被往回改过（从备份恢复等）的文件里，更新的记录也要找到。
@Test func codexReaderDoesNotTrustModifiedTimesToStopEarly() async throws {
    let home = try makeQuotaTestHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let sessions = home.appendingPathComponent(".codex/sessions", isDirectory: true)
    try writeCodexLog(codexRecord(at: "2026-12-14T05:00:00Z", used: 90),
                      to: try codexFile(sessions, "rollout-a.jsonl"), modifiedAt: quotaNow)
    try writeCodexLog(codexRecord(at: "2026-12-14T05:10:00Z", used: 25),
                      to: try codexFile(sessions, "rollout-b.jsonl"), modifiedAt: quotaNow.addingTimeInterval(-7_200))
    let quota = try await AIQuotaReader(home: home).codex(now: quotaNow).get()
    #expect(quota.windows.first?.remainingFraction == 0.75)
}

/// 时钟走快时写下的「未来」记录不压过真正最新的记录；同一个文件里会往前找可信的那条。
@Test func codexReaderSkipsRecordsFromTheFuture() async throws {
    let home = try makeQuotaTestHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let sessions = home.appendingPathComponent(".codex/sessions", isDirectory: true)
    let skewed = [codexRecord(at: "2026-12-14T04:00:00Z", used: 50), codexRecord(at: "2026-12-14T08:00:00Z", used: 90),
                  ordinaryCodexLine].joined(separator: "\n")
    try writeCodexLog(skewed, to: try codexFile(sessions, "rollout-skewed.jsonl"), modifiedAt: quotaNow)
    let alone = try await AIQuotaReader(home: home).codex(now: quotaNow).get()
    #expect(alone.windows.first?.remainingFraction == 0.5)

    try writeCodexLog(codexRecord(at: "2026-12-14T06:30:00Z", used: 25),
                      to: try codexFile(sessions, "rollout-fresh.jsonl"), modifiedAt: quotaNow.addingTimeInterval(-60))
    let quota = try await AIQuotaReader(home: home).codex(now: quotaNow).get()
    #expect(quota.windows.first?.remainingFraction == 0.75)
}

/// 没写时间的额度记录按文件的修改时间算，不当成「刚刚」。
@Test func codexRecordWithoutTimeCountsAsTheFileTime() async throws {
    let home = try makeQuotaTestHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let sessions = home.appendingPathComponent(".codex/sessions", isDirectory: true)
    let undated = #"{"payload":{"rate_limits":{"primary":{"used_percent":90,"window_minutes":300,"resets_at":1797248046}}}}"#
    let undatedTime = quotaNow.addingTimeInterval(-7_200)   // 04:33:20
    try writeCodexLog(undated, to: try codexFile(sessions, "rollout-undated.jsonl"), modifiedAt: undatedTime)
    let alone = try await AIQuotaReader(home: home).codex(now: quotaNow).get()
    #expect(alone.asOf == undatedTime)

    // 别的文件里的记录更新：用它
    let dated = try codexFile(sessions, "rollout-dated.jsonl")
    try writeCodexLog(codexRecord(at: "2026-12-14T05:00:00Z", used: 25), to: dated, modifiedAt: quotaNow.addingTimeInterval(-3_600))
    let newer = try await AIQuotaReader(home: home).codex(now: quotaNow).get()
    #expect(newer.windows.first?.remainingFraction == 0.75)
    #expect(newer.asOf == Date(timeIntervalSince1970: 1_797_224_400))

    // 别的文件里的记录更旧：没写时间的这条按 04:33:20 算，比它新
    try writeCodexLog(codexRecord(at: "2026-12-14T04:00:00Z", used: 25), to: dated, modifiedAt: quotaNow.addingTimeInterval(-3_600))
    let older = try await AIQuotaReader(home: home).codex(now: quotaNow).get()
    #expect(abs(try #require(older.windows.first).remainingFraction - 0.1) < 1e-9)
    #expect(older.asOf == undatedTime)
}

/// 两个文件里的记录时间一样时，用修改时间较新的那个文件。
@Test func codexReaderBreaksTiesByTheNewerFile() async throws {
    let home = try makeQuotaTestHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let sessions = home.appendingPathComponent(".codex/sessions", isDirectory: true)
    try writeCodexLog(codexRecord(at: "2026-12-14T05:00:00Z", used: 25),
                      to: try codexFile(sessions, "rollout-a.jsonl"), modifiedAt: quotaNow)
    try writeCodexLog(codexRecord(at: "2026-12-14T05:00:00Z", used: 90),
                      to: try codexFile(sessions, "rollout-z.jsonl"), modifiedAt: quotaNow.addingTimeInterval(-60))
    let quota = try await AIQuotaReader(home: home).codex(now: quotaNow).get()
    #expect(quota.windows.first?.remainingFraction == 0.75)
}

/// 完整的额度行正好从末尾 4 MB 的第一个字节开始：前一个字节是换行，这一行要读到。
@Test func codexReaderKeepsALineThatStartsExactlyAtTheTailWindow() async throws {
    let home = try makeQuotaTestHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let record = codexRecord(at: "2026-12-14T05:00:00Z", used: 25)
    let padding = String(repeating: "x", count: 4 * 1_024 * 1_024 - record.utf8.count - 2)
    let file = try codexFile(home.appendingPathComponent(".codex/sessions"), "rollout-edge.jsonl")
    try writeCodexLog("head\n\(record)\n\(padding)\n", to: file, modifiedAt: quotaNow)
    let quota = try await AIQuotaReader(home: home).codex(now: quotaNow).get()
    #expect(quota.windows.first?.remainingFraction == 0.75)
}

private func codexRecord(at time: String, used: Int, weeklyUsed: Double = 45) -> String {
    codexLine(usedPercent: used)
        .replacingOccurrences(of: "2026-12-14T05:59:03.512Z", with: time)
        .replacingOccurrences(of: #""used_percent":45.0"#, with: #""used_percent":\#(weeklyUsed)"#)
}

private func codexFile(_ folder: URL, _ relative: String) throws -> URL {
    let url = folder.appendingPathComponent(relative)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    return url
}
