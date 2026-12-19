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
    #expect(q.windows[0].resetsAt == (try utc("2026-12-15T20:10:59Z")))
    #expect(q.windows[1].resetsAt == (try utc("2026-12-18T02:00:59Z")))
    // 重置时间已经过了：按已重置算
    let later = try #require(ClaudeUsage.parse(text: usageText, now: utc("2026-12-15T21:00:00Z")))
    #expect(later.windows[0].remainingFraction == 1 && later.windows[0].resetsAt == nil)
}

@Test func claudeResetTimesWithoutAYearOrDate() throws {
    let newYear = try utc("2026-12-30T12:00:00Z")
    #expect(ClaudeUsage.resetDate(in: "resets Jan 2 at 12am (UTC)", now: newYear) == (try utc("2027-01-02T00:00:59Z")))
    #expect(ClaudeUsage.resetDate(in: "resets Jan 2, 2027 at 12pm (UTC)", now: newYear) == (try utc("2027-01-02T12:00:59Z")))
    #expect(ClaudeUsage.resetDate(in: "resets 3pm (UTC)", now: newYear) == (try utc("2026-12-30T15:00:59Z")))
    #expect(ClaudeUsage.resetDate(in: "resets 9:05am (UTC)", now: newYear) == (try utc("2026-12-31T09:05:59Z")))
    for bad in ["resets Feb 30 at 1pm (UTC)", "resets Dec 31 at 13pm (UTC)", "resets Dec 31 at 1pm (Nowhere/City)", "resets soon"] {
        #expect(ClaudeUsage.resetDate(in: bad, now: newYear) == nil, "\(bad)")
    }
    // 夏令时结束那天 1:30 出现两次：取后一次（美东标准时间）
    let fall = try utc("2027-11-07T04:00:00Z")
    #expect(ClaudeUsage.resetDate(in: "resets Nov 7 at 1:30am (America/New_York)", now: fall) == (try utc("2027-11-07T06:30:59Z")))
    #expect(ClaudeUsage.resetDate(in: "resets 1:30am (America/New_York)", now: fall) == (try utc("2027-11-07T06:30:59Z")))
    // 百分比的写法不认识就不显示，不能把 12,5% 读成 5%
    #expect(ClaudeUsage.parse(text: "Current session: 12,5% used · resets soon", now: newYear) == nil)
    // 就在重置的那一分钟里：还没重置，也不能跳到明天
    let sameMinute = try utc("2026-12-30T15:00:05Z")
    #expect(ClaudeUsage.resetDate(in: "resets 3pm (UTC)", now: sameMinute) == (try utc("2026-12-30T15:00:59Z")))
    #expect(ClaudeUsage.resetDate(in: "resets Dec 30 at 3pm (UTC)", now: sameMinute) == (try utc("2026-12-30T15:00:59Z")))
    // 剩 6.5% 不能因为小数误差少显示 1%
    #expect(ClaudeUsage.parse(text: "Current session: 93.5% used", now: newYear)?.windows.first?.remainingFraction == 0.065)
    // 重置时间认不出来，剩余比例照样显示
    let q = try #require(ClaudeUsage.parse(text: "Current session: 12.5% used · resets soon", now: newYear))
    #expect(q.windows == [QuotaWindow(kind: .fiveHour, remainingFraction: 0.875, resetsAt: nil)])
}

@Test func claudeProblemsAreExplained() throws {
    let now = Date()
    // 不是订阅账户时 claude 真实打印的内容
    let noSubscription = "Estimated cost:        $0.0000\nTotal duration (API):  0s\nUsage:                 0 input, 0 output"
    #expect(ClaudeUsage.parse(output: try wrapped(noSubscription), now: now) == .failure(.failed(ClaudeUsage.noSubscriptionMessage)))
    let unreadable = Result<AIQuota, AIQuotaError>.failure(.failed(ClaudeUsage.unreadableMessage))
    #expect(ClaudeUsage.parse(output: try wrapped(usageText, isError: true), now: now) == unreadable)
    #expect(ClaudeUsage.parse(output: try wrapped("something new"), now: now) == unreadable)
    #expect(ClaudeUsage.parse(output: "not json", now: now) == unreadable)
}

