import Foundation
import Testing
@testable import PulseCore

@Test func claudeUsageIsParsed() throws {
    let json = Data("""
    {"five_hour":{"utilization":23.5,"resets_at":"2026-12-14T09:00:00.123456+00:00"},
     "seven_day":{"utilization":41,"resets_at":"2026-12-19T00:00:00+00:00"},
     "seven_day_opus":null,"extra_usage":{"is_enabled":false}}
    """.utf8)
    let now = try #require(ClaudeUsage.parseDate("2026-12-14T08:00:00Z"))
    let q = try #require(ClaudeUsage.parse(json: json, now: now, plan: "max"))
    #expect(q.provider == .claude && q.plan == "max")
    #expect(q.windows.map(\.kind) == [.fiveHour, .weekly])
    #expect(abs(q.windows[0].remainingFraction - 0.765) < 0.0001)
    #expect(abs(q.windows[1].remainingFraction - 0.59) < 0.0001)
    #expect(q.windows[1].resetsAt == ClaudeUsage.parseDate("2026-12-19T00:00:00Z"))
    // 5 小时窗口已经重置
    let later = try #require(ClaudeUsage.parseDate("2026-12-14T10:00:00Z"))
    let r = try #require(ClaudeUsage.parse(json: json, now: later, plan: nil))
    #expect(r.windows[0].remainingFraction == 1 && r.windows[0].resetsAt == nil)
    // 窗口缺失、格式不对
    #expect(ClaudeUsage.parse(json: Data("{\"five_hour\":null}".utf8), now: now, plan: nil) == nil)
    #expect(ClaudeUsage.parse(json: Data("not json".utf8), now: now, plan: nil) == nil)
}

@Test func claudeCredentialsAreParsedWithoutKeepingExtraFields() throws {
    let data = Data("""
    {"claudeAiOauth":{"accessToken":"tok","refreshToken":"ref","expiresAt":1797300000000,"scopes":["user:inference"],"subscriptionType":"max"}}
    """.utf8)
    let c = try #require(ClaudeUsage.parseCredentials(data))
    #expect(c.accessToken == "tok" && c.plan == "max")
    #expect(c.expiresAt == Date(timeIntervalSince1970: 1_797_300_000))
    #expect(ClaudeUsage.parseCredentials(Data("{\"claudeAiOauth\":{\"accessToken\":\"\"}}".utf8)) == nil)
    #expect(ClaudeUsage.parseCredentials(Data("{}".utf8)) == nil)
}

/// 手动检查：MP_LIVE=1 swift test --filter liveQuotaReaders 读这台 Mac 上真实的 Codex 和 Gemini 额度（只读）。
/// Claude 那项会弹钥匙串授权，不在这里跑。
@Test(.enabled(if: ProcessInfo.processInfo.environment["MP_LIVE"] != nil))
func liveQuotaReaders() async throws {
    let reader = AIQuotaReader()
    for (name, result) in [("codex", await reader.codex()), ("gemini", await reader.gemini())] {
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
    #expect(SpeedTest.failureMessage(errorCode: code) == tr("安全连接失败，可能要先在浏览器里登录这个网络", "Secure connection failed. Try signing in to the network in a browser."))
    #expect(SpeedTest.failureMessage(errorCode: -1009) == tr("这个网络现在连不上互联网", "This network isn’t connected to the internet right now"))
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
