import SwiftUI
import Testing
@testable import MacPulse

/// 调试用的放慢倍数：只接受 1～20 之间的有限数（Codex 审查：inf 会让动画永远放不完）。
@Test(arguments: [
    (nil, 1.0), ("", 1.0), ("abc", 1.0), ("inf", 1.0), ("-inf", 1.0), ("nan", 1.0),
    ("0", 1.0), ("-5", 1.0), ("0.5", 1.0), ("1", 1.0), ("8", 8.0), ("20", 20.0), ("1e9", 20.0),
] as [(String?, Double)])
func slowMotionFactorIsFiniteAndBounded(raw: String?, expected: Double) {
    let value = PanelMotion.slowdown(from: raw)
    #expect(value.isFinite)
    #expect(value == expected, "\(raw ?? "nil")")
}

/// 打开「减弱动态效果」时，数字和进度条不做动画，换页只剩 0.15 秒的淡入淡出；平时换页 0.35 秒、旧页 0.12 秒淡出、读数 0.4 秒。
@Test func panelAnimationsHaveTheIntendedTiming() {
    let k = PanelMotion.slowdown
    #expect(PanelMotion.value(reduceMotion: true) == nil)
    #expect(PanelMotion.value(reduceMotion: false) == .easeOut(duration: 0.4 * k))
    #expect(PanelMotion.page(reduceMotion: true) == .easeOut(duration: 0.15 * k))
    #expect(PanelMotion.page(reduceMotion: false) == .smooth(duration: 0.35 * k))
    #expect(PanelMotion.exit == .easeOut(duration: 0.12 * k))
}
