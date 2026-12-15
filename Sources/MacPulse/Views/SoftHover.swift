import SwiftUI

/// 鼠标停留的效果：柔柔地亮起来，离开时更慢地淡掉。从一项移到下一项时，前一项的余光和后一项的亮起叠在一起，不会一下子跳。
/// 这里只有透明度在变，没有位移和缩放，所以「减弱动态效果」打开时也照常。
enum HoverMotion {
    static func animation(entering: Bool) -> Animation {
        .easeInOut(duration: (entering ? 0.22 : 0.4) * PanelMotion.slowdown)
    }
}

/// 鼠标是否停在上面。命令行工具里没有 @State 宏插件，所以用 @StateObject。
@MainActor
final class HoverTracker: ObservableObject {
    @Published private(set) var inside = false

    func set(_ value: Bool) {
        guard value != inside else { return }
        withAnimation(HoverMotion.animation(entering: value)) { inside = value }
    }

    /// 面板收起时收不到「鼠标离开」，直接清掉，下次打开才不会还亮着。
    func reset() { inside = false }
}

/// 左侧目录一行的底：一块没有亮边的圆角毛玻璃。已选中的那一项本来就有底色，不再叠。
struct SidebarHoverGlass: View {
    let selected: Bool
    @StateObject private var hover = HoverTracker()
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        shape
            .fill(reduceTransparency ? AnyShapeStyle(.clear) : AnyShapeStyle(.thinMaterial))
            .overlay { shape.fill(.primary.opacity(0.08)) }
            .padding(.horizontal, 10)
            .opacity(hover.inside && !selected ? 1 : 0)
            .animation(HoverMotion.animation(entering: false), value: selected)
            .contentShape(Rectangle())
            .onHover { hover.set($0) }
            .onDisappear { hover.reset() }
    }
}

/// 菜单栏面板里的卡片和按钮：鼠标停在上面时整块微微变一点。画在内容底下，文字颜色不受影响。
private struct SoftHover<S: Shape>: ViewModifier {
    let shape: S
    let strength: Double
    @StateObject private var hover = HoverTracker()
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content
            .background { shape.fill(.primary.opacity(strength)).opacity(hover.inside && isEnabled ? 1 : 0) }
            .onHover { hover.set($0) }
            .onDisappear { hover.reset() }
    }
}

/// 玻璃按钮的底：鼠标停在上面时玻璃自己的颜色慢慢变一点。叠一层颜色不行，会被玻璃盖住。
/// tint 为 nil 是普通玻璃，给了颜色就是实心主按钮。
private struct HoverGlass<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color?
    @StateObject private var hover = HoverTracker()
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let lit = hover.inside && isEnabled
        let color = tint.map { lit ? $0.mix(with: .white, by: 0.12) : $0 }
            ?? (scheme == .dark ? Color.white : .black).opacity(lit ? 0.08 : 0)
        content
            .glassEffect(.regular.tint(color).interactive(isEnabled), in: shape)
            .onHover { hover.set($0) }
            .onDisappear { hover.reset() }
    }
}

extension View {
    func hoverGlass(_ shape: some Shape, tint: Color? = nil) -> some View {
        modifier(HoverGlass(shape: shape, tint: tint))
    }

    func softHover(_ shape: some Shape, strength: Double = 0.06) -> some View {
        modifier(SoftHover(shape: shape, strength: strength))
    }
}
