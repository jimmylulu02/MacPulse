import SwiftUI
import AppKit
import PulseCore

// MARK: - 状态颜色（一种颜色只表示一种意思：绿=正常，橙=注意，红=严重；都配文字或符号，不单靠颜色）

enum Tone {
    case ok, warning, critical, neutral

    var color: Color {
        switch self {
        case .ok: return .green
        case .warning: return .orange
        case .critical: return .red
        case .neutral: return .secondary
        }
    }

    var symbol: String {
        switch self {
        case .ok: return "checkmark.circle"
        case .warning: return "exclamationmark.triangle"
        case .critical: return "xmark.octagon"
        case .neutral: return "info.circle"
        }
    }

    /// 比例越高越差的指标（CPU、内存、磁盘）的分档。
    static func load(_ fraction: Double, warn: Double = 0.8, critical: Double = 0.95) -> Tone {
        fraction >= critical ? .critical : fraction >= warn ? .warning : .ok
    }
}

extension HealthIssue.Severity {
    var tone: Tone {
        switch self {
        case .critical: return .critical
        case .warning: return .warning
        case .info: return .neutral
        }
    }
}

// MARK: - 容量条（HIG gauges.md：capacity 样式，分档换色）

struct LevelBar: View {
    let value: Double
    var tone: Tone? = nil

    var body: some View {
        let v = min(1, max(0, value))
        // 不用系统的 Gauge：它在 macOS 上能用鼠标拖动，拖完就和旁边的数字对不上了
        let shape = RoundedRectangle(cornerRadius: 3, style: .continuous)
        shape.fill(.fill.secondary)
            .overlay(alignment: .leading) {
                GeometryReader { g in
                    Rectangle().fill((tone ?? Tone.load(v)).color).frame(width: g.size.width * v)
                }
            }
            .clipShape(shape)
            // 显示的百分比或颜色变了，长度和颜色一起平滑地变过去（减弱动态效果时直接变）
            .valueMotion("\(Fmt.percent(v)) \(tone ?? Tone.load(v))")
            .frame(height: 16)
            .accessibilityElement()
            .accessibilityValue(Fmt.percent(v))
    }
}

// MARK: - 招牌元素：启动磁盘容量条，扫描后标出「可回收」部分

struct DiskCapacityBar: View {
    let total: UInt64
    let available: UInt64
    let reclaimable: UInt64?
    @Environment(\.appAccent) private var accent

    var body: some View {
        let used = total > available ? total - available : 0
        let reclaim = min(reclaimable ?? 0, used)
        GeometryReader { geo in
            let w = geo.size.width
            let scale = total > 0 ? w / CGFloat(total) : 0
            let usedW = CGFloat(used - reclaim) * scale
            let reclaimW = max(reclaim > 0 ? 3 : 0, CGFloat(reclaim) * scale)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 7).fill(.fill.tertiary)
                HStack(spacing: 0) {
                    Rectangle().fill(Color.secondary.opacity(0.75)).frame(width: max(0, usedW))
                    if reclaim > 0 {
                        Hatch().fill(accent).frame(width: reclaimW)
                            .background(accent.opacity(0.45))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 7))
            }
        }
        .frame(height: 26)
        .accessibilityElement()
        .accessibilityLabel(L("启动磁盘", "Startup Disk"))
        .accessibilityValue(L("已用 \(Fmt.bytes(used))，可用 \(Fmt.bytes(available))", "\(Fmt.bytes(used)) used, \(Fmt.bytes(available)) available"))
    }
}

/// 斜线填充，用来标「可回收」。
struct Hatch: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let step: CGFloat = 8
        var x = rect.minX - rect.height
        while x < rect.maxX {
            p.move(to: CGPoint(x: x, y: rect.maxY))
            p.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            p.addLine(to: CGPoint(x: x + rect.height + step / 2, y: rect.minY))
            p.addLine(to: CGPoint(x: x + step / 2, y: rect.maxY))
            p.closeSubpath()
            x += step
        }
        return p
    }
}

