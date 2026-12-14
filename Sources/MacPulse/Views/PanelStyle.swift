import SwiftUI

/// 菜单栏面板的背景样式。样稿阶段用偏好设置切换，挑定后只留一种：
/// defaults write com.macpulse.app panelGlassStyle system|frosted|cards
enum PanelGlassStyle: String {
    /// 系统默认的面板背景，只有按钮是玻璃
    case system
    /// 整块面板换成更通透的毛玻璃（能看到后面的桌面）
    case frosted
    /// 每一段内容放在一张毛玻璃卡片上（像控制中心的模块）
    case cards

    static var current: PanelGlassStyle {
        PanelGlassStyle(rawValue: UserDefaults.standard.string(forKey: "panelGlassStyle") ?? "") ?? .system
    }
}

/// 面板的动效：都很短，只跟着数据变化和用户的操作走，打开面板本身不做动画（每天要开很多次）。
/// 打开「减弱动态效果」时换页只剩淡入淡出，数字和进度条直接变。
enum PanelMotion {
    /// 调试版可以把动画放慢几倍来检查（MACPULSE_SLOW_MOTION=10），正式版固定为 1。
    static let slowdown: Double = {
        #if DEBUG
        return max(1, Double(ProcessInfo.processInfo.environment["MACPULSE_SLOW_MOTION"] ?? "") ?? 1)
        #else
        return 1
        #endif
    }()

    /// 换页：0.35 秒平滑曲线，不回弹。
    static func page(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.15 * slowdown) : .smooth(duration: 0.35 * slowdown)
    }

    /// 换页时旧页淡出：0.12 秒，比新页进来快。
    static var exit: Animation { .easeOut(duration: 0.12 * slowdown) }

    /// 数字、进度条跟着新读数变：0.4 秒减速曲线。
    static func value(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.4 * slowdown)
    }
}

/// 「通透」样式：把面板窗口的背景换成超薄材质；打开「降低透明度」时保持系统默认（不透明）。
struct PanelWindowBackground: ViewModifier {
    let style: PanelGlassStyle
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        if style == .frosted && !reduceTransparency {
            content.containerBackground(.ultraThinMaterial, for: .window)
        } else {
            content
        }
    }
}
