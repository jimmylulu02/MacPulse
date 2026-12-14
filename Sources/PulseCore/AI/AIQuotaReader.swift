import CoreFoundation
import Foundation

/// 读取 AI 工具的剩余额度。只读本机文件或运行本机命令，不写任何东西。
public struct AIQuotaReader: Sendable {
    let home: URL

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

    /// Gemini：运行 ~/.gemini/bin/agy usage --json。
    public func gemini(now: Date = Date()) async -> Result<AIQuota, AIQuotaError> {
        let executable = home.appendingPathComponent(".gemini/bin/agy").path
        let isExecutable = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: FileManager.default.isExecutableFile(atPath: executable))
            }
        }
        guard isExecutable else { return .failure(.notInstalled) }

        let result = await SystemCommand(executable: executable, arguments: ["usage", "--json"])
            .run(timeout: 20)
        guard result.succeeded,
              let start = result.output.firstIndex(of: "{"), let end = result.output.lastIndex(of: "}"), start < end,
              let quota = Self.parseAgyUsage(json: Data(result.output[start...end].utf8), now: now) else {
            return .failure(.failed(tr("读取 Gemini 额度失败", "Couldn’t read Gemini usage")))
        }
        return .success(quota)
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
                  let used = number(window["used_percent"]),
                  let reset = number(window["resets_at"]) else { return nil }
            let kind: QuotaWindowKind
            switch minutes {
            case ...720: kind = .fiveHour
            case 7200...: kind = .weekly
            default: return nil
            }
            return quotaWindow(kind, remaining: 1 - used / 100,
                               reset: Date(timeIntervalSince1970: reset), now: now)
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

        // 早于 2000 年的时间表示重置时间未知。
        let earliestReset = Date(timeIntervalSince1970: 946_684_800)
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
        for case let url as URL in entries where url.pathExtension == "jsonl" {
            guard let metadata = try? url.resourceValues(forKeys: keys),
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
        let handle = try FileHandle(forReadingFrom: url)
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

    private static func number(_ value: Any?) -> Double? {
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
