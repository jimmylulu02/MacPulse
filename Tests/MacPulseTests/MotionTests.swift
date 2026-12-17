import Foundation
import SwiftUI
import Testing
@testable import MacPulse

/// 用户说过主窗口的读数「直接跳，生硬」：进度条自己带动效，用到它的地方（主窗口、面板、AI 额度）都不会漏。
@Test func levelBarAnimatesToNewReadingsByItself() throws {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/MacPulse/Views/Components.swift")
    let source = try String(contentsOf: file, encoding: .utf8)
    let start = try #require(source.range(of: "struct LevelBar: View {"))
    let end = try #require(source.range(of: "\n}\n", range: start.upperBound..<source.endIndex))
    #expect(source[start.upperBound..<end.lowerBound].contains(".valueMotion("))
}

/// 主窗口会变的读数都按位滚动：概览的系统状态，实时监控的大数字和详细数据。
@Test func mainWindowReadingsRoll() throws {
    let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/MacPulse/Views")
    let main = try String(contentsOf: views.appendingPathComponent("MainView.swift"), encoding: .utf8)
    let monitor = try String(contentsOf: views.appendingPathComponent("MonitorView.swift"), encoding: .utf8)
    #expect(main.components(separatedBy: ".rollingNumber(").count - 1 >= 3)
    #expect(monitor.components(separatedBy: ".rollingNumber(").count - 1 >= 3)
    #expect(monitor.contains(".valueMotion(MonitorView.perCoreMotionKey"))
}

/// 带数字的文字按位滚动（给了数值时按增减定方向）；纯文字只淡入淡出；减弱动态效果时直接换。
@Test func rollingNumberPicksTheRightTransition() {
    #expect(RollingNumber.transition(for: "29%", value: 0.29, reduceMotion: true) == .identity)
    #expect(RollingNumber.transition(for: "压力偏高", value: nil, reduceMotion: false) == .opacity)
    #expect(RollingNumber.transition(for: "en0 · Wi-Fi", value: nil, reduceMotion: false) == .numericText())
    #expect(RollingNumber.transition(for: "29%", value: 0.29, reduceMotion: false) == .numericText(value: 0.29))
    #expect(RollingNumber.transition(for: "↓ 21 KB/s", value: nil, reduceMotion: false) == .numericText())
}

/// 各核心柱子按 2% 一档比较，1% 的抖动不触发动画；异常读数不崩。
@Test func perCoreMotionIgnoresInvisibleJitter() {
    #expect(MonitorView.perCoreMotionKey([0.30, 0.50]) == MonitorView.perCoreMotionKey([0.305, 0.509]))
    #expect(MonitorView.perCoreMotionKey([0.30]) != MonitorView.perCoreMotionKey([0.34]))
    #expect(MonitorView.perCoreMotionKey([.nan, .infinity, -1, 2]) == [0, 0, 0, 50])
}

/// 用户要「仿照 macOS 自带应用」把动效补全：各页换屏淡入淡出、提示条从上方滑入、展开内容等空间让出来再淡入（不叠在下面的行上）。
@Test func featurePagesChangeScreensSmoothly() throws {
    let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/MacPulse/Views")
    func read(_ name: String) throws -> String { try String(contentsOf: views.appendingPathComponent(name), encoding: .utf8) }
    let junk = try read("JunkView.swift"), files = try read("FilesViews.swift"), manage = try read("ManageViews.swift")
    let tools = try read("ToolsViews.swift"), components = try read("Components.swift")
    #expect(junk.contains(".valueMotion(screen)"))
    #expect(files.contains(".valueMotion([large.scanning, large.scanned])"))
    #expect(files.contains(".valueMotion([space.trail.isEmpty, space.scanning])"))
    for source in [junk, files, manage] { #expect(source.contains(".transition(.banner)")) }
    #expect(junk.contains(".transition(.reveal(animated: !reduceMotion"))
    #expect(manage.contains(".transition(.reveal(animated: !reduceMotion"))
    // 提示条在自己裁切的框里滑出，不从上面的栏滑过
    #expect(files.components(separatedBy: ".clipped()").count - 1 >= 2)
    // 审查退回过：动画只挂在真正变化的那一刻，不挂在整个页面上
    #expect(!manage.contains(".valueMotion(apps.uninstalling)"))
    #expect(!(try read("MainView.swift")).contains(".valueMotion(model.smartScan)"))
    #expect(tools.contains(".valueMotion([speed.running"))
    #expect(components.contains(".rollingNumber(trailing, value: trailingValue)"))
}

/// 不做动画时展开内容直接出现，不空等淡入；点击的动画比读数快。
@Test func revealAndClickMotionRespectReduceMotion() {
    #expect(PanelMotion.click(reduceMotion: true) == nil)
    #expect(PanelMotion.click(reduceMotion: false) != nil)
    #expect(JunkView.animatedExpandLimit == 200)
}
