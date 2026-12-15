import Foundation
import Testing
@testable import PulseCore

private func utc(_ text: String) throws -> Date {
    try Date(text, strategy: .iso8601)
}

/// claude -p "/usage" 在这台 Mac 上真实打印的内容（数字之外的部分原样）。
private let usageText = """
You are currently using your subscription to power your Claude Code usage

Current session: 31% used · resets Dec 15 at 2:10pm (America/Chicago)
Current week (all models): 45% used · resets Dec 17 at 8pm (America/Chicago)
Current week (Fable): 7% used · resets Dec 17 at 8pm (America/Chicago)

What's contributing to your usage?
  87%  Review sessions active over many hours
"""

private func wrapped(_ text: String, isError: Bool = false) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: ["type": "result", "is_error": isError, "result": text])
    return String(decoding: data, as: UTF8.self)
}

@Test func claudeUsageTextIsParsed() throws {
    let now = try utc("2026-12-15T16:00:00Z")
    let q = try ClaudeUsage.parse(output: wrapped(usageText), now: now).get()
    #expect(q.provider == .claude && q.asOf == now)
    #expect(q.windows.map(\.kind) == [.fiveHour, .weekly])
    #expect(abs(q.windows[0].remainingFraction - 0.69) < 0.0001)
    #expect(abs(q.windows[1].remainingFraction - 0.55) < 0.0001)
    #expect(q.windows[0].resetsAt == (try utc("2026-12-15T20:10:00Z")))
    #expect(q.windows[1].resetsAt == (try utc("2026-12-18T02:00:00Z")))
    // 重置时间已经过了：按已重置算
    let later = try #require(ClaudeUsage.parse(text: usageText, now: utc("2026-12-15T21:00:00Z")))
    #expect(later.windows[0].remainingFraction == 1 && later.windows[0].resetsAt == nil)
}

@Test func claudeResetTimesWithoutAYearOrDate() throws {
    let newYear = try utc("2026-12-30T12:00:00Z")
    #expect(ClaudeUsage.resetDate(in: "resets Jan 2 at 12am (UTC)", now: newYear) == (try utc("2027-01-02T00:00:00Z")))
    #expect(ClaudeUsage.resetDate(in: "resets Jan 2, 2027 at 12pm (UTC)", now: newYear) == (try utc("2027-01-02T12:00:00Z")))
    #expect(ClaudeUsage.resetDate(in: "resets 3pm (UTC)", now: newYear) == (try utc("2026-12-30T15:00:00Z")))
    #expect(ClaudeUsage.resetDate(in: "resets 9:05am (UTC)", now: newYear) == (try utc("2026-12-31T09:05:00Z")))
    for bad in ["resets Feb 30 at 1pm (UTC)", "resets Dec 31 at 13pm (UTC)", "resets Dec 31 at 1pm (Nowhere/City)", "resets soon"] {
        #expect(ClaudeUsage.resetDate(in: bad, now: newYear) == nil, "\(bad)")
    }
    // 重置时间认不出来，剩余比例照样显示
    let q = try #require(ClaudeUsage.parse(text: "Current session: 12.5% used · resets soon", now: newYear))
    #expect(q.windows == [QuotaWindow(kind: .fiveHour, remainingFraction: 0.875, resetsAt: nil)])
}

@Test func claudeProblemsAreExplained() throws {
    let now = Date()
    // 没登录时 claude 真实打印的内容
    let signedOut = "Estimated cost:        $0.0000\nTotal duration (API):  0s\nUsage:                 0 input, 0 output"
    #expect(ClaudeUsage.parse(output: try wrapped(signedOut), now: now) == .failure(.failed(ClaudeUsage.signedOutMessage)))
    let unreadable = Result<AIQuota, AIQuotaError>.failure(.failed(ClaudeUsage.unreadableMessage))
    #expect(ClaudeUsage.parse(output: try wrapped(usageText, isError: true), now: now) == unreadable)
    #expect(ClaudeUsage.parse(output: try wrapped("something new"), now: now) == unreadable)
    #expect(ClaudeUsage.parse(output: "not json", now: now) == unreadable)
}

@Test func claudeCommandGetsNoToolsSettingsOrAPIKey() {
    let args = ClaudeUsage.arguments
    for option in ["--tools", "--setting-sources"] {
        let index = args.firstIndex(of: option)
        #expect(index != nil && args[index! + 1].isEmpty)
    }
    #expect(args.contains("--strict-mcp-config") && args.contains("--no-session-persistence"))
    let env = ClaudeUsage.environment(home: URL(fileURLWithPath: "/Users/nobody"),
                                      inherited: ["ANTHROPIC_API_KEY": "k", "CLAUDECODE": "1", "USER": "nobody"])
    #expect(env["ANTHROPIC_API_KEY"] == nil && env["CLAUDECODE"] == nil)
    #expect(env["USER"] == "nobody" && env["HOME"] == "/Users/nobody")
}

