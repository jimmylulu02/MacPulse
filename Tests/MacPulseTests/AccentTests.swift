import SwiftUI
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
@Test func viewsAvoidTheSystemAccentAndLinkStyle() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/MacPulse/Views")
    for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains("accentColor") && !text.contains(".buttonStyle(.link)"), "\(file.lastPathComponent)")
    }
}

/// 三个场景都要把配色传下去，漏一个那边就一直是系统颜色。
@Test func everySceneAppliesTheAccent() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let text = try String(contentsOf: root.appendingPathComponent("Sources/MacPulse/MacPulseApp.swift"), encoding: .utf8)
    for scene in ["MainView()", "SettingsView()", "MenuBarPanel()"] {
        let start = try #require(text.range(of: scene), "\(scene)")
        #expect(text[start.upperBound...].prefix(160).contains(".modifier(AppAccent("), "\(scene)")
    }
}

@Test func linkTextIsReadableInEveryPreset() throws {
    for choice in AccentChoice.swatches.map({ ($0, "") }) + [(.custom, "#BFBFBF"), (.custom, "#808080")] {
        let color = AccentColor.text(choice.0.nsColor(customHex: choice.1))
        for (name, dark) in [(NSAppearance.Name.aqua, false), (.darkAqua, true)] {
            var l = 0.0
            try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance { l = AccentColor.luminance(color) }
            #expect(dark ? l >= 0.24 : l <= 0.181, "\(choice) \(name.rawValue) \(l)")
        }
    }
}

@Test func buttonTextAndStoredChoice() {
    #expect(AccentColor.needsDarkText(luminance: 0.352, custom: true))      // #A0A0A0
    #expect(!AccentColor.needsDarkText(luminance: 0.21, custom: true))      // 蓝色
    #expect(!AccentColor.needsDarkText(luminance: 0.44, custom: false))     // 系统橙色
    #expect(AccentChoice.stored("custom", customHex: "") == .system)
    #expect(AccentChoice.stored("custom", customHex: "#A0A0A0") == .custom)
    #expect(AccentChoice.stored("nope", customHex: "") == .system)
}

/// 系统的 Gauge 在 macOS 上能用鼠标拖动，只用来显示的条不能用它。
@Test func levelBarsCannotBeDragged() throws {
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/MacPulse")
    let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
    for case let file as URL in files where file.pathExtension == "swift" {
        #expect(!(try String(contentsOf: file, encoding: .utf8)).contains(#/Gauge\s*[({]/#), "\(file.lastPathComponent)")
    }
}

/// 条的长度要和数值一致：半满时左边是颜色，右边是底色。
@MainActor
@Test func levelBarFillsToItsValue() throws {
    func pixel(_ value: Double, at x: Double) throws -> NSColor {
        let renderer = ImageRenderer(content: LevelBar(value: value, tone: .critical).frame(width: 200))
        let image = try #require(renderer.cgImage)
        let rep = NSBitmapImageRep(cgImage: image)
        return try #require(rep.colorAt(x: Int(x * Double(rep.pixelsWide)), y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
    }
    func isFilled(_ value: Double, at x: Double) throws -> Bool {
        let c = try pixel(value, at: x)
        return c.alphaComponent > 0.9 && c.redComponent > c.blueComponent + 0.2
    }
    #expect(try isFilled(0.5, at: 0.45))
    #expect(try !isFilled(0.5, at: 0.55))
    #expect(try isFilled(1, at: 0.95))
    #expect(try !isFilled(0, at: 0.05))
}