@Test func claudeCommandGetsNoToolsSettingsOrAPIKey() {
    // 整条写死：少了任何一个限制都要报错
    #expect(ClaudeUsage.arguments == ["-p", "/usage", "--output-format", "json", "--no-session-persistence",
                                      "--tools", "", "--strict-mcp-config", "--setting-sources", "", "--safe-mode",
                                      "--max-budget-usd", "0.01"])
    let env = ClaudeUsage.environment(home: URL(fileURLWithPath: "/Users/nobody"),
                                      inherited: ["ANTHROPIC_API_KEY": "k", "CLAUDECODE": "1", "USER": "nobody"])
    #expect(env["ANTHROPIC_API_KEY"] == nil && env["CLAUDECODE"] == nil)
    #expect(env["USER"] == "nobody" && env["HOME"] == "/Users/nobody")
}

/// 登录之后才升级的账户：auth status 还写着 pro，账户资料里已经是 Max。这台 Mac 上真实遇到过。
@Test func claudePlanFollowsTheAccountProfileAfterAnUpgrade() {
    let status = #"{"loggedIn":true,"orgId":"org-1","subscriptionType":"pro","planTier":"pro"}"#
    func plan(_ account: String) -> String? {
        ClaudeUsage.account(in: status, profile: Data("{\"oauthAccount\":\(account)}".utf8))?.plan
    }
    #expect(plan(#"{"organizationUuid":"org-1","organizationType":"claude_max","organizationRateLimitTier":"default_claude_max_5x","userRateLimitTier":null}"#) == "Max 5x")
    #expect(plan(#"{"organizationUuid":"org-1","organizationType":"claude_max","organizationRateLimitTier":"default_claude_max_20x"}"#) == "Max 20x")
    #expect(plan(#"{"organizationUuid":"org-1","organizationType":"claude_max"}"#) == "Max")
    #expect(plan(#"{"organizationUuid":"org-1","organizationType":"claude_team"}"#) == "Team")
    // 别的账户的资料、不认识的类型、读不出来：用 auth status 的
    #expect(plan(#"{"organizationUuid":"org-2","organizationType":"claude_max"}"#) == "pro")
    #expect(plan(#"{"organizationUuid":"org-1","organizationType":"something_new"}"#) == "pro")
    #expect(ClaudeUsage.account(in: status, profile: Data("oops".utf8))?.plan == "pro")
    #expect(ClaudeUsage.account(in: status)?.plan == "pro")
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
    func put(_ text: String, _ name: String) throws { try Data(text.utf8).write(to: home.appendingPathComponent(name)) }
    func text(_ name: String) throws -> String { try String(contentsOf: home.appendingPathComponent(name), encoding: .utf8) }
    try put("2.1.329 (Claude Code)\n", "version")
    try put(#"{"loggedIn": true, "email": "someone@example.com", "orgId": "org-1", "subscriptionType": "pro", "planTier": "pro"}"#, "auth")
    try put(#"{"oauthAccount": {"organizationUuid": "org-1", "organizationType": "claude_max", "organizationRateLimitTier": "default_claude_max_20x"}}"#, ".claude.json")
    try put(wrapped(usageText), "answer")
    let script = """
    #!/bin/sh
    echo "$1" >> "$HOME/order"
    case "$1" in
    --version) cat "$HOME/version" ;;
    auth) echo "$*" > "$HOME/auth-args"; cat "$HOME/auth"; exit 1 ;;
    -p) for a in "$@"; do echo "$a"; done > "$HOME/args"; env > "$HOME/env"; pwd -P > "$HOME/cwd"; cat "$HOME/answer" ;;
    esac
    """
    try Data(script.utf8).write(to: tool)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("claude"), withDestinationURL: tool)
    /// 换一个版本 = 换了程序文件（真实的升级也是这样）：重新写入并签名。
    func reinstall() throws {
        try FileManager.default.removeItem(at: tool)
        try Data(script.utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        try adHocSignForTesting(tool, identifier: "claude-stand-in")
    }

    // 没有签名：不运行
    guard case .failure(.failed(let reason)) = await reader.claude() else { Issue.record("ran an unsigned file"); return }
    #expect(reason.contains("claude"))
    #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("args").path))

    try adHocSignForTesting(tool, identifier: "claude-stand-in")
    let quota = try await reader.claude(now: utc("2026-12-15T16:00:00Z")).get()
    #expect(quota.windows.count == 2 && quota.plan == "Max 20x")
    // 参数、环境变量、当前目录都真的传到了
    #expect(try text("args") == ClaudeUsage.arguments.joined(separator: "\n") + "\n")
    #expect(try text("auth-args") == "auth status --json\n")
    let env = try text("env")
    #expect(env.contains("DISABLE_TELEMETRY=1\n") && env.contains("HOME=\(home.path)\n"))
    #expect(try text("cwd").hasSuffix("/var/empty\n"))

    #expect(try text("order") == "--version\nauth\n-p\n")

    // 同一个文件再查一次：版本号已经记住，不再多启动一次 --version
    try FileManager.default.removeItem(at: home.appendingPathComponent("order"))
    #expect(try await reader.claude(now: utc("2026-12-15T16:00:00Z")).get().plan == "Max 20x")
    #expect(try text("order") == "auth\n-p\n")

    // 旧版、没登录：不去查用量
    for name in ["args", "order"] { try FileManager.default.removeItem(at: home.appendingPathComponent(name)) }
    try put("2.1.328 (Claude Code)\n", "version")
    try reinstall()
    #expect(await reader.claude() == .failure(.failed(tr("Claude Code 版本过旧，请更新", "Claude Code is out of date. Update it."))))
    #expect(try text("order") == "--version\n")
    try put("2.2.0 (Claude Code)\n", "version")
    try reinstall()
    try put(#"{"loggedIn": false}"#, "auth")
    #expect(await reader.claude() == .failure(.failed(tr("Claude Code 未登录", "Claude Code is not signed in"))))
    #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("args").path))
}

@Test func claudeAccountAndVersionAreParsed() {
    func plan(_ json: String) -> String? { ClaudeUsage.account(in: json)?.plan }
    #expect(plan(#"{"loggedIn":true,"subscriptionType":"pro","planTier":"pro"}"#) == "pro")
    #expect(plan(#"{"loggedIn":true,"subscriptionType":"max","planTier":"max_5x"}"#) == "Max 5x")
    #expect(plan(#"{"loggedIn":true,"subscriptionType":"max","planTier":"max_other"}"#) == "max")
    #expect(plan(#"{"loggedIn":true,"subscriptionType":"team","planTier":"other"}"#) == "team")
    #expect(plan(#"{"loggedIn":true}"#) == nil)
    #expect(ClaudeUsage.account(in: "oops") == nil)
    #expect(ClaudeUsage.version(in: "2.1.333 (Claude Code)\n") == [2, 1, 333])
    #expect(ClaudeUsage.version(in: "claude 2.1.333") == nil)
    #expect([2, 1, 99].lexicographicallyPrecedes(ClaudeUsage.minimumVersion) && ![2, 2, 0].lexicographicallyPrecedes(ClaudeUsage.minimumVersion))
    #expect(AIQuota.planLabel("plus") == "Plus" && AIQuota.planLabel("Max 20x") == "Max 20x")
    #expect(AIQuota.planLabel("self_serve_business") == "Self serve business")
    #expect(AIQuota.planLabel("") == nil && AIQuota.planLabel(nil) == nil)
}

private func makeAgyStandIn(_ body: String) throws -> (home: URL, reader: AIQuotaReader) {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("plan-" + UUID().uuidString, isDirectory: true)
    let tool = home.appendingPathComponent(".gemini/bin/agy")
    try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
    let script = """
    #!/bin/sh
    [ -t 0 ] && [ -t 1 ] && [ "$1" = "--settings" ] || exit 1
    command=$(printf %s "$2" | /usr/bin/plutil -extract statusLine.command raw -o - -)
    show() { printf %s "$1" | /bin/sh -c "$command"; }
    \(body)
    """
    try Data(script.utf8).write(to: tool)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    try adHocSignForTesting(tool, identifier: "agy-stand-in")
    var reader = AIQuotaReader(home: home)
    reader.agyRequirement = #"identifier "agy-stand-in""#
    return (home, reader)
}

private func pid(in file: URL) -> pid_t? {
    (try? String(contentsOf: file, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
}

private func isGone(_ pid: pid_t) async -> Bool {
    for _ in 0..<100 {
        if kill(pid, 0) == -1 { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

/// 用签了名的替身走一遍：agy 要接在终端上，状态栏命令只留下套餐名，拿到后连同子进程一起结束。
@Test func geminiPlanComesFromTheStatusLine() async throws {
    var (home, reader) = try makeAgyStandIn("""
    /bin/sh -c 'trap "" TERM HUP; echo $$ > "$HOME/child"; while :; do /bin/sleep 1; done' &
    while [ ! -s "$HOME/child" ]; do /bin/sleep 0.05; done
    show '{"email":"someone@example.com"}'
    show '{"email":"someone@example.com","plan_tier":"Google AI Ultra"}'
    echo $$ > "$HOME/pid"
    exec /bin/sleep 60
    """)
    defer { try? FileManager.default.removeItem(at: home) }
    let trusted = reader.agyRequirement
    reader.agyRequirement = AIQuotaReader.googleAgyRequirement
    #expect(await reader.geminiPlan() == nil)     // 签名不对：不运行
    #expect(pid(in: home.appendingPathComponent("child")) == nil)

    reader.agyRequirement = trusted
    #expect(await reader.geminiPlan() == "Ultra")
    let child = try #require(pid(in: home.appendingPathComponent("child")))
    #expect(await isGone(child))
}

@Test func geminiPlanIsReadEvenWhenAgyExitsAtOnceAndOnlyAsText() async throws {
    let quick = try makeAgyStandIn(#"show '{"plan_tier":"Pro"}'; exit 0"#)
    defer { try? FileManager.default.removeItem(at: quick.home) }
    #expect(await quick.reader.geminiPlan() == "Pro")
    let wrong = try makeAgyStandIn(#"show '{"plan_tier":true}'; exit 0"#)
    defer { try? FileManager.default.removeItem(at: wrong.home) }
    #expect(await wrong.reader.geminiPlan() == nil)
}

@Test func cancellingTheGeminiPlanEndsAgy() async throws {
    let (home, reader) = try makeAgyStandIn(#"echo $$ > "$HOME/pid"; exec /bin/sleep 60"#)
    defer { try? FileManager.default.removeItem(at: home) }
    let file = home.appendingPathComponent("pid")
    let task = Task { await reader.geminiPlan() }
    for _ in 0..<500 where pid(in: file) == nil { try await Task.sleep(for: .milliseconds(20)) }
    let running = try #require(pid(in: file))
    task.cancel()
    #expect(await task.value == nil)
    #expect(kill(running, 0) == -1)   // 返回时已经结束，不是稍后才结束
}

/// 这次启动不能触发用户自己配的终端标题脚本；路径里有引号也不会被当成命令。
@Test func geminiPlanSettingsTouchNothingElse() throws {
    let text = try GeminiPlan.settings(output: "/tmp/it's here/plan")
    let root = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: [String: Any]])
    #expect(Set(root.keys) == ["statusLine", "title"])
    #expect(root["title"]?["enabled"] as? Bool == false)
    #expect((root["statusLine"]?["command"] as? String)?.contains(#"'/tmp/it'\''s here/plan'"#) == true)
}

@Test func geminiPlanNamesAreCleaned() {
    #expect(GeminiPlan.clean("Google AI Pro\n") == "Pro")
    #expect(GeminiPlan.clean("Free") == "Free")
    #expect(GeminiPlan.clean("  \n") == nil && GeminiPlan.clean("a\nb") == nil)
    #expect(GeminiPlan.clean(String(repeating: "x", count: 31)) == nil)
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
    print("LIVE gemini plan: \(await reader.geminiPlan() ?? "-")")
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


/// 版本号按文件记：内容或文件一换，键就不同。
@Test func claudeVersionCacheIsKeyedByTheFileItself() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("claude-key-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data("a".utf8).write(to: file)
    let first = try #require(ClaudeUsage.VersionCache.Key(path: file.path))
    #expect(ClaudeUsage.VersionCache.Key(path: file.path) == first)
    let cache = ClaudeUsage.VersionCache()
    #expect(cache.version(for: first) == nil)
    cache.store([2, 1, 333], for: first)
    #expect(cache.version(for: first) == [2, 1, 333])
    try Data("bb".utf8).write(to: file)
    let second = try #require(ClaudeUsage.VersionCache.Key(path: file.path))
    #expect(second != first && cache.version(for: second) == nil)
    // 换了文件后旧条目清掉，不会越积越多
    cache.store([2, 1, 334], for: second)
    #expect(cache.version(for: first) == nil && cache.version(for: second) == [2, 1, 334])
    #expect(ClaudeUsage.VersionCache.Key(path: file.path + "-missing") == nil)
}
