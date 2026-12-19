import Foundation
import Observation
import AppKit
import SwiftUI
import PulseCore

/// 侧边栏的各个功能页。
enum AppSection: String, CaseIterable, Identifiable, Hashable {
    case overview, monitor, speedTest, junk, largeFiles, spaceLens, uninstaller, launchItems, security, maintenance

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return L("概览", "Overview")
        case .monitor: return L("实时监控", "Monitor")
        case .speedTest: return L("网速测试", "Speed Test")
        case .junk: return L("系统垃圾", "System Junk")
        case .largeFiles: return L("大文件", "Large Files")
        case .spaceLens: return L("空间透镜", "Space Lens")
        case .uninstaller: return L("应用卸载", "Uninstaller")
        case .launchItems: return L("启动项", "Startup Items")
        case .security: return L("安全", "Security")
        case .maintenance: return L("维护", "Maintenance")
        }
    }

    var symbol: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.50percent"
        case .monitor: return "waveform.path.ecg"
        case .speedTest: return "speedometer"
        case .junk: return "trash"
        case .largeFiles: return "doc.text.magnifyingglass"
        case .spaceLens: return "chart.pie"
        case .uninstaller: return "square.grid.2x2"
        case .launchItems: return "power"
        case .security: return "lock.shield"
        case .maintenance: return "wrench.and.screwdriver"
        }
    }

    /// 菜单「显示」里的快捷键 ⌘1…⌘9；第十个起没有快捷键。
    var shortcut: KeyboardShortcut? {
        let index = (AppSection.allCases.firstIndex(of: self) ?? 0) + 1
        guard index <= 9, let digit = String(index).first else { return nil }
        return KeyboardShortcut(KeyEquivalent(digit), modifiers: .command)
    }
}

/// 实时监控图表用的一个采样点。
struct HistoryPoint: Identifiable, Sendable {
    let id: Int
    let date: Date
    let cpu: Double
    let cpuUser: Double
    let cpuSystem: Double
    let memory: Double
    let download: Double
    let upload: Double
    let diskRead: Double
    let diskWrite: Double
    let gpu: Double?
}

/// 概览和菜单栏里「需要注意」的事项。
struct HealthIssue: Identifiable, Equatable {
    enum Severity { case warning, critical, info }
    let id: String
    let severity: Severity
    let title: String
    let actionTitle: String
    let target: AppSection?
    let settingsURL: URL?
}

enum SmartScanState: Equatable {
    case idle, running, finished(Date)
}

/// 页面里的临时界面状态（展开、确认框等）。
/// 命令行工具里没有 SwiftUI 的 @State 宏插件，所以统一放在这里。
@MainActor
@Observable
final class UIState {
    var junkExpanded: Set<JunkCategory> = []
    var junkConfirmPermanent = false
    var largeConfirmDelete = false
    var spacePendingDelete: FolderNode?
    var uninstallConfirmQuit = false
    var launchPendingRemove: LaunchItem?
    var maintenanceExpandedOutput: Set<MaintenanceTask> = []
    var launchAtLogin = false
    var loginError: String?
    /// 等用户确认的结束进程操作（强制退出，或给没有图形界面的进程发结束信号）。
    var processActionPending: PendingProcessAction?
    /// 结束进程没成功时给用户看的说明。
    var processActionError: String?
}

/// 一块界面（主窗口或菜单栏面板）看不看得见，按探针投票：任一个探针看得见就算看得见。
/// 切换语言整页重建时新旧探针会同时存在一会儿，旧探针收尾报「看不见」只撤掉它自己那一票。
struct VisibilityVotes {
    private(set) var visibleProbes: Set<UInt64> = []
    var anyVisible: Bool { !visibleProbes.isEmpty }

    mutating func set(_ probe: UInt64, visible: Bool) {
        if visible { visibleProbes.insert(probe) } else { visibleProbes.remove(probe) }
    }
}