/// 用签了名的替身走一遍：~/.local/bin/claude 是指向某个版本的链接。不运行真的 claude。
@Test func claudeIsRunThroughItsVersionLinkOnlyWhenTrusted() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("claude-" + UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: home) }
    var reader = AIQuotaReader(home: home)
    reader.claudeSystemPaths = []
    reader.claudeRequirement = #"identifier "claude-stand-in""#
    #expect(await reader.claude() == .failure(.notInstalled))

    let versions = home.appendingPathComponent("versions"), bin = home.appendingPathComponent(".local/bin")
    for directory in [versions, bin] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
    let tool = versions.appendingPathComponent("1.0")
    let answer = home.appendingPathComponent("answer.json")
    try Data(wrapped(usageText).utf8).write(to: answer)
    // 当前目录不对、或者参数不对就不回答
    try Data("#!/bin/sh\n[ \"$(pwd -P)\" = \"$(cd /var/empty && pwd -P)\" ] && [ \"$1 $2\" = \"-p /usage\" ] && cat \"$HOME/answer.json\"\n".utf8).write(to: tool)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("claude"), withDestinationURL: tool)

    // 没有签名：不运行
    guard case .failure(.failed(let reason)) = await reader.claude() else { Issue.record("ran an unsigned file"); return }
    #expect(reason != ClaudeUsage.unreadableMessage)
    try adHocSignForTesting(tool, identifier: "claude-stand-in")
    #expect(try await reader.claude(now: utc("2026-12-15T16:00:00Z")).get().windows.count == 2)
}

/// MacPulse 自己不读钥匙串：每次打包签名都变，读别的 App 的项目会一直要密码。
@Test func nothingReadsTheKeychain() throws {
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources")
    let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
    var count = 0
    for case let file as URL in files where file.pathExtension == "swift" {
        count += 1
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains("SecItem") && !text.contains("find-generic-password"), "\(file.lastPathComponent)")
    }
    #expect(count > 10)
}

/// 手动检查：MP_LIVE=1 swift test --filter liveQuotaReaders 读这台 Mac 上真实的额度（只读）。
@Test(.enabled(if: ProcessInfo.processInfo.environment["MP_LIVE"] != nil))
func liveQuotaReaders() async throws {
    let reader = AIQuotaReader()
    for (name, result) in [("codex", await reader.codex()), ("gemini", await reader.gemini()), ("claude", await reader.claude())] {
        switch result {
        case .success(let q):
            print("LIVE \(name): " + q.windows.map { "\($0.kind.rawValue) \(Int(($0.remainingFraction * 100).rounded()))% left, resets \($0.resetsAt.map { "\($0)" } ?? "-")" }.joined(separator: "; ") + " plan=\(q.plan ?? "-") asOf=\(q.asOf)")
        case .failure(let e):
            print("LIVE \(name): \(e)")
        }
    }
    if let w = WiFiInfo.current() { print("LIVE wifi: on=\(w.poweredOn) connected=\(w.connected) rssi=\(w.rssi.map(String.init) ?? "-") std=\(w.standard ?? "-")") }
}

@Test func speedTestInterfaceNamesAreValidated() {
    #expect(SpeedTest.isValidInterfaceName("en0"))
    #expect(SpeedTest.isValidInterfaceName("en7"))
    #expect(!SpeedTest.isValidInterfaceName(""))
    #expect(!SpeedTest.isValidInterfaceName("-v"))
    #expect(!SpeedTest.isValidInterfaceName("en0 -C"))
}

@Test func speedTestErrorsAreExplained() throws {
    // 这台 Mac 绑定 Wi-Fi 测速时真实拿到的输出（NSURLErrorServerCertificateUntrusted）
    let json = Data(#"{"cli_options":["-c","-M","5","-I","en0"],"error_code":-1202,"error_domain":"NSURLErrorDomain"}"#.utf8)
    #expect(SpeedTest.parse(json: json, date: Date()) == nil)
    let code = try #require(SpeedTest.errorCode(json: json))
    #expect(code == -1202)
    #expect(SpeedTest.failureMessage(errorCode: code) == tr("安全连接失败，可能需要先在浏览器中登录此网络", "Secure connection failed. Try signing in to the network in a browser."))
    #expect(SpeedTest.failureMessage(errorCode: -1009) == tr("此网络当前未连接互联网", "This network is not currently connected to the internet"))
    #expect(SpeedTest.failureMessage(errorCode: -42).contains("-42"))
}

/// 手动检查：MP_LIVE_WIFI=1 swift test --filter liveWiFiSpeedTest 只走 Wi-Fi 测一次，打印结果或出错文案。
@Test(.enabled(if: ProcessInfo.processInfo.environment["MP_LIVE_WIFI"] != nil))
func liveWiFiSpeedTest() async {
    guard let name = WiFiInfo.current()?.interfaceName else { print("LIVE no wifi"); return }
    switch await SpeedTest.run(maxSeconds: 5, interface: name) {
    case .success(let r): print("LIVE wifi ok: \(r.downloadBitsPerSecond) / \(r.uploadBitsPerSecond) via \(r.interfaceName ?? "-")")
    case .failure(let e): print("LIVE wifi failed: \(e)")
    }
}
