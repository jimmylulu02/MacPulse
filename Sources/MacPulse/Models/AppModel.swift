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

    /// 主窗口、菜单栏面板是否打开。决定采样频率和要不要取进程列表。
    var mainWindowVisible = false {
        didSet {
            guard mainWindowVisible != oldValue else { return }
            // 窗口可能一打开就被别的窗口挡着（这时不会再收到「被挡住」的通知），所以打开时先看一眼
            refreshMainWindowOnScreen()
            visibilityChanged()
        }
    }
    var panelVisible = false { didSet { if panelVisible != oldValue { visibilityChanged() } } }
    /// 主窗口此刻真的看得见：没有最小化、没有隐藏、没被别的窗口整个挡住、不在别的桌面、屏幕没锁或睡眠。
    /// 看不见时和关掉主窗口一样：慢一点采样、不取进程列表；重新露出来马上补采一次。
    @ObservationIgnored private var mainWindowOnScreen = true
    /// 主窗口里有内容给人看（打开着，并且看得见）。
    private var windowShowsContent: Bool { mainWindowVisible && mainWindowOnScreen }

    /// 主窗口开着但谁也看不见（面板也没开）：读数照常采，但先不交给窗口，免得藏起来的窗口每次都重画数字动画。
    /// 菜单栏图标用自己的读数（menuBarCPU 等），不受影响；窗口一露出来就把最新的一次性补上（不播动画）。
    private var holdingWindowUpdates: Bool { mainWindowVisible && !mainWindowOnScreen && !panelVisible }
    @ObservationIgnored private var holding = false
    /// 最新一次采样（窗口藏起来时 snapshot 停在藏起来那一刻，这里照样更新）。
    @ObservationIgnored private(set) var latestSnapshot: SystemSnapshot?
    /// 窗口藏起来期间攒下的历史点，露出来时并进 history。
    @ObservationIgnored private var pendingHistory: [HistoryPoint] = []
    /// 菜单栏图标上显示的 CPU、内存占用。只在显示的百分数变了时才更新。
    private(set) var menuBarCPU: Double = 0
    private(set) var menuBarMemory: Double = 0
    /// 「需要注意」用的读数：只在算出来的提示（标题、严重程度）变了时才换，见 issues。
    private(set) var healthSnapshot: SystemSnapshot?

    private var loop: Task<Void, Never>?
    private var lastSample = Date.distantPast
    private var historyCounter = 0
    /// 采样循环在等下一次采样；可见性或刷新频率变了就提前叫醒它重新算。
    @ObservationIgnored private var nap: Task<Void, Never>?
    @ObservationIgnored private var occlusionObserver: NSObjectProtocol?

    private init() {}

    func start() {
        guard loop == nil else { return }
        QuitDrill.startIfOn(speed)
        observeMainWindowOcclusion()
        loop = Task { [weak self] in
            await self?.runLoop()
        }
    }

    /// 两次采样之间的间隔：有界面在看时按设置，只有菜单栏图标时至少 5 秒。
    var samplingInterval: Double {
        let visible = windowShowsContent || panelVisible
        return visible ? prefs.refreshInterval : max(5, prefs.refreshInterval)
    }

    private func runLoop() async {
        let monitor = self.monitor
        info = await Task.detached(priority: .utility) { monitor.systemInfo() }.value
        Task { await refreshSecurity() }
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

    // MARK: 主窗口看不看得见

    private func observeMainWindowOcclusion() {
        guard occlusionObserver == nil else { return }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.mainWindowOcclusionMayHaveChanged() }
        }
    }

    /// SwiftUI 给 Window(id: "main") 建的窗口，标识是 "main" 或以 "main-" 开头。
    nonisolated static func isMainWindowIdentifier(_ identifier: String?) -> Bool {
        guard let identifier else { return false }
        return identifier == "main" || identifier.hasPrefix("main-")
    }

    private func mainWindowOcclusionMayHaveChanged() {
        guard refreshMainWindowOnScreen() else { return }
        visibilityChanged()
        if mainWindowOnScreen, mainWindowVisible {
            // 重新露出来：马上补采一次，数字和进程列表不用等下一个周期
            Task { await sampleNow() }
        }
    }

    /// 重新看主窗口是不是看得见；变了返回 true。
    @discardableResult
    private func refreshMainWindowOnScreen() -> Bool {
        let windows = NSApp.windows.filter { Self.isMainWindowIdentifier($0.identifier?.rawValue) }
        // 找不到主窗口时按看得见处理（和原来一样照常采样）。以系统报的遮挡状态为准：
        // 没摆上屏幕、最小化、所在的应用被隐藏、整个被挡住、在别的桌面、锁屏或屏幕睡眠时都不含 .visible
        let onScreen = windows.isEmpty || windows.contains { $0.occlusionState.contains(.visible) }
        guard onScreen != mainWindowOnScreen else { return false }
        mainWindowOnScreen = onScreen
        return true
    }

    /// 窗口、面板开关或主窗口被挡住 / 露出来之后调用。
    private func visibilityChanged() {
        let hold = holdingWindowUpdates
        if holding, !hold { releaseHeldUpdates() }
        holding = hold
        wakeLoop()
    }

    /// 把藏起来期间的读数一次性交给界面。不播动画：看起来就像窗口一直在更新，没有数字一路滚过来。
    private func releaseHeldUpdates() {
        guard latestSnapshot != nil || !pendingHistory.isEmpty else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if let latest = latestSnapshot { snapshot = latest }
            if !pendingHistory.isEmpty {
                history.append(contentsOf: pendingHistory)
                pendingHistory = []
                trimHistory()
            }
        }
    }

    /// 立即采样一次（打开窗口或面板时调用，不用等下一个周期）。
    /// 同一时间只跑一次；跑的过程中又有人要（比如改了排序），结束后再补一次，旧结果不会盖掉新的。
    func sampleNow() async {
        if sampling { resampleRequested = true; return }
        sampling = true
        defer { sampling = false }
        // 保险：万一漏了遮挡通知，每次采样前再核对一次主窗口看不看得见
        if mainWindowVisible, refreshMainWindowOnScreen() { visibilityChanged() }
        repeat {
            resampleRequested = false
            lastSample = Date()
            let monitor = self.monitor
            let windowWantsProcesses = windowShowsContent && (selection == .monitor || selection == .overview)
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
        guard p.pid > 1, p.pid != getpid(), let start = p.startTime,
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

    /// 一次采样的结果交给界面：菜单栏图标、「需要注意」随时更新；窗口藏起来时其余的先攒着。
    private func publish(_ s: SystemSnapshot) {
        latestSnapshot = s
        let memory = Self.memoryFraction(of: s)
        let cpu = s.cpu.total
        if Fmt.percent(cpu) != Fmt.percent(menuBarCPU) { menuBarCPU = cpu }
        if Fmt.percent(memory) != Fmt.percent(menuBarMemory) { menuBarMemory = memory }
        if healthSnapshot == nil || Self.snapshotIssues(s) != Self.snapshotIssues(healthSnapshot) { healthSnapshot = s }
        historyCounter += 1
        let point = HistoryPoint(
            id: historyCounter, date: s.timestamp, cpu: cpu, cpuUser: s.cpu.user, cpuSystem: s.cpu.system,
            memory: memory, download: s.network.downloadBytesPerSecond, upload: s.network.uploadBytesPerSecond,
            diskRead: s.diskIO.readBytesPerSecond, diskWrite: s.diskIO.writeBytesPerSecond, gpu: s.gpu.utilization)
        if holding {
            pendingHistory.append(point)
            if pendingHistory.count > Self.historyLimit { pendingHistory.removeFirst(pendingHistory.count - Self.historyLimit) }
            return
        }
        snapshot = s
        history.append(point)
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
        let risky = launch.items.filter { !$0.risks.isEmpty }.count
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
