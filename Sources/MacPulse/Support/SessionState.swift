import Foundation
import PulseCore

/// 界面进程闲着退出前存下、下次启动时读回的界面状态：看起来和一直开着一样。
///
/// 存什么：选中的页面、智能扫描完成时间、安全检查结果、系统垃圾 / 大文件 / 空间透镜 / 应用卸载 / 启动项的扫描结果
/// （连同扫描时记下的文件身份）、维护任务的输出、测速出错提示、AI 额度的查询节流时间、几处展开 / 排序状态。
/// 测速记录和 AI 额度本身原来就存在偏好设置里，不重复存。
///
/// 怎么存：JSON → zlib 压缩，前面加 HMAC-SHA256（密钥只在 agent 的内存里，经管道交给界面），
/// 写在 ~/Library/Caches/<bundle id>/session.state（目录 0700、文件 0600，先写临时文件再改名）。
/// 读回时签名不对、太大、格式不对的一律不用，也不删（可能是另一份 MacPulse 的）；签名对的读回后马上删掉，
/// 下次退出时再写新的（新的扫描结果就取代了旧的）。
/// 用户选了退出时 agent 删掉它，下次打开是全新的一次（和以前退出应用一样）。
///
/// 删除安全：读回来的扫描结果连同扫描时的文件身份（卷、inode、类型、大小、修改时间）一起恢复，
/// 删除、卸载前照旧逐项核对；身份对不上、没有记录的一律按「扫描后已更改」拒绝，和一直开着时完全一样。
enum SessionStore {
    /// 压缩后最多 4 MB；超过就不存，界面留着不退出（见 AgentBridge.unsavedReason）。
    static let maxStoredBytes = 4 * 1024 * 1024
    /// 解压后最多 32 MB。
    static let maxDecodedBytes = 32 * 1024 * 1024
    static let fileName = "session.state"
    static let magic = Data("MPU1".utf8)

    static var directory: URL { AgentLink.cacheDirectory }

