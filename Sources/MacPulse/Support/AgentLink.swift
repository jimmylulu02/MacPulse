import AppKit
import CommonCrypto
import CrashMarker
import Darwin
import Observation
import SwiftUI

/// 界面进程和菜单栏常驻进程（agent，Agent/MacPulseAgent.m）之间的连接。
///
/// 应用包里有两个程序：agent 是 CFBundleExecutable，一直开着，只画菜单栏图标、记最近的读数；这个 SwiftUI 界面进程
/// （Contents/MacOS/MacPulseUI）只在点图标、打开主窗口、选「设置…」时由 agent 拉起来，
/// 没有窗口和面板（或应用被隐藏）、没有长任务时保存状态，过一会儿自己退出。
/// 直接运行（swift run、测试）时没有 agent：一切照旧，菜单栏图标由 SwiftUI 的 MenuBarExtra 画。
enum AgentLink {
    /// 启动参数（agent 传进来的）。
    struct Launch: Sendable {
        var agentPID: pid_t?
        var main = false
        var activate = false
        var settings = false
        var panelFrame: NSRect?
        var t0: Double?
        var risky: Int?
        /// agent 的小菜单里选的命令（见 MenuCommand），界面起来后照做。
        var run: String?

        var isSplit: Bool { agentPID != nil }

        static func parse(_ args: [String]) -> Launch {
            var l = Launch()
            var i = 1
            func next() -> String? { i += 1; return i < args.count ? args[i] : nil }
            while i < args.count {
                switch args[i] {
                case "--agent-pid": l.agentPID = next().flatMap { Int32($0) }.flatMap { $0 > 1 ? $0 : nil }
                case "--main": l.main = true
                case "--activate": l.activate = true
                case "--settings": l.settings = true
                case "--panel": l.panelFrame = next().map { NSRectFromString($0) }.flatMap { $0.isEmpty ? nil : $0 }
                case "--t0": l.t0 = next().flatMap { Double($0) }
                case "--risky": l.risky = next().flatMap { Int($0) }.flatMap { $0 >= 0 ? $0 : nil }
                case "--run": l.run = next().flatMap { MenuCommand(name: $0) != nil ? $0 : nil }
                default: break
                }
                i += 1
            }
            return l
        }
    }

    /// 启动参数，核对过：说自己是 agent 拉起来的（--agent-pid），父进程就得真是那个进程号，而且它的程序文件
    /// 就是本应用包里的 agent。对不上（别的程序冒充 agent 拉起界面、往管道里塞自己的密钥）就当作直接运行：
    /// 单进程模式，不读管道、不读 session.state 和 history.bin。
    static let launch: Launch = {
        let parsed = Launch.parse(CommandLine.arguments)
        guard let claimed = parsed.agentPID else { return parsed }
        let parent = getppid()
        guard parentIsAgent(claimed: claimed, parent: parent, parentPath: executablePath(of: parent), agentExecutable: agentExecutable) else {
            FileHandle.standardError.write(Data("MacPulse: --agent-pid is not this app's agent; running as a single process\n".utf8))
            return Launch()
        }
        return parsed
    }()
    static var isSplit: Bool { launch.isSplit }

    /// 父进程是不是本应用包的 agent：进程号对得上，程序文件（解析过符号链接）就是包里的 Contents/MacOS/MacPulse。
    static func parentIsAgent(claimed: pid_t, parent: pid_t, parentPath: String?, agentExecutable: String?) -> Bool {
        guard claimed > 1, claimed == parent, let parentPath, let agentExecutable else { return false }
        return parentPath == agentExecutable
    }

    /// 通知名前缀，和 agent 一致：「<bundle id>.split.」。
    static let prefix = (Bundle.main.bundleIdentifier ?? "com.macpulse.app") + ".split."

    /// 窗口、面板都关了以后，再等多少秒退出（期间再点图标不用重新启动）。
    static let linger: TimeInterval = {
        if let raw = ProcessInfo.processInfo.environment["MACPULSE_UI_LINGER"], let v = Double(raw), v.isFinite, v >= 0 {
            return min(v, 3600)
        }
        return 10
    }()

    /// 应用包里 agent 的程序文件（解析过符号链接）：只听这个程序发来的消息。
    static let agentExecutable: String? = realPath(Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/MacPulse").path)

    /// 缓存目录：~/Library/Caches/<bundle id>（测试用的副本各有各的）。
    static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
        return base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.macpulse.app", isDirectory: true)
    }

    /// 界面闲着退出（或换语言重新打开）时存下的 session.state、history.bin 是哪一次存的：存的界面进程号 + 这个进程里第几次存。
    /// 两个文件带同一个戳，界面在 exiting / relaunch 消息里把它报给 agent（文件都写好了才发，等于「交接完成」）。
    /// agent 只收戳对得上的 history.bin，并把戳交给下一个界面：界面只读戳对得上的 session.state。
    /// 闲着退出被取消后留下的、交接没完成的（界面在发消息前就没了）旧文件都不会被当成新的读回来。
    struct Stamp: Equatable, Sendable {
        var pid: Int32
        var generation: UInt64
    }

    /// agent 经管道交过来的：存储密钥（签 session.state、history.bin、agent 的退出标记，agent 的整个生命周期不变）、
    /// 这次界面会话的消息密钥（每次拉起界面都是新的）、上一次完成交接的戳（没有时为 nil）和它记下的历史读数。只在启动时读一次。
    struct Handoff: Sendable {
        var key: Data
        var sessionKey: Data
        var stamp: Stamp?
        var history: [HistoryCodec.Point]
    }
    nonisolated(unsafe) private(set) static var handoff: Handoff?

