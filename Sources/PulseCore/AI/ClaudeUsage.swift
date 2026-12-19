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

    /// 不给它任何工具，不读用户的设置（里面可能有钩子）、插件和 MCP 配置，不保存会话；/usage 不调用模型，
    /// 花费上限只是多一层保险（按它自己的估算，实际可能略超）。
    static let arguments = ["-p", "/usage", "--output-format", "json", "--no-session-persistence",
                            "--tools", "", "--strict-mcp-config", "--setting-sources", "", "--safe-mode",
                            "--max-budget-usd", "0.01"]

    /// 更早的版本在 ~/.claude.json 写坏（2.1.318 修复）或者一时读不出来（2.1.329 修复）时，
    /// 会用默认值把它覆盖掉，所以不运行。
    static let minimumVersion = [2, 1, 329]

    static func environment(home: URL, inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        SystemCommand.minimalEnvironment(home: home, adding: [
            "DISABLE_AUTOUPDATER": "1", "DISABLE_TELEMETRY": "1", "DISABLE_ERROR_REPORTING": "1",
        ], inherited: inherited)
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
            return .failure(.failed(tr("claude 的文件权限不符合要求，因此未运行", "The file permissions of claude are not as expected, so it was not run")))
        case .badSignature:
            return .failure(.failed(tr("claude 的签名与预期不符，因此未运行", "The claude signature is not as expected, so it was not run")))
        }
        guard let executable else { return .failure(.notInstalled) }
        func run(_ arguments: [String], timeout: TimeInterval) async -> SystemCommand.Result {
            await SystemCommand(executable: executable, arguments: arguments,
                                environment: environment(home: home), directory: SystemCommand.emptyDirectory)
                .run(timeout: timeout, discardStandardError: true, terminateOnCancel: true, killAfterTimeout: true)
        }
        // 同一个文件的版本号只查一次（见 VersionCache）
        let fileKey = VersionCache.Key(path: executable)
        let installed: [Int]
        if let fileKey, let known = versionCache.version(for: fileKey) {
            installed = known
        } else {
            guard let parsed = version(in: await run(["--version"], timeout: 10).output) else {
                return .failure(.failed(unreadableMessage))
            }
            installed = parsed
            // 运行期间文件被换掉了就不记，下次重新查
            if let fileKey, VersionCache.Key(path: executable) == fileKey { versionCache.store(parsed, for: fileKey) }
        }
        guard !installed.lexicographicallyPrecedes(minimumVersion) else {
            return .failure(.failed(tr("Claude Code 版本过旧，请更新", "Claude Code is out of date. Update it.")))
        }
        // 没登录时它的退出码不是 0，内容照样有，所以不看退出码；读不出来就只是不显示套餐
        let account = account(in: await run(["auth", "status", "--json"], timeout: 10).output,
                              profile: try? Data(contentsOf: home.appendingPathComponent(".claude.json")))
        if account?.signedIn == false {
            return .failure(.failed(tr("Claude Code 未登录", "Claude Code is not signed in")))
        }
        let result = await run(arguments, timeout: 30)
        guard result.succeeded else { return .failure(.failed(unreadableMessage)) }
        return parse(output: result.output, now: now, plan: account?.plan)
    }

    static let versionCache = VersionCache()

    /// `claude --version` 的结果按文件记在内存里：同一个文件（路径、设备、inode、大小、修改时间、状态改变时间都没变）
    /// 不再重复运行。实测每次 --version 都要启动一个约 9 MB 的进程、跑 0.1 秒多。
    /// 升级后 ~/.local/bin/claude 指向新的文件，或者文件被原地改写，键就变了，会重新查。
    final class VersionCache: @unchecked Sendable {
        struct Key: Hashable {
            let path: String
            let device: Int64, inode: UInt64, size: Int64
            let modified: Int64, modifiedNanos: Int, changed: Int64, changedNanos: Int

            init?(path: String) {
                var info = stat()
                guard stat(path, &info) == 0 else { return nil }
                self.path = path
                device = Int64(info.st_dev); inode = UInt64(info.st_ino); size = Int64(info.st_size)
                modified = Int64(info.st_mtimespec.tv_sec); modifiedNanos = info.st_mtimespec.tv_nsec
                changed = Int64(info.st_ctimespec.tv_sec); changedNanos = info.st_ctimespec.tv_nsec
            }
        }

        private let lock = NSLock()
        /// 每个路径只记最新的那个文件：同一路径换了文件就覆盖旧条目。路径一般只有一两个，最多记 8 个。
        private var entries: [String: (key: Key, version: [Int])] = [:]

        func version(for key: Key) -> [Int]? {
            lock.withLock {
                guard let entry = entries[key.path], entry.key == key else { return nil }
                return entry.version
            }
        }

        func store(_ version: [Int], for key: Key) {
            lock.withLock {
                if entries[key.path] == nil, entries.count >= 8 { entries.removeAll() }
                entries[key.path] = (key, version)
            }
        }
    }

    /// "2.1.333 (Claude Code)" → [2, 1, 333]
    static func version(in output: String) -> [Int]? {
        guard let match = output.prefixMatch(of: #/(\d{1,6})\.(\d{1,6})\.(\d{1,6})\b/#),
              let major = Int(match.1), let minor = Int(match.2), let patch = Int(match.3) else { return nil }
        return [major, minor, patch]
    }

    /// 只取是否登录和套餐两项，邮箱、组织等其他内容不保存。
    /// auth status 里的套餐是登录那一刻存下的，之后升级了也不变；profile（~/.claude.json）里是
    /// Claude Code 定期从服务器取回的账户资料，所以是同一个账户时以它为准。
    static func account(in output: String, profile: Data? = nil) -> (signedIn: Bool, plan: String?)? {
        guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"), start < end,
              let root = (try? JSONSerialization.jsonObject(with: Data(output[start...end].utf8))) as? [String: Any],
              let signedIn = root["loggedIn"] as? Bool else { return nil }
        if let organization = root["orgId"] as? String, let plan = currentPlan(in: profile, organization: organization) {
            return (signedIn, plan)
        }
        let plan: String? = switch root["planTier"] as? String {
        case "max_5x": "Max 5x"
        case "max_20x": "Max 20x"
        default: root["subscriptionType"] as? String   // pro、max、team、enterprise
        }
        return (signedIn, plan)
    }

    /// 账户资料里的套餐。不是这个组织的资料（换过账户、还没更新）或者类型不认识，返回 nil。
    private static func currentPlan(in profile: Data?, organization: String) -> String? {
        guard let profile,
              let root = (try? JSONSerialization.jsonObject(with: profile)) as? [String: Any],
              let account = root["oauthAccount"] as? [String: Any],
              account["organizationUuid"] as? String == organization else { return nil }
        switch account["organizationType"] as? String {
        case "claude_max":
            let tier = account["userRateLimitTier"] as? String ?? account["organizationRateLimitTier"] as? String ?? ""
            return tier.hasSuffix("max_5x") ? "Max 5x" : tier.hasSuffix("max_20x") ? "Max 20x" : "Max"
        case "claude_pro": return "Pro"
        case "claude_team": return "Team"
        case "claude_enterprise": return "Enterprise"
        default: return nil
        }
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
    static var noSubscriptionMessage: String {
        tr("Claude Code 未返回订阅额度", "Claude Code returned no subscription usage")
    }

    /// 输出是一个 JSON，用量文字在 result 里。
    static func parse(output: String, now: Date, plan: String? = nil) -> Result<AIQuota, AIQuotaError> {
        guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"), start < end,
              let root = (try? JSONSerialization.jsonObject(with: Data(output[start...end].utf8))) as? [String: Any],
              root["is_error"] as? Bool != true, let text = root["result"] as? String else {
            return .failure(.failed(unreadableMessage))
        }
        if let quota = parse(text: text, now: now, plan: plan) { return .success(quota) }
        // 不是订阅账户（例如按量计费）时，/usage 只打印这次会话的费用
        return .failure(.failed(text.contains("Total duration (API)") ? noSubscriptionMessage : unreadableMessage))
    }

    /// 解析用量文字：
    ///   Current session: 31% used · resets Dec 15 at 2:10pm (America/Chicago)
    ///   Current week (all models): 45% used · resets Dec 17 at 8pm (America/Chicago)
    /// 只属于某个模型的那几行（Current week (Fable)）不看。
    static func parse(text: String, now: Date, plan: String? = nil) -> AIQuota? {
        var windows: [QuotaWindow] = []
        for (labels, kind) in [(["Current session:"], QuotaWindowKind.fiveHour),
                               (["Current week (all models):", "Current week:"], .weekly)] {
            // 百分比必须紧跟在标签后面，写法不认识就不显示，免得把 12,5% 读成 5%
            guard let (line, label) = text.split(whereSeparator: \.isNewline).lazy
                .compactMap({ line in labels.first(where: line.hasPrefix).map { (line, $0) } }).first,
                  let match = line.dropFirst(label.count).prefixMatch(of: #/ *(\d+(?:\.\d+)?)% used/#),
                  let used = Double(match.1) else { continue }
            windows.append(AIQuotaReader.quotaWindow(kind, remaining: (100 - used) / 100,
                                                     reset: resetDate(in: String(line), now: now), now: now))
        }
        guard !windows.isEmpty else { return nil }
        return AIQuota(provider: .claude, windows: windows, asOf: now, plan: plan)
    }

    /// "resets Dec 17 at 8pm (America/Chicago)"。没写年份：取离现在最近的那一年；没写日期：取下一次到这个钟点。
    /// 文字只写到分钟，所以按那一分钟的最后一秒算，不会提前当成已重置。
    static func resetDate(in line: String, now: Date) -> Date? {
        let pattern = #/resets (?:([A-Za-z]{3})[a-z]* (\d{1,2})(?:, (\d{4}))?(?: at|,) )?(\d{1,2})(?::(\d{2}))? ?([ap])m \(([^)]+)\)/#
        guard let m = line.firstMatch(of: pattern), let zone = TimeZone(identifier: String(m.7)),
              let hour12 = Int(m.4), (1...12).contains(hour12),
              let minute = Int(m.5 ?? "0"), (0..<60).contains(minute) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let hour = hour12 % 12 + (m.6 == "p" ? 12 : 0)
        // 夏令时结束那天，同一个钟点会出现两次：取后一次，宁可晚一点才当成已重置
        func clock(after date: Date) -> Date? {
            calendar.nextDate(after: date, matching: DateComponents(hour: hour, minute: minute, second: 0),
                              matchingPolicy: .nextTime, repeatedTimePolicy: .last)?.addingTimeInterval(59)
        }
        guard let monthName = m.1, let day = m.2.flatMap({ Int($0) }) else { return clock(after: now.addingTimeInterval(-60)) }
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let index = months.firstIndex(of: monthName.lowercased()),
              let thisYear = calendar.dateComponents([.year], from: now).year else { return nil }
        let years = m.3.flatMap { Int($0) }.map { [$0] } ?? [thisYear - 1, thisYear, thisYear + 1]
        return years.compactMap { year -> Date? in
            guard let start = calendar.date(from: DateComponents(year: year, month: index + 1, day: day)),
                  calendar.component(.day, from: start) == day else { return nil }   // 2 月 30 日这类不存在的日期
            return clock(after: start.addingTimeInterval(-1))
        }.min { abs($0.timeIntervalSince(now)) < abs($1.timeIntervalSince(now)) }
    }
}