    /// 编码、压缩、签名。太大时返回 nil。
    static func encode(_ snapshot: SessionSnapshot, key: Data) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let json = try? encoder.encode(snapshot), json.count <= maxDecodedBytes,
              let packed = try? (json as NSData).compressed(using: .zlib) as Data,
              packed.count <= maxStoredBytes else { return nil }
        var out = magic
        out.append(MessageAuth.hmac(key: key, packed))
        out.append(packed)
        return out
    }

    static func decode(_ data: Data, key: Data) -> SessionSnapshot? {
        guard data.count > 36, data.count <= maxStoredBytes + 36, data.prefix(4) == magic else { return nil }
        let mac = Data(data[data.startIndex + 4 ..< data.startIndex + 36])
        let packed = Data(data.dropFirst(36))
        guard MessageAuth.hmac(key: key, packed) == mac,
              let json = try? (packed as NSData).decompressed(using: .zlib) as Data, json.count <= maxDecodedBytes
        else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let s = try? decoder.decode(SessionSnapshot.self, from: json), s.version == SessionSnapshot.currentVersion else { return nil }
        return s
    }

    /// 存下来。返回是否成功（失败时界面不退出）。
    @discardableResult
    static func save(_ snapshot: SessionSnapshot, key: Data) -> Bool {
        guard let data = encode(snapshot, key: key) else { return false }
        return writeAtomically(data, name: fileName, prefix: ".session-")
    }

    /// 读回。签名核对通过才删掉文件；没有、读不出、签名不对都返回 nil，文件原样不动
    /// （签名不对的可能是另一个 agent 的界面存的，不能替它删）。
    /// stamp：agent 交来的、上一次完成交接的戳（见 AgentLink.Stamp）。文件里的戳和它不一样（交接没完成、
    /// 闲着退出被取消后没删掉的旧文件）就不用，签名对的照样删掉；没有戳时什么都不用。
    static func load(key: Data, stamp: AgentLink.Stamp?, directory dir: URL = directory) -> SessionSnapshot? {
        var snapshot: SessionSnapshot?
        _ = takeOwnedFile(named: fileName, in: dir, limit: maxStoredBytes + 36) { data in
            guard let s = decode(data, key: key) else { return false }
            if let stamp, s.stampPID == stamp.pid, s.stampGeneration == stamp.generation { snapshot = s }
            return true
        }
        return snapshot
    }

    /// 删掉交接用的两个文件（闲着退出被取消、只存下了一半时）。
    static func removeHandoffFiles(directory dir: URL = directory) {
        let dirFD = openDirectory(dir)
        guard dirFD >= 0 else { return }
        unlinkat(dirFD, fileName, 0)
        unlinkat(dirFD, "history.bin", 0)
        close(dirFD)
    }

    /// 打开缓存目录（不存在就建）：不跟随符号链接，确认是自己的目录后每次都设回 0700（以前建好后被改过权限也改回来）。
    /// 返回目录描述符，调用方负责关；失败返回 -1。
    static func openDirectory(_ dir: URL) -> Int32 {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return -1 }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid(), fchmod(fd, 0o700) == 0 else {
            close(fd)
            return -1
        }
        return fd
    }

    /// 先写同目录下的临时文件（0600）再改名，都相对于上面核对过的目录描述符。目录或文件是符号链接时不写。
    @discardableResult
    static func writeAtomically(_ data: Data, name: String, prefix: String, directory dir: URL = directory) -> Bool {
        let dirFD = openDirectory(dir)
        guard dirFD >= 0 else { return false }
        defer { close(dirFD) }
        let tmp = prefix + UUID().uuidString
        let fd = openat(dirFD, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let ok = data.withUnsafeBytes { buf -> Bool in
            var off = 0
            while off < buf.count {
                let n = write(fd, buf.baseAddress! + off, buf.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
        close(fd)
        guard ok, renameat(dirFD, tmp, dirFD, name) == 0 else {
            unlinkat(dirFD, tmp, 0)
            return false
        }
        return true
    }

    /// 读缓存目录里自己的一个普通文件，accept 认可了才删掉它并返回内容；否则原样不动，返回 nil。
    /// 目录和文件都相对于核对过的目录描述符（见 openDirectory）打开、删除，目录本身被换成符号链接时不读也不删；
    /// 文件不跟随符号链接，带 O_NONBLOCK 打开（被换成 FIFO 的不会卡在 open 上，打开后核对类型），超过 limit 不读。
    static func takeOwnedFile(named name: String, in dir: URL, limit: Int, accept: (Data) -> Bool) -> Data? {
        let dirFD = openDirectory(dir)
        guard dirFD >= 0 else { return nil }
        defer { close(dirFD) }
        guard let data = readOwnedFile(named: name, directoryFD: dirFD, limit: limit), accept(data) else { return nil }
        unlinkat(dirFD, name, 0)
        return data
    }

    /// 只读自己的普通文件（不跟随符号链接、不卡在 FIFO 上），超过 limit 不读。
    static func readOwnedFile(named name: String, directoryFD: Int32, limit: Int) -> Data? {
        let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid(), st.st_size <= limit else { return nil }
        let data = AgentLink.readAll(fd: fd, timeoutMs: 2000, limit: limit + 1)
        return data.count == Int(st.st_size) ? data : nil
    }
}

// MARK: - 存下来的内容

/// 文件路径：只存路径和是不是目录，读回时不碰文件系统（URL(fileURLWithPath:) 不带 isDirectory 会去查一次）。
struct SavedURL: Codable, Hashable {
    var p: String
    var d: Bool
    init(_ url: URL) { p = url.path; d = url.hasDirectoryPath }
    var url: URL { URL(fileURLWithPath: p, isDirectory: d) }
}

struct SessionSnapshot: Codable {
    static let currentVersion = 2
    var version = SessionSnapshot.currentVersion
    /// 哪一次存的（见 AgentLink.Stamp）：和 history.bin 一样，agent 收下那次交接后把戳交给下一个界面核对。
    var stampPID: Int32 = 0
    var stampGeneration: UInt64 = 0
    var savedAt: Date
    var selection: String?
    var panelPage: String
    var processSort: String
    var smartScanFinished: Date?
    var security: Security?
    var junk: Junk?
    var large: Large?
    var space: Space?
    var apps: Apps?
    var launch: Launch?
    var maintenance: [Maintenance]
    var junkExpanded: [String]
    var maintenanceExpanded: [String]
    var speedError: String?
    var speedOnlyWiFi: Bool
    /// AI 额度：每个来源上次查到的时间（一分钟内不重复查）、已经补查过的重置时间。
    var aiAnswered: [String: Date]
    var aiRefreshedForReset: [String: Date]

    struct Identity: Codable, Hashable {
        var path: String
        var device: UInt64
        var inode: UInt64
        var type: UInt16
        var size: Int64?
        var mtimeS: Int?
        var mtimeNS: Int?

        init(path: String, _ id: FileIdentity) {
            self.path = path; device = id.device; inode = id.inode; type = id.type
            size = id.size; mtimeS = id.modifiedSeconds; mtimeNS = id.modifiedNanoseconds
        }
        var identity: FileIdentity {
            FileIdentity(device: device, inode: inode, type: type, size: size, modifiedSeconds: mtimeS, modifiedNanoseconds: mtimeNS)
        }
        static func list(_ map: [String: FileIdentity]) -> [Identity] { map.map { Identity(path: $0.key, $0.value) } }
        static func map(_ list: [Identity]) -> [String: FileIdentity] {
            Dictionary(list.map { ($0.path, $0.identity) }, uniquingKeysWith: { a, _ in a })
        }
    }

    struct Failure: Codable, Hashable {
        var url: SavedURL
        var reason: String
    }

    struct Removal: Codable {
        var removed: [SavedURL]
        var freed: UInt64
        var failures: [Failure]
        init(_ r: RemovalResult) {
            removed = r.removed.map(SavedURL.init); freed = r.freedBytes
            failures = r.failures.map { Failure(url: SavedURL($0.url), reason: $0.reason) }
        }
        var result: RemovalResult {
            RemovalResult(removed: removed.map(\.url), freedBytes: freed, failures: failures.map { RemovalFailure(url: $0.url.url, reason: $0.reason) })
        }
    }

    struct Security: Codable {
        var sip: Bool?
        var gatekeeper: Bool?
        var fileVault: Bool?
        var firewall: Bool?
        var fullDiskAccess: Bool
        init(_ s: SecurityStatus) {
            sip = s.sipEnabled; gatekeeper = s.gatekeeperEnabled; fileVault = s.fileVaultOn
            firewall = s.firewallEnabled; fullDiskAccess = s.fullDiskAccess
        }
        var status: SecurityStatus {
            SecurityStatus(sipEnabled: sip, gatekeeperEnabled: gatekeeper, fileVaultOn: fileVault,
                           firewallEnabled: firewall, fullDiskAccess: fullDiskAccess)
        }
    }

    struct JunkEntry: Codable {
        var url: SavedURL
        var category: String
        var name: String
        var size: UInt64
        var dir: Bool
        var modified: Date?
        var byDefault: Bool
        init(_ i: JunkItem) {
            url = SavedURL(i.url); category = i.category.rawValue; name = i.name; size = i.size
            dir = i.isDirectory; modified = i.modified; byDefault = i.selectedByDefault
        }
        var item: JunkItem? {
            guard let c = JunkCategory(rawValue: category) else { return nil }
            return JunkItem(url: url.url, category: c, name: name, size: size, isDirectory: dir, modified: modified, selectedByDefault: byDefault)
        }
    }

    struct Issue: Codable {
        var path: String
        var reason: String
    }

    struct Junk: Codable {
        var items: [JunkEntry]
        var issues: [Issue]
        var selected: [String]
        var identities: [Identity]
        var lastRemoval: Removal?
        var movedToTrash: Bool
    }

    struct LargeEntry: Codable {
        var url: SavedURL
        var size: UInt64
        var modified: Date?
        var opened: Date?
        var kind: String
        init(_ f: LargeFile) { url = SavedURL(f.url); size = f.size; modified = f.modified; opened = f.lastOpened; kind = f.kind.rawValue }
        var file: LargeFile { LargeFile(url: url.url, size: size, modified: modified, lastOpened: opened, kind: FileKind(rawValue: kind) ?? .other) }
    }

    struct Large: Codable {
        var files: [LargeEntry]
        var selection: [String]
        var kind: String?
        var onlyOld: Bool
        var sortBySize: Bool
        var ascending: Bool
        var threshold: Int?
        var identities: [Identity]
        var lastRemoval: Removal?
    }

    struct Node: Codable {
        var url: SavedURL
        var name: String
        var size: UInt64
        var dir: Bool
        var package: Bool
        var children: [Node]
        init(_ n: FolderNode) {
            url = SavedURL(n.url); name = n.name; size = n.size; dir = n.isDirectory; package = n.isPackage
            children = n.children.map(Node.init)
        }
        var node: FolderNode {
            FolderNode(url: url.url, name: name, size: size, isDirectory: dir, isPackage: package, children: children.map(\.node))
        }
    }

    struct Space: Codable {
        var trail: [SavedURL]
        var node: Node?
        var identities: [Identity]
        var lastRemoval: Removal?
    }

    struct AppEntry: Codable {
        var url: SavedURL
        var name: String
        var bundleID: String?
        var version: String?
        var size: UInt64
        var lastUsed: Date?
        var appStore: Bool
        init(_ a: InstalledApp) {
            url = SavedURL(a.url); name = a.name; bundleID = a.bundleIdentifier; version = a.version
            size = a.size; lastUsed = a.lastUsed; appStore = a.isAppStore
        }
        var app: InstalledApp {
            InstalledApp(url: url.url, name: name, bundleIdentifier: bundleID, version: version, size: size, lastUsed: lastUsed, isAppStore: appStore)
        }
    }

    struct LeftoverEntry: Codable {
        var url: SavedURL
        var kind: String
        var size: UInt64
        var byName: Bool
        init(_ l: AppLeftover) { url = SavedURL(l.url); kind = l.kind; size = l.size; byName = l.matchedByName }
        var leftover: AppLeftover { AppLeftover(url: url.url, kind: kind, size: size, matchedByName: byName) }
    }

    struct Apps: Codable {
        var apps: [AppEntry]
        var identities: [Identity]
        var loaded: Bool
        var search: String
        var sort: String
        var selectedID: String?
        var leftovers: [LeftoverEntry]
        var leftoverSelection: [String]
        var sharedWarning: Bool
        /// 残留在扫描时的文件身份：恢复后重新找残留时，只给身份没变的项目带上之前的勾选。
        var leftoverIdentities: [Identity] = []
        var lastRemoval: Removal?
        var lastRemovedAppName: String?
        var quitFailedAppName: String?
    }

    struct LaunchEntry: Codable {
        var label: String
        var plist: SavedURL
        var scope: String
        var program: String?
        var programExists: Bool
        var runAtLoad: Bool
        var keepAlive: Bool
        var signature: String
        var team: String?
        var risks: [String]
        var riskDetail: [String]
        /// 扫描时 plist 内容的 SHA-256：恢复后移除前照样核对（没有的一律不删）。
        var digest: String?

        init(_ i: LaunchItem) {
            label = i.label; plist = SavedURL(i.plistURL); scope = i.scope.rawValue; program = i.programPath
            digest = i.contentDigest
            programExists = i.programExists; runAtLoad = i.runAtLoad; keepAlive = i.keepAlive
            switch i.signature {
            case .apple: signature = "apple"; team = nil
            case .developerID(let t): signature = "developerID"; team = t
            case .adHoc: signature = "adHoc"; team = nil
            case .unsigned: signature = "unsigned"; team = nil
            case .unknown: signature = "unknown"; team = nil
            }
            risks = []; riskDetail = []
            for r in i.risks {
                switch r {
                case .missingExecutable: risks.append("missing"); riskDetail.append("")
                case .unsigned: risks.append("unsigned"); riskDetail.append("")
                case .suspiciousLocation(let s): risks.append("location"); riskDetail.append(s)
                }
            }
        }

        var item: LaunchItem? {
            guard let scope = LaunchItemScope(rawValue: scope), risks.count == riskDetail.count else { return nil }
            let sig: CodeSignature
            switch signature {
            case "apple": sig = .apple
            case "developerID": sig = .developerID(team: team ?? "")
            case "adHoc": sig = .adHoc
            case "unsigned": sig = .unsigned
            default: sig = .unknown
            }
            var list: [LaunchItemRisk] = []
            for (r, d) in zip(risks, riskDetail) {
                switch r {
                case "missing": list.append(.missingExecutable)
                case "unsigned": list.append(.unsigned)
                case "location": list.append(.suspiciousLocation(d))
                default: return nil
                }
            }
            return LaunchItem(label: label, plistURL: plist.url, scope: scope, programPath: program, programExists: programExists,
                              runAtLoad: runAtLoad, keepAlive: keepAlive, signature: sig, risks: list, contentDigest: digest)
        }
    }

    struct Launch: Codable {
        var items: [LaunchEntry]
        var errorMessage: String?
    }

    struct Maintenance: Codable {
        var task: String
        var succeeded: Bool
        var cancelled: Bool
        var output: String
        var date: Date
    }
}
