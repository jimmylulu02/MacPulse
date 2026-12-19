import Foundation
import SwiftUI
import Testing
@testable import MacPulse

/// 关上、最小化、被挡住的主窗口和收起的面板，SwiftUI 并不销毁，里面的读数动画会一直逐帧在 CPU 上画，
/// 字形缓存越攒越多（实测空闲时 150～290 MB）。读数动画都要在看不见时停下。
private func viewSource(_ name: String) throws -> String {
    let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/MacPulse/Views")
    return try String(contentsOf: views.appendingPathComponent(name), encoding: .utf8)
}

@Test func readingAnimationsStopWhileTheirWindowIsHidden() throws {
    let main = try viewSource("MainView.swift")
    let panel = try viewSource("MenuBarAndSettings.swift")
    let style = try viewSource("PanelStyle.swift")
    // 两个显示读数的地方都按自己窗口看不看得见设 liveReadings，并且跟踪遮挡、最小化
    #expect(main.contains(".environment(\\.liveReadings, model.mainWindowVisible)"))
    #expect(main.contains(".onWindowVisibilityChange"))
    #expect(panel.contains(".environment(\\.liveReadings, model.panelVisible)"))
    #expect(panel.contains(".onWindowVisibilityChange"))
    // onAppear 不能直接把窗口算成看得见：一打开就被挡住或屏幕锁着时收不到遮挡通知，会一直按看得见采样、做动画
    #expect(!main.contains("onAppear { model.setMainWindowVisible(true)"))
    #expect(!panel.contains("onAppear { model.setPanelVisible(true)"))
    // 面板里的读数动画都走 readingMotion（看不见时为 nil），不能直接写 PanelMotion.value(reduceMotion: reduceMotion)
    #expect(!panel.contains(".animation(PanelMotion.value(reduceMotion: reduceMotion)"))
    // 公共的滚动数字和读数动效都看 liveReadings
    #expect(style.components(separatedBy: "@Environment(\\.liveReadings)").count - 1 >= 2)
}

/// 看不见时和「减弱动态效果」一样：直接换，不滚动。
@Test func stillReadingsUseNoTransition() {
    #expect(RollingNumber.transition(for: "29%", value: 0.29, reduceMotion: true) == .identity)
    #expect(PanelMotion.value(reduceMotion: true) == nil)
}

/// 可见状态没变时不重复采样；任一窗口可见就算在显示实时读数。
@MainActor
@Test func liveReadingsFollowVisibility() {
    let model = AppModel.shared
    let (main, panel) = (model.mainWindowVisible, model.panelVisible)
    defer { model.mainWindowVisible = main; model.panelVisible = panel }
    model.mainWindowVisible = false
    model.panelVisible = false
    #expect(!model.showsLiveReadings)
    model.setMainWindowVisible(false)
    #expect(!model.mainWindowVisible)
    model.panelVisible = true
    #expect(model.showsLiveReadings)
}

/// 字形缓存的名义上限压到 1 MB。系统接口找不到时什么都不做（返回 false），不会崩。
@Test func glyphCacheLimitIsApplied() {
    if GlyphCache.applyLimit() {
        #expect(GlyphCache.currentLimit == GlyphCache.limitBytes)
    } else {
        #expect(GlyphCache.currentLimit == nil)
    }
    #expect(GlyphCache.limitBytes == 1 << 20)
    #expect(!GlyphCache.applyLimit(0))
}