// MARK: - 分组面板（像「系统设置」里的分组列表）

struct GroupPanel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .padding(.horizontal, 14)
            .background(.fill.quinary, in: RoundedRectangle(cornerRadius: 10))
    }
}

struct PanelRow<Content: View>: View {
    var showDivider = true
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) { content }
                .frame(minHeight: 38)
            if showDivider { Divider() }
        }
    }
}

struct SectionTitle: View {
    let title: String
    var trailing: String? = nil
    /// 右边数字对应的数值：给了就按变大变小决定往上还是往下滚。
    var trailingValue: Double? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.headline)
            Spacer()
            if let trailing {
                // 右边的数字变了按位滚动；固定的文字不变，不会动
                Text(trailing).foregroundStyle(.secondary).monospacedDigit().rollingNumber(trailing, value: trailingValue)
            }
        }
    }
}

// MARK: - 扫描进度

struct ScanProgressView: View {
    let title: String
    let progress: ScanProgress?
    var onCancel: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 14) {
            if let f = progress?.fractionCompleted {
                ProgressView(value: f) { Text(progress?.phase ?? title) }
                    .frame(maxWidth: 420)
            } else {
                ProgressView { Text(progress?.phase ?? title) }
                    .progressViewStyle(.linear)
                    .frame(maxWidth: 420)
            }
            if let p = progress {
                Text(L("已找到 \(Fmt.bytes(p.bytesFound))", "\(Fmt.bytes(p.bytesFound)) found"))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                if let path = p.currentPath {
                    Text(path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 420)
                }
            }
            if let onCancel {
                Button(L("停止", "Stop"), action: onCancel)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 删除结果提示（在界面里反馈，不弹窗：HIG feedback.md）

struct RemovalBanner: View {
    let result: RemovalResult
    var movedToTrash = true
    var onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: result.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(result.failures.isEmpty ? Color.green : Color.orange)
                Text(movedToTrash
                     ? L("已将 \(result.removed.count) 项（\(Fmt.bytes(result.freedBytes))）移到废纸篓", "Moved \(result.removed.count) items (\(Fmt.bytes(result.freedBytes))) to the Trash")
                     : L("已删除 \(result.removed.count) 项，释放 \(Fmt.bytes(result.freedBytes))", "Deleted \(result.removed.count) items, freed \(Fmt.bytes(result.freedBytes))"))
                    .monospacedDigit()
                Spacer()
                Button(action: onDismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(L("关闭提示", "Dismiss"))
            }
            if movedToTrash && !result.removed.isEmpty {
                Text(L("清空废纸篓后才会释放空间", "Space is freed when you empty the Trash"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if !result.failures.isEmpty {
                DisclosureGroup(L("\(result.failures.count) 项无法删除", "\(result.failures.count) items could not be removed")) {
                    ForEach(result.failures, id: \.self) { f in
                        Text("\(Fmt.path(f.url)) — \(f.reason)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(12)
        .background(.fill.quinary, in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - 权限提示

struct FullDiskAccessBanner: View {
    let unreadableCount: Int
    /// 确定没开时才给「去开启」的按钮；已经开了还读不了的是别的原因。
    let offersAccess: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.trianglebadge.exclamationmark")
                .foregroundStyle(.orange)
            Text(L("\(unreadableCount) 个位置无法读取", "\(unreadableCount) locations could not be read"))
            Spacer()
            if offersAccess {
                Button(L("开启完全磁盘访问权限", "Turn On Full Disk Access")) {
                    NSWorkspace.shared.open(SystemSettings.fullDiskAccess)
                }
            }
        }
        .padding(12)
        .background(.fill.quinary, in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - 文件图标和访达

struct FileIcon: View {
    let url: URL
    var size: CGFloat = 18

    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
            .resizable()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

enum Finder {
    static func reveal(_ urls: [URL]) {
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }
}