    /// 在 main() 里、任何别的东西碰标准输入之前调用：读 agent 写进管道的「MPS3 + 存储密钥 + 消息密钥 + 戳 + 历史读数」。
    static func readHandoff() {
        guard isSplit else { return }
        let data = readAll(fd: STDIN_FILENO, timeoutMs: 1500, limit: 64 * 1024)
        handoff = parseHandoff(data)
        // 标准输入以后不再用
        let null = open("/dev/null", O_RDONLY)
        if null >= 0 { dup2(null, STDIN_FILENO); close(null) }
    }

    /// 「MPS3」+ 存储密钥（32）+ 消息密钥（32）+ 戳（进程号 Int32 + 第几次 UInt64，小端；进程号为 0 表示没有）+ 历史读数。
    static func parseHandoff(_ data: Data) -> Handoff? {
        guard data.count >= 4 + 64 + 12, data.prefix(4) == Data("MPS3".utf8) else { return nil }
        let bytes = [UInt8](data)
        let key = Data(bytes[4 ..< 36])
        let sessionKey = Data(bytes[36 ..< 68])
        let pid = bytes.withUnsafeBytes { Int32(littleEndian: $0.loadUnaligned(fromByteOffset: 68, as: Int32.self)) }
        let generation = bytes.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 72, as: UInt64.self)) }
        let history = HistoryCodec.decodePoints(Data(bytes[80...])) ?? []
        return Handoff(key: key, sessionKey: sessionKey, stamp: pid > 0 ? Stamp(pid: pid, generation: generation) : nil, history: history)
    }

    /// 测试用：按 agent 的格式拼一份。
    static func handoffData(key: Data, sessionKey: Data, stamp: Stamp?, history: [HistoryCodec.Point]) -> Data {
        var data = Data("MPS3".utf8)
        data.append(key)
        data.append(sessionKey)
        withUnsafeBytes(of: (stamp?.pid ?? 0).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: (stamp?.generation ?? 0).littleEndian) { data.append(contentsOf: $0) }
        data.append(HistoryCodec.encodePoints(history))
        return data
    }

    /// 界面把 agent 重新拉起来时经管道交给它的：「MPA2」+ 存储密钥 + 新的消息密钥。
    static func adoptHandoff(key: Data, sessionKey: Data) -> Data {
        var data = Data("MPA2".utf8)
        data.append(key)
        data.append(sessionKey)
        return data
    }

    static func randomKey() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        arc4random_buf(&bytes, bytes.count)
        return Data(bytes)
    }

    // MARK: agent 退出时留下的标记

    /// agent 被用户 ⌘Q（或从程序坞退出）时，退出前在缓存目录里留下的标记：「MPQ1」+ 进程号（4 字节，小端）+
    /// HMAC-SHA256（存储密钥）。格式和 Agent/MacPulseAgent.m 的 writeQuitMarker 一样（有测试核对）。
    static let quitMarkerName = "agent.quit"
    /// agent 崩溃时（崩溃信号的处理函数里）留下的标记：「MPC1」+ 进程号 + HMAC，格式和 Agent/AgentCore.h 的 PrepareCrashMarker 一样。
    /// 被强制退出（kill -9、活动监视器的「强制退出」）、正常退出时都没有这个标记。
    static let crashMarkerName = "agent.crash"

    /// 界面进程崩溃时留下的标记：「MPCU」+ 进程号 + HMAC，由 Sources/CrashMarker（和 agent 同一段 C 代码）写。
    /// agent 看到它才当作界面崩溃（自己留着）；界面没留标记就没了（被强制退出）时，agent 当作用户让 MacPulse 退出。
    static let uiCrashMarkerName = "ui.crash"

    static func quitMarker(pid: pid_t, key: Data) -> Data { marker("MPQ1", pid: pid, key: key) }
    static func crashMarker(pid: pid_t, key: Data) -> Data { marker("MPC1", pid: pid, key: key) }
    static func uiCrashMarker(pid: pid_t, key: Data) -> Data { marker("MPCU", pid: pid, key: key) }

    private static func marker(_ magic: String, pid: pid_t, key: Data) -> Data {
        var data = Data(magic.utf8)
        withUnsafeBytes(of: Int32(pid).littleEndian) { data.append(contentsOf: $0) }
        data.append(MessageAuth.hmac(key: key, data))
        return data
    }

    static func isQuitMarker(_ data: Data, pid: pid_t, key: Data) -> Bool { sameBytes(data, quitMarker(pid: pid, key: key)) }
    static func isCrashMarker(_ data: Data, pid: pid_t, key: Data) -> Bool { sameBytes(data, crashMarker(pid: pid, key: key)) }
    static func isUICrashMarker(_ data: Data, pid: pid_t, key: Data) -> Bool { sameBytes(data, uiCrashMarker(pid: pid, key: key)) }

    /// 界面进程启动时（拆成两个进程、拿到了存储密钥）登记崩溃信号的处理函数：崩溃时留下 ui.crash。
    /// 缓存目录的描述符一直开着到进程结束（崩溃时不用再找目录）。
    static func installUICrashMarker() {
        guard isSplit, let key = handoff?.key, key.count == 32 else { return }
        let dir = SessionStore.openDirectory(cacheDirectory)
        guard dir >= 0 else { return }
        key.withUnsafeBytes { MPUICrashMarkerInstall(dir, $0.bindMemory(to: UInt8.self).baseAddress, Int32(key.count)) }
    }

    private static func sameBytes(_ data: Data, _ want: Data) -> Bool {
        guard data.count == want.count else { return false }
        var d: UInt8 = 0
        for (a, b) in zip(data, want) { d |= a ^ b }
        return d == 0
    }

    /// 刚退出的 agent（pid）是不是用户让它退出的。是的话顺手删掉标记。
    static func agentQuitOnPurpose(pid: pid_t, key: Data, directory: URL = cacheDirectory) -> Bool {
        SessionStore.takeOwnedFile(named: quitMarkerName, in: directory, limit: 64) { isQuitMarker($0, pid: pid, key: key) } != nil
    }

    /// 刚退出的 agent（pid）是不是崩溃了（只有这时才把它拉回来）。是的话顺手删掉标记。
    static func agentCrashed(pid: pid_t, key: Data, directory: URL = cacheDirectory) -> Bool {
        SessionStore.takeOwnedFile(named: crashMarkerName, in: directory, limit: 64) { isCrashMarker($0, pid: pid, key: key) } != nil
    }

    static func readAll(fd: Int32, timeoutMs: Int, limit: Int) -> Data {
        var out = Data()
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        var buffer = [UInt8](repeating: 0, count: 16384)
        while out.count < limit {
            let left = Int32(deadline.timeIntervalSinceNow * 1000)
            guard left > 0 else { break }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, left) > 0 else { break }
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            guard n > 0 else { break }
            out.append(contentsOf: buffer.prefix(n))
        }
        return out
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// 这个进程的程序文件（解析过符号链接）；进程不在了返回 nil。
    static func executablePath(of pid: pid_t) -> String? {
        guard pid > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return realPath(String(cString: buffer))
    }

    /// 现在为这个界面服务的 agent 的进程号（没有 agent 时为 0）。进程列表里不能从 MacPulse 自己结束它
    /// （和界面自己的进程一样），见 AppModel.isSameProcess、MonitorView。
    nonisolated(unsafe) static var currentAgentPID: pid_t = launch.agentPID ?? 0

    /// 最近一次点击图标的时刻（agent 发来的，毫秒），只给计时日志用。
    nonisolated(unsafe) static var clickT0: Double?

    /// 调试用的计时日志（MACPULSE_TIMING=1 时写到标准错误）。
    static func timing(_ what: String) {
        guard ProcessInfo.processInfo.environment["MACPULSE_TIMING"] == "1" else { return }
        let now = Date().timeIntervalSince1970 * 1000
        let since = (clickT0 ?? launch.t0).map { String(format: " +%.0f ms since click", now - $0) } ?? ""
        FileHandle.standardError.write(Data("[MacPulseUI] \(what) at \(String(format: "%.1f", now))\(since)\n".utf8))
    }
}

