import SwiftUI
import AppKit
import PulseCore

/// 入口：由菜单栏常驻进程（agent）拉起来时（拆成两个进程）只建窗口和设置，菜单栏图标由 agent 画；
/// 直接运行时和以前一样，自己用 MenuBarExtra 画菜单栏图标。
@main
enum MacPulseMain {
    static func main() {
        if AgentLink.isSplit {
            // 先读 agent 从管道交来的密钥和历史读数，再开始启动
            AgentLink.readHandoff()
            // 交接没读到（例如还在跑的旧版 agent 用旧格式拉起了新装的界面）：没有密钥既收不到也发不出消息，
            // 留着只会成一个没有图标、退不掉的进程。直接退出；旧 agent 看到界面退出，用户重新打开 MacPulse 就是新版
            guard AgentLink.handoff != nil else {
                FileHandle.standardError.write(Data("MacPulse: agent handoff missing or from another version\n".utf8))
                exit(0)
            }
            // 崩溃时留下签过名的 ui.crash：agent 看到它才当作崩溃（自己留着），没有它就当作被强制退出（一起退出）
            AgentLink.installUICrashMarker()
            AppModel.primeSampler(AppModel.shared.monitor)
            MacPulseWindowsApp.main()
        } else {
            MacPulseApp.main()
        }
    }
}

struct MacPulseApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let model = AppModel.shared
    private let prefs = Prefs.shared

    var body: some Scene {
        MacPulseWindows(model: model, prefs: prefs)

        MenuBarExtra(isInserted: Bindable(prefs).showMenuBarExtra) {
            MenuBarPanel()
                .environment(model)
                .environment(prefs)
                .modifier(AppAccent(prefs: prefs, tints: false))
                .id(prefs.isChinese)
        } label: {
            MenuBarLabel(model: model, prefs: prefs)
        }
        .menuBarExtraStyle(.window)
    }
}

/// 拆成两个进程时的界面进程：没有菜单栏图标（agent 画），菜单栏面板是 StatusPanelController 的窗口。
struct MacPulseWindowsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MacPulseWindows(model: AppModel.shared, prefs: Prefs.shared)
    }
}

/// 主窗口和设置窗口。
struct MacPulseWindows: Scene {
    let model: AppModel
    let prefs: Prefs

    var body: some Scene {
        Window("MacPulse", id: "main") {
            MainView()
                .environment(model)
                .environment(prefs)
                .modifier(AppAccent(prefs: prefs))
                .id(prefs.isChinese)            // 切换语言时整体重建，所有文字立即换
                .frame(minWidth: 860, minHeight: 560)
                .modifier(CaptureWindowActions())
        }
        .defaultSize(width: 1080, height: 720)
        // 拆成两个进程后，界面进程多半是为了菜单栏面板才启动的：只有 agent 要求时才打开主窗口
        .defaultLaunchBehavior(AgentLink.isSplit && !AgentLink.launch.main ? .suppressed : .automatic)
        .commands { AppCommands(model: model, prefs: prefs) }

        Settings {
            SettingsView()
                .environment(model)
                .environment(prefs)
                .modifier(AppAccent(prefs: prefs))
                .id(prefs.isChinese)
                .modifier(CaptureWindowActions())
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 在任何窗口画出来之前给字形缓存定上限（见 GlyphCache）。
    /// 只为菜单栏面板启动时，先不进程序坞、不抢前台（和以前点菜单栏图标一样，原来在前台的应用保持在前台）。
    func applicationWillFinishLaunching(_ notification: Notification) {
        GlyphCache.applyLimit()
        MainActor.assumeIsolated { AgentBridge.shared.willFinishLaunching() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AgentLink.timing("did finish launching")
        MainActor.assumeIsolated {
            AppModel.shared.start()
            AgentBridge.shared.start()
        }
    }

    /// 关掉主窗口后继续在菜单栏运行。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// 退出前先停掉测速和 AI 额度查询，等它们收好尾再退出（最多等 3 秒），不留下还在跑的子进程。
    /// 等待在主线程的异步任务里进行，不会卡住界面。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            // 正在退出：这期间 agent 先退出了也不要再把它拉起来
            AgentBridge.shared.noteTerminating()
            let model = AppModel.shared
            guard model.speed.running || model.ai.isBusy else { return .terminateNow }
            model.ai.cancelAll()
            // 当场取消：即使下面的主线程任务排不上（见保险路径），测速也已经在停
            model.speed.beginShutdown()
            let reply = QuitReply { NSApp.reply(toApplicationShouldTerminate: true) }
            Task { @MainActor in
                async let speed: Void = model.speed.stopAndWait(timeout: .seconds(3))
                async let quota = model.ai.waitUntilIdle(timeout: .seconds(3))
                _ = await (speed, quota)
                reply.fire()
            }
            // 保险：退出如果是在主队列的回调里发起的，等待退出期间主队列排不上，上面的任务就不会跑。
            // 所以 3.5 秒后直接从主线程的 run loop（包括等待退出时用的模式）回复。
            QuitReply.fireFromRunLoop(reply, after: 3.5)
            return .terminateLater
        }
    }

    /// 最后的保险：退出时再取消一次。取消回调会当场结束 networkQuality、agy 和 claude。
    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppModel.shared.speed.cancel()
            AppModel.shared.ai.cancelAll()
            // 拆成两个进程时由 agent 负责重新打开界面；直接运行时照旧用脚本重新打开
            AgentBridge.shared.willTerminate()
            if !AgentLink.isSplit { Relaunch.launchHelperIfRequested() }
        }
    }
}

