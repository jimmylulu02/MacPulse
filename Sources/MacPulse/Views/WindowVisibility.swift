import SwiftUI
import AppKit

extension View {
    /// 所在的窗口看不看得见：关上、最小化、被别的窗口完全挡住、切到别的桌面、隐藏应用都算看不见。
    /// SwiftUI 的 onDisappear 只管关窗，最小化和被挡住时不会告诉我们，所以直接看窗口的遮挡状态。
    ///
    /// 每个探针带自己的编号（probe）一起报。同一块界面可能同时有新旧两个探针：切换语言时整页按 .id 重建，
    /// 旧页的收尾（离开窗口、onDisappear）会晚于新页报「看得见」。按编号记，旧探针收尾只撤掉它自己那一票，
    /// 不会把还开着的窗口算成看不见（见 VisibilityVotes）。
    /// 出现、消失时只让探针按窗口当时的真实状态重看一眼，不直接认定看得见或看不见。
    func onWindowVisibilityChange(_ action: @escaping @MainActor (_ probe: UInt64, _ visible: Bool) -> Void) -> some View {
        background(WindowVisibilityProbe(onChange: action).frame(width: 0, height: 0).accessibilityHidden(true))
            .onAppear { WindowVisibilityProbe.ProbeView.recheckAll() }
            .onDisappear { WindowVisibilityProbe.ProbeView.recheckAll() }
    }
}

struct WindowVisibilityProbe: NSViewRepresentable {
    let onChange: @MainActor (UInt64, Bool) -> Void

    func makeNSView(context: Context) -> ProbeView { ProbeView(onChange: onChange) }

    func updateNSView(_ view: ProbeView, context: Context) { view.onChange = onChange }

    /// 从界面上拿掉时撤回这个探针的那一票。
    static func dismantleNSView(_ view: ProbeView, coordinator: ()) { view.withdraw() }

    final class ProbeView: NSView {
        /// 请所有探针重看一眼自己窗口的真实状态。
        static let recheckNotification = Notification.Name("MacPulse.WindowVisibilityRecheck")
        private static var nextID: UInt64 = 0

        var onChange: @MainActor (UInt64, Bool) -> Void
        /// 这个探针的编号：新旧探针各报各的。
        let id: UInt64
        /// 窗口看不看得见。测试时可以换成假的（离屏测试窗口的遮挡状态不会变）。
        var windowIsVisible: (NSWindow) -> Bool
        private var observers: [NSObjectProtocol] = []
        private var recheckObserver: NSObjectProtocol?
        private var withdrawn = false

        init(onChange: @escaping @MainActor (UInt64, Bool) -> Void,
             windowIsVisible: @escaping (NSWindow) -> Bool = ProbeView.isOnScreen) {
            self.onChange = onChange
            self.windowIsVisible = windowIsVisible
            Self.nextID &+= 1
            id = Self.nextID
            super.init(frame: .zero)
            recheckObserver = NotificationCenter.default.addObserver(forName: Self.recheckNotification, object: nil,
                                                                     queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.check(closing: false) }
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        static func isOnScreen(_ window: NSWindow) -> Bool {
            if let override = testingOverride { return override(window) }
            return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        }

        /// 只给测试用：离屏测试窗口的遮挡状态不会变，换成假的判断。
        static var testingOverride: ((NSWindow) -> Bool)?

        /// 现在看一眼，下一轮界面更新后再看一眼（关面板时 onDisappear 可能早于窗口真正收起）。
        static func recheckAll() {
            NotificationCenter.default.post(name: recheckNotification, object: nil)
            DispatchQueue.main.async { NotificationCenter.default.post(name: recheckNotification, object: nil) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else {
                report(false)
                return
            }
            withdrawn = false
            let names: [Notification.Name] = [NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
                                               NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification]
            for name in names {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                    let closing = note.name == NSWindow.willCloseNotification
                    MainActor.assumeIsolated { self?.check(closing: closing) }
                })
            }
            // 刚放进窗口时窗口往往还没摆上屏幕：现在看一眼，这一轮界面更新完再看一眼。
            // 窗口一打开就被挡住（或屏幕锁着）时遮挡状态一直不变、收不到通知，只能靠这一眼报「看不见」；
            // 之后真的露出来时会收到遮挡状态的通知。
            check(closing: false)
            DispatchQueue.main.async { [weak self] in self?.check(closing: false) }
        }

        func check(closing: Bool) {
            guard !withdrawn, let window else { return }
            report(!closing && windowIsVisible(window))
        }

        /// 不再参与：之后的通知都不理，报一次「看不见」撤掉这一票。
        func withdraw() {
            guard !withdrawn else { return }
            report(false)
            withdrawn = true
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
        }

        /// 每次都照实报（不在这里记「上次报过什么」：那份记录和模型对不上时会再也报不出去）。
        /// 模型那边按编号记票，同样的票重复报不会引起任何变化。
        private func report(_ visible: Bool) {
            onChange(id, visible)
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
            if let recheckObserver { NotificationCenter.default.removeObserver(recheckObserver) }
            // 正常会先被拿下窗口或 dismantle 撤票；万一没有，也不能让这一票一直留着
            if !withdrawn {
                let (id, onChange) = (id, onChange)
                Task { @MainActor in onChange(id, false) }
            }
        }
    }
}