/// 两个进程之间的消息签名：HMAC-SHA256（名字、发送方进程号、序号、内容），密钥只经过管道传递。
enum MessageAuth {
    static func hmac(key: Data, _ data: Data) -> Data {
        var out = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        key.withUnsafeBytes { k in
            data.withUnsafeBytes { d in
                CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA256), k.baseAddress, key.count, d.baseAddress, data.count, &out)
            }
        }
        return Data(out)
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func mac(key: Data, name: String, pid: Int, seq: UInt64, body: String) -> String {
        hex(hmac(key: key, Data("\(name)\n\(pid)\n\(seq)\n\(body)".utf8)))
    }

    /// 定长比较。
    static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var d: UInt8 = 0
        for i in x.indices { d |= x[i] ^ y[i] }
        return d == 0
    }

    /// 核对一条消息，通过时返回内容。expectedPID：应该是谁发的；expectedPath：那个进程的程序文件应该是哪个；
    /// lastSeq：同一个发送方上一条消息的序号（这条必须更大，录下来再发一遍的不认）。
    static func verify(name: String, info: [AnyHashable: Any]?, key: Data?, expectedPID: pid_t?, expectedPath: String?,
                       lastSeq: UInt64, pathOf: (pid_t) -> String? = AgentLink.executablePath(of:)) -> (body: [String: Any], seq: UInt64)? {
        guard let key, let expectedPID, let expectedPath,
              let pid = (info?["pid"] as? NSNumber)?.int32Value, pid == expectedPID,
              let seq = (info?["seq"] as? NSNumber)?.uint64Value, seq > lastSeq,
              let body = info?["body"] as? String, let mac = info?["mac"] as? String,
              same(mac, self.mac(key: key, name: name, pid: Int(pid), seq: seq, body: body)),
              pathOf(pid) == expectedPath,
              let dict = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any]
        else { return nil }
        return (dict, seq)
    }
}

/// 历史读数在两个进程之间传递时的格式：10 个 double（时间、CPU、用户、系统、内存、下载、上传、读、写、GPU；GPU 没有时是 NaN）。
enum HistoryCodec {
    typealias Point = (date: Double, cpu: Double, user: Double, system: Double, memory: Double,
                       download: Double, upload: Double, diskRead: Double, diskWrite: Double, gpu: Double?)

    /// 和 AppModel.historyLimit、agent 的 HISTORY_LIMIT 一样（有测试核对）。
    static let limit = 150

    /// 「点数（UInt32）+ 每点 10 个 double」。
    static func encodePoints(_ points: [Point]) -> Data {
        var data = Data()
        var n = UInt32(min(points.count, limit))
        withUnsafeBytes(of: &n) { data.append(contentsOf: $0) }
        for p in points.suffix(limit) {
            for var v in [p.date, p.cpu, p.user, p.system, p.memory, p.download, p.upload, p.diskRead, p.diskWrite, p.gpu ?? .nan] {
                withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
            }
        }
        return data
    }

