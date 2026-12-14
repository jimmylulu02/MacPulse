import Foundation
import Security

/// Claude 订阅额度：用 Claude Code 存在钥匙串里的登录信息，查询 Claude Code 的 /usage 用的那个接口。
/// 这个接口没有公开文档，格式可能变；变了就报「读取失败」，不会出别的问题。
/// 登录信息只读、只在这一次请求里用，不保存、不写日志、不刷新（刷新会换掉 Claude Code 自己的登录）。
enum ClaudeUsage {
    static let keychainService = "Claude Code-credentials"
    static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    struct Credentials {
        let accessToken: String
        let expiresAt: Date?
        let plan: String?
    }

    enum CredentialsResult {
        case found(Credentials)
        case notFound
        case denied
        case unreadable
    }

    static func fetch(now: Date) async -> Result<AIQuota, AIQuotaError> {
        // 钥匙串可能弹授权窗口，等用户点的时候不能卡住调用方线程
        let credentials = await Task.detached(priority: .userInitiated) { readCredentials() }.value
        let creds: Credentials
        switch credentials {
        case .found(let c): creds = c
        case .notFound: return .failure(.notInstalled)
        case .denied:
            return .failure(.failed(tr("没有获得读取 Claude Code 登录信息的许可", "MacPulse wasn’t allowed to read Claude Code’s sign-in")))
        case .unreadable:
            return .failure(.failed(tr("读不懂 Claude Code 的登录信息", "Couldn’t read Claude Code’s sign-in")))
        }
        if let expires = creds.expiresAt, expires <= now {
            return .failure(.failed(expiredMessage))
        }

        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("MacPulse", forHTTPHeaderField: "User-Agent")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            return .failure(.failed(tr("连不上 Anthropic，请检查网络", "Couldn’t reach Anthropic. Check your network.")))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200: break
        case 401, 403: return .failure(.failed(expiredMessage))
        case 429: return .failure(.failed(tr("查询太频繁，过一会儿再看", "Too many requests. Try again in a while.")))
        default: return .failure(.failed(tr("Anthropic 返回了错误（\(status)）", "Anthropic returned an error (\(status))")))
        }
        guard let quota = parse(json: data, now: now, plan: creds.plan) else {
            return .failure(.failed(tr("额度数据的格式看不懂，可能接口改了", "The usage data has an unexpected format")))
        }
        return .success(quota)
    }

    static var expiredMessage: String {
        tr("Claude Code 的登录已过期，打开一次 Claude Code 就会自动续上", "Claude Code’s sign-in has expired. Open Claude Code once to renew it.")
    }

    /// 解析接口返回：{"five_hour": {"utilization": 23.0, "resets_at": "2026-…"}, "seven_day": {…}, …}
    /// utilization 是已用百分比（0–100）。
    static func parse(json: Data, now: Date, plan: String?) -> AIQuota? {
        guard let root = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return nil }
        var windows: [QuotaWindow] = []
        for (key, kind) in [("five_hour", QuotaWindowKind.fiveHour), ("seven_day", .weekly)] {
            guard let window = root[key] as? [String: Any],
                  let used = (window["utilization"] as? NSNumber)?.doubleValue else { continue }
            var remaining = min(max(1 - used / 100, 0), 1)
            var resets = (window["resets_at"] as? String).flatMap(parseDate)
            if let r = resets, r <= now { remaining = 1; resets = nil }
            windows.append(QuotaWindow(kind: kind, remainingFraction: remaining, resetsAt: resets))
        }
        guard !windows.isEmpty else { return nil }
        return AIQuota(provider: .claude, windows: windows, asOf: now, plan: plan)
    }

    static func parseDate(_ text: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFraction.date(from: text) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text)
    }

    /// 钥匙串里的内容：{"claudeAiOauth": {"accessToken": "…", "expiresAt": 毫秒, "subscriptionType": "max", …}}
    static func parseCredentials(_ data: Data) -> Credentials? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }
        let expires = (oauth["expiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        return Credentials(accessToken: token, expiresAt: expires, plan: oauth["subscriptionType"] as? String)
    }

    private static func readCredentials() -> CredentialsResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let creds = parseCredentials(data) else { return .unreadable }
            return .found(creds)
        case errSecItemNotFound:
            return .notFound
        case errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed:
            return .denied
        default:
            return .unreadable
        }
    }
}
