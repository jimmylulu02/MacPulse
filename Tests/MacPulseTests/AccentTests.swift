import AppKit
import Foundation
import Testing
@testable import MacPulse

@Test func accentHexRoundTripsAndRejectsBadText() {
    #expect(AccentColor.parse("#12AB9F").flatMap(AccentColor.hex) == "#12AB9F")
    for bad in ["", "12AB9F", "#12AB9", "#12AB9FF", "#GGGGGG", "#+1AB9F"] { #expect(AccentColor.parse(bad) == nil) }
}

@Test func extremeCustomColorsStayVisible() {
    #expect(AccentColor.luminance(AccentColor.adjusted(.black, dark: true)) >= AccentColor.darkModeMinimum)
    #expect(AccentColor.luminance(AccentColor.adjusted(.white, dark: false)) <= AccentColor.lightModeMaximum)
}

/// 系统强调色和系统链接样式不跟用户选的配色走，界面代码里不能直接用。
@Test func viewsUseTheChosenAccent() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/MacPulse/Views")
    for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains("accentColor") && !text.contains(".buttonStyle(.link)"), "\(file.lastPathComponent)")
    }
}