    /// 读回来：数目、长度对得上，除 GPU 外都是有限数才收。
    static func decodePoints(_ data: Data) -> [Point]? {
        guard data.count >= 4 else { return nil }
        let bytes = [UInt8](data)
        let n = Int(bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) })
        guard n <= limit, data.count == 4 + n * 80 else { return nil }
        var out: [Point] = []
        for i in 0..<n {
            let v = (0..<10).map { k in bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4 + i * 80 + k * 8, as: Double.self) } }
            guard v[0..<9].allSatisfy(\.isFinite) else { return nil }
            out.append((v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9].isFinite ? v[9] : nil))
        }
        return out
    }

    /// 界面退出前交还给 agent 的文件：「MPH2」+ 戳（进程号 Int32 + 第几次 UInt64，小端）+ 读数 + HMAC。
    /// 格式和 agent 的 takeHistoryBackFrom:generation: 一样（有测试核对）。
    static func signedFile(_ points: [Point], stamp: AgentLink.Stamp, key: Data) -> Data {
        var data = Data("MPH2".utf8)
        withUnsafeBytes(of: stamp.pid.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: stamp.generation.littleEndian) { data.append(contentsOf: $0) }
        data.append(encodePoints(points))
        data.append(MessageAuth.hmac(key: key, data))
        return data
    }

    static func readSignedFile(_ data: Data, key: Data) -> (stamp: AgentLink.Stamp, points: [Point])? {
        guard data.count >= 16 + 4 + 32, data.prefix(4) == Data("MPH2".utf8) else { return nil }
        let body = Data(data.prefix(data.count - 32))
        guard MessageAuth.hmac(key: key, body) == Data(data.suffix(32)) else { return nil }
        let bytes = [UInt8](body)
        let pid = bytes.withUnsafeBytes { Int32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: Int32.self)) }
        let generation = bytes.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) }
        guard let points = decodePoints(Data(bytes[16...])) else { return nil }
        return (AgentLink.Stamp(pid: pid, generation: generation), points)
    }
}

/// 界面进程这一侧的连接：收 agent 的命令、把菜单栏要显示的数推给 agent、决定什么时候退出、agent 不在了把它拉回来。
@MainActor
final class AgentBridge {
    static let shared = AgentBridge()

    private let center = DistributedNotificationCenter.default()
    private var lastState: [String: AnyHashable] = [:]
    private var idleSince: Date?
    private var lastReason = ""
    private var lifetimeTimer: Timer?
    private var agentWatch: DispatchSourceProcess?
    private var sendSeq: UInt64 = 0
    private var recvSeq: UInt64 = 0
    /// agent 回过 ack 的最大序号（quitAll、relaunch）。
    private var ackedSeq: UInt64 = 0
    /// agent 发来了 quit（它自己正在退出）：退出时不用等它回 ack。
    private var agentAskedToQuit = false
    /// 现在为这个界面服务的 agent（agent 被拉回来后会换）。
    private(set) var agentPID: pid_t? = AgentLink.launch.agentPID {
        didSet { AgentLink.currentAgentPID = agentPID ?? 0 }
    }
    /// 这个界面进程第几次存状态（见 AgentLink.Stamp）。
    private var saveGeneration: UInt64 = 0
    private var agentRelaunches: [Date] = []
    /// 因为闲着而退出（不是用户选了退出）：退出时不叫 agent 一起退。
    private(set) var exitingForIdle = false
    /// 闲着退出的最后 0.15 秒里收到了 agent 的命令（打开面板、窗口等）。
    private(set) var commandDuringIdleExit = false
    /// 要界面做事的命令（收到后不能再闲着退出）。
    nonisolated static let commandNames: Set<String> = ["toggle", "showMain", "showSettings", "activate", "run"]
    private var terminating = false
    /// 上一次存状态失败或状态存不下的时刻：一分钟内不再试，界面先留着。
    private var saveBlockedAt: Date?

    private var model: AppModel { AppModel.shared }
    /// 存储密钥：签 session.state、history.bin，核对 agent 的退出标记。
    private var key: Data? { AgentLink.handoff?.key }
    /// 消息密钥：这次会话的通知都用它签、用它核对。agent 被拉回来时换一把新的。
    private lazy var sessionKey: Data? = AgentLink.handoff?.sessionKey

    /// 界面进程现在是不是程序坞里的那个 MacPulse（有窗口、在前台时是；只开着菜单栏面板时不是，程序坞图标留给 agent）。
    private(set) var ownsDock = true

    func willFinishLaunching() {
        guard AgentLink.isSplit else { return }
        let l = AgentLink.launch
        if !l.main && !l.activate && !l.settings {
            NSApp.setActivationPolicy(.accessory)
            ownsDock = false
        }
    }

    /// 要打开窗口或到前台了：接管程序坞图标和菜单栏菜单（agent 退到后台）。
    func takeDock() {
        guard AgentLink.isSplit, !ownsDock else { return }
        ownsDock = true
        NSApp.setActivationPolicy(.regular)
        post("dock", ["regular": true])
    }

