import Darwin
import Foundation

/// Claude 订阅额度：运行本机的 Claude Code 命令 `claude -p "/usage"`，读它打印的用量。
/// 登录信息由 Claude Code 自己读、自己续期，MacPulse 不碰钥匙串：钥匙串按 App 的签名放行，
/// MacPulse 每次打包签名都会变，自己去读就会一直要密码。
/// /usage 是 Claude Code 的本地命令，不调用模型，不消耗额度。文字格式可能变，变了就报「无法读取」。
enum ClaudeUsage {
    /// Anthropic 的开发者 ID（Team ID Q6L2SF6YDW）签名的 Claude Code，由 Apple 签发的证书链担保。
    static let anthropicRequirement =
        #"anchor apple generic and identifier "com.anthropic.claude-code" and certificate leaf[subject.OU] = "Q6L2SF6YDW""#

    /// 不给它任何工具，不读用户的设置（里面可能有钩子）和 MCP 配置，不保存会话。
    static let arguments = ["-p", "/usage", "--output-format", "json", "--no-session-persistence",
                            "--tools", "", "--strict-mcp-config", "--setting-sources", ""]

    /// 系统自带的空目录，只读：Claude Code 不会在里面找到项目文件，也不用每次新建目录。
    static let workingDirectory = "/var/empty"

    /// 只带必要的环境变量：别的变量（例如 ANTHROPIC_API_KEY）会让它改用另一种登录方式。
    static func environment(home: URL, inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var result = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "dumb",
                      "DISABLE_AUTOUPDATER": "1"]
        for key in ["USER", "LOGNAME", "TMPDIR", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY",
                    "https_proxy", "http_proxy", "no_proxy"] {
            result[key] = inherited[key]
        }
        return result
    }

    static func fetch(home: URL, systemPaths: [String], requirement: String, now: Date) async -> Result<AIQuota, AIQuotaError> {
        let (check, executable) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: locate(home: home, systemPaths: systemPaths, requirement: requirement))
            }
        }
        switch check {
        case .trusted: break
        case .notFound: return .failure(.notInstalled)
        case .unsafePermissions:
            return .failure(.failed(tr("其他用户可能有权修改 claude，因此未运行", "Other users may be able to modify claude, so it was not run")))
        case .badSignature:
            return .failure(.failed(tr("claude 的签名与预期不符，因此未运行", "The claude signature is not as expected, so it was not run")))
        }
        guard let executable else { return .failure(.notInstalled) }
        let command = SystemCommand(executable: executable, arguments: arguments,
                                    environment: environment(home: home), directory: workingDirectory)
        let result = await command.run(timeout: 30, discardStandardError: true, terminateOnCancel: true, killAfterTimeout: true)
        guard result.succeeded else { return .failure(.failed(unreadableMessage)) }
        return parse(output: result.output, now: now)
    }

    /// 找第一个通过检查的 claude。~/.local/bin/claude 是指向某个版本的链接，先解析再检查，运行的就是检查过的那个文件。
    /// 都没通过时，返回第一个真实存在的那个没通过的原因。
    static func locate(home: URL, systemPaths: [String], requirement: String) -> (AIQuotaReader.AgyCheck, String?) {
        var problem = AIQuotaReader.AgyCheck.notFound
        for candidate in [home.appendingPathComponent(".local/bin/claude").path] + systemPaths {
            guard let pointer = realpath(candidate, nil) else { continue }
            let real = String(cString: pointer)
            free(pointer)
            let (check, resolved) = AIQuotaReader.checkAgy(at: real, requirement: requirement)
            if check == .trusted { return (.trusted, resolved) }
            if problem == .notFound { problem = check }
        }
        return (problem, nil)
    }

    static var unreadableMessage: String { tr("无法读取 Claude 额度", "Could not read Claude usage") }
    static var signedOutMessage: String {
        tr("Claude Code 未登录订阅账户", "Claude Code is not signed in to a subscription")
    }

    /// 输出是一个 JSON，用量文字在 result 里。
    static func parse(output: String, now: Date) -> Result<AIQuota, AIQuotaError> {
        guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"), start < end,
              let root = (try? JSONSerialization.jsonObject(with: Data(output[start...end].utf8))) as? [String: Any],
              root["is_error"] as? Bool != true, let text = root["result"] as? String else {
            return .failure(.failed(unreadableMessage))
        }
        if let quota = parse(text: text, now: now) { return .success(quota) }
        // 没有登录订阅账户时，/usage 只打印这次会话的费用
        return .failure(.failed(text.contains("Total duration (API)") ? signedOutMessage : unreadableMessage))
    }

    /// 解析用量文字：
    ///   Current session: 31% used · resets Dec 15 at 2:10pm (America/Chicago)
    ///   Current week (all models): 45% used · resets Dec 17 at 8pm (America/Chicago)
    /// 只属于某个模型的那几行（Current week (Fable)）不看。
    static func parse(text: String, now: Date) -> AIQuota? {
        var windows: [QuotaWindow] = []
        for (labels, kind) in [(["Current session:"], QuotaWindowKind.fiveHour),
                               (["Current week (all models):", "Current week:"], .weekly)] {
            guard let line = text.split(whereSeparator: \.isNewline).first(where: { line in labels.contains { line.hasPrefix($0) } }),
                  let match = line.firstMatch(of: #/(\d+(?:\.\d+)?)% used/#), let used = Double(match.1) else { continue }
            windows.append(AIQuotaReader.quotaWindow(kind, remaining: 1 - used / 100,
                                                     reset: resetDate(in: String(line), now: now), now: now))
        }
        guard !windows.isEmpty else { return nil }
        return AIQuota(provider: .claude, windows: windows, asOf: now, plan: nil)
    }

    /// "resets Dec 17 at 8pm (America/Chicago)"。没写年份：取离现在最近的那一年；没写日期：取下一次到这个钟点。
    static func resetDate(in line: String, now: Date) -> Date? {
        let pattern = #/resets (?:([A-Za-z]{3})[a-z]* (\d{1,2})(?:, (\d{4}))?(?: at|,) )?(\d{1,2})(?::(\d{2}))? ?([ap])m \(([^)]+)\)/#
        guard let m = line.firstMatch(of: pattern), let zone = TimeZone(identifier: String(m.7)),
              let hour12 = Int(m.4), (1...12).contains(hour12),
              let minute = Int(m.5 ?? "0"), (0..<60).contains(minute) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let hour = hour12 % 12 + (m.6 == "p" ? 12 : 0)
        let today = calendar.dateComponents([.year, .month, .day], from: now)

        guard let monthName = m.1, let day = m.2.flatMap({ Int($0) }) else {
            return calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute, second: 0),
                                     matchingPolicy: .nextTime)
        }
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let index = months.firstIndex(of: monthName.lowercased()), let thisYear = today.year else { return nil }
        let years = m.3.flatMap { Int($0) }.map { [$0] } ?? [thisYear - 1, thisYear, thisYear + 1]
        return years.compactMap { year -> Date? in
            let wanted = DateComponents(year: year, month: index + 1, day: day, hour: hour, minute: minute)
            guard let date = calendar.date(from: wanted),
                  calendar.component(.day, from: date) == day else { return nil }   // 2 月 30 日这类不存在的日期
            return date
        }.min { abs($0.timeIntervalSince(now)) < abs($1.timeIntervalSince(now)) }
    }
}
