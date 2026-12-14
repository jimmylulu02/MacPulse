import CoreFoundation
import Darwin
import Foundation
import Security

/// 读取 AI 工具的剩余额度。只读本机文件或运行本机命令，不写任何东西。
public struct AIQuotaReader: Sendable {
    let home: URL
    /// agy 必须满足的代码签名要求。测试里换成临时签名的替身。
    var agyRequirement = AIQuotaReader.googleAgyRequirement
    /// 遍历 ~/.codex/sessions 时最多看这么多项，目录再大也不会一直扫下去。
    var codexEntryLimit = 20_000

    /// Google LLC 的开发者 ID（Team ID EQHXZ8M8AV）签名，由 Apple 签发的证书链担保。
    static let googleAgyRequirement = #"anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV""#

    /// 运行 agy 之前的检查结果。
    enum AgyCheck: Equatable, Sendable {
        case trusted
        /// 不存在，或者不是普通的可执行文件（目录、符号链接等）。
        case notFound
        /// 不归当前用户所有，或者别人也能改它。
        case unsafePermissions
        /// 没有签名，或者签名不是 Google 的。
        case badSignature
    }

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    /// Codex：读 ~/.codex/sessions 里最新的额度记录。
    public func codex(now: Date = Date()) async -> Result<AIQuota, AIQuotaError> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: readCodex(now: now))
            }
        }
    }

    /// Gemini：运行 ~/.gemini/bin/agy usage --json。运行前先确认它是 Google 签名、只有自己能改的普通文件。
    public func gemini(now: Date = Date()) async -> Result<AIQuota, AIQuotaError> {
        let executable = home.appendingPathComponent(".gemini/bin/agy").path
        let requirement = agyRequirement
        let check = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: Self.isTrustedAgy(at: executable, requirement: requirement))
            }
        }
        switch check {
        case .trusted:
            break
        case .notFound:
            return .failure(.notInstalled)
        case .unsafePermissions:
            return .failure(.failed(tr("Antigravity 命令行工具（agy）的文件权限不安全（别人也能改它），出于安全没有运行它",
                                       "The Antigravity command-line tool (agy) can be changed by other users, so MacPulse didn’t run it")))
        case .badSignature:
            return .failure(.failed(tr("Antigravity 命令行工具（agy）的签名对不上，出于安全没有运行它",
                                       "The Antigravity command-line tool (agy) isn’t signed as expected, so MacPulse didn’t run it")))
        }

        let result = await SystemCommand(executable: executable, arguments: ["usage", "--json"])
            .run(timeout: 20, discardStandardError: true, terminateOnCancel: true, killAfterTimeout: true)
        guard result.succeeded,
              let start = result.output.firstIndex(of: "{"), let end = result.output.lastIndex(of: "}"), start < end,
              let quota = Self.parseAgyUsage(json: Data(result.output[start...end].utf8), now: now) else {
            return .failure(.failed(tr("读取 Gemini 额度失败", "Couldn’t read Gemini usage")))
        }
        return .success(quota)
    }

    /// 检查 agy：必须是普通文件（不是符号链接、目录）且可执行，归当前用户所有、组和其他人不能写，
    /// 并且代码签名满足 requirement。只看文件，不运行它。
    static func isTrustedAgy(at path: String, requirement: String = googleAgyRequirement) -> AgyCheck {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & S_IXUSR != 0 else {
            return .notFound
        }
        guard info.st_uid == getuid(), info.st_mode & 0o022 == 0 else { return .unsafePermissions }
        return signatureSatisfies(path: path, requirement: requirement) ? .trusted : .badSignature
    }

    /// 文件的代码签名有效，并且满足给定的要求。
    static func signatureSatisfies(path: String, requirement: String) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        var compiled: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess,
              let compiled else { return false }
        // 严格校验（和 codesign --verify 默认一样），签名布局不规范的也不认
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), compiled) == errSecSuccess
    }

    /// Claude：用 Claude Code 存在钥匙串里的登录信息查 /usage 用的接口（见 ClaudeUsage）。
    /// 第一次调用时 macOS 会问是否允许读取那条钥匙串项目。
    public func claude(now: Date = Date()) async -> Result<AIQuota, AIQuotaError> {
        await ClaudeUsage.fetch(now: now)
    }

    /// 解析 Codex 会话日志里的一行（含 "rate_limits"）。不是额度记录时返回 nil。
    public static func parseCodexRateLimits(jsonLine: String, now: Date) -> AIQuota? {
        guard let root = (try? JSONSerialization.jsonObject(with: Data(jsonLine.utf8))) as? JSONObject,
              let payload = root["payload"] as? JSONObject,
              let limits = payload["rate_limits"] as? JSONObject else { return nil }

        let parsedWindows = [limits["primary"], limits["secondary"]].compactMap { value -> QuotaWindow? in
            guard let window = value as? JSONObject,
                  let minutes = number(window["window_minutes"]),
                  let used = number(window["used_percent"]) else { return nil }
            let kind: QuotaWindowKind
            switch minutes {
            case 1...720: kind = .fiveHour
            case 7200...: kind = .weekly
            default: return nil
            }
            // 没有重置时间或早于 2000 年：重置时间未知，窗口照样显示。
            let reset = number(window["resets_at"]).map { Date(timeIntervalSince1970: $0) }
                .flatMap { $0 >= earliestReset ? $0 : nil }
            return quotaWindow(kind, remaining: 1 - used / 100, reset: reset, now: now)
        }
        let windows = orderedWindows(parsedWindows)
        guard !windows.isEmpty else { return nil }
        return AIQuota(provider: .codex, windows: windows,
                       asOf: isoDate(root["timestamp"]) ?? now, plan: limits["plan_type"] as? String)
    }

    /// 解析 `agy usage --json` 的输出，取 Gemini 模型组。
    public static func parseAgyUsage(json: Data, now: Date) -> AIQuota? {
        guard let root = (try? JSONSerialization.jsonObject(with: json)) as? JSONObject,
              root["status"] as? String == "SUCCESS",
              let command = root["command"] as? JSONObject,
              let data = command["data"] as? JSONObject,
              let groups = data["groups"] as? [Any],
              let group = groups.lazy.compactMap({ $0 as? JSONObject }).first(where: {
                  ($0["name"] as? String)?.lowercased().contains("gemini") == true
              }),
              let buckets = group["buckets"] as? [Any] else { return nil }

        let parsedWindows = buckets.compactMap { value -> QuotaWindow? in
            guard let bucket = value as? JSONObject,
                  let remaining = number(bucket["remaining_fraction"]) else { return nil }
            let kind: QuotaWindowKind
            switch bucket["window"] as? String {
            case "5h": kind = .fiveHour
            case "weekly": kind = .weekly
            default: return nil
            }
            let reset = isoDate(bucket["reset_time"]).flatMap { $0 >= earliestReset ? $0 : nil }
            return quotaWindow(kind, remaining: remaining, reset: reset, now: now)
        }
        let windows = orderedWindows(parsedWindows)
        guard !windows.isEmpty else { return nil }
        return AIQuota(provider: .gemini, windows: windows, asOf: now, plan: nil)
    }

    private typealias JSONObject = [String: Any]

    /// 早于 2000 年的时间表示重置时间未知。
    private static let earliestReset = Date(timeIntervalSince1970: 946_684_800)

    private func readCodex(now: Date) -> Result<AIQuota, AIQuotaError> {
        let manager = FileManager.default
        let codex = home.appendingPathComponent(".codex", isDirectory: true)
        guard manager.fileExists(atPath: codex.path) else { return .failure(.notInstalled) }

        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        guard let entries = manager.enumerator(at: codex.appendingPathComponent("sessions", isDirectory: true),
                                               includingPropertiesForKeys: Array(keys),
                                               errorHandler: { _, _ in true }) else { return .failure(.noData) }
        let cutoff = now.addingTimeInterval(-30 * 24 * 60 * 60)
        var files: [(url: URL, modified: Date)] = []
        var visited = 0
        for case let url as URL in entries {
            visited += 1
            if visited > codexEntryLimit { break }
            let name = url.lastPathComponent
            guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"),
                  let metadata = try? url.resourceValues(forKeys: keys),
                  metadata.isRegularFile == true,
                  let modified = metadata.contentModificationDate, modified >= cutoff else { continue }
            files.append((url, modified))
        }
        files.sort { $0.modified > $1.modified }

        for file in files.prefix(30) {
            if let quota = try? Self.readCodexTail(from: file.url, now: now) {
                return .success(quota)
            }
        }
        return .failure(.noData)
    }

    private static func readCodexTail(from url: URL, now: Date) throws -> AIQuota? {
        guard let handle = openRegularFile(url.path) else { return nil }
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let count = min(size, 4 * 1024 * 1024)
        let offset = size - count
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: Int(count)) else { return nil }

        var start = data.startIndex
        if offset > 0 {
            guard let newline = data.firstIndex(of: 0x0A) else { return nil }
            start = data.index(after: newline)
        }
        var end = data.endIndex
        while end > start {
            let newline = data[start..<end].lastIndex(of: 0x0A)
            let lineStart = newline.map { data.index(after: $0) } ?? start
            if let line = String(data: data[lineStart..<end], encoding: .utf8),
               line.contains("\"rate_limits\""),
               let quota = parseCodexRateLimits(jsonLine: line, now: now) {
                return quota
            }
            end = newline ?? start
        }
        return nil
    }

    /// 只读普通文件：不跟随符号链接，遇到管道等特殊文件不会卡住。
    static func openRegularFile(_ path: String) -> FileHandle? {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            return nil
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// JSON 里的数字：不接受 true/false，也不接受无穷大或 NaN。
    static func number(_ value: Any?) -> Double? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite else { return nil }
        return value.doubleValue
    }

    private static func isoDate(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        return text.wholeMatch(of: Date.ISO8601FormatStyle(includingFractionalSeconds: true))?.output
            ?? text.wholeMatch(of: Date.ISO8601FormatStyle())?.output
    }

    private static func quotaWindow(_ kind: QuotaWindowKind, remaining: Double,
                                    reset: Date?, now: Date) -> QuotaWindow {
        if let reset, reset <= now {
            return QuotaWindow(kind: kind, remainingFraction: 1, resetsAt: nil)
        }
        return QuotaWindow(kind: kind, remainingFraction: min(1, max(0, remaining)), resetsAt: reset)
    }

    private static func orderedWindows(_ windows: [QuotaWindow]) -> [QuotaWindow] {
        [QuotaWindowKind.fiveHour, .weekly].compactMap { kind in windows.first { $0.kind == kind } }
    }
}