/// 菜单栏上的图标（可选带一个数字）。图标用 SF 符号，系统自动适配浅色/深色菜单栏。
/// 数字读 menuBarCPU / menuBarMemory：只在显示的百分数变了时才更新，图标不用每次采样都重画。
struct MenuBarLabel: View {
    let model: AppModel
    let prefs: Prefs

    var body: some View {
        let symbol = model.attentionCount > 0 ? "gauge.with.dots.needle.67percent" : "gauge.with.dots.needle.33percent"
        switch prefs.menuBarMetric {
        case .none:
            Image(systemName: symbol)
                .accessibilityLabel("MacPulse")
        case .cpu:
            Label(Fmt.percent(model.menuBarCPU), systemImage: symbol)
                .labelStyle(.titleAndIcon)
                .monospacedDigit()
        case .memory:
            Label(Fmt.percent(model.menuBarMemory), systemImage: symbol)
                .labelStyle(.titleAndIcon)
                .monospacedDigit()
        }
    }
}

/// 菜单栏里的命令：每个功能都能从菜单走到（HIG：the-menu-bar.md）。
struct AppCommands: Commands {
    let model: AppModel
    let prefs: Prefs
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandMenu(L("扫描", "Scan")) {
            Button(L("智能扫描", "Smart Scan")) { MenuCommand.smartScan.perform(model: model) { openWindow(id: "main") } }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(model.smartScan == .running)
            Divider()
            Button(L("扫描系统垃圾", "Scan System Junk")) { MenuCommand.scanJunk.perform(model: model) { openWindow(id: "main") } }
            Button(L("查找大文件", "Find Large Files")) { MenuCommand.findLarge.perform(model: model) { openWindow(id: "main") } }
        }
        CommandGroup(before: .sidebar) {
            ForEach(AppSection.allCases) { section in
                Button(section.title) { MenuCommand.section(section).perform(model: model) { openWindow(id: "main") } }
                .keyboardShortcut(section.shortcut)
            }
            Divider()
        }
        CommandGroup(after: .windowArrangement) {
            Button(L("主窗口", "Main Window")) { openWindow(id: "main") }
                .keyboardShortcut("0", modifiers: .command)
        }
        // 没有帮助手册：帮助菜单放反馈入口（和系统自带应用的「发送反馈」一样的位置）
        CommandGroup(replacing: .help) {
            Link(L("报告问题…", "Report a Problem…"), destination: Feedback.bugReportURL())
            Link(L("建议新功能…", "Suggest a Feature…"), destination: Feedback.featureRequestURL())
            Divider()
            Link(L("在 GitHub 上查看反馈", "View Feedback on GitHub"), destination: Feedback.allIssuesURL)
        }
    }
}

