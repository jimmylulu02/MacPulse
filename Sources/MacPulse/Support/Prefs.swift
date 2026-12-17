import AppKit
import Foundation
import Observation
import PulseCore

/// 界面语言。「跟随系统」时按系统首选语言判断是否中文。
enum AppLanguage: String, CaseIterable, Identifiable {
    case system, chinese, english
    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return L("跟随系统", "Match System")
        case .chinese: return "简体中文"
        case .english: return "English"
        }
    }
}

enum MenuBarMetric: String, CaseIterable, Identifiable {
    case none, cpu, memory
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return L("仅显示图标", "Icon Only")
        case .cpu: return L("CPU 占用", "CPU Usage")
        case .memory: return L("内存占用", "Memory Usage")
        }
    }
}

enum RemovalChoice: String, CaseIterable, Identifiable {
    case trash, delete
    var id: String { rawValue }
    var label: String {
        switch self {
        case .trash: return L("移到废纸篓（可恢复）", "Move to Trash (recoverable)")
        case .delete: return L("立即删除（无法恢复）", "Delete Immediately (cannot be undone)")
        }
    }
}

/// 全部用户设置，存 UserDefaults。@Observable：界面读到的属性变了会自动刷新。
@Observable
final class Prefs {
    @MainActor static let shared = Prefs()

    private let defaults = UserDefaults.standard

    var language: AppLanguage {
        didSet {
            defaults.set(language.rawValue, forKey: "language")
            applyLanguage()
        }
    }
    var showMenuBarExtra: Bool { didSet { defaults.set(showMenuBarExtra, forKey: "showMenuBarExtra") } }
    var menuBarMetric: MenuBarMetric { didSet { defaults.set(menuBarMetric.rawValue, forKey: "menuBarMetric") } }
    var accent: AccentChoice { didSet { defaults.set(accent.rawValue, forKey: "accent") } }
    /// 用户自己取的颜色，「#RRGGBB」；没取过是空字符串。
    var customAccentHex: String { didSet { defaults.set(customAccentHex, forKey: "customAccentHex") } }
    var accentNSColor: NSColor { accent.nsColor(customHex: customAccentHex) }
    /// 窗口可见时的刷新间隔（秒）。窗口都关着、只剩菜单栏时自动放慢到至少 5 秒。
    var refreshInterval: Double { didSet { defaults.set(refreshInterval, forKey: "refreshInterval") } }
    var removalChoice: RemovalChoice { didSet { defaults.set(removalChoice.rawValue, forKey: "removalChoice") } }
    var largeFileThresholdMB: Int { didSet { defaults.set(largeFileThresholdMB, forKey: "largeFileThresholdMB") } }

    /// 当前是否显示中文（由 language 推出来，供 L() 使用）。
    private(set) var isChinese: Bool = true

    /// 这次启动时系统菜单用的语言是不是中文（系统菜单只在启动时读一次）。
    @ObservationIgnored private(set) var menusAreChinese: Bool = true

    /// 换了语言、系统菜单还停在旧语言：要重新打开 MacPulse 才会跟着变。
    var menusNeedRelaunch: Bool { isChinese != menusAreChinese }

    static let refreshOptions: [Double] = [1, 2, 5]
    static let thresholdOptions: [Int] = [50, 100, 250, 500, 1000]

    private init() {
        // 系统菜单实际用的语言：系统在启动时按应用包里的语言（en、zh-Hans）和首选语言选好了，直接读它
        let launched = Bundle.main.preferredLocalizations.first
        language = AppLanguage(rawValue: defaults.string(forKey: "language") ?? "") ?? .system
        showMenuBarExtra = defaults.object(forKey: "showMenuBarExtra") as? Bool ?? true
        menuBarMetric = MenuBarMetric(rawValue: defaults.string(forKey: "menuBarMetric") ?? "") ?? .cpu
        let hex = defaults.string(forKey: "customAccentHex") ?? ""
        customAccentHex = AccentColor.parse(hex) == nil ? "" : hex
        // 选的是自定颜色、颜色却读不出来时，连选项一起回到跟随系统
        accent = AccentChoice.stored(defaults.string(forKey: "accent"), customHex: hex)
        // 只接受设置里提供的选项，别的值（手改 defaults、旧版本）一律回到默认
        let interval = defaults.double(forKey: "refreshInterval")
        refreshInterval = Self.refreshOptions.contains(interval) ? interval : 2
        removalChoice = RemovalChoice(rawValue: defaults.string(forKey: "removalChoice") ?? "") ?? .trash
        let threshold = defaults.integer(forKey: "largeFileThresholdMB")
        largeFileThresholdMB = Self.thresholdOptions.contains(threshold) ? threshold : 100
        applyLanguage()
        menusAreChinese = launched.map { $0.hasPrefix("zh") } ?? isChinese
    }

    /// 系统首选语言是不是中文。要读系统全局的设置：Locale.preferredLanguages 会先给出下面 applyLanguage
    /// 为本应用写的 AppleLanguages，从 English 改回「跟随系统」后就一直停在英文。
    static func systemIsChinese(global: [String]?, fallback: [String]) -> Bool {
        (global?.first ?? fallback.first ?? "en").hasPrefix("zh")
    }

    private func applyLanguage() {
        switch language {
        case .chinese: isChinese = true
        case .english: isChinese = false
        case .system:
            isChinese = Self.systemIsChinese(
                global: defaults.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String],
                fallback: Locale.preferredLanguages)
        }
        PulseLanguage.isChinese = isChinese
        // 系统提供的菜单（编辑、窗口等）跟随 AppleLanguages，重启应用后生效。
        switch language {
        case .system: defaults.removeObject(forKey: "AppleLanguages")
        case .chinese: defaults.set(["zh-Hans", "en"], forKey: "AppleLanguages")
        case .english: defaults.set(["en", "zh-Hans"], forKey: "AppleLanguages")
        }
    }

    var locale: Locale { Locale(identifier: isChinese ? "zh_CN" : "en_US") }
}

/// 双语文字：L("中文", "English")。任何线程可调用；切换语言时根视图用 .id(isChinese) 整体重建来刷新。
func L(_ zh: String, _ en: String) -> String {
    PulseLanguage.isChinese ? zh : en
}