    func start() {
        guard AgentLink.isSplit else { return }
        observe("toggle") { info in
            let frame = (info["frame"] as? String).map { NSRectFromString($0) } ?? .zero
            AgentLink.clickT0 = (info["t0"] as? NSNumber)?.doubleValue
            StatusPanelController.shared.toggle(statusFrame: frame)
        }
        observe("showMain") { _ in WindowOpener.openMain() }
        observe("showSettings") { _ in WindowOpener.showSettings() }
        // agent 的小菜单里选了扫描、切换页面、帮助（界面闲着退出后菜单栏上只剩 agent 的菜单）
        observe("run") { info in
            if let name = info["command"] as? String, let command = MenuCommand(name: name) { AgentBridge.perform(command) }
        }
        observe("activate") { _ in
            AgentBridge.shared.takeDock()
            NSApp.activate()
        }
        // agent 被 ⌘Q、程序坞菜单退出：界面一起退出（等于用户选了退出）。agent 自己已经在退出，不用再等它回 ack
        observe("quit") { _ in
            AgentBridge.shared.agentAskedToQuit = true
            AgentBridge.terminateSoon()
        }
        // 新拉起来的 agent 准备好了：把 ready 和菜单栏要显示的数重新报一遍
        observe("hello") { _ in AgentBridge.shared.announce() }
        // agent 收到了 quitAll / relaunch（界面退出前等它）
        observe("ack") { info in
            let bridge = AgentBridge.shared
            if let seq = (info["seq"] as? NSNumber)?.uint64Value { bridge.ackedSeq = max(bridge.ackedSeq, seq) }
        }
        if ProcessInfo.processInfo.environment["MACPULSE_TEST_HOOKS"] == "1" {
            // 测试用（只在设了 MACPULSE_TEST_HOOKS=1 时才听）
            observeUnsigned("test.settings") { WindowOpener.showSettings() }
            observeUnsigned("test.main") { WindowOpener.openMain() }
            observeUnsigned("test.quit") { AgentBridge.terminateSoon() }
            // 只让界面退出（和在面板里选「退出 MacPulse」一样），agent 不听这个
            observeUnsigned("test.uiQuit") { AgentBridge.terminateSoon() }
            observeUnsigned("test.relaunch") { RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { Relaunch.now() } } }
            observeUnsigned("test.hide") { NSApp.hide(nil) }
            // 模拟主线程卡住 6 秒（比 agent 退出时等界面的 4.5 秒长）
            observeUnsigned("test.hang") { Thread.sleep(forTimeInterval: 6) }
            observeUnsigned("test.escape") {
                // 和按下 Esc 一样交给 NSApp：只有面板是键盘焦点所在的窗口时才收得到
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: NSApp.keyWindow?.windowNumber ?? 0, context: nil, characters: "\u{1b}",
                                             charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)
                AgentLink.timing("test escape (key window: \(NSApp.keyWindow.map { "\(type(of: $0))" } ?? "none"))")
                if let event { NSApp.sendEvent(event) }
            }
            observeUnsigned("test.state") {
                let windows = NSApp.windows.filter(\.isVisible).map { "\(type(of: $0))\($0.isKeyWindow ? "*" : "")" }
                AgentLink.timing("state: panel=\(StatusPanelController.shared.isOpen) key=\(StatusPanelController.shared.isKey) active=\(NSApp.isActive) hidden=\(NSApp.isHidden) policy=\(NSApp.activationPolicy().rawValue) windows=\(windows) history=\(AppModel.shared.history.count) selection=\(AppModel.shared.selection?.rawValue ?? "-")")
            }
            observeUnsigned("test.selectJunk") { AppModel.shared.selection = .junk }
            // 智能扫描（只扫描，不清理）：看 agent 菜单里的「智能扫描」在扫描时变灰
            observeUnsigned("test.smartScan") { AgentBridge.perform(.smartScan) }
            observeUnsigned("test.closeAll") {
                StatusPanelController.shared.close(reason: "test")
                for w in NSApp.windows where w.isVisible && !(w is StatusPanelWindow) { w.performClose(nil) }
            }
        }
        watchAgent()
        trackState()
        announce()
        AgentLink.timing("ready")

        let l = AgentLink.launch
        if let frame = l.panelFrame { StatusPanelController.shared.open(statusFrame: frame, coldStart: true) }
        if l.main { WindowOpener.openMain() }
        if l.settings { WindowOpener.showSettings() }
        if let name = l.run, let command = MenuCommand(name: name) { AgentBridge.perform(command) }
        if l.activate { NSApp.activate() }
        // 只开着面板时，用户从面板以外的地方把应用切到前台（例如从面板打开了窗口）也要接管程序坞图标
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AgentBridge.shared.takeDock() }
        }
        // 注销、关机时 agent 也在退出，不要把它拉回来
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AgentBridge.shared.terminating = true }
        }

        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated { AgentBridge.shared.lifetimeTick() }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        lifetimeTimer = timer
    }

    /// 照做 agent 交来的菜单命令（打开主窗口用 WindowOpener，和 agent 的「主窗口」一样）。
    static func perform(_ command: MenuCommand) {
        command.perform(model: AppModel.shared) { WindowOpener.openMain() }
    }

    /// 告诉 agent：界面起来了（谁占程序坞、面板开没开），并重新推一次菜单栏要显示的数。
    func announce() {
        post("ready", ["regular": ownsDock, "panel": StatusPanelController.shared.isOpen])
        lastState = [:]
        trackState()
    }

    // MARK: 通知

    private var relays: [NotificationRelay] = []

    /// 用「立即送达」方式接收：应用在后台时系统默认会攒着分布式通知，等应用到前台才送。
    /// 只收当前 agent 发来、签名对得上的消息。
    private func observe(_ name: String, _ handler: @escaping @MainActor ([String: Any]) -> Void) {
        let relay = NotificationRelay { info in
            let bridge = AgentBridge.shared
            guard let (body, seq) = MessageAuth.verify(name: name, info: info, key: bridge.sessionKey, expectedPID: bridge.agentPID,
                                                       expectedPath: AgentLink.agentExecutable, lastSeq: bridge.recvSeq)
            else { return }
            bridge.recvSeq = seq
            // 闲着退出的最后 0.15 秒里收到的打开窗口、面板之类的命令：照做，并且不退出了（见 finishIdleExit）
            if bridge.exitingForIdle, AgentBridge.commandNames.contains(name) { bridge.commandDuringIdleExit = true }
            handler(body)
        }
        relays.append(relay)
        center.addObserver(relay, selector: #selector(NotificationRelay.fire(_:)),
                           name: Notification.Name(AgentLink.prefix + name), object: nil,
                           suspensionBehavior: .deliverImmediately)
    }

    private func observeUnsigned(_ name: String, _ handler: @escaping @MainActor () -> Void) {
        let relay = NotificationRelay { _ in handler() }
        relays.append(relay)
        center.addObserver(relay, selector: #selector(NotificationRelay.fire(_:)),
                           name: Notification.Name(AgentLink.prefix + name), object: nil,
                           suspensionBehavior: .deliverImmediately)
    }

    /// 用这次会话的消息密钥签名发出，返回序号（没发出去时为 nil）。
    @discardableResult
    func post(_ name: String, _ info: [String: Any] = [:]) -> UInt64? {
        guard AgentLink.isSplit, let sessionKey else { return nil }
        let body = (try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        sendSeq += 1
        let pid = Int(getpid())
        let userInfo: [String: Any] = ["pid": pid, "seq": sendSeq, "body": body,
                                       "mac": MessageAuth.mac(key: sessionKey, name: name, pid: pid, seq: sendSeq, body: body)]
        center.postNotificationName(Notification.Name(AgentLink.prefix + name), object: nil,
                                    userInfo: userInfo, deliverImmediately: true)
        return sendSeq
    }

    /// 退出前发 quitAll / relaunch：等 agent 回 ack（最多 timeout 秒），确认它知道了再退出。
    /// agent 已经不在了就不等。返回是否收到了 ack。
    @discardableResult
    func postAndWaitForAck(_ name: String, _ info: [String: Any] = [:], timeout: TimeInterval = 0.5) -> Bool {
        guard let seq = post(name, info), let pid = agentPID, kill(pid, 0) == 0 else { return false }
        let start = Date()
        let ok = AgentBridge.spin(timeout: timeout) { AgentBridge.shared.ackedSeq >= seq }
        AgentLink.timing("\(name): ack \(ok ? "received" : "missing") after \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        return ok
    }

    /// 收到通知后要退出时用：放到主线程 run loop 的下一轮再退出，不在送通知的回调里退出。
    /// 否则 applicationWillTerminate 里等 ack 时，ack 和这条通知走同一个来源，要等这个回调返回才送得进来。
    static func terminateSoon() {
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { NSApp.terminate(nil) } }
    }

    /// 转主线程的 run loop（分布式通知从这里送进来），直到 done() 或超时。
    static func spin(timeout: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !done() {
            let now = Date()
            guard now < deadline else { return false }
            _ = RunLoop.current.run(mode: .default, before: min(deadline, now.addingTimeInterval(0.02)))
        }
        return true
    }

    // MARK: 菜单栏图标要显示的数

    /// 跟踪菜单栏图标用到的所有数据（CPU、内存、需要注意的项数、设置），变了就推给 agent。
    private func trackState() {
        let state = withObservationTracking {
            currentState()
        } onChange: {
            DispatchQueue.main.async { MainActor.assumeIsolated { AgentBridge.shared.trackState() } }
        }
        // 只在显示出来的东西变了时才发（CPU 的小数变化不发）
        var visible = state
        if let cpu = state["cpu"] as? Double { visible["cpu"] = Fmt.percent(cpu) }
        if let mem = state["mem"] as? Double { visible["mem"] = Fmt.percent(mem) }
        guard visible != lastState else { return }
        lastState = visible
        post("state", state.mapValues { $0 as Any })
    }

    func currentState() -> [String: AnyHashable] {
        let prefs = model.prefs
        let metric: Int
        switch prefs.menuBarMetric {
        case .none: metric = 0
        case .cpu: metric = 1
        case .memory: metric = 2
        }
        var state: [String: AnyHashable] = [
            "risky": model.riskyLaunchItemsIfKnown,
            "security": model.securityIssueCount,
            "show": prefs.showMenuBarExtra,
            "metric": metric,
            "interval": prefs.refreshInterval,
            // agent 菜单里的「智能扫描」在扫描时变灰（和界面自己的菜单一样）
            "smartScan": model.smartScan == .running,
        ]
        // 「需要注意」的项数要等第一次完整采样、安全检查都有了结果才报：刚启动时还没算出来，报 0 会让菜单栏图标
        // 先闪回正常的样子。没报之前 agent 用它自己算的（它一直在采样、启动时查过安全设置）
        if model.attentionReady { state["attention"] = model.attentionCount }
        // 和菜单栏图标一样只在显示的百分数变了时才变（见 AppModel.menuBarCPU）
        if model.snapshot != nil {
            state["cpu"] = model.menuBarCPU
            state["mem"] = model.menuBarMemory
        }
        return state
    }

    // MARK: 什么时候退出

    /// 不能退出的原因（界面状态存不下来）；nil 表示可以退出。
    var unsavedReason: String? {
        if key == nil { return "no session key" }
        if let pending = model.pendingConfirmation { return "pending confirmation: \(pending)" }
        if let at = saveBlockedAt, Date().timeIntervalSince(at) < 60 { return "state could not be saved" }
        return nil
    }

    /// 每半秒看一次：没有窗口（或应用被隐藏）、面板关着、没有长任务、状态存得下，连续 linger 秒后退出。
    /// 在前台但没有窗口也算闲着（菜单交回 agent 的小菜单）。
    private func lifetimeTick() {
        guard !exitingForIdle else { return }
        let hidden = NSApp.isHidden
        var reasons = busyReasons()
        if reasons.isEmpty, let unsaved = unsavedReason { reasons.append(unsaved) }
        let reason = reasons.isEmpty ? "idle" + (NSApp.isActive ? " (active)" : "") + (hidden ? " (hidden)" : "") : reasons.joined(separator: "; ")
        if reason != lastReason { lastReason = reason; AgentLink.timing("lifetime: " + reason) }
        guard reasons.isEmpty else { idleSince = nil; return }
        let since = idleSince ?? Date()
        idleSince = since
        if Date().timeIntervalSince(since) >= AgentLink.linger { exitForIdle() }
    }

    /// 现在不能闲着退出的原因：有窗口（应用没被隐藏）、面板开着、有长任务、正在换语言重新打开。
    private func busyReasons() -> [String] {
        let windows = NSApp.windows.filter { w in !(w is StatusPanelWindow) && (w.isVisible || w.isMiniaturized) }
        var reasons: [String] = []
        if !windows.isEmpty && !NSApp.isHidden { reasons.append("windows: " + windows.map { "\(type(of: $0))" }.joined(separator: ",")) }
        if StatusPanelController.shared.isOpen { reasons.append("panel") }
        if model.hasLongTask { reasons.append("long task") }
        if Relaunch.requested { reasons.append("relaunching") }
        return reasons
    }

    private func exitForIdle() {
        guard !exitingForIdle else { return }
        guard let stamp = saveState() else {
            saveBlockedAt = Date()
            idleSince = nil
            AgentLink.timing("state not saved: staying open")
            return
        }
        exitingForIdle = true
        commandDuringIdleExit = false
        AgentLink.timing("idle exit")
        let active = NSApp.isActive
        // 在前台（只剩菜单栏）时把前台交给 agent：菜单栏换成 agent 的小菜单，不会跳到别的应用
        if active, let pid = agentPID, let agent = NSRunningApplication(processIdentifier: pid) {
            NSApp.yieldActivation(to: agent)
        }
        // 两个文件都写好了才发：戳（第几次存）就是「交接完成」的标记，agent 只收戳对得上的 history.bin
        post("exiting", ["active": active, "hidden": NSApp.isHidden, "gen": stamp.generation])
        // 给 agent 一点时间接手程序坞图标和前台，再退出
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            MainActor.assumeIsolated { AgentBridge.shared.finishIdleExit() }
        }
    }

    /// 闲着退出的最后一步。这 0.15 秒里 agent 可能又送来了打开窗口、面板的命令（已经照做了）：
    /// 那就不退出了，重新接管（ready 让 agent 把程序坞图标、面板状态改回来），存下的状态留着也没关系（下次退出时覆盖）。
    func finishIdleExit() {
        guard exitingForIdle, !terminating else { return }
        if let busy = commandDuringIdleExit ? "command from the agent" : busyReasons().first {
            AgentLink.timing("idle exit cancelled: \(busy)")
            commandDuringIdleExit = false
            exitingForIdle = false
            idleSince = nil
            // 刚存下的状态和历史读数不再是最新的：删掉（agent 收到 ready 也会作废这次交接，不会再收它们）
            SessionStore.removeHandoffFiles()
            announce()
            return
        }
        NSApp.terminate(nil)
    }

    /// 保存界面状态和历史读数（闲着退出、换语言重新打开时），两个文件带同一个戳（这个进程号 + 第几次存）。
    /// 两样都存下才返回戳：历史读数没存下就退出，界面采到的高频读数就丢了，所以和状态一样，存不下就先不退出
    /// （存了一半的删掉）。
    @discardableResult
    func saveState() -> AgentLink.Stamp? {
        guard let key else { return nil }
        saveGeneration += 1
        let stamp = AgentLink.Stamp(pid: getpid(), generation: saveGeneration)
        var snapshot = model.sessionSnapshot()
        snapshot.stampPID = stamp.pid
        snapshot.stampGeneration = stamp.generation
        let ok = SessionStore.save(snapshot, key: key)
        let history = HistoryCodec.signedFile(model.historyForHandoff(), stamp: stamp, key: key)
        let historyOK = ok && SessionStore.writeAtomically(history, name: "history.bin", prefix: ".history-")
        guard historyOK else {
            SessionStore.removeHandoffFiles()
            return nil
        }
        return stamp
    }

    /// agent 崩溃了：没人画菜单栏图标，也没人再把界面拉起来。把它重新拉起来，
    /// 让它接着为这个界面服务（一分钟内最多三次，免得反复崩溃时一直拉）。被强制退出、正常退出时不拉，界面也退出（见 agentExited）。
    private func watchAgent() {
        agentWatch?.cancel()
        guard let pid = agentPID else { return }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated { AgentBridge.shared.agentExited(pid) }
        }
        source.resume()
        agentWatch = source
        // 登记之前就已经退出了
        if kill(pid, 0) != 0 && errno == ESRCH { agentExited(pid) }
    }

    private func agentExited(_ pid: pid_t) {
        guard pid == agentPID else { return }
        agentWatch?.cancel()
        agentWatch = nil
        guard !terminating, !exitingForIdle else { return }
        // 核对不了 agent 留下的标记（没有密钥、找不到 agent 程序）：拆开运行的界面不能比 agent 活得久，一起退出
        guard let key, let path = AgentLink.agentExecutable else {
            AgentLink.timing("agent gone and its markers cannot be checked: quitting too")
            terminating = true
            NSApp.terminate(nil)
            return
        }
        // 用户让 agent 退出的（它留下了签过名的标记）：不拉回来，界面也一起退出（它发来的 quit 这时已经核对不了）
        if AgentLink.agentQuitOnPurpose(pid: pid, key: key) {
            AgentLink.timing("agent quit on purpose: quitting too")
            terminating = true
            NSApp.terminate(nil)
            return
        }
        // 只有崩溃了（崩溃信号的处理函数留下了签过名的标记）才拉回来。没有标记的都当作用户不要它了：
        // 被强制退出（活动监视器的「强制退出」、kill -9）、⌘Q 时退出标记没写成（界面又卡住超过 4.5 秒）。界面也一起退出
        guard AgentLink.agentCrashed(pid: pid, key: key) else {
            AgentLink.timing("agent gone without a crash marker: quitting too")
            terminating = true
            NSApp.terminate(nil)
            return
        }
        let now = Date()
        agentRelaunches = agentRelaunches.filter { now.timeIntervalSince($0) < 60 }
        guard agentRelaunches.count < 3 else { AgentLink.timing("agent keeps exiting: not relaunching"); return }
        agentRelaunches.append(now)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = ["--adopt-ui", "\(getpid())"]
        var env = ProcessInfo.processInfo.environment
        env["MACPULSE_NO_INITIAL_WINDOW"] = "1"
        // 直接运行不经过 LaunchServices，拿不到 Info.plist 的 LSEnvironment：照样给 agent 省空间的分配方式
        env["MallocSpaceEfficient"] = "1"
        env["MACPULSE_AGENT_SPACE"] = "1"
        task.environment = env
        let pipe = Pipe()
        task.standardInput = pipe
        do {
            try task.run()
        } catch {
            AgentLink.timing("agent relaunch failed: \(error)")
            return
        }
        // 新的 agent 用新的消息密钥：发给旧 agent 的消息录下来发给它也对不上
        let newSessionKey = AgentLink.randomKey()
        try? pipe.fileHandleForWriting.write(contentsOf: AgentLink.adoptHandoff(key: key, sessionKey: newSessionKey))
        try? pipe.fileHandleForWriting.close()
        sessionKey = newSessionKey
        agentPID = task.processIdentifier
        recvSeq = 0
        AgentLink.timing("agent relaunched: \(task.processIdentifier)")
        watchAgent()
    }

    func noteTerminating() { terminating = true }

    /// 由 applicationWillTerminate 调用。
    func willTerminate() {
        guard AgentLink.isSplit else { return }
        terminating = true
        agentWatch?.cancel()
        lifetimeTimer?.invalidate()
        if Relaunch.requested {
            // 换语言后重新打开：状态留着，新的界面接着用（戳告诉 agent 交接完成了）。等 agent 回 ack 再退出，免得消息比退出晚到被丢掉
            let stamp = saveState()
            postAndWaitForAck("relaunch", stamp.map { ["gen": $0.generation] } ?? [:])
        } else if agentAskedToQuit {
            // agent 让界面退出的（它被 ⌘Q）：照样告诉它，但它已经在等界面退出了，不用等 ack
            post("quitAll")
        } else if !exitingForIdle {
            // 用户选了退出（⌘Q、面板里的「退出 MacPulse」、程序坞菜单）：agent 也退出，存下的状态由 agent 删掉
            postAndWaitForAck("quitAll")
        }
    }
}

