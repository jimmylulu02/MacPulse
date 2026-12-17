import CoreFoundation
import Darwin
import Foundation
import Security

/// 读取 AI 工具的剩余额度。只读本机文件或运行本机命令，不写任何东西。
public struct AIQuotaReader: Sendable {
    let home: URL
    /// agy 必须满足的代码签名要求。测试里换成临时签名的替身。
    var agyRequirement = AIQuotaReader.googleAgyRequirement
    /// claude 必须满足的代码签名要求，以及 ~/.local/bin 之外还会看的位置。测试里换掉。
    var claudeRequirement = ClaudeUsage.anthropicRequirement
    var claudeSystemPaths = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
    /// 遍历 ~/.codex/sessions 时最多看这么多项，目录再大也不会一直扫下去。
    var codexEntryLimit = 20_000

    /// Google LLC 的开发者 ID（Team ID EQHXZ8M8AV）签名，由 Apple 签发的证书链担保。
    static let googleAgyRequirement = #"anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV""#

    /// 运行 agy 之前的检查结果。
    enum AgyCheck: Equatable, Sendable {
        case trusted
        /// 不存在，或者不是普通的可执行文件（目录、符号链接等）。
        case notFound
        /// 不归当前用户所有，或者别人也能改它、能在它所在的目录里把它换掉。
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

    /// Gemini：运行 ~/.gemini/bin/agy usage --json。运行前先确认它是 Google 签名、只有自己能改的普通文件，
    /// 而且它所在的各层目录别人都没法换掉它。
    public func gemini(now: Date = Date()) async -> Result<AIQuota, AIQuotaError> {
        let executable: String
        switch await trustedAgy() {
        case .success(let path): executable = path
        case .failure(let error): return .failure(error)
        }

        let result = await SystemCommand(executable: executable, arguments: ["usage", "--json"])
            .run(timeout: 20, discardStandardError: true, terminateOnCancel: true, killAfterTimeout: true)
        guard result.succeeded,
              let start = result.output.firstIndex(of: "{"), let end = result.output.lastIndex(of: "}"), start < end,
              let quota = Self.parseAgyUsage(json: Data(result.output[start...end].utf8), now: now) else {
            return .failure(.failed(tr("无法读取 Gemini 额度", "Could not read Gemini usage")))
        }
        return .success(quota)
    }

    /// Gemini 的套餐名（见 GeminiPlan）。要启动一次 agy 的交互界面，比查额度重，不要每次刷新都调用。
    public func geminiPlan() async -> String? {
        guard case .success(let executable) = await trustedAgy() else { return nil }
        return await GeminiPlan.read(executable: executable, home: home)
    }

