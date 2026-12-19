import SwiftUI
import AppKit

extension View {
    /// 所在的窗口看不看得见：关上、最小化、被别的窗口完全挡住、切到别的桌面、隐藏应用都算看不见。
    /// SwiftUI 的 onDisappear 只管关窗，最小化和被挡住时不会告诉我们，所以直接看窗口的遮挡状态。
    func onWindowVisibilityChange(_ action: @escaping @MainActor (Bool) -> Void) -> some View {
        background(WindowVisibilityProbe(onChange: action).frame(width: 0, height: 0).accessibilityHidden(true))
    }
}

private struct WindowVisibilityProbe: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> ProbeView { ProbeView(onChange: onChange) }

    func updateNSView(_ view: ProbeView, context: Context) { view.onChange = onChange }

    final class ProbeView: NSView {
        var onChange: @MainActor (Bool) -> Void
        private var observers: [NSObjectProtocol] = []
        private var reported: Bool?

        init(onChange: @escaping @MainActor (Bool) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else {
                report(false)
                return
            }
            let names: [Notification.Name] = [NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
                                               NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification]
            for name in names {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                    let closing = note.name == NSWindow.willCloseNotification
                    MainActor.assumeIsolated { self?.check(closing: closing) }
                })
            }
            // 刚放进窗口时窗口往往还没摆上屏幕：看得见就马上报，否则等这一轮界面更新完再看一眼。
            // 窗口一打开就被挡住（或屏幕锁着）时遮挡状态一直不变、收不到通知，只能靠这一眼报「看不见」；
            // 之后真的露出来时会收到遮挡状态的通知。
            if isWindowVisible(window) {
                report(true)
            } else {
                DispatchQueue.main.async { [weak self] in self?.check(closing: false) }
            }
        }

        private func isWindowVisible(_ window: NSWindow) -> Bool {
            window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        }

        private func check(closing: Bool) {
            guard let window else { return }
            report(!closing && isWindowVisible(window))
        }

        private func report(_ visible: Bool) {
            guard visible != reported else { return }
            reported = visible
            onChange(visible)
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }
}