struct PendingProcessAction {
    let process: ProcessSample
    let force: Bool
}

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let monitor = SystemMonitor()
    let prefs = Prefs.shared

    var info: SystemInfo?
    var snapshot: SystemSnapshot?
    var history: [HistoryPoint] = []
    var processes: [ProcessSample] = []
    var processSort: ProcessSort = .cpu
    var security: SecurityStatus?
    var securityLoading = false

    var selection: AppSection? = .overview
    var smartScan: SmartScanState = .idle

    let junk = JunkModel()
    let large = LargeFilesModel()
    let space = SpaceLensModel()
    let apps = UninstallerModel()
    let launch = LaunchItemsModel()
    let maintenance = MaintenanceModel()
    let ai = AIQuotaModel(fetchGeminiPlan: { await AIQuotaReader().geminiPlan() }, defaults: .standard)
    let speed = QuitDrill.makeSpeedModel()
    let ui = UIState()

    /// 菜单栏面板当前显示哪一页；面板关上时回到状态页。
    enum PanelPage { case status, ai, speed }
    var panelPage: PanelPage = .status

    /// 主窗口、菜单栏面板是否真的看得见（关上、最小化、被别的窗口完全挡住、切到别的桌面都算看不见）。
    /// 决定采样频率、要不要取进程列表，以及读数变化要不要做动画。
    var mainWindowVisible = false
    var panelVisible = false

    /// 菜单栏图标上显示的 CPU、内存占用。只在显示的百分数变了时才更新，图标不用每次采样都重画。
    private(set) var menuBarCPU: Double = 0
    private(set) var menuBarMemory: Double = 0
    /// 「需要注意」用的读数：只在算出来的提示（标题、严重程度）变了时才换，见 issues。
    private(set) var healthSnapshot: SystemSnapshot?

    /// 有没有看得见的窗口或面板在显示实时读数。
    var showsLiveReadings: Bool { mainWindowVisible || panelVisible }

    /// 每块界面各自的探针投票（见 onWindowVisibilityChange）：哪个探针看得见。
    @ObservationIgnored private var mainWindowVotes = VisibilityVotes()
    @ObservationIgnored private var panelVotes = VisibilityVotes()

    /// 主窗口里某个探针报告它看不看得见。任一个探针看得见就算看得见；旧探针收尾时只撤自己那一票。
    func reportMainWindow(probe: UInt64, visible: Bool) {
        mainWindowVotes.set(probe, visible: visible)
        setMainWindowVisible(mainWindowVotes.anyVisible)
    }

    /// 菜单栏面板同上。
    func reportPanel(probe: UInt64, visible: Bool) {
        panelVotes.set(probe, visible: visible)
        setPanelVisible(panelVotes.anyVisible)
    }

    /// 主窗口变得看得见时立即采样一次（不用等下一个周期）；状态没变时什么都不做，不会连着采两次。
    func setMainWindowVisible(_ visible: Bool) {
        guard visible != mainWindowVisible else { return }
        mainWindowVisible = visible
        wakeLoop()
        if visible { Task { await sampleNow() } }
    }

    /// 菜单栏面板同上。
    func setPanelVisible(_ visible: Bool) {
        guard visible != panelVisible else { return }
        panelVisible = visible
        wakeLoop()
        if visible { Task { await sampleNow() } }
    }

    private var loop: Task<Void, Never>?
    private var lastSample = Date.distantPast
    private var historyCounter = 0
    /// 采样循环在等下一次采样；可见性或刷新频率变了就提前叫醒它重新算。
    @ObservationIgnored private var nap: Task<Void, Never>?

    private init() {}

    func start() {
        guard loop == nil else { return }
        QuitDrill.startIfOn(speed)
        var restoredSecurity = false
        if AgentLink.isSplit, let handoff = AgentLink.handoff {
            // agent 记下的最近读数接到图表前面；上次退出时存下的界面状态读回来（读完文件就删掉）
            restoreHistory(handoff.history)
            if let saved = SessionStore.load(key: handoff.key, stamp: handoff.stamp) {
                restoredSecurity = saved.security != nil
                restoreSession(saved)
            }
        }
        loop = Task { [weak self] in
            await self?.runLoop(checkSecurity: !restoredSecurity)
        }
    }

    /// 在应用刚开始启动时先读一次（不用结果）：CPU 占用、网速、磁盘读写都是和上一次读数比出来的，
    /// 界面进程按需启动，没有这一次，第一次读数的 CPU 总是 0%、网速总是 0。
    nonisolated static func primeSampler(_ monitor: SystemMonitor) {
        DispatchQueue.global(qos: .userInitiated).async { _ = monitor.sample() }
    }

    /// 两次采样之间的间隔：有看得见的窗口或面板时按设置，只有菜单栏图标时至少 5 秒。
    var samplingInterval: Double {
        showsLiveReadings ? prefs.refreshInterval : max(5, prefs.refreshInterval)
    }

    private func runLoop(checkSecurity: Bool = true) async {
        let monitor = self.monitor
        info = await Task.detached(priority: .utility) { monitor.systemInfo() }.value
        // 以前整个应用只在启动时查一次安全设置；界面进程会退出、再打开，恢复了上次的结果就不再查
        if checkSecurity { Task { await refreshSecurity() } }
        var woken = false
        while !Task.isCancelled {
            // 照原来的节奏：每 0.4 秒看一次到没到时间（所以实际间隔是设置值再多 0～0.4 秒）。
            // 只是不再空转：直接睡到下一个 0.4 秒刻度上该采样的那一刻。
            // 中途被叫醒（窗口、面板开关，刷新频率改了）就按新的间隔重算；叫醒后至少再等一个刻度，
            // 和原来一样让打开窗口时那一次立即采样先跑，不会紧接着重复采一次。
            let interval = samplingInterval
            let elapsed = Date().timeIntervalSince(lastSample)
            if elapsed >= interval, !woken {
                await sampleNow()
                woken = await napFor(0.4)
                continue
            }
            let ticks = ((interval - elapsed) / 0.4).rounded(.up)
            woken = await napFor(max(1, ticks) * 0.4)
        }
    }

    /// 睡 seconds 秒；被 wakeLoop() 提前叫醒时返回 true。
    private func napFor(_ seconds: Double) async -> Bool {
        watchRefreshInterval()
        let task = Task<Void, Never> { try? await Task.sleep(for: .seconds(seconds)) }
        nap = task
        await task.value
        if nap == task { nap = nil }
        return task.isCancelled
    }

    private func wakeLoop() {
        nap?.cancel()
    }

    /// 刷新频率改了就叫醒采样循环。只挂一个观察，触发后再挂下一个（不会越积越多）。
    @ObservationIgnored private var watchingRefreshInterval = false
    private func watchRefreshInterval() {
        guard !watchingRefreshInterval else { return }
        watchingRefreshInterval = true
        withObservationTracking { _ = prefs.refreshInterval } onChange: { [weak self] in
            Task { @MainActor in
                self?.watchingRefreshInterval = false
                self?.wakeLoop()
            }
        }
    }

    /// 立即采样一次（打开窗口或面板时调用，不用等下一个周期）。
    /// 同一时间只跑一次；跑的过程中又有人要（比如改了排序），结束后再补一次，旧结果不会盖掉新的。
    func sampleNow() async {
        if sampling { resampleRequested = true; return }
        sampling = true
        defer { sampling = false }
        repeat {
            resampleRequested = false
            lastSample = Date()
            let monitor = self.monitor
            let windowWantsProcesses = mainWindowVisible && (selection == .monitor || selection == .overview)
            let wantProcesses = windowWantsProcesses || panelVisible
            // 菜单栏面板永远显示 CPU 前三；主窗口按内存排时单独再取一份按 CPU 的
            let sort = windowWantsProcesses ? processSort : .cpu
            let wantPanelCPU = panelVisible && sort != .cpu
            let result = await Task.detached(priority: .utility) { () -> (SystemSnapshot, [ProcessSample]?, [ProcessSample]?) in
                let snap = monitor.sample()
                guard wantProcesses else { return (snap, nil, nil) }
                // CPU 占用是和上一次读数比出来的，一个周期只读一次；两种排序都从这一份里取
                if wantPanelCPU {
                    let all = monitor.topProcesses(limit: 100_000, sortBy: sort)
                    let panel = Array(all.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(3))
                    return (snap, Array(all.prefix(60)), panel)
                }
                return (snap, monitor.topProcesses(limit: 60, sortBy: sort), nil)
            }.value
            publish(result.0)
            if let procs = result.1 { processes = procs }
            if let procs = result.1, sort == .cpu { panelProcesses = Array(procs.prefix(3)) }
            if let panel = result.2 { panelProcesses = panel }
        } while resampleRequested
    }

    private var sampling = false
    private var resampleRequested = false
    /// 菜单栏面板用：CPU 占用最高的三个进程。
    var panelProcesses: [ProcessSample] = []

    // MARK: 结束进程

    /// 进程还是列表里那一个吗（防止 pid 被新进程复用）。
    private func stillSameProcess(_ p: ProcessSample) -> Bool {
        let ok = Self.isSameProcess(p)
        if !ok {
            ui.processActionError = L("「\(p.name)」可能已退出，请在列表刷新后重试", "“\(p.name)” may have quit already. Try again after the list refreshes.")
        }
        return ok
    }

    /// 还是不是采样时那个进程：pid + 启动时刻都对得上（pid 会被复用，启动时刻不会）。
    /// 程序文件在运行中被更新替换后路径会读不到，这种进程照样可以结束；
    /// 自己、pid 1、结束了会注销整个会话的进程（loginwindow 等）一律不动。
    nonisolated static func isSameProcess(_ p: ProcessSample) -> Bool {
        guard p.pid > 1, p.pid != getpid(), p.pid != AgentLink.currentAgentPID, let start = p.startTime,
              ProcessControl.startTime(pid: p.pid) == start else { return false }
        let current = ProcessControl.executablePath(pid: p.pid)
        if ProcessControl.isCritical(executablePath: current ?? p.executablePath, name: p.name) { return false }
        if let expected = p.executablePath, let current, current != expected { return false }
        return true
    }

    /// 这个进程能不能「正常退出」（图形界面的应用，会提示保存未存的内容）。
    func canQuitGracefully(_ p: ProcessSample) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: p.pid) else { return false }
        return app.activationPolicy != .prohibited
    }

    /// 请图形界面的应用正常退出。没有图形界面的进程不走这里，界面会先确认再发结束信号。
    @discardableResult
    func quitProcess(_ p: ProcessSample) -> Bool {
        guard stillSameProcess(p), let app = NSRunningApplication(processIdentifier: p.pid),
              app.activationPolicy != .prohibited else { return false }
        return app.terminate()
    }

    /// 给进程发结束信号（SIGTERM）。调用前界面要先确认：进程可能来不及保存。
    @discardableResult
    func terminateProcess(_ p: ProcessSample) -> Bool {
        guard stillSameProcess(p) else { return false }
        return ProcessControl.terminate(pid: p.pid, force: false, expectedStart: p.startTime)
    }

    /// 强制退出：不保存，立即结束。调用前界面要先确认。
    @discardableResult
    func forceQuitProcess(_ p: ProcessSample) -> Bool {
        guard stillSameProcess(p) else { return false }
        if let app = NSRunningApplication(processIdentifier: p.pid), app.activationPolicy != .prohibited {
            return app.forceTerminate()
        }
        return ProcessControl.terminate(pid: p.pid, force: true, expectedStart: p.startTime)
    }

    /// 一次采样的结果交给界面。菜单栏图标、「需要注意」只在显示出来的内容变了时才更新。
    private func publish(_ s: SystemSnapshot) {
        let memory = Self.memoryFraction(of: s)
        let cpu = s.cpu.total
        if Fmt.percent(cpu) != Fmt.percent(menuBarCPU) { menuBarCPU = cpu }
        if Fmt.percent(memory) != Fmt.percent(menuBarMemory) { menuBarMemory = memory }
        if healthSnapshot == nil || Self.snapshotIssues(s) != Self.snapshotIssues(healthSnapshot) { healthSnapshot = s }
        historyCounter += 1
        snapshot = s
        history.append(HistoryPoint(
            id: historyCounter, date: s.timestamp, cpu: cpu, cpuUser: s.cpu.user, cpuSystem: s.cpu.system,
            memory: memory, download: s.network.downloadBytesPerSecond, upload: s.network.uploadBytesPerSecond,
            diskRead: s.diskIO.readBytesPerSecond, diskWrite: s.diskIO.writeBytesPerSecond, gpu: s.gpu.utilization))
        trimHistory()
    }

    static let historyLimit = 150

    private func trimHistory() {
        if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
    }

    nonisolated static func memoryFraction(of s: SystemSnapshot) -> Double {
        s.memory.total > 0 ? Double(s.memory.used) / Double(s.memory.total) : 0
    }

    func refreshSecurity() async {
        securityLoading = true
        security = await Task.detached(priority: .utility) { await SecurityAuditor.check() }.value
        securityLoading = false
    }

    // MARK: 智能扫描

    func runSmartScan() {
        guard smartScan != .running else { return }
        // 只有智能扫描的开始和结束带动画（状态行淡换、扫描结果淡入），其余部分照常更新
        withReadingMotion { smartScan = .running }
        Task {
            async let junkScan: Void = junk.scan()
            async let launchScan: Void = launch.scan()
            async let security: Void = refreshSecurity()
            _ = await (junkScan, launchScan, security)
            withReadingMotion { smartScan = .finished(Date()) }
        }
    }

    // MARK: 派生数据

    var bootDisk: DiskVolume? { Self.bootDisk(of: snapshot) }

    var memoryFraction: Double { snapshot.map(Self.memoryFraction(of:)) ?? 0 }

    var diskFraction: Double {
        guard let d = bootDisk, d.total > 0 else { return 0 }
        return Double(d.used) / Double(d.total)
    }

    var memoryIsStrained: Bool { Self.memoryIsStrained(snapshot) }

    nonisolated static func memoryIsStrained(_ s: SystemSnapshot?) -> Bool {
        guard let m = s?.memory else { return false }
        return m.pressure != .normal || m.swapUsed > m.total / 4
    }

    nonisolated static func bootDisk(of s: SystemSnapshot?) -> DiskVolume? {
        s?.disks.first(where: { $0.mountPoint == "/" }) ?? s?.disks.first
    }

    /// 需要注意的事项，按严重程度排序。
    var issues: [HealthIssue] {
        var list = Self.snapshotIssues(healthSnapshot)
        appendStatusIssues(to: &list)
        let order: [HealthIssue.Severity] = [.critical, .warning, .info]
        return list.sorted { order.firstIndex(of: $0.severity)! < order.firstIndex(of: $1.severity)! }
    }

    /// 由采样读数（磁盘、内存、电池、温度）得出的提示。healthSnapshot 只在这一部分变了时才换。
    nonisolated static func snapshotIssues(_ snapshot: SystemSnapshot?) -> [HealthIssue] {
        var list: [HealthIssue] = []
        if let d = bootDisk(of: snapshot), d.total > 0 {
            let free = Double(d.available) / Double(d.total)
            if free < 0.15 {
                list.append(HealthIssue(
                    id: "disk", severity: free < 0.05 ? .critical : .warning,
                    title: L("启动磁盘可用空间仅剩 \(Fmt.percent(free))", "Startup disk is \(Fmt.percent(1 - free)) full"),
                    actionTitle: L("查找可清理的文件", "Find Files to Clean"), target: .junk, settingsURL: nil))
            }
        }
        if let m = snapshot?.memory, memoryIsStrained(snapshot) {
            list.append(HealthIssue(
                id: "memory", severity: m.pressure == .critical ? .critical : .warning,
                // 标题按真实原因写：系统报压力偏高，或者只是交换文件用得多。
                title: m.pressure != .normal
                    ? L("内存压力\(m.pressure.label)，交换已用 \(Fmt.memory(m.swapUsed))",
                        "Memory pressure is \(m.pressure.label.lowercased()), \(Fmt.memory(m.swapUsed)) swap used")
                    : L("交换内存用量较高，已用 \(Fmt.memory(m.swapUsed))",
                        "Swap usage is high, \(Fmt.memory(m.swapUsed)) used"),
                actionTitle: L("查看占用最高的应用", "View Top Apps"), target: .monitor, settingsURL: nil))
        }
        if let b = snapshot?.battery, let h = b.health, h < 0.8 {
            list.append(HealthIssue(
                id: "battery", severity: .warning,
                title: L("电池最大容量已降至 \(Fmt.percent(h))", "Maximum battery capacity has decreased to \(Fmt.percent(h))"),
                actionTitle: L("查看电池", "View Battery"), target: .monitor, settingsURL: nil))
        }
        if let t = snapshot?.thermal, t == .serious || t == .critical {
            list.append(HealthIssue(
                id: "thermal", severity: .critical,
                title: L("此 Mac 过热，系统正在降频", "This Mac is overheating and is being throttled"),
                actionTitle: L("查看占用最高的应用", "View Top Apps"), target: .monitor, settingsURL: nil))
        }
        return list
    }

    /// 安全设置、启动项、垃圾扫描结果得出的提示。
    private func appendStatusIssues(to list: inout [HealthIssue]) {
        if let s = security {
            if s.sipEnabled == false {
                list.append(HealthIssue(id: "sip", severity: .critical, title: L("系统完整性保护已关闭", "System Integrity Protection is off"),
                                        actionTitle: L("了解", "Details"), target: .security, settingsURL: nil))
            }
            if s.gatekeeperEnabled == false {
                list.append(HealthIssue(id: "gatekeeper", severity: .warning, title: L("Gatekeeper 已关闭", "Gatekeeper is off"),
                                        actionTitle: L("了解", "Details"), target: .security, settingsURL: nil))
            }
            if s.fileVaultOn == false {
                list.append(HealthIssue(id: "filevault", severity: .warning, title: L("FileVault 磁盘加密未开启", "FileVault is off"),
                                        actionTitle: L("打开设置", "Open Settings"), target: nil, settingsURL: SystemSettings.fileVault))
            }
            if s.firewallEnabled == false {
                list.append(HealthIssue(id: "firewall", severity: .warning, title: L("防火墙未开启", "Firewall is off"),
                                        actionTitle: L("打开设置", "Open Settings"), target: nil, settingsURL: SystemSettings.firewall))
            }
        }
        // 这次运行还没扫描过启动项时，用菜单栏常驻进程记住的上一次结果
        let risky = launch.loaded ? launch.items.filter { !$0.risks.isEmpty }.count : (carriedRiskyLaunchItems ?? 0)
        if risky > 0 {
            list.append(HealthIssue(id: "launch", severity: .warning,
                                    title: L("\(risky) 个启动项需要检查", "\(risky) startup items to review"),
                                    actionTitle: L("查看", "Review"), target: .launchItems, settingsURL: nil))
        }
        if let r = junk.result, r.totalSize > 500 * 1024 * 1024 {
            list.append(HealthIssue(id: "junk", severity: .info,
                                    title: L("找到 \(Fmt.bytes(r.totalSize)) 可清理文件", "\(Fmt.bytes(r.totalSize)) of junk found"),
                                    actionTitle: L("查看并清理", "Review and Clean"), target: .junk, settingsURL: nil))
        }
        if security?.fullDiskAccess == false {
            list.append(HealthIssue(id: "fda", severity: .info,
                                    title: L("未开启完全磁盘访问权限，部分位置无法扫描", "Full Disk Access is off. Some locations cannot be scanned."),
                                    actionTitle: L("打开设置", "Open Settings"), target: nil, settingsURL: SystemSettings.fullDiskAccess))
        }
    }

    var attentionCount: Int { issues.filter { $0.severity != .info }.count }

    /// 「需要注意」的项数算得出来了：第一次完整采样（磁盘、内存、电池、温度）和安全检查都有结果了。
    /// 之前界面不把项数报给菜单栏的 agent（见 AgentBridge.currentState）。
    var attentionReady: Bool { healthSnapshot != nil && security != nil }

    /// 上一个界面进程扫描到的「需要检查的启动项」个数（由菜单栏常驻进程转交）；nil：不知道。
    @ObservationIgnored var carriedRiskyLaunchItems: Int? = AgentLink.launch.risky

    /// 需要检查的启动项个数；这次运行还没扫描过（也没恢复）时是 -1。
    var riskyLaunchItemsIfKnown: Int { launch.loaded ? launch.items.filter { !$0.risks.isEmpty }.count : -1 }

    /// 安全检查里关着的项目数（SIP、Gatekeeper、FileVault、防火墙）；还没查完时是 -1。
    var securityIssueCount: Int {
        guard let s = security else { return -1 }
        return [s.sipEnabled, s.gatekeeperEnabled, s.fileVaultOn, s.firewallEnabled].filter { $0 == false }.count
    }

    /// 有没有不能被打断的长任务在跑：扫描、清理、卸载、维护、测速、AI 额度查询等。
    /// 界面进程在窗口和面板都关了以后，要等这些都结束才退出。
    var hasLongTask: Bool {
        smartScan == .running || securityLoading
            || junk.phase == .scanning || junk.phase == .cleaning
            || large.scanning || large.removing
            || space.scanning || space.removing
            || apps.loading || apps.uninstalling || apps.loadingLeftovers
            || launch.loading || launch.isRemoving
            || !maintenance.running.isEmpty
            || speed.running || ai.isBusy
    }

    /// 正在等用户确认的操作（删除、卸载、结束进程的确认框）。这种半截的操作不存盘：有它时界面不退出。
    var pendingConfirmation: String? {
        if ui.junkConfirmPermanent { return "junk" }
        if ui.largeConfirmDelete { return "large files" }
        if ui.spacePendingDelete != nil { return "space lens" }
        if ui.uninstallConfirmQuit { return "uninstall" }
        if ui.launchPendingRemove != nil { return "startup item" }
        if ui.processActionPending != nil { return "process" }
        return nil
    }

    // MARK: 界面进程退出、重新打开（见 SessionStore）

    func sessionSnapshot(now: Date = Date()) -> SessionSnapshot {
        var finished: Date?
        if case .finished(let d) = smartScan { finished = d }
        let page: String
        switch panelPage {
        case .status: page = "status"
        case .ai: page = "ai"
        case .speed: page = "speed"
        }
        return SessionSnapshot(
            savedAt: now, selection: selection?.rawValue, panelPage: page,
            processSort: processSort == .memory ? "memory" : "cpu", smartScanFinished: finished,
            security: security.map(SessionSnapshot.Security.init), junk: junk.sessionState(), large: large.sessionState(),
            space: space.sessionState(), apps: apps.sessionState(), launch: launch.sessionState(),
            maintenance: maintenance.sessionState(), junkExpanded: ui.junkExpanded.map(\.rawValue),
            maintenanceExpanded: ui.maintenanceExpandedOutput.map(\.rawValue),
            speedError: speed.sessionError, speedOnlyWiFi: speed.onlyWiFi,
            aiAnswered: ai.sessionAnswered(now: now), aiRefreshedForReset: ai.sessionRefreshedForReset())
    }

    func restoreSession(_ s: SessionSnapshot) {
        selection = s.selection.flatMap(AppSection.init(rawValue:)) ?? selection
        switch s.panelPage {
        case "ai": panelPage = .ai
        case "speed": panelPage = .speed
        default: panelPage = .status
        }
        processSort = s.processSort == "memory" ? .memory : .cpu
        if let d = s.smartScanFinished { smartScan = .finished(d) }
        if let sec = s.security, security == nil { security = sec.status }
        if let j = s.junk { junk.restore(j) }
        if let l = s.large { large.restore(l) }
        if let sp = s.space { space.restore(sp) }
        if let a = s.apps { apps.restore(a) }
        if let l = s.launch { Task { await launch.restore(l) } }
        maintenance.restore(s.maintenance)
        ui.junkExpanded = Set(s.junkExpanded.compactMap(JunkCategory.init(rawValue:)))
        ui.maintenanceExpandedOutput = Set(s.maintenanceExpanded.compactMap(MaintenanceTask.init(rawValue:)))
        speed.restoreSession(error: s.speedError, onlyWiFi: s.speedOnlyWiFi)
        ai.restoreSession(answered: s.aiAnswered, refreshedForReset: s.aiRefreshedForReset)
    }

    /// agent 交来的历史读数接在图表前面（编号从 1 起，之后的读数接着编）。
    func restoreHistory(_ points: [HistoryCodec.Point]) {
        guard history.isEmpty, !points.isEmpty else { return }
        history = points.suffix(Self.historyLimit).enumerated().map { i, p in
            HistoryPoint(id: i + 1, date: Date(timeIntervalSince1970: p.date), cpu: p.cpu, cpuUser: p.user, cpuSystem: p.system,
                         memory: p.memory, download: p.download, upload: p.upload, diskRead: p.diskRead, diskWrite: p.diskWrite, gpu: p.gpu)
        }
        historyCounter = history.count
    }

    /// 退出时交还给 agent 的历史读数。
    func historyForHandoff() -> [HistoryCodec.Point] {
        history.suffix(Self.historyLimit).map {
            ($0.date.timeIntervalSince1970, $0.cpu, $0.cpuUser, $0.cpuSystem, $0.memory, $0.download, $0.upload, $0.diskRead, $0.diskWrite, $0.gpu)
        }
    }

    // MARK: 动作

    func open(_ issue: HealthIssue) {
        if let url = issue.settingsURL {
            NSWorkspace.shared.open(url)
        } else if let target = issue.target {
            selection = target
        }
    }
}

/// 系统设置的深链接。
enum SystemSettings {
    static let fullDiskAccess = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
    static let firewall = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall")!
    static let fileVault = URL(string: "x-apple.systempreferences:com.apple.preference.security?FileVault")!
    static let privacy = URL(string: "x-apple.systempreferences:com.apple.preference.security")!
    static let loginItems = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!
}
