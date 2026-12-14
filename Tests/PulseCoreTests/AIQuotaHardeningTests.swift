import Darwin
import Foundation
import Security
import Testing
@testable import PulseCore

// AI 额度读取的加固：agy 运行前的检查、命令的取消和超时、Claude 请求、Codex 日志。
// 全部用临时文件和假的网络，不碰真的 agy、钥匙串和 Anthropic。

private let hardeningNow = Date(timeIntervalSince1970: 1_797_230_000)

private func makeHardeningHome() throws -> URL {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("aiq-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    return home
}

private func writeScript(_ body: String, to url: URL, permissions: Int = 0o755) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
}

/// 测试替身：临时签名（ad-hoc），标识只有测试认。签名存在文件的扩展属性里。
func adHocSignForTesting(_ url: URL, identifier: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    process.arguments = ["--force", "--sign", "-", "--identifier", identifier, url.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
}

/// 等某个条件成立，最多 timeout 秒。
private func eventually(timeout: TimeInterval = 20, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

private func processIsGone(_ pid: pid_t) -> Bool {
    kill(pid, 0) == -1 && errno == ESRCH
}

private func readPID(_ url: URL) -> pid_t? {
    (try? String(contentsOf: url, encoding: .utf8))
        .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
}

// MARK: - A1 运行 agy 之前的检查

@Test func agyCheckRejectsAnUnsignedScript() throws {
    let home = try makeHardeningHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let agy = home.appendingPathComponent("agy")
    try writeScript("echo hi", to: agy)
    #expect(AIQuotaReader.isTrustedAgy(at: agy.path) == .badSignature)
    // 签了名但不是 Google 的也不行
    try adHocSignForTesting(agy, identifier: "agy-hardening-test")
    #expect(AIQuotaReader.isTrustedAgy(at: agy.path) == .badSignature)
    #expect(AIQuotaReader.isTrustedAgy(at: agy.path, requirement: #"identifier "agy-hardening-test""#) == .trusted)
}

@Test func agyCheckRejectsMissingFilesDirectoriesAndNonExecutables() throws {
    let home = try makeHardeningHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let agy = home.appendingPathComponent("agy")
    #expect(AIQuotaReader.isTrustedAgy(at: agy.path) == .notFound)
    try FileManager.default.createDirectory(at: agy, withIntermediateDirectories: false)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)
    #expect(AIQuotaReader.isTrustedAgy(at: agy.path) == .notFound)

    let plain = home.appendingPathComponent("agy-plain")
    try writeScript("echo hi", to: plain, permissions: 0o644)
    #expect(AIQuotaReader.isTrustedAgy(at: plain.path) == .notFound)
}

@Test func agyCheckRejectsGroupOrOtherWritableFiles() throws {
    let home = try makeHardeningHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let agy = home.appendingPathComponent("agy")
    try writeScript("echo hi", to: agy)
    try adHocSignForTesting(agy, identifier: "agy-hardening-test")
    let requirement = #"identifier "agy-hardening-test""#
    #expect(AIQuotaReader.isTrustedAgy(at: agy.path, requirement: requirement) == .trusted)
    for mode in [0o775, 0o757, 0o777] {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: agy.path)
        #expect(AIQuotaReader.isTrustedAgy(at: agy.path, requirement: requirement) == .unsafePermissions)
    }
}

@Test func agyCheckRejectsASymlinkEvenToATrustedFile() throws {
    let home = try makeHardeningHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let target = home.appendingPathComponent("real-agy")
    try writeScript("echo hi", to: target)
    try adHocSignForTesting(target, identifier: "agy-hardening-test")
    let link = home.appendingPathComponent("agy")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    let requirement = #"identifier "agy-hardening-test""#
    #expect(AIQuotaReader.isTrustedAgy(at: target.path, requirement: requirement) == .trusted)
    #expect(AIQuotaReader.isTrustedAgy(at: link.path, requirement: requirement) == .notFound)
}

