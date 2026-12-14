import SwiftUI

/// 面板的动效：都很短，只跟着数据变化和用户的操作走，打开面板本身不做动画（每天要开很多次）。
/// 打开「减弱动态效果」时换页只剩淡入淡出，数字和进度条直接变。
enum PanelMotion {
    /// 调试版可以把动画放慢几倍来检查（MACPULSE_SLOW_MOTION=10），正式版固定为 1。
    static let slowdown: Double = {
        #if DEBUG
        return slowdown(from: ProcessInfo.processInfo.environment["MACPULSE_SLOW_MOTION"])
        #else
        return 1
        #endif
    }()

    /// 放慢倍数：只接受 1～20 之间的有限数；写错、inf、nan 都按 1（不放慢），太大按 20。
    static func slowdown(from raw: String?) -> Double {
        guard let value = raw.flatMap({ Double($0) }), value.isFinite else { return 1 }
        return min(max(value, 1), 20)
    }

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

/// 面板里的一段内容放在一张圆角毛玻璃卡片上（像控制中心的模块）。
/// 卡片属于内容层，按 HIG 用系统标准材质，不用 Liquid Glass（玻璃只留给按钮）；
/// 打开「降低透明度」时换成不透明的底色。
struct PanelCard: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(reduceTransparency ? AnyShapeStyle(Color(nsColor: .controlBackgroundColor)) : AnyShapeStyle(.regularMaterial),
                        in: .rect(cornerRadius: 16, style: .continuous))
    }
}

extension View {
    func panelCard() -> some View { modifier(PanelCard()) }
}