/// 菜单里的命令（扫描、切换页面、帮助）。界面进程自己的菜单和 agent 的小菜单（界面闲着退出后只剩它）用同一份：
/// agent 把选中的命令名经签过名的 run 消息（或启动参数 --run）交给界面，界面在这里照做。
/// 只认下面这几个名字，做的事也只有打开窗口、开始扫描、打开反馈网页，伪造的消息做不出删除之类的操作。
enum MenuCommand: Equatable {
    case smartScan, scanJunk, findLarge
    case section(AppSection)
    case reportProblem, suggestFeature, viewFeedback

    init?(name: String) {
        switch name {
        case "smartScan": self = .smartScan
        case "scanJunk": self = .scanJunk
        case "findLarge": self = .findLarge
        case "feedback.bug": self = .reportProblem
        case "feedback.feature": self = .suggestFeature
        case "feedback.all": self = .viewFeedback
        default:
            guard name.hasPrefix("section."), let section = AppSection(rawValue: String(name.dropFirst("section.".count))) else { return nil }
            self = .section(section)
        }
    }

    /// 和 init(name:) 对应（agent 的菜单里用这些名字，有测试核对）。
    var name: String {
        switch self {
        case .smartScan: return "smartScan"
        case .scanJunk: return "scanJunk"
        case .findLarge: return "findLarge"
        case .section(let s): return "section." + s.rawValue
        case .reportProblem: return "feedback.bug"
        case .suggestFeature: return "feedback.feature"
        case .viewFeedback: return "feedback.all"
        }
    }

    /// 要不要打开主窗口（反馈命令只开网页）。
    var opensMainWindow: Bool {
        switch self {
        case .reportProblem, .suggestFeature, .viewFeedback: return false
        default: return true
        }
    }

    @MainActor
    func perform(model: AppModel, openMain: () -> Void) {
        switch self {
        case .smartScan:
            openMain()
            model.selection = .overview
            if model.smartScan != .running { model.runSmartScan() }
        case .scanJunk:
            openMain()
            model.selection = .junk
            Task { await model.junk.scan() }
        case .findLarge:
            openMain()
            model.selection = .largeFiles
            Task { await model.large.scan(thresholdMB: model.prefs.largeFileThresholdMB) }
        case .section(let section):
            openMain()
            model.selection = section
        case .reportProblem: NSWorkspace.shared.open(Feedback.bugReportURL())
        case .suggestFeature: NSWorkspace.shared.open(Feedback.featureRequestURL())
        case .viewFeedback: NSWorkspace.shared.open(Feedback.allIssuesURL)
        }
    }
}

/// 退出时的回复只发一次：正常路径（测速和查询收好尾）和保险路径（时间到）谁先到算谁。
final class QuitReply: @unchecked Sendable {
    private let lock = NSLock()
    private var sent = false
    private let send: @MainActor () -> Void

    init(send: @escaping @MainActor () -> Void) { self.send = send }

    /// 第一次调用时发出回复并返回 true，之后的调用什么都不做。只能在主线程调用。
    @discardableResult
    func fire() -> Bool {
        let first = lock.withLock { () -> Bool in
            defer { sent = true }
            return !sent
        }
        if first { MainActor.assumeIsolated { send() } }
        return first
    }

    var hasFired: Bool { lock.withLock { sent } }

    /// 过 delay 秒后在主线程的 run loop 里调用 fire()。不经过主队列，所以即使主队列正被占着
    /// （例如退出是在主队列的回调里发起的、AppKit 正在等回复），也能按时执行。
    static func fireFromRunLoop(_ reply: QuitReply, after delay: TimeInterval) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) {
            RunLoop.main.perform(inModes: [.common, .modalPanel, .default]) { reply.fire() }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }
}
