import AppKit
import CommonCrypto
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
                default: break
                }
                i += 1
            }
            return l
        }
    }

    static let launch = Launch.parse(CommandLine.arguments)
    static var isSplit: Bool { launch.isSplit }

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

    /// agent 经管道交过来的：消息密钥和它记下的历史读数。只在启动时读一次。
    struct Handoff: Sendable {
        var key: Data
        var history: [HistoryCodec.Point]
    }
    nonisolated(unsafe) private(set) static var handoff: Handoff?

    /// 在 main() 里、任何别的东西碰标准输入之前调用：读 agent 写进管道的「MPS1 + 密钥 + 历史读数」。
    static func readHandoff() {
        guard isSplit else { return }
        let data = readAll(fd: STDIN_FILENO, timeoutMs: 1500, limit: 64 * 1024)
        handoff = parseHandoff(data)
        // 标准输入以后不再用
        let null = open("/dev/null", O_RDONLY)
        if null >= 0 { dup2(null, STDIN_FILENO); close(null) }
    }

    static func parseHandoff(_ data: Data) -> Handoff? {
        guard data.count >= 4 + 32, data.prefix(4) == Data("MPS1".utf8) else { return nil }
        let key = Data(data[data.startIndex + 4 ..< data.startIndex + 36])
        let history = HistoryCodec.decodePoints(Data(data.dropFirst(36))) ?? []
        return Handoff(key: key, history: history)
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

    /// 界面退出前交还给 agent 的文件：「MPH1」+ 读数 + HMAC。
    static func signedFile(_ points: [Point], key: Data) -> Data {
        var data = Data("MPH1".utf8)
        data.append(encodePoints(points))
        data.append(MessageAuth.hmac(key: key, data))
        return data
    }

    static func readSignedFile(_ data: Data, key: Data) -> [Point]? {
        guard data.count >= 8 + 32, data.prefix(4) == Data("MPH1".utf8) else { return nil }
        let body = data.prefix(data.count - 32)
        guard MessageAuth.hmac(key: key, Data(body)) == Data(data.suffix(32)) else { return nil }
        return decodePoints(Data(body.dropFirst(4)))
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
    /// 现在为这个界面服务的 agent（agent 被拉回来后会换）。
    private(set) var agentPID: pid_t? = AgentLink.launch.agentPID
    private var agentRelaunches: [Date] = []
    /// 因为闲着而退出（不是用户选了退出）：退出时不叫 agent 一起退。
    private(set) var exitingForIdle = false
    private var terminating = false
    /// 上一次存状态失败或状态存不下的时刻：一分钟内不再试，界面先留着。
    private var saveBlockedAt: Date?

    private var model: AppModel { AppModel.shared }
    private var key: Data? { AgentLink.handoff?.key }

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
        observe("activate") { _ in
            AgentBridge.shared.takeDock()
            NSApp.activate()
        }
        // agent 被 ⌘Q、程序坞菜单退出：界面一起退出（等于用户选了退出）
        observe("quit") { _ in NSApp.terminate(nil) }
        // 新拉起来的 agent 准备好了：把 ready 和菜单栏要显示的数重新报一遍
        observe("hello") { _ in AgentBridge.shared.announce() }
        if ProcessInfo.processInfo.environment["MACPULSE_TEST_HOOKS"] == "1" {
            // 测试用（只在设了 MACPULSE_TEST_HOOKS=1 时才听）
            observeUnsigned("test.settings") { WindowOpener.showSettings() }
            observeUnsigned("test.main") { WindowOpener.openMain() }
            observeUnsigned("test.quit") { NSApp.terminate(nil) }
            observeUnsigned("test.relaunch") { Relaunch.now() }
            observeUnsigned("test.hide") { NSApp.hide(nil) }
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
            guard let (body, seq) = MessageAuth.verify(name: name, info: info, key: bridge.key, expectedPID: bridge.agentPID,
                                                       expectedPath: AgentLink.agentExecutable, lastSeq: bridge.recvSeq)
            else { return }
            bridge.recvSeq = seq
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

    func post(_ name: String, _ info: [String: Any] = [:]) {
        guard AgentLink.isSplit, let key else { return }
        let body = (try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        sendSeq += 1
        let pid = Int(getpid())
        let userInfo: [String: Any] = ["pid": pid, "seq": sendSeq, "body": body,
                                       "mac": MessageAuth.mac(key: key, name: name, pid: pid, seq: sendSeq, body: body)]
        center.postNotificationName(Notification.Name(AgentLink.prefix + name), object: nil,
                                    userInfo: userInfo, deliverImmediately: true)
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

    private func currentState() -> [String: AnyHashable] {
        let prefs = model.prefs
        let metric: Int
        switch prefs.menuBarMetric {
        case .none: metric = 0
        case .cpu: metric = 1
        case .memory: metric = 2
        }
        var state: [String: AnyHashable] = [
            "attention": model.attentionCount,
            "risky": model.riskyLaunchItemsIfKnown,
            "security": model.securityIssueCount,
            "show": prefs.showMenuBarExtra,
            "metric": metric,
            "interval": prefs.refreshInterval,
        ]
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
        let windows = NSApp.windows.filter { w in !(w is StatusPanelWindow) && (w.isVisible || w.isMiniaturized) }
        let hidden = NSApp.isHidden
        let panel = StatusPanelController.shared.isOpen
        var reasons: [String] = []
        if !windows.isEmpty && !hidden { reasons.append("windows: " + windows.map { "\(type(of: $0))" }.joined(separator: ",")) }
        if panel { reasons.append("panel") }
        if model.hasLongTask { reasons.append("long task") }
        if Relaunch.requested { reasons.append("relaunching") }
        if reasons.isEmpty, let unsaved = unsavedReason { reasons.append(unsaved) }
        let reason = reasons.isEmpty ? "idle" + (NSApp.isActive ? " (active)" : "") + (hidden ? " (hidden)" : "") : reasons.joined(separator: "; ")
        if reason != lastReason { lastReason = reason; AgentLink.timing("lifetime: " + reason) }
        guard reasons.isEmpty else { idleSince = nil; return }
        let since = idleSince ?? Date()
        idleSince = since
        if Date().timeIntervalSince(since) >= AgentLink.linger { exitForIdle() }
    }

    private func exitForIdle() {
        guard !exitingForIdle else { return }
        guard saveState() else {
            saveBlockedAt = Date()
            idleSince = nil
            AgentLink.timing("state not saved: staying open")
            return
        }
        exitingForIdle = true
        AgentLink.timing("idle exit")
        let active = NSApp.isActive
        // 在前台（只剩菜单栏）时把前台交给 agent：菜单栏换成 agent 的小菜单，不会跳到别的应用
        if active, let pid = agentPID, let agent = NSRunningApplication(processIdentifier: pid) {
            NSApp.yieldActivation(to: agent)
        }
        post("exiting", ["active": active, "hidden": NSApp.isHidden])
        // 给 agent 一点时间接手程序坞图标和前台，再退出
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { NSApp.terminate(nil) }
    }

    /// 保存界面状态和历史读数（闲着退出、换语言重新打开时）。存不下返回 false。
    @discardableResult
    func saveState() -> Bool {
        guard let key else { return false }
        let ok = SessionStore.save(model.sessionSnapshot(), key: key)
        let history = HistoryCodec.signedFile(model.historyForHandoff(), key: key)
        SessionStore.writeAtomically(history, name: "history.bin", prefix: ".history-")
        return ok
    }

    /// agent 不在了（被结束、崩溃）：没人画菜单栏图标，也没人再把界面拉起来。把它重新拉起来，
    /// 让它接着为这个界面服务（一分钟内最多三次，免得反复崩溃时一直拉）。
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
        guard !terminating, !exitingForIdle, let key, let path = AgentLink.agentExecutable else { return }
        let now = Date()
        agentRelaunches = agentRelaunches.filter { now.timeIntervalSince($0) < 60 }
        guard agentRelaunches.count < 3 else { AgentLink.timing("agent keeps exiting: not relaunching"); return }
        agentRelaunches.append(now)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = ["--adopt-ui", "\(getpid())"]
        var env = ProcessInfo.processInfo.environment
        env["MACPULSE_NO_INITIAL_WINDOW"] = "1"
        task.environment = env
        let pipe = Pipe()
        task.standardInput = pipe
        do {
            try task.run()
        } catch {
            AgentLink.timing("agent relaunch failed: \(error)")
            return
        }
        var handoff = Data("MPA1".utf8)
        handoff.append(key)
        try? pipe.fileHandleForWriting.write(contentsOf: handoff)
        try? pipe.fileHandleForWriting.close()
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
        if Relaunch.requested {
            // 换语言后重新打开：状态留着，新的界面接着用
            saveState()
            post("relaunch")
        } else if !exitingForIdle {
            // 用户选了退出（⌘Q、面板里的「退出 MacPulse」、程序坞菜单）：agent 也退出，存下的状态由 agent 删掉
            post("quitAll")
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
            DispatchQueue.main.async { MainActor.assumeIsolated { self.handler(info) } }
        }
    }
}
