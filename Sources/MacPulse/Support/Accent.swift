import AppKit
import SwiftUI

/// 配色：整个 App 的按钮、图表、选中项都用这一种颜色。
/// 前几项是 macOS「外观」里的同一组颜色；custom 是用户自己取的颜色（存在 Prefs.customAccentHex）。
enum AccentChoice: String, CaseIterable, Identifiable {
    case system, blue, purple, pink, red, orange, yellow, green, graphite, custom
    var id: String { rawValue }

    /// 设置里排成一行的色块（自选颜色另有取色器）。
    static let swatches: [AccentChoice] = allCases.filter { $0 != .custom }

    static func stored(_ raw: String?, customHex: String) -> AccentChoice {
        let choice = raw.flatMap(AccentChoice.init(rawValue:)) ?? .system
        return choice == .custom && AccentColor.parse(customHex) == nil ? .system : choice
    }

    var label: String {
        switch self {
        case .system: return L("跟随系统", "Match System")
        case .blue: return L("蓝色", "Blue")
        case .purple: return L("紫色", "Purple")
        case .pink: return L("粉色", "Pink")
        case .red: return L("红色", "Red")
        case .orange: return L("橙色", "Orange")
        case .yellow: return L("黄色", "Yellow")
        case .green: return L("绿色", "Green")
        case .graphite: return L("石墨色", "Graphite")
        case .custom: return L("自定颜色", "Custom")
        }
    }

    /// customHex 只有 custom 用得到；读不出来（手改过设置）时按跟随系统。
    func nsColor(customHex: String) -> NSColor {
        switch self {
        case .system: return .controlAccentColor
        case .blue: return .systemBlue
        case .purple: return .systemPurple
        case .pink: return .systemPink
        case .red: return .systemRed
        case .orange: return .systemOrange
        case .yellow: return .systemYellow
        case .green: return .systemGreen
        case .graphite: return .systemGray
        case .custom: return AccentColor.parse(customHex).map(AccentColor.visible) ?? .controlAccentColor
        }
    }
}

enum AccentColor {
    /// 「#RRGGBB」→ 颜色；格式不对返回 nil。
    static func parse(_ hex: String) -> NSColor? {
        guard hex.utf8.count == 7, hex.hasPrefix("#"), hex.dropFirst().allSatisfy(\.isHexDigit),
              let v = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255,
                       blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    /// 颜色 →「#RRGGBB」。取色器可能给出 sRGB 以外的颜色，先转成 sRGB 并夹到 0～1。
    static func hex(_ color: NSColor) -> String? {
        guard let c = color.usingColorSpace(.sRGB) else { return nil }
        let parts = [c.redComponent, c.greenComponent, c.blueComponent].map { Int((min(1, max(0, $0)) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", parts[0], parts[1], parts[2])
    }

    /// 相对亮度（WCAG），0 是黑，1 是白。
    static func luminance(_ color: NSColor) -> Double {
        guard let c = color.usingColorSpace(.sRGB) else { return 0 }
        func linear(_ v: CGFloat) -> Double {
            let v = Double(min(1, max(0, v)))
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
    }

    /// 自选颜色可能是近黑或近白，直接用会和窗口底色混在一起：深色界面里调亮、浅色界面里调暗，到看得见为止。
    static let darkModeMinimum = 0.09
    static let lightModeMaximum = 0.65

    static func visible(_ color: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            adjusted(color, dark: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        }
    }

    /// 链接文字用的配色：比图形要求高，浅色界面里压暗、深色界面里提亮，对比度达到 4.5:1。
    static func text(_ color: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            var resolved = color
            appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) ?? color }
            return adjusted(resolved, dark: dark, minimum: 0.25, maximum: 0.18)
        }
    }

    static func adjusted(_ color: NSColor, dark: Bool, minimum: Double = darkModeMinimum,
                         maximum: Double = lightModeMaximum) -> NSColor {
        let target: NSColor = dark ? .white : .black
        for step in 0...20 {
            guard let c = color.usingColorSpace(.sRGB)?.blended(withFraction: CGFloat(step) / 20, of: target) else { return color }
            let l = luminance(c)
            if dark ? l >= minimum : l <= maximum { return c }
        }
        return color
    }

    /// 实心按钮上的文字：系统那几种颜色和系统按钮一致，只有黄色用黑字；
    /// 自选颜色没有现成的搭配，白字对比度不到 3:1 就换黑字。
    static func needsDarkText(luminance: Double, custom: Bool) -> Bool { luminance > (custom ? 0.3 : 0.55) }

    /// 双线图的第二条线：平时用橙色；配色本身接近橙色（红、橙、黄）时换成蓝色，两条线才分得开。
    static func usesBlueCompanion(_ color: NSColor) -> Bool {
        guard let c = color.usingColorSpace(.sRGB), c.saturationComponent > 0.2 else { return false }
        return c.hueComponent < 0.18 || c.hueComponent > 0.94
    }
}

private struct AppAccentKey: EnvironmentKey {
    static let defaultValue = Color.accentColor
}

private struct AccentCompanionKey: EnvironmentKey {
    static let defaultValue = Color.orange
}

private struct AccentTextKey: EnvironmentKey {
    static let defaultValue = Color.accentColor
}

private struct AccentIsCustomKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 链接文字的颜色：配色调到读得清为止。
    var accentText: Color {
        get { self[AccentTextKey.self] }
        set { self[AccentTextKey.self] = newValue }
    }
    var accentIsCustom: Bool {
        get { self[AccentIsCustomKey.self] }
        set { self[AccentIsCustomKey.self] = newValue }
    }
    /// 用户选的配色。代码里不要直接用 Color.accentColor，那是系统的强调色，不跟设置走。
    var appAccent: Color {
        get { self[AppAccentKey.self] }
        set { self[AppAccentKey.self] = newValue }
    }
    /// 双线图里第二条线的颜色。
    var accentCompanion: Color {
        get { self[AccentCompanionKey.self] }
        set { self[AccentCompanionKey.self] = newValue }
    }
}

/// 链接样子的按钮。系统的 .link 样式固定用系统强调色，不跟配色走。
struct AccentLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { AccentLinkLabel(configuration: configuration) }
}

private struct AccentLinkLabel: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.accentText) private var accent

    var body: some View {
        configuration.label
            .foregroundStyle(accent)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
            .pointerStyle(.link)
    }
}

/// 加在每个场景（主窗口、设置、菜单栏面板）的最外层。
struct AppAccent: ViewModifier {
    let prefs: Prefs
    /// 菜单栏面板传 false：在那里设 tint 会把「测速」这类普通玻璃按钮也涂成实心。
    var tints = true

    func body(content: Content) -> some View {
        let color = prefs.accentNSColor
        content
            .environment(\.appAccent, Color(nsColor: color))
            .environment(\.accentText, Color(nsColor: AccentColor.text(color)))
            .environment(\.accentIsCustom, prefs.accent == .custom)
            .environment(\.accentCompanion, AccentColor.usesBlueCompanion(color) ? .blue : .orange)
            // 跟随系统时不设，控件保持系统原样
            .tint(tints && prefs.accent != .system ? Color(nsColor: color) : nil)
    }
}
