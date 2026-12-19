import CommonCrypto
import Darwin
import Foundation
import Security

enum LaunchItems {
    private enum RemovalError: LocalizedError {
        case notUserAgent
        case unusualFile
        case changed
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .notUserAgent: return tr("只能移除当前用户的启动项", "Only the current user’s startup items can be removed")
            case .unusualFile: return tr("此文件不是常规配置文件，请在访达中处理", "This is not a regular property list. Manage it in Finder.")
            case .changed: return tr("启动项文件已更改，请重新读取", "The startup item file has changed. Reload and try again.")
            case .failed(let reason): return tr("无法移除启动项：", "Could not remove startup item: ") + reason
            }
        }
    }

    private static let defaultFlags: SecCSFlags = []
    private static let appleRequirement: SecRequirement? = {
        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString("anchor apple" as CFString, defaultFlags, &requirement)
        return status == errSecSuccess ? requirement : nil
    }()

    static func scan(home: URL, includeGlobal: Bool) -> [LaunchItem] {
        var locations: [(URL, LaunchItemScope)] = [
            (home.appendingPathComponent("Library/LaunchAgents", isDirectory: true), .userAgent),
        ]
        if includeGlobal {
            locations.append((URL(fileURLWithPath: "/Library/LaunchAgents", isDirectory: true), .globalAgent))
            locations.append((URL(fileURLWithPath: "/Library/LaunchDaemons", isDirectory: true), .globalDaemon))
        }

        return locations.flatMap { directory, scope -> [LaunchItem] in
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            return files.filter { $0.pathExtension.lowercased() == "plist" }.compactMap {
                load(plist: $0, scope: scope)
            }
        }.sorted { first, second in
            if first.risks.isEmpty != second.risks.isEmpty { return !first.risks.isEmpty }
            if first.label != second.label { return first.label < second.label }
            return first.plistURL.path < second.plistURL.path
        }
    }

    static func removeUserAgent(_ item: LaunchItem) async throws {
        guard item.scope == .userAgent else { throw RemovalError.notUserAgent }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let library = home.appendingPathComponent("Library", isDirectory: true)
        let agentsURL = library.appendingPathComponent("LaunchAgents", isDirectory: true)
        // 配置文件必须是 ~/Library/LaunchAgents 里的直接子项；Library 和 LaunchAgents 都不能是符号链接。
        guard !isSymlink(library), !isSymlink(agentsURL),
              canonicalPath(item.plistURL.deletingLastPathComponent()) == canonicalPath(agentsURL)
        else { throw RemovalError.notUserAgent }
        guard item.plistURL.pathExtension.lowercased() == "plist", isRegularFile(item.plistURL)
        else { throw RemovalError.unusualFile }
        // 列表读出之后，同一路径可能被更新器写成了别的启动项：按列表时的同一规则再读一次，对不上就停；
        // Label 一样但内容变了（例如换了程序）也停：和扫描时读到的内容逐字节一样才继续
        guard labelStillMatches(item), contentStillMatches(item) else { throw RemovalError.changed }
        // 没有 Label 的 plist launchd 加载不了，不会有对应的服务，直接移到废纸篓
        let hasLabel = plistLabel(at: item.plistURL) != nil
        if hasLabel, !isValidLabel(item.label) { throw RemovalError.unusualFile }
        let before = identity(of: item.plistURL)
        guard before != nil else { throw RemovalError.changed }
        if hasLabel {
            // 只有正在运行的服务确实是从这个文件加载的才停止它；
            // 同一个 Label 也可能来自 /Library/LaunchAgents，那就不去动它。
            let service = "gui/\(getuid())/\(item.label)"
            let printed = await SystemCommand(executable: "/bin/launchctl", arguments: ["print", service]).run(timeout: 10)
            // 等命令期间目录或文件可能被换掉：再核对一次，任何变化都停下
            guard !isSymlink(library), !isSymlink(agentsURL),
                  canonicalPath(item.plistURL.deletingLastPathComponent()) == canonicalPath(agentsURL),
                  identity(of: item.plistURL) == before
            else { throw RemovalError.changed }
            if printed.succeeded, let loaded = loadedPlistPath(fromLaunchctlPrint: printed.output),
               canonicalPath(URL(fileURLWithPath: loaded)) == canonicalPath(item.plistURL) {
                _ = await SystemCommand(executable: "/bin/launchctl", arguments: ["bootout", service]).run(timeout: 10)
            }
        }
        guard !isSymlink(library), !isSymlink(agentsURL),
              canonicalPath(item.plistURL.deletingLastPathComponent()) == canonicalPath(agentsURL),
              identity(of: item.plistURL) == before, contentStillMatches(item)
        else { throw RemovalError.changed }
        // Cleaner 可能要等别的清理做完才轮到这里：紧挨着删之前再核对一次文件身份和内容
        let result = await Cleaner.remove([item.plistURL], mode: .moveToTrash, stillValid: { url in
            identity(of: url) == before && contentStillMatches(item)
        })
        if let failure = result.failures.first {
            throw RemovalError.failed(failure.reason)
        }
    }

    /// launchd 的 Label：不能为空，不能含斜杠和控制字符（免得拼出别的服务目标）。
    /// 其他字符（@、+、空格等，例如 homebrew.mxcl.postgresql@14）都允许：参数按数组传给 launchctl，不经过 shell。
    static func isValidLabel(_ label: String) -> Bool {
        !label.isEmpty && label.count <= 512
            && !label.unicodeScalars.contains { $0 == "/" || CharacterSet.controlCharacters.contains($0) }
    }

    /// 列表里显示的 Label：plist 里的 Label，没有就用文件名。列表和移除共用这一条规则。
    static func listedLabel(of plist: URL, settings: [String: Any]) -> String {
        settings["Label"] as? String ?? plist.lastPathComponent
    }

    /// 文件现在读出来的 Label（按列表规则）还和列表里那一项一样吗。文件读不了也算不一样。
    static func labelStillMatches(_ item: LaunchItem) -> Bool {
        guard let data = readRegularFile(item.plistURL),
              let settings = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        else { return false }
        return listedLabel(of: item.plistURL, settings: settings) == item.label
    }

    /// 文件现在的内容还和扫描时读到的一样吗（SHA-256）。扫描时没有记下（nil）、文件读不了都算不一样。
    static func contentStillMatches(_ item: LaunchItem) -> Bool {
        guard let expected = item.contentDigest, let data = readRegularFile(item.plistURL) else { return false }
        return digest(of: data) == expected
    }

    /// 启动项配置文件最大读多少（正常的 plist 只有几 KB）。
    static let readLimit = 1 << 20

    /// 读一个启动项配置文件：带 O_NONBLOCK 打开（核对类型之前被换成 FIFO 的不会卡在 open 上），
    /// 打开后用 fstat 核对是普通文件、不超过 limit，再从同一个描述符读（核对和读的是同一个文件）。否则 nil。
    /// 移除时的核对不跟随符号链接；扫描列表时跟随（launchd 也会加载链接过来的 plist，和以前一样要列出来）。
    static func readRegularFile(_ url: URL, limit: Int = readLimit, followSymlinks: Bool = false) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followSymlinks ? 0 : O_NOFOLLOW))
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0, st.st_size <= off_t(limit) else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count <= limit {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }
            data.append(contentsOf: buffer[0..<n])
        }
        // 读的时候文件又被写大了：超过上限的不要
        return data.count <= limit ? data : nil
    }

    /// 内容的 SHA-256（十六进制小写）。
    static func digest(of data: Data) -> String {
        var out = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG($0.count), &out) }
        return out.map { String(format: "%02x", $0) }.joined()
    }

    /// 读 plist 里的 Label；没有或读不到为 nil。
    static func plistLabel(at url: URL) -> String? {
        guard let data = readRegularFile(url),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return dict["Label"] as? String
    }

    private static func identity(of url: URL) -> [UInt64]? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return [UInt64(bitPattern: Int64(st.st_dev)), UInt64(st.st_ino), UInt64(st.st_mode)]
    }

    private static func isSymlink(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// 从 `launchctl print` 的输出里取出服务的配置文件路径（形如「\tpath = /Users/…/x.plist」的第一行）。
    static func loadedPlistPath(fromLaunchctlPrint output: String) -> String? {
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("path = ") {
                let path = String(trimmed.dropFirst("path = ".count))
                return path.isEmpty ? nil : path
            }
        }
        return nil
    }

    private static func load(plist: URL, scope: LaunchItemScope) -> LaunchItem? {
        guard let data = readRegularFile(plist, followSymlinks: true),
              let settings = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        else { return nil }

        let label = listedLabel(of: plist, settings: settings)
        let configuredProgram = settings["Program"] as? String
        let arguments = settings["ProgramArguments"] as? [String]
        let programPath = configuredProgram.flatMap { $0.isEmpty ? nil : $0 } ?? arguments?.first
        let program = programPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        let exists = program.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let signature = exists ? program.map(checkSignature) ?? .unknown : .unknown
        let keepAlive = settings["KeepAlive"] as? Bool ?? (settings["KeepAlive"] is [String: Any])
        var risks: [LaunchItemRisk] = []
        if !exists { risks.append(.missingExecutable) }
        if signature == .unsigned || signature == .adHoc { risks.append(.unsigned) }
        if let program, let reason = suspiciousLocation(program) {
            risks.append(.suspiciousLocation(reason))
        }

        return LaunchItem(label: label, plistURL: plist, scope: scope, programPath: programPath,
                          programExists: exists, runAtLoad: settings["RunAtLoad"] as? Bool ?? false,
                          keepAlive: keepAlive, signature: signature, risks: risks, contentDigest: digest(of: data))
    }

    static func checkSignature(_ url: URL) -> CodeSignature {
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        var code: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(canonical as CFURL, defaultFlags, &code)
        if createStatus == errSecCSUnsigned { return .unsigned }
        guard createStatus == errSecSuccess, let code else { return .unknown }

        let validationFlags = SecCSFlags(rawValue: kSecCSDoNotValidateResources)
        let validity = SecStaticCodeCheckValidity(code, validationFlags, appleRequirement)
        if validity == errSecCSUnsigned { return .unsigned }
        if validity == errSecSuccess, appleRequirement != nil { return .apple }
        guard validity == errSecSuccess || validity == errSecCSReqFailed else { return .unknown }

        var signingInfo: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &signingInfo)
        if infoStatus == errSecCSUnsigned { return .unsigned }
        guard infoStatus == errSecSuccess, let info = signingInfo as? [String: Any] else { return .unknown }
        // 先看是不是临时签名：临时签名里也能填别人的 Team ID，不能拿来当开发者签名。
        if CodeSigning.isAdHoc(info) { return .adHoc }
        if let team = CodeSigning.genuineTeam(of: code, info: info) { return .developerID(team: team) }
        return .unknown
    }

    private static func suspiciousLocation(_ url: URL) -> String? {
        let temp = ["tmp"]
        let privateTemp = ["private", "tmp"]
        let privateVarTemp = ["private", "var", "tmp"]
        let shared = ["Users", "Shared"]
        for candidate in [url.standardizedFileURL, url.resolvingSymlinksInPath().standardizedFileURL] {
            let components = Array(candidate.pathComponents.dropFirst())
            for location in [temp, privateTemp, privateVarTemp, shared] where components.starts(with: location) {
                return tr("程序位于 /", "Program is in /") + location.joined(separator: "/")
            }
            if components.dropLast().contains(where: { $0.hasPrefix(".") }) {
                return tr("程序位于隐藏目录", "Program is in a hidden folder")
            }
        }
        return nil
    }
}
