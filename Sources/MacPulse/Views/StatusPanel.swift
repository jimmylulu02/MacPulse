import AppKit
import SwiftUI

/// 菜单栏面板的窗口（拆成两个进程后用）。照着系统给 SwiftUI MenuBarExtra(.window) 做的窗口
/// （SwiftUI.MenuBarExtraWindow，在旧版里实测读出来的值）：
/// - NSPanel，无边框 + 不激活应用 + 内容占满（styleMask 0x8080），层级 101（弹出菜单），collectionBehavior 只有
///   canJoinAllApplications，透明背景、系统窗口阴影；
/// - 窗口和阴影的圆角 16 点（_cornerMask 是 33×33、四边各 16 点可拉伸的图），背景是 Liquid Glass（同样 16 点连续圆角）；
/// - 不在前台时控件也按「活跃」的样子画（_hasActiveAppearance / _hasActiveControls 都是 YES），shadowOptions 是 18；
/// - 左边和菜单栏图标的窗口对齐，顶边在图标窗口底边下面 2 点。
/// 点别处、切到别的应用、再点一次图标、按 Esc 都会关上。
final class StatusPanelWindow: NSPanel {
    static let cornerRadius: CGFloat = 16
    /// 顶边离菜单栏图标窗口底边的距离。
    static let gapBelowStatusItem: CGFloat = 2

    /// 面板顶边的位置（屏幕坐标）。内容变高变矮时顶边不动，往下长。
    var anchorTop: CGFloat = 0
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Esc（和 ⌘.）：不管焦点在面板里的哪个控件上都关面板（MenuBarExtra 的窗口也是这样）。
    /// 先于控件处理，所以按钮、菜单按钮拿着焦点时也一样。弹出的菜单开着时按键不经过这里，由菜单自己关。
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, Self.isCancelKey(event) {
            onCancel?()
            return
        }
        super.sendEvent(event)
    }

    static func isCancelKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        if event.keyCode == 53 && mods.isEmpty { return true }            // Esc
        if event.charactersIgnoringModifiers == "." && mods == .command { return true }
        return false
    }

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func accessibilityPerformCancel() -> Bool {
        onCancel?()
        return true
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(pinned(frameRect), display: flag)
    }

    override func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate animateFlag: Bool) {
        super.setFrame(pinned(frameRect), display: displayFlag, animate: animateFlag)
    }

    private func pinned(_ r: NSRect) -> NSRect {
        guard anchorTop != 0 else { return r }
        var r = r
        r.origin.y = anchorTop - r.height
        return r
    }

    // 下面三个是 AppKit 的私有方法，MenuBarExtraWindow 也覆盖了它们；系统不调用时没有任何影响。

    /// 窗口阴影和窗口形状用的圆角图（和 MenuBarExtraWindow 一样：33×33，四边各 16 点可拉伸）。
    @objc(_cornerMask) func mp_cornerMask() -> NSImage { Self.cornerMask }

    @objc(_hasActiveAppearance) func mp_hasActiveAppearance() -> Bool { true }

    @objc(_hasActiveControls) func mp_hasActiveControls() -> Bool { true }

    @objc(shadowOptions) func mp_shadowOptions() -> UInt { 18 }

    static let cornerMask: NSImage = {
        let side = cornerRadius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: cornerRadius, left: cornerRadius, bottom: cornerRadius, right: cornerRadius)
        image.resizingMode = .stretch
        return image
    }()
}

/// 点击是 agent 收到的，界面进程通常不在前台，面板一开始不是键盘焦点所在的窗口：
/// 第一下点击也要直接按到按钮上（不用先点一下「激活」面板）。
final class PanelHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 关上菜单栏面板（MenuBarExtra 里是 dismiss；自己做的面板里由 StatusPanelController 提供）。
struct ClosePanelAction {
    let run: @MainActor () -> Void
    @MainActor func callAsFunction() { run() }
}

private struct ClosePanelKey: EnvironmentKey {
    static let defaultValue = ClosePanelAction {}
}

extension EnvironmentValues {
    var closePanel: ClosePanelAction {
        get { self[ClosePanelKey.self] }
        set { self[ClosePanelKey.self] = newValue }
    }
}

/// 面板里的内容，和 MenuBarExtra 里放的一样，背景是和系统一样的 16 点圆角 Liquid Glass。
private struct StatusPanelRoot: View {
    let model: AppModel
    let prefs: Prefs
    let close: ClosePanelAction

    var body: some View {
        MenuBarPanel()
            .environment(model)
            .environment(prefs)
            .modifier(AppAccent(prefs: prefs, tints: false))
            .id(prefs.isChinese)
            .environment(\.closePanel, close)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: StatusPanelWindow.cornerRadius, style: .continuous))
    }
}

@MainActor
final class StatusPanelController: NSObject {
    static let shared = StatusPanelController()

    private var panel: StatusPanelWindow?
    private var clickMonitor: Any?
    private var localClickMonitor: Any?
    private var activationObserver: NSObjectProtocol?
    private var lastClosed = Date.distantPast
    private var opening = false

    var isOpen: Bool { panel != nil || opening }
    /// 测试和计时用：面板现在是不是键盘焦点所在的窗口。
    var isKey: Bool { panel?.isKeyWindow ?? false }

    /// 点了菜单栏图标。
    func toggle(statusFrame: NSRect) {
        if panel != nil || opening { close(reason: "status item clicked"); return }
        // 这次点击已经通过「点了面板外面」把面板关上了，不要马上又打开
        if Date().timeIntervalSince(lastClosed) < 0.35 { return }
        open(statusFrame: statusFrame, coldStart: false)
    }

