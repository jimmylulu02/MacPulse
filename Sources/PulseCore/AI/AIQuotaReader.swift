import Foundation

/// 读取 AI 工具的剩余额度。只读本机文件或运行本机命令，不写任何东西。
public struct AIQuotaReader: Sendable {
    let home: URL

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    /// Codex：读 ~/.codex/sessions 里最新的额度记录。
    public func codex(now: Date = Date()) async -> Result<AIQuota, AIQuotaError> {
        .failure(.noData)   // 待实现
    }

    /// Gemini：运行 ~/.gemini/bin/agy usage --json。
    public func gemini(now: Date = Date()) async -> Result<AIQuota, AIQuotaError> {
        .failure(.noData)   // 待实现
    }

    /// Claude：数据来源待定。
    public func claude(now: Date = Date()) async -> Result<AIQuota, AIQuotaError> {
        .failure(.noData)   // 待实现
    }

    /// 解析 Codex 会话日志里的一行（含 "rate_limits"）。不是额度记录时返回 nil。
    public static func parseCodexRateLimits(jsonLine: String, now: Date) -> AIQuota? { nil }

    /// 解析 `agy usage --json` 的输出，取 Gemini 模型组。
    public static func parseAgyUsage(json: Data, now: Date) -> AIQuota? { nil }
}