@Test func agyCheckRejectsAFileOwnedBySomeoneElse() throws {
    try #require(getuid() != 0)
    // /bin/ls 归 root 所有，签名是 Apple 的
    #expect(AIQuotaReader.isTrustedAgy(at: "/bin/ls", requirement: "anchor apple") == .unsafePermissions)
}

@Test func signatureCheckAcceptsTheRightSignerAndRejectsOthers() throws {
    var compiled: SecRequirement?
    #expect(SecRequirementCreateWithString(AIQuotaReader.googleAgyRequirement as CFString, [], &compiled) == errSecSuccess)
    #expect(AIQuotaReader.signatureSatisfies(path: "/bin/ls", requirement: "anchor apple"))
    #expect(!AIQuotaReader.signatureSatisfies(path: "/bin/ls", requirement: AIQuotaReader.googleAgyRequirement))
    #expect(!AIQuotaReader.signatureSatisfies(path: "/bin/ls", requirement: "this is not a requirement"))
}

@Test func geminiReaderRefusesAnUnsignedAgyWithoutRunningIt() async throws {
    let home = try makeHardeningHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let marker = home.appendingPathComponent("ran")
    let agy = home.appendingPathComponent(".gemini/bin/agy")
    try writeScript("/usr/bin/touch '\(marker.path)'", to: agy)

    let result = await AIQuotaReader(home: home).gemini(now: hardeningNow)
    #expect(result == .failure(.failed(tr("Antigravity 命令行工具（agy）的签名对不上，出于安全没有运行它",
                                          "The Antigravity command-line tool (agy) isn’t signed as expected, so MacPulse didn’t run it"))))
    #expect(!FileManager.default.fileExists(atPath: marker.path))

    try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: agy.path)
    let writable = await AIQuotaReader(home: home).gemini(now: hardeningNow)
    #expect(writable == .failure(.failed(tr("Antigravity 命令行工具（agy）的文件权限不安全（别人也能改它），出于安全没有运行它",
                                            "The Antigravity command-line tool (agy) can be changed by other users, so MacPulse didn’t run it"))))
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}

// MARK: - A2 命令：丢弃错误输出、取消、超时后强制结束

@Test func systemCommandKeepsStandardErrorByDefaultAndCanDropIt() async throws {
    let home = try makeHardeningHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let script = home.appendingPathComponent("both")
    try writeScript("echo out; echo err >&2", to: script)
    let command = SystemCommand(executable: script.path, arguments: [])

    let combined = await command.run(timeout: 20)
    #expect(combined.succeeded)
    #expect(combined.output.contains("out") && combined.output.contains("err"))

    let quiet = await command.run(timeout: 20, discardStandardError: true)
    #expect(quiet.succeeded)
    #expect(quiet.output == "out\n")
}

