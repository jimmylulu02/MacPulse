import SwiftUI
import AppKit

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

    /// 点击后的变化（展开、关掉提示条、清除记录）：0.25 秒平滑，比读数快，和访达、系统设置的手感一样。
    static func click(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .smooth(duration: 0.25 * slowdown)
    }
}

private struct LiveReadingsKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// 读数所在的窗口（主窗口、菜单栏面板）现在看不看得见。
    /// 关上、最小化、被完全挡住时为 false：读数直接换成新值，不做滚动和渐变。
    /// SwiftUI 不会销毁关上的窗口，里面的数字照样每次都逐帧在 CPU 上画；滚动时每一帧字形的大小、模糊都不同，
    /// 系统的字形缓存会越攒越多（一直开着能到两三百 MB）。看得见时的动画和以前一模一样。
    var liveReadings: Bool {
        get { self[LiveReadingsKey.self] }
        set { self[LiveReadingsKey.self] = newValue }
    }
}

/// 主窗口和面板共用的读数动效：显示出来的值（文字）变了才动，没变不做动画，省 CPU。
struct ValueMotion<V: Equatable>: ViewModifier {
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.liveReadings) private var live

    func body(content: Content) -> some View {
        content.animation(PanelMotion.value(reduceMotion: reduceMotion || !live), value: value)
    }
}

extension View {
    /// 进度条、颜色、图表跟着新读数平滑地变过去（0.4 秒减速）；减弱动态效果时直接变。
    func valueMotion<V: Equatable>(_ value: V) -> some View { modifier(ValueMotion(value: value)) }

    /// 文字里的数字按位滚动到新值，和面板一样。给了 value 时按增减决定往上还是往下滚。
    func rollingNumber(_ text: String, value: Double? = nil) -> some View {
        modifier(RollingNumber(text: text, value: value))
    }
}

struct RollingNumber: ViewModifier {
    let text: String
    let value: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.liveReadings) private var live

    func body(content: Content) -> some View {
        // 窗口看不见时和「减弱动态效果」一样直接换
        let still = reduceMotion || !live
        content
            .contentTransition(Self.transition(for: text, value: value, reduceMotion: still))
            .animation(PanelMotion.value(reduceMotion: still), value: text)
    }

    /// 带数字的文字按位滚动；不带数字的文字（「正常」「偏高」）只淡入淡出；减弱动态效果时直接换。
    static func transition(for text: String, value: Double?, reduceMotion: Bool) -> ContentTransition {
        if reduceMotion { return .identity }
        guard text.contains(where: \.isNumber) else { return .opacity }
        return value.map { .numericText(value: $0) } ?? .numericText()
    }
}

extension PanelMotion {
    /// 系统设置里「减弱动态效果」现在是否打开（在视图之外、按钮动作里用）。
    @MainActor static var systemReduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

/// 后台结果回来时改状态用（删完一行、卸载完成）：和读数一样 0.4 秒减速；减弱动态效果时直接变。
@MainActor func withReadingMotion<Result>(_ body: () throws -> Result) rethrows -> Result {
    try withAnimation(PanelMotion.value(reduceMotion: PanelMotion.systemReduceMotion), body)
}

/// 用户点击后改状态用：0.25 秒平滑；减弱动态效果时直接变。
@MainActor func withClickMotion<Result>(_ body: () throws -> Result) rethrows -> Result {
    try withAnimation(PanelMotion.click(reduceMotion: PanelMotion.systemReduceMotion), body)
}

extension AnyTransition {
    /// 删除完成提示条、警告这类插在内容上方的条：从上方滑入并淡入，下面的内容跟着平滑下移（像系统设置里的提示）。
    static var banner: AnyTransition { .move(edge: .top).combined(with: .opacity) }