/// 从 AppKit 代码里打开主窗口、设置窗口。SwiftUI 的 openWindow / openSettings 只在视图里拿得到，
/// 所以这里先用视图出现时记下的那一份，没有就走菜单里对应的命令（和用户按 ⌘0、⌘, 一样）。
@MainActor
enum WindowOpener {
    static var openWindow: OpenWindowAction?
    static var openSettings: OpenSettingsAction?

    static func openMain() {
        AgentBridge.shared.takeDock()
        NSApp.activate()
        if let openWindow {
            openWindow(id: "main")
        } else {
            performMenuItem(key: "0")
        }
        AgentLink.timing("main window requested")
    }

    static func showSettings() {
        AgentBridge.shared.takeDock()
        NSApp.activate()
        if let openSettings {
            openSettings()
        } else {
            performMenuItem(key: ",")
        }
    }

    /// 在主菜单里找快捷键是 ⌘<key> 的命令并执行。
    private static func performMenuItem(key: String) {
        func search(_ menu: NSMenu) -> Bool {
            for (index, item) in menu.items.enumerated() {
                if item.keyEquivalent == key, item.keyEquivalentModifierMask == .command, item.isEnabled {
                    menu.performActionForItem(at: index)
                    return true
                }
                if let sub = item.submenu, search(sub) { return true }
            }
            return false
        }
        if let menu = NSApp.mainMenu { _ = search(menu) }
    }
}

/// 视图出现时记下 openWindow / openSettings，给 WindowOpener 用。
struct CaptureWindowActions: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.onAppear {
            WindowOpener.openWindow = openWindow
            WindowOpener.openSettings = openSettings
        }
    }
}

private final class NotificationRelay: NSObject {
    let handler: @MainActor ([AnyHashable: Any]?) -> Void
    init(_ handler: @escaping @MainActor ([AnyHashable: Any]?) -> Void) { self.handler = handler }

    @objc func fire(_ note: Notification) {
        let info = note.userInfo
        if Thread.isMainThread {
            MainActor.assumeIsolated { handler(info) }
        } else {
            // 走主线程的 run loop，不走主队列：退出前等 ack 时可能正在主队列的回调里，主队列排不上
            RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { self.handler(info) } }
        }
    }
}