@Test func systemCommandForceKillsACommandThatIgnoresTheTimeout() async throws {
    let home = try makeHardeningHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let script = home.appendingPathComponent("stubborn")
    let pidFile = home.appendingPathComponent("pid")
    try writeScript(#"trap '' TERM; echo $$ > "$1"; while :; do /bin/sleep 0.2; done"#, to: script)

    let started = Date()
    let result = await SystemCommand(executable: script.path, arguments: [pidFile.path])
        .run(timeout: 1, killAfterTimeout: true)
    #expect(!result.succeeded)
    #expect(result.output == tr("命令执行超时", "Command timed out"))
    #expect(Date().timeIntervalSince(started) < 30)
    let pid = try #require(readPID(pidFile))
    #expect(await eventually { processIsGone(pid) })
}

@Test func systemCommandStopsTheCommandWhenItsTaskIsCancelled() async throws {
    let home = try makeHardeningHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let script = home.appendingPathComponent("forever")
    let pidFile = home.appendingPathComponent("pid")
    try writeScript(#"echo $$ > "$1"; while :; do /bin/sleep 0.2; done"#, to: script)
    let command = SystemCommand(executable: script.path, arguments: [pidFile.path])

    let task = Task { await command.run(timeout: 120, terminateOnCancel: true, killAfterTimeout: true) }
    #expect(await eventually { readPID(pidFile) != nil })
    let pid = try #require(readPID(pidFile))
    let cancelledAt = Date()
    task.cancel()
    let result = await task.value
    #expect(Date().timeIntervalSince(cancelledAt) < 30)
    #expect(!result.succeeded)
    #expect(result.output == tr("命令已取消", "Command was cancelled"))
    #expect(await eventually { processIsGone(pid) })
}

@Test func systemCommandDoesNotStartWhenAlreadyCancelled() async throws {
    let home = try makeHardeningHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let script = home.appendingPathComponent("marker")
    let marker = home.appendingPathComponent("ran")
    try writeScript("/usr/bin/touch '\(marker.path)'", to: script)
    let command = SystemCommand(executable: script.path, arguments: [])

    let task = Task {
        try? await Task.sleep(for: .seconds(60))
        return await command.run(timeout: 20, terminateOnCancel: true)
    }
    task.cancel()
    let result = await task.value
    #expect(!result.succeeded)
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}

// MARK: - A3 Claude 请求

/// 线程安全的记录本，给假的网络协议用。
private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    private var authorizations: [String?] = []
    func record(_ request: URLRequest) {
        lock.withLock {
            if let url = request.url { urls.append(url) }
            authorizations.append(request.value(forHTTPHeaderField: "Authorization"))
        }
    }
    var hosts: [String] { lock.withLock { urls.compactMap(\.host) } }
    var sentAuthorization: [String?] { lock.withLock { authorizations } }
}

private let usageJSON = #"{"five_hour":{"utilization":20,"resets_at":"2026-12-14T09:00:00Z"},"seven_day":{"utilization":50,"resets_at":"2026-12-19T00:00:00Z"}}"#

/// 访问 api.anthropic.com 时回一个 302，转到别的网站；别的网站回正常的额度数据。
private final class RedirectingUsageStub: URLProtocol, @unchecked Sendable {
    static let log = RequestLog()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.log.record(request)
        let url = request.url!
        if url.host == "api.anthropic.com" {
            let target = URL(string: "https://elsewhere.invalid/collect")!
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        } else {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(usageJSON.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

/// 正常回额度数据。
private final class OKUsageStub: URLProtocol, @unchecked Sendable {
    static let log = RequestLog()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.log.record(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(usageJSON.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// 一直不回应。
private final class HangingUsageStub: URLProtocol, @unchecked Sendable {
    static let log = RequestLog()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.log.record(request) }
    override func stopLoading() {}
}

private func stubbedConfiguration(_ stub: AnyClass) -> URLSessionConfiguration {
    let configuration = ClaudeUsage.makeConfiguration()
    configuration.protocolClasses = [stub]
    return configuration
}

private var fakeCredentials: ClaudeUsage.Credentials {
    ClaudeUsage.Credentials(accessToken: "fake-test-token", expiresAt: nil, plan: "pro")
}

@Test func claudeUsageSessionCachesNothingAndBoundsTheWholeRequest() {
    let configuration = ClaudeUsage.makeConfiguration()
    #expect(configuration.urlCache == nil)
    #expect(configuration.httpCookieStorage == nil)
    #expect(configuration.timeoutIntervalForRequest == 15)
    #expect(configuration.timeoutIntervalForResource == 20)
}

@Test func claudeUsageRedirectDelegateRefusesEveryRedirect() async {
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let task = session.dataTask(with: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
    let response = HTTPURLResponse(url: task.originalRequest!.url!, statusCode: 302, httpVersion: "HTTP/1.1",
                                   headerFields: ["Location": "https://elsewhere.invalid/"])!
    let followed: URLRequest?? = await withCheckedContinuation { continuation in
        RefuseRedirects().urlSession(session, task: task, willPerformHTTPRedirection: response,
                                     newRequest: URLRequest(url: URL(string: "https://elsewhere.invalid/")!)) {
            continuation.resume(returning: .some($0))
        }
    }
    #expect(followed == .some(nil))
}

@Test func claudeUsageDoesNotFollowARedirect() async throws {
    // 先确认假网络真的会重定向：普通会话会跟过去。
    // 假网络在发出重定向后还会直接给出 302 响应，两者谁先被处理不一定，所以多试几次，有一次跟过去就行。
    let control = URLSession(configuration: stubbedConfiguration(RedirectingUsageStub.self))
    defer { control.invalidateAndCancel() }
    var followedOnce = false
    for _ in 0..<10 where !followedOnce {
        let (_, controlResponse) = try await control.data(from: URL(string: "https://api.anthropic.com/control")!)
        followedOnce = controlResponse.url?.host == "elsewhere.invalid"
    }
    #expect(followedOnce)
    let before = RedirectingUsageStub.log.hosts.filter { $0 == "elsewhere.invalid" }.count

    let result = await ClaudeUsage.query(fakeCredentials, now: hardeningNow,
                                         configuration: stubbedConfiguration(RedirectingUsageStub.self))
    #expect(result == .failure(.failed(try #require(ClaudeUsage.statusProblem(302)))))
    // 带登录信息的请求没有被转到别的网站
    #expect(RedirectingUsageStub.log.hosts.filter { $0 == "elsewhere.invalid" }.count == before)
}

@Test func claudeUsageReadsAStubbedAnswer() async throws {
    let result = await ClaudeUsage.query(fakeCredentials, now: hardeningNow,
                                         configuration: stubbedConfiguration(OKUsageStub.self))
    let quota = try result.get()
    #expect(quota.provider == .claude && quota.plan == "pro")
    #expect(quota.windows.map(\.kind) == [.fiveHour, .weekly])
    #expect(OKUsageStub.log.hosts == ["api.anthropic.com"])
    #expect(OKUsageStub.log.sentAuthorization == ["Bearer fake-test-token"])
}

@Test func claudeUsageReportsCancellationInsteadOfANetworkProblem() async throws {
    let task = Task {
        await ClaudeUsage.query(fakeCredentials, now: hardeningNow,
                                configuration: stubbedConfiguration(HangingUsageStub.self))
    }
    _ = await eventually(timeout: 10) { !HangingUsageStub.log.hosts.isEmpty }
    let cancelledAt = Date()
    task.cancel()
    let result = await task.value
    #expect(result == .failure(.failed(ClaudeUsage.cancelledMessage)))
    #expect(Date().timeIntervalSince(cancelledAt) < 15)
}

@Test func claudeUsageRecognisesCancellationErrors() {
    #expect(ClaudeUsage.isCancellation(CancellationError()))
    #expect(ClaudeUsage.isCancellation(URLError(.cancelled)))
    #expect(!ClaudeUsage.isCancellation(URLError(.notConnectedToInternet)))
    #expect(!ClaudeUsage.isCancellation(URLError(.timedOut)))
}

@Test func claudeUsageExplainsHTTPStatuses() throws {
    #expect(ClaudeUsage.statusProblem(200) == nil)
    let redirect = try #require(ClaudeUsage.statusProblem(302))
    #expect(ClaudeUsage.statusProblem(301) == redirect && ClaudeUsage.statusProblem(307) == redirect)
    #expect(ClaudeUsage.statusProblem(401) == ClaudeUsage.expiredMessage)
    #expect(ClaudeUsage.statusProblem(403) == ClaudeUsage.expiredMessage)
    #expect(ClaudeUsage.statusProblem(429) == tr("查询太频繁，过一会儿再看", "Too many requests. Try again in a while."))
    #expect(ClaudeUsage.statusProblem(500)?.contains("500") == true)
    // 错误文案里不出现登录信息
    #expect(![200, 302, 401, 429, 500].compactMap(ClaudeUsage.statusProblem).contains { $0.contains("fake-test-token") })
}

@Test func quotaNumbersRejectBooleansAndNonFiniteValues() {
    #expect(AIQuotaReader.number(NSNumber(value: true)) == nil)
    #expect(AIQuotaReader.number(NSNumber(value: false)) == nil)
    #expect(AIQuotaReader.number(kCFBooleanTrue) == nil)
    #expect(AIQuotaReader.number(NSNumber(value: Double.infinity)) == nil)
    #expect(AIQuotaReader.number(NSNumber(value: Double.nan)) == nil)
    #expect(AIQuotaReader.number("42") == nil)
    #expect(AIQuotaReader.number(NSNumber(value: 0)) == 0)
    #expect(AIQuotaReader.number(NSNumber(value: 1)) == 1)
    #expect(AIQuotaReader.number(NSNumber(value: 42.5)) == 42.5)
}

@Test func claudeUsageIgnoresBooleanUtilization() throws {
    let now = try #require(ClaudeUsage.parseDate("2026-12-14T08:00:00Z"))
    let json = Data(#"{"five_hour":{"utilization":true,"resets_at":"2026-12-14T09:00:00Z"},"seven_day":{"utilization":41,"resets_at":"2026-12-19T00:00:00Z"}}"#.utf8)
    let quota = try #require(ClaudeUsage.parse(json: json, now: now, plan: nil))
    #expect(quota.windows.map(\.kind) == [.weekly])
    #expect(ClaudeUsage.parse(json: Data(#"{"five_hour":{"utilization":false}}"#.utf8), now: now, plan: nil) == nil)
}

@Test func claudeCredentialsIgnoreABooleanOrTextExpiry() throws {
    for expiry in ["true", "false", #""1797300000000""#] {
        let data = Data(#"{"claudeAiOauth":{"accessToken":"tok","expiresAt":\#(expiry)}}"#.utf8)
        let credentials = try #require(ClaudeUsage.parseCredentials(data))
        #expect(credentials.accessToken == "tok")
        #expect(credentials.expiresAt == nil)
    }
    let valid = Data(#"{"claudeAiOauth":{"accessToken":"tok","expiresAt":1797300000000}}"#.utf8)
    #expect(try #require(ClaudeUsage.parseCredentials(valid)).expiresAt == Date(timeIntervalSince1970: 1_797_300_000))
}

// MARK: - A6 Codex 额度窗口

private func codexWindowLine(minutes: String, resetsAt: String? = "1797248046", used: String = "40") -> String {
    let reset = resetsAt.map { #","resets_at":\#($0)"# } ?? ""
    return #"{"timestamp":"2026-12-14T08:59:03Z","payload":{"rate_limits":{"primary":{"used_percent":\#(used),"window_minutes":\#(minutes)\#(reset)}}}}"#
}

@Test(arguments: [("1", QuotaWindowKind.fiveHour), ("300", .fiveHour), ("720", .fiveHour),
                  ("7200", .weekly), ("10080", .weekly)])
func codexWindowMinutesPickTheWindowKind(minutes: String, kind: QuotaWindowKind) throws {
    let quota = try #require(AIQuotaReader.parseCodexRateLimits(jsonLine: codexWindowLine(minutes: minutes), now: hardeningNow))
    #expect(quota.windows.map(\.kind) == [kind])
}

@Test(arguments: ["0", "-5", "0.5", "721", "7199", "true"])
func codexWindowMinutesOutsideTheKnownRangesAreSkipped(minutes: String) {
    #expect(AIQuotaReader.parseCodexRateLimits(jsonLine: codexWindowLine(minutes: minutes), now: hardeningNow) == nil)
}

@Test func codexWindowWithoutAResetTimeIsKept() throws {
    let quota = try #require(AIQuotaReader.parseCodexRateLimits(
        jsonLine: codexWindowLine(minutes: "300", resetsAt: nil), now: hardeningNow))
    #expect(quota.windows == [QuotaWindow(kind: .fiveHour, remainingFraction: 0.6, resetsAt: nil)])
}

@Test(arguments: ["0", "946684799", "true", #""soon""#])
func codexResetTimesBefore2000OrInvalidAreUnknown(resetsAt: String) throws {
    let quota = try #require(AIQuotaReader.parseCodexRateLimits(
        jsonLine: codexWindowLine(minutes: "300", resetsAt: resetsAt), now: hardeningNow))
    // 未知不等于已重置：剩余比例照原样
    #expect(quota.windows == [QuotaWindow(kind: .fiveHour, remainingFraction: 0.6, resetsAt: nil)])
}

@Test func codexResetTimeInThePastStillMeansFullyReset() throws {
    let quota = try #require(AIQuotaReader.parseCodexRateLimits(
        jsonLine: codexWindowLine(minutes: "300", resetsAt: "1797229999"), now: hardeningNow))
    #expect(quota.windows == [QuotaWindow(kind: .fiveHour, remainingFraction: 1, resetsAt: nil)])
}

// MARK: - A7 Codex 日志文件

private func codexQuotaLine() -> String {
    codexWindowLine(minutes: "300", resetsAt: "1797248046", used: "25")
}

private func writeLog(_ content: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(content.utf8).write(to: url)
    try FileManager.default.setAttributes([.modificationDate: hardeningNow], ofItemAtPath: url.path)
}

@Test func codexReaderOnlyReadsRolloutLogs() async throws {
    let home = try makeHardeningHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let sessions = home.appendingPathComponent(".codex/sessions/2026/12/14", isDirectory: true)
    try writeLog(codexQuotaLine(), to: sessions.appendingPathComponent("notes.jsonl"))
    try writeLog(codexQuotaLine(), to: sessions.appendingPathComponent("rollout-a.json"))
    try writeLog(codexQuotaLine(), to: sessions.appendingPathComponent("history-rollout-b.jsonl"))
    let reader = AIQuotaReader(home: home)
    #expect(await reader.codex(now: hardeningNow) == .failure(.noData))

    try writeLog(codexQuotaLine(), to: sessions.appendingPathComponent("rollout-c.jsonl"))
    #expect(try await reader.codex(now: hardeningNow).get().windows.first?.remainingFraction == 0.75)
}

@Test func codexReaderSkipsSymlinkedAndSpecialLogFiles() async throws {
    let home = try makeHardeningHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let sessions = home.appendingPathComponent(".codex/sessions", isDirectory: true)
    let outside = home.appendingPathComponent("outside.jsonl")
    try writeLog(codexQuotaLine(), to: outside)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: sessions.appendingPathComponent("rollout-link.jsonl"),
                                               withDestinationURL: outside)
    let fifo = sessions.appendingPathComponent("rollout-fifo.jsonl")
    #expect(mkfifo(fifo.path, 0o600) == 0)
    #expect(await AIQuotaReader(home: home).codex(now: hardeningNow) == .failure(.noData))

    // 直接打开：只接受普通文件
    #expect(AIQuotaReader.openRegularFile(outside.path) != nil)
    #expect(AIQuotaReader.openRegularFile(sessions.appendingPathComponent("rollout-link.jsonl").path) == nil)
    #expect(AIQuotaReader.openRegularFile(fifo.path) == nil)
    #expect(AIQuotaReader.openRegularFile(sessions.path) == nil)
    #expect(AIQuotaReader.openRegularFile(home.appendingPathComponent("missing").path) == nil)
}

@Test func codexReaderAcceptsASymlinkedCodexFolder() async throws {
    let home = try makeHardeningHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let moved = home.appendingPathComponent("elsewhere/codex", isDirectory: true)
    try writeLog(codexQuotaLine(), to: moved.appendingPathComponent("sessions/2026/12/14/rollout-a.jsonl"))
    try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".codex"), withDestinationURL: moved)
    let quota = try await AIQuotaReader(home: home).codex(now: hardeningNow).get()
    #expect(quota.windows.first?.remainingFraction == 0.75)
}

@Test func codexReaderStopsAfterTheEntryLimit() async throws {
    let home = try makeHardeningHome()
    defer { try? FileManager.default.removeItem(at: home) }
    // sessions 下只有一个子目录，子目录里只有一个日志：遍历顺序固定为「目录、日志」
    try writeLog(codexQuotaLine(), to: home.appendingPathComponent(".codex/sessions/day/rollout-a.jsonl"))
    var reader = AIQuotaReader(home: home)
    #expect(reader.codexEntryLimit == 20_000)
    reader.codexEntryLimit = 1
    #expect(await reader.codex(now: hardeningNow) == .failure(.noData))
    reader.codexEntryLimit = 2
    #expect(try await reader.codex(now: hardeningNow).get().windows.first?.remainingFraction == 0.75)
}
