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
        Gauge(value: v) { EmptyView() }
            .gaugeStyle(.linearCapacity)
            .tint((tone ?? Tone.load(v)).color)
            .accessibilityValue(Fmt.percent(v))
    }
}

// MARK: - 招牌元素：启动磁盘容量条，扫描后标出「可回收」部分

struct DiskCapacityBar: View {
    let total: UInt64
    let available: UInt64
    let reclaimable: UInt64?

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
                        Hatch().fill(Color.accentColor).frame(width: reclaimW)
                            .background(Color.accentColor.opacity(0.45))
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

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.headline)
            Spacer()
            if let trailing {
                Text(trailing).foregroundStyle(.secondary).monospacedDigit()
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

    @State private var showFailures = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: result.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(result.failures.isEmpty ? Color.green : Color.orange)
                Text(movedToTrash
                     ? L("已把 \(result.removed.count) 项（\(Fmt.bytes(result.freedBytes))）移到废纸篓", "Moved \(result.removed.count) items (\(Fmt.bytes(result.freedBytes))) to the Trash")
                     : L("已删除 \(result.removed.count) 项，释放 \(Fmt.bytes(result.freedBytes))", "Deleted \(result.removed.count) items, freed \(Fmt.bytes(result.freedBytes))"))
                    .monospacedDigit()
                Spacer()
                if !result.failures.isEmpty {
                    Button(showFailures ? L("收起", "Hide") : L("\(result.failures.count) 项没删掉", "\(result.failures.count) failed")) {
                        showFailures.toggle()
                    }
                    .buttonStyle(.link)
                }
                Button(action: onDismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(L("关闭提示", "Dismiss"))
            }
            if movedToTrash && !result.removed.isEmpty {
                Text(L("清空废纸篓后才会真正释放空间；在废纸篓里可以把它们放回原处。", "Space is freed when you empty the Trash. You can put items back from the Trash."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if showFailures {
                ForEach(result.failures, id: \.self) { f in
                    Text("\(Fmt.path(f.url)) — \(f.reason)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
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

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.trianglebadge.exclamationmark")
                .foregroundStyle(.orange)
            Text(L("有 \(unreadableCount) 个位置没有权限读取。开启「完全磁盘访问权限」后可以扫描到更多。",
                   "\(unreadableCount) locations couldn’t be read. Turn on Full Disk Access to scan them."))
            Spacer()
            Button(L("打开系统设置", "Open System Settings")) {
                NSWorkspace.shared.open(SystemSettings.fullDiskAccess)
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

/// 页面顶部的说明文字。
struct PageIntro: View {
    let text: String
    var body: some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