    /// 展开、收起的内容（像访达展开文件夹）：展开时先让出空间，内容随后淡入，不和下面还在移动的行叠在一起；
    /// 收起时内容先快速淡出，空间再合上。不做动画时（减弱动态效果、内容太多）直接出现和消失，不空等。
    static func reveal(animated: Bool) -> AnyTransition {
        guard animated else { return .identity }
        return .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.15 * PanelMotion.slowdown).delay(0.1 * PanelMotion.slowdown)),
                           removal: .opacity.animation(PanelMotion.exit))
    }
}

/// 面板里的一段内容放在一张圆角毛玻璃卡片上（像控制中心的模块）。
/// 卡片属于内容层，按 HIG 用系统标准材质，不用 Liquid Glass（玻璃只留给按钮）；
/// 打开「降低透明度」时换成不透明的底色。
struct PanelCard: ViewModifier {
    /// 面板里卡片和大按钮共用的圆角。
    static let cornerRadius: CGFloat = 16
    static let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .softHover(Self.shape)
            .background(reduceTransparency ? AnyShapeStyle(Color(nsColor: .controlBackgroundColor)) : AnyShapeStyle(.regularMaterial),
                        in: Self.shape)
    }
}

/// 面板里三个大按钮的样子：和卡片同一个圆角的玻璃。
/// 系统的 .glass 按钮样式不理会 buttonBorderShape 给的圆角（写 12 或 16，画出来都是 8 左右），所以自己画形状。
struct PanelButtonStyle: ButtonStyle {
    /// 高度要大于圆角的两倍，不然两头会变成半圆，看起来和卡片的圆角不一样。
    static let height: CGFloat = 40

    var prominent = false
    var morph: Morph? = nil

    /// 换页时变形成子页返回按钮用的玻璃 ID（id 为 nil 时不变形）。
    struct Morph {
        let id: AppModel.PanelPage?
        let namespace: Namespace.ID
        let transition: GlassEffectTransition
    }

    func makeBody(configuration: Configuration) -> some View {
        PanelButtonBody(label: configuration.label, pressed: configuration.isPressed, prominent: prominent, morph: morph)
    }
}

private struct PanelButtonBody<Label: View>: View {
    let label: Label
    let pressed: Bool
    let prominent: Bool
    let morph: PanelButtonStyle.Morph?
    @Environment(\.self) private var environment

    var body: some View {
        let accent = environment.appAccent
        let enabled = environment.isEnabled
        let base = label
            .lineLimit(1)
            .foregroundStyle(prominent ? textOnAccent(accent) : .primary)
            .frame(maxWidth: .infinity)
            .frame(height: PanelButtonStyle.height)
            .contentShape(PanelCard.shape)
            .contentShape(.focusEffect, PanelCard.shape)
            .hoverGlass(PanelCard.shape, tint: prominent ? accent : nil)
        Group {
            if let morph {
                base.glassEffectID(morph.id, in: morph.namespace).glassEffectTransition(morph.transition)
            } else {
                base
            }
        }
        .opacity(enabled ? (pressed ? 0.8 : 1) : 0.5)
    }

    /// 底色太亮（黄色、浅色）时用黑字。
    private func textOnAccent(_ accent: Color) -> Color {
        let c = accent.resolve(in: environment)
        let l = 0.2126 * Double(c.linearRed) + 0.7152 * Double(c.linearGreen) + 0.0722 * Double(c.linearBlue)
        return AccentColor.needsDarkText(luminance: l, custom: environment.accentIsCustom) ? .black : .white
    }
}

/// 面板里的小玻璃按钮（「测速」、返回）。自己画是为了让悬停的亮光画在玻璃里面。
struct SmallGlassButtonStyle<S: Shape>: ButtonStyle {
    let shape: S
    let size: CGSize?
    let morph: PanelButtonStyle.Morph

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, size == nil ? 10 : 0)
            .frame(width: size?.width, height: size?.height ?? 22)
            .contentShape(shape)
            .contentShape(.focusEffect, shape)
            .hoverGlass(shape)
            .glassEffectID(morph.id, in: morph.namespace)
            .glassEffectTransition(morph.transition)
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

extension View {
    func panelCard() -> some View { modifier(PanelCard()) }
}