    /// 检查 agy，通过了就返回检查过的那个路径（目录里的符号链接都已解析），不再经过可能被换掉的链接。
    private func trustedAgy() async -> Result<String, AIQuotaError> {
        let path = home.appendingPathComponent(".gemini/bin/agy").path
        let requirement = agyRequirement
        let (check, resolved) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: Self.checkAgy(at: path, requirement: requirement))
            }
        }
        switch check {
        case .trusted: return resolved.map { .success($0) } ?? .failure(.notInstalled)
        case .notFound: return .failure(.notInstalled)
        case .unsafePermissions:
            return .failure(.failed(tr("agy 的文件权限不符合要求，因此未运行", "The file permissions of agy are not as expected, so it was not run")))
        case .badSignature:
            return .failure(.failed(tr("agy 的签名与预期不符，因此未运行", "The agy signature is not as expected, so it was not run")))
        }
    }

    /// 检查 agy：必须是普通文件（不是符号链接、目录）且可执行，归当前用户所有、组和其他人不能写，
    /// 所在的各层目录别人也动不了（见 checkAgy），并且代码签名满足 requirement。只看文件，不运行它。
    static func isTrustedAgy(at path: String, requirement: String = googleAgyRequirement) -> AgyCheck {
        checkAgy(at: path, requirement: requirement).check
    }

    /// 和 isTrustedAgy 一样，另外返回解析过目录符号链接的路径，运行时要用这个路径。
    /// 检查完到运行前，别的账户不能把文件换掉：从文件到 / 的每一层目录（原路径和解析后的路径两条）
    /// 都只能归自己或 root，组和其他人不能写（带粘滞位的公共目录除外），ACL 也不能允许别人加、删、改名或改权限。
    static func checkAgy(at path: String, requirement: String = googleAgyRequirement)
        -> (check: AgyCheck, resolvedPath: String?) {
        // 只接受以 / 开头的完整路径
        guard path.utf8.first == UInt8(ascii: "/"), path.utf8.last != UInt8(ascii: "/") else { return (.notFound, nil) }
        let name = lastComponent(of: path)
        let directory = parentDirectory(of: path)
        guard !name.isEmpty, name != ".", name != "..", let pointer = realpath(directory, nil) else { return (.notFound, nil) }
        let realDirectory = String(cString: pointer)
        free(pointer)
        let resolved = realDirectory == "/" ? "/" + name : realDirectory + "/" + name

        var info = stat()
        guard lstat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & S_IXUSR != 0 else {
            return (.notFound, resolved)
        }
        let aclBefore = safeACLSnapshot(resolved, forbidding: fileChangePermissions)
        guard info.st_uid == getuid(), info.st_mode & 0o022 == 0,
              volumeHonoursOwnership(resolved),
              aclBefore != nil,
              directoryChainIsSafe(from: directory, allowSymlinks: true),
              directoryChainIsSafe(from: realDirectory, allowSymlinks: false),
              launchPathIsSafe(for: resolved, name: name, realDirectory: realDirectory),
              // 权限位和 ACL 是分开读的：再读一次，确认这期间权限没被改过
              metadataUnchanged(resolved, since: info), aclUnchanged(resolved, since: aclBefore) else {
            return (.unsafePermissions, resolved)
        }
        return (signatureSatisfies(path: resolved, requirement: requirement) ? .trusted : .badSignature, resolved)
    }

    /// 别人有了这些权限就能改写或换掉 agy 文件。
    private static let fileChangePermissions = [ACL_WRITE_DATA, ACL_APPEND_DATA, ACL_DELETE, ACL_WRITE_SECURITY,
                                                ACL_CHANGE_OWNER, ACL_WRITE_ATTRIBUTES, ACL_WRITE_EXTATTRIBUTES]
    /// 别人有了这些权限就能在目录里放入、删掉或改名文件，或者改目录的权限。
    private static let directoryChangePermissions = [ACL_ADD_FILE, ACL_ADD_SUBDIRECTORY, ACL_DELETE_CHILD,
                                                     ACL_DELETE, ACL_WRITE_SECURITY, ACL_CHANGE_OWNER]

    /// Process 启动前会把路径规范化（例如 /private/var/… 变成 /var/…，改走 / 下属于 root 的链接）。
    /// 真正启动的那个路径也要检查：各层安全，并且指向同一个目录。
    private static func launchPathIsSafe(for resolved: String, name: String, realDirectory: String) -> Bool {
        // Process 用 URL(fileURLWithPath:) 拿路径再规范化：照它的做法算出真正启动的那个路径
        let launchPath = (URL(fileURLWithPath: resolved).path as NSString).standardizingPath
        // 按字节比较：String 的 == 会把写法不同但「看起来一样」的 Unicode 当成相等
        guard !launchPath.utf8.elementsEqual(resolved.utf8) else { return true }
        let launchDirectory = parentDirectory(of: launchPath)
        guard launchPath.utf8.first == UInt8(ascii: "/"), lastComponent(of: launchPath).utf8.elementsEqual(name.utf8),
              let pointer = realpath(launchDirectory, nil) else { return false }
        defer { free(pointer) }
        return String(cString: pointer).utf8.elementsEqual(realDirectory.utf8)
            && directoryChainIsSafe(from: launchDirectory, allowSymlinks: true)
    }

    /// 路径的上一层（只按文字截，不解析链接）。"/a" 的上一层是 "/"。
    /// 按 UTF-8 字节里的 "/" 切，不按 Swift 的字符切：Swift 会把 "/" 和紧跟着的组合符号（例如 U+0301）
    /// 算成一个字符，按字符找 "/" 会把那一层目录漏掉、不检查。
    static func parentDirectory(of path: String) -> String {
        var bytes = Array(path.utf8)
        let slash = UInt8(ascii: "/")
        while bytes.count > 1, bytes.last == slash { bytes.removeLast() }
        guard let index = bytes.lastIndex(of: slash) else { return "." }
        return index == 0 ? "/" : String(decoding: bytes[..<index], as: UTF8.self)
    }

    /// 路径的最后一段，同样按字节里的 "/" 切。
    static func lastComponent(of path: String) -> String {
        let bytes = Array(path.utf8)
        guard let index = bytes.lastIndex(of: UInt8(ascii: "/")) else { return path }
        return String(decoding: bytes[(index + 1)...], as: UTF8.self)
    }

    /// 和先前读到的比，类型、权限位、所有者、所属组、文件本身都没变。
    static func metadataUnchanged(_ path: String, since before: stat) -> Bool {
        var after = stat()
        return lstat(path, &after) == 0 && after.st_mode == before.st_mode && after.st_uid == before.st_uid
            && after.st_gid == before.st_gid && after.st_ino == before.st_ino && after.st_dev == before.st_dev
    }

    /// 扩展 ACL 的二进制形式（acl_copy_ext），用来比较前后两次是否一样。没有 ACL 返回空数组，读不出来返回 nil。
    /// 不用文字形式：转成文字要查用户名、组名，目录服务一时连不上时，ACL 没变也会比出不一样。
    static func aclSnapshot(_ path: String) -> [UInt8]? {
        errno = 0
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return errno == ENOENT ? [] : nil }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        return externalForm(of: acl)
    }

    /// 只读一次 ACL：检查用的和最后拿来比较的是同一份。
    /// 有「允许」条目给了其中任何一项权限，或者读不出来，返回 nil；否则返回这份 ACL 的二进制形式。
    private static func safeACLSnapshot(_ path: String, forbidding permissions: [acl_perm_t]) -> [UInt8]? {
        errno = 0
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return errno == ENOENT ? [] : nil }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard !allowsAny(acl, of: permissions) else { return nil }
        return externalForm(of: acl)
    }

    private static func externalForm(of acl: acl_t) -> [UInt8]? {
        let size = acl_size(acl)
        guard size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        let copied = bytes.withUnsafeMutableBytes { acl_copy_ext($0.baseAddress, acl, size) }
        guard copied > 0, copied <= size else { return nil }
        return Array(bytes.prefix(copied))
    }

    /// 检查期间只改了 ACL（权限位没动）也要发现：开始时和结束时的 ACL 必须一样。
    static func aclUnchanged(_ path: String, since before: [UInt8]?) -> Bool {
        guard let before, let after = aclSnapshot(path) else { return false }
        return after == before
    }

    /// 从 directory 一直到 /，每一层都只有自己或 root 能动。
    /// allowSymlinks：原路径里的某一层可以是符号链接（它指向的地方由解析后的那条链检查）。
    private static func directoryChainIsSafe(from directory: String, allowSymlinks: Bool) -> Bool {
        var current = directory
        while true {
            var info = stat()
            guard lstat(current, &info) == 0, info.st_uid == getuid() || info.st_uid == 0 else { return false }
            let aclBefore = safeACLSnapshot(current, forbidding: directoryChangePermissions)
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                // 组或其他人能写的目录，只有带粘滞位时别人才动不了不属于他的文件
                if info.st_mode & 0o022 != 0, info.st_mode & S_ISVTX == 0 { return false }
            case S_IFLNK where allowSymlinks:
                break
            default:
                return false
            }
            if aclBefore == nil { return false }
            if !volumeHonoursOwnership(current) { return false }
            // 权限位和 ACL 是分开读的：再读一次，确认这期间没被改过
            if !metadataUnchanged(current, since: info) || !aclUnchanged(current, since: aclBefore) { return false }
            if current.utf8.elementsEqual("/".utf8) { return true }
            let parent = parentDirectory(of: current)
            guard parent.utf8.count < current.utf8.count else { return false }
            current = parent
        }
    }

    /// 所在的卷是本机磁盘、由 root 或自己挂载，并且认文件的归属。「忽略此宗卷上的所有权」的外接盘、磁盘映像，
    /// 以及网络共享上，看到的归属不能说明别人改不了它，按不安全处理。
    static func volumeHonoursOwnership(_ path: String) -> Bool {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return false }
        let flags = UInt32(truncatingIfNeeded: info.f_flags)
        // 别的账户挂载的卷（磁盘映像等），归属由那个账户说了算，还能随时卸下重挂
        return flags & UInt32(MNT_LOCAL) != 0 && flags & UInt32(MNT_IGNORE_OWNERSHIP) == 0
            && (info.f_owner == 0 || info.f_owner == getuid())
    }

    /// ACL 里有没有「允许」条目给了其中任何一项权限。条目读不出来按有处理。
    /// 「拒绝」条目（例如主目录的 group:everyone deny delete）不影响。
    private static func allowsAny(_ acl: acl_t, of permissions: [acl_perm_t]) -> Bool {
        var entry: acl_entry_t?
        var entryID = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(acl, entryID, &entry) == 0, let current = entry {
            entryID = ACL_NEXT_ENTRY.rawValue
            var tag = ACL_UNDEFINED_TAG
            guard acl_get_tag_type(current, &tag) == 0 else { return true }
            guard tag == ACL_EXTENDED_ALLOW else { continue }
            var permissionSet: acl_permset_t?
            guard acl_get_permset(current, &permissionSet) == 0, let permissionSet else { return true }
            // 1 表示有这项权限，-1 表示读不出来，都按有处理
            if permissions.contains(where: { acl_get_perm_np(permissionSet, $0) != 0 }) { return true }
        }
        return false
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

    /// Claude：运行本机的 Claude Code 命令查 /usage（见 ClaudeUsage）。运行前的检查和 agy 一样。
    public func claude(now: Date = Date()) async -> Result<AIQuota, AIQuotaError> {
        await ClaudeUsage.fetch(home: home, systemPaths: claudeSystemPaths, requirement: claudeRequirement, now: now)
    }

    /// 解析 Codex 会话日志里的一行（含 "rate_limits"）。不是额度记录时返回 nil。
    /// 这一行没写时间时，记录时间按 undated 算（读文件时传文件的修改时间），没给就按 now。
    public static func parseCodexRateLimits(jsonLine: String, now: Date, undated: Date? = nil) -> AIQuota? {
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
                       asOf: isoDate(root["timestamp"]) ?? undated ?? now, plan: limits["plan_type"] as? String)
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

        let cutoff = now.addingTimeInterval(-30 * 24 * 60 * 60)
        var files: [(url: URL, modified: Date)] = []
        var visited = 0
        // 目录是 sessions/年/月/日/rollout-时间-编号.jsonl：名字倒序就是从新到旧，
        // 项数到上限时，跳过的是最旧的那些。
        func walk(_ directory: URL, depth: Int) {
            guard let names = try? manager.contentsOfDirectory(atPath: directory.path) else { return }
            for name in Self.newestFirst(names) where !name.hasPrefix(".") {
                guard visited < codexEntryLimit else { return }
                visited += 1
                let url = directory.appendingPathComponent(name)
                // lstat：不跟随 sessions 里面的符号链接
                var info = stat()
                guard lstat(url.path, &info) == 0 else { continue }
                switch info.st_mode & S_IFMT {
                case S_IFDIR where depth < 6:
                    walk(url, depth: depth + 1)
                case S_IFREG where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl"):
                    let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                                        + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
                    if modified >= cutoff { files.append((url, modified)) }
                default:
                    continue
                }
            }
        }
        walk(codex.appendingPathComponent("sessions", isDirectory: true), depth: 0)
        // 已经按名字从新到旧走过；下面再按修改时间排
        files.sort { $0.modified > $1.modified }

        // 修改时间最新的文件里不一定是最新的额度：Codex 有时会往很早以前的会话文件里追加一行别的内容，
        // 那个文件里的额度还是当时的。所以比较每个文件最后一条额度记录本身的时间，取最新的。
        // 修改时间也可能被往回改（从备份恢复等），所以不按它提前停止，最近的 30 个文件都看。
        var best: AIQuota?
        for file in files.prefix(30) {
            if let quota = Self.readCodexTail(from: file.url, now: now, undated: file.modified),
               best.map({ quota.asOf > $0.asOf }) ?? true {
                best = quota
            }
        }
        return best.map { .success($0) } ?? .failure(.noData)
    }

    /// 文件末尾最后一条可用的额度记录。额度记录写得很勤，通常末尾 256 KB 里就有；没有再看末尾 4 MB。
    private static func readCodexTail(from url: URL, now: Date, undated: Date) -> AIQuota? {
        guard let handle = openRegularFile(url.path) else { return nil }
        defer { try? handle.close() }
        for limit: UInt64 in [256 * 1024, 4 * 1024 * 1024] {
            guard let result = try? readCodexTail(handle, limit: limit, now: now, undated: undated) else { return nil }
            if result.quota != nil || result.wholeFile { return result.quota }
        }
        return nil
    }

    /// 读末尾 limit 字节里最后一条额度记录。wholeFile：这次已经读到了文件开头。
    private static func readCodexTail(_ handle: FileHandle, limit: UInt64, now: Date, undated: Date)
        throws -> (quota: AIQuota?, wholeFile: Bool) {
        let size = try handle.seekToEnd()
        let count = min(size, limit)
        let offset = size - count
        // 多读前面一个字节：它是换行时，窗口里第一行是完整的，不能当残行丢掉
        let readFrom = offset > 0 ? offset - 1 : 0
        try handle.seek(toOffset: readFrom)
        guard let data = try handle.read(upToCount: Int(size - readFrom)) else { return (nil, offset == 0) }

        var start = data.startIndex
        if offset > 0 {
            guard let newline = data.firstIndex(of: 0x0A) else { return (nil, false) }
            start = data.index(after: newline)
        }
        var end = data.endIndex
        while end > start {
            let newline = data[start..<end].lastIndex(of: 0x0A)
            let lineStart = newline.map { data.index(after: $0) } ?? start
            // 时间比现在晚 5 分钟以上的记录（时钟曾经走快时写下的）不可信，跳过，继续往前找
            if let line = String(data: data[lineStart..<end], encoding: .utf8),
               line.contains("\"rate_limits\""),
               let quota = parseCodexRateLimits(jsonLine: line, now: now, undated: undated),
               quota.asOf <= now.addingTimeInterval(300) {
                return (quota, offset == 0)
            }
            end = newline ?? start
        }
        return (nil, offset == 0)
    }

    /// 遍历顺序：全是数字的名字（年、月、日目录）在前，按倒序（从新到旧）；其他名字放在后面，也按倒序。
    /// 这样即使 sessions 里有别的大目录，也不会先把遍历上限用光。
    static func newestFirst(_ names: [String]) -> [String] {
        func dated(_ name: String) -> Bool { !name.isEmpty && name.allSatisfy { $0.isASCII && $0.isNumber } }
        // 数字按大小比：去掉开头的 0 后位数多的大，位数一样再按文字比（"10" 排在 "9" 前面，"9" 排在 "01" 前面）
        func digits(_ name: String) -> Substring {
            let trimmed = name.drop { $0 == "0" }
            return trimmed.isEmpty ? "0" : trimmed
        }
        let byNumber: (String, String) -> Bool = { a, b in
            let x = digits(a), y = digits(b)
            if x.count != y.count { return x.count > y.count }
            if x != y { return x > y }
            return a > b
        }
        return names.filter(dated).sorted(by: byNumber) + names.filter { !dated($0) }.sorted(by: >)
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

    static func quotaWindow(_ kind: QuotaWindowKind, remaining: Double,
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