    func open(statusFrame: NSRect, coldStart: Bool) {
        guard panel == nil, !opening else { return }
        opening = true
        let model = AppModel.shared
        // 刚启动时等第一次读数（最多 1 秒），面板一出来就是完整的高度，不先显示转圈再变高
        if coldStart && model.snapshot == nil {
            let deadline = Date().addingTimeInterval(1)
            func wait() {
                if model.snapshot != nil || Date() >= deadline || !opening {
                    if opening { present(statusFrame: statusFrame) }
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { MainActor.assumeIsolated { wait() } }
                }
            }
            wait()
        } else {
            present(statusFrame: statusFrame)
        }
    }

    /// 面板的位置：左边和图标对齐，顶边在图标下 2 点；放不下时往左挪，不出屏幕。
    static func frame(for size: NSSize, statusFrame: NSRect, screen: NSRect?) -> NSRect {
        let top = statusFrame.minY - StatusPanelWindow.gapBelowStatusItem
        var x = statusFrame.minX
        if let bounds = screen {
            x = min(x, bounds.maxX - size.width)
            x = max(x, bounds.minX)
        }
        return NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
    }

    /// 和 MenuBarExtraWindow 一样设置的空面板（层级 101、canJoinAllApplications、透明背景、系统阴影）。
    static func makeWindow(size: NSSize) -> StatusPanelWindow {
        let window = StatusPanelWindow(contentRect: NSRect(origin: .zero, size: size),
                                       styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                                       backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // 先设 isFloatingPanel（它会把层级改回普通或浮动），最后再设层级
        window.isFloatingPanel = false
        window.becomesKeyOnlyIfNeeded = false
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllApplications]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.isMovable = false
        return window
    }

    private func present(statusFrame: NSRect) {
        opening = false
        let close = ClosePanelAction { StatusPanelController.shared.close() }
        let host = PanelHostingView(rootView: StatusPanelRoot(model: AppModel.shared, prefs: Prefs.shared, close: close))
        host.sizingOptions = [.minSize, .maxSize, .intrinsicContentSize]
        let size = host.fittingSize
        let window = Self.makeWindow(size: size)
        window.onCancel = { StatusPanelController.shared.close(reason: "escape") }
        window.contentView = host

        let screen = NSScreen.screens.first { $0.frame.intersects(statusFrame) } ?? NSScreen.main
        let frame = Self.frame(for: size, statusFrame: statusFrame, screen: screen?.frame)
        window.anchorTop = frame.maxY
        window.setFrame(frame, display: false)
        window.makeKeyAndOrderFront(nil)
        panel = window
        ensureKey(window, attempt: 0)
        // 和面板里的探针报告看得见时走同一条路：马上叫醒采样循环、立即采样一次（不用等下一个周期）
        AppModel.shared.setPanelVisible(true)
        AgentBridge.shared.post("panel", ["open": true])
        AgentLink.timing("panel visible (key: \(window.isKeyWindow), active: \(NSApp.isActive))")
        // 画出第一帧的时刻（下一轮 run loop，CoreAnimation 已提交）
        DispatchQueue.main.async { AgentLink.timing("panel first frame committed") }

        // 什么时候关：点了别的应用、菜单栏（包括再点一次图标）、桌面；点了自己的其他窗口；切到别的应用。
        // 不靠「面板失去键盘焦点」：点击是 agent 收到的，焦点来回变会让面板一开就关。
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { _ in
            MainActor.assumeIsolated { StatusPanelController.shared.close(reason: "click in another app") }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
            MainActor.assumeIsolated {
                let controller = StatusPanelController.shared
                if let panel = controller.panel, event.window !== panel, !(event.window is NSPanel && event.window?.level ?? .normal > .popUpMenu) {
                    controller.close(reason: "click in another window")
                }
            }
            return event
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                if app?.processIdentifier != getpid() {
                    StatusPanelController.shared.close(reason: "activated \(app?.bundleIdentifier ?? "?") \(app?.processIdentifier ?? 0)")
                }
            }
        }
    }

    /// 面板要拿到键盘焦点，Esc 才按得到它。不激活应用的面板一般 makeKey 就拿到了；刚启动、或系统不让后台进程
    /// 拿焦点时会落空：再试几次，还不行就把应用切到前台（只在面板里的应用，没有程序坞图标），和点了面板一样。
    private func ensureKey(_ window: StatusPanelWindow, attempt: Int) {
        guard panel === window, window.isVisible else { return }
        if window.isKeyWindow {
            AgentLink.timing("panel is key (attempt \(attempt))")
            return
        }
        if attempt == 3 {
            AgentLink.timing("panel not key: activating")
            NSApp.activate()
        }
        guard attempt < 8 else { AgentLink.timing("panel never became key"); return }
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { MainActor.assumeIsolated {
            StatusPanelController.shared.ensureKey(window, attempt: attempt + 1)
        } }
    }

    func close(reason: String = "toggle") {
        if panel != nil { AgentLink.timing("panel closed: \(reason)") }
        opening = false
        guard let window = panel else { return }
        panel = nil
        lastClosed = Date()
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        clickMonitor = nil
        localClickMonitor = nil
        activationObserver = nil
        window.orderOut(nil)
        // 拿掉内容：面板里的视图收到 onDisappear（回到状态页、放慢采样），和 MenuBarExtra 一样每次打开都是新的
        window.contentView = nil
        AppModel.shared.setPanelVisible(false)
        AppModel.shared.panelPage = .status
        AgentBridge.shared.post("panel", ["open": false])
    }
}
