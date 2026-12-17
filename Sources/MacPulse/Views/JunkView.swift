import SwiftUI
import PulseCore

struct JunkView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppModel.self) private var model
    @Environment(Prefs.self) private var prefs
    private var junk: JunkModel { model.junk }
    private var ui: UIState { model.ui }

    /// 看到的是哪一屏：清理中仍算结果页，开始和结束清理不整页淡入淡出。
    private var screen: JunkModel.Phase { junk.phase == .cleaning ? .results : junk.phase }

    var body: some View {
        // 未扫描 / 扫描中 / 结果三屏之间淡入淡出（只在换屏时动，扫描进度更新不动）
        ZStack {
            switch screen {
            case .idle:
                idle.transition(.opacity)
            case .scanning:
                ScanProgressView(title: L("正在扫描系统垃圾…", "Scanning for junk…"), progress: junk.progress) { junk.cancel() }
                    .transition(.opacity)
            case .results, .cleaning:
                results.transition(.opacity)
            }
        }
        .valueMotion(screen)
        .toolbar {
            if junk.phase == .results || junk.phase == .cleaning {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await junk.scan() } } label: {
                        Label(L("重新扫描", "Rescan"), systemImage: "arrow.clockwise")
                    }
                    .disabled(junk.phase == .cleaning)
                }
                ToolbarSpacer(.fixed)
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        let job = junk.prepareClean(choice: prefs.removalChoice)
                        guard !job.items.isEmpty else { return }
                        if job.items.contains(where: { $0.category == .trash }) || job.choice == .delete {
                            ui.junkConfirmPermanent = true
                        } else {
                            Task { await junk.clean(job) }
                        }
                    } label: {
                        Text(junk.phase == .cleaning ? L("正在清理…", "Cleaning…") : L("清理 \(Fmt.bytes(junk.selectedSize))", "Clean \(Fmt.bytes(junk.selectedSize))"))
                            .monospacedDigit()
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(junk.selected.isEmpty || junk.phase == .cleaning)
                }
            } else if junk.phase == .idle {
                ToolbarItem(placement: .primaryAction) {
                    Button(L("扫描", "Scan")) { Task { await junk.scan() } }
                        .buttonStyle(.glassProminent)
                }
            }
        }
        .confirmationDialog(confirmTitle, isPresented: Bindable(ui).junkConfirmPermanent) {
            Button(L("删除", "Delete"), role: .destructive) {
                if let job = junk.pendingClean { Task { await junk.clean(job) } }
            }
            Button(L("取消", "Cancel"), role: .cancel) { junk.pendingClean = nil }
        } message: {
            Text(confirmMessage)
        }
    }

    /// 按实际动作分开算：永久删除的部分 / 移到废纸篓的部分。
    private var pendingSplit: (permanent: UInt64, toTrash: UInt64) {
        let items = junk.pendingClean?.items ?? []
        let deleteAll = junk.pendingClean?.choice == .delete
        let permanent = items.filter { deleteAll || $0.category == .trash }.reduce(UInt64(0)) { $0 + $1.size }
        let total = items.reduce(UInt64(0)) { $0 + $1.size }
        return (permanent, total - permanent)
    }

    private var confirmTitle: String {
        let size = Fmt.bytes(pendingSplit.permanent)
        return L("永久删除 \(size) 的文件？", "Delete \(size) of files permanently?")
    }

    private var confirmMessage: String {
        let rest = pendingSplit.toTrash
        let base = L("这些文件将被永久删除，无法恢复。", "These files will be deleted permanently. This action cannot be undone.")
        guard rest > 0 else { return base }
        return base + L("其余 \(Fmt.bytes(rest)) 将移到废纸篓。", " The remaining \(Fmt.bytes(rest)) will be moved to the Trash.")
    }

    private var idle: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                GroupPanel {
                    ForEach(Array(JunkCategory.allCases.enumerated()), id: \.element) { index, c in
                        PanelRow(showDivider: index < JunkCategory.allCases.count - 1) {
                            Image(systemName: symbol(for: c)).frame(width: 20).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(c.title)
                                Text(c.detail).font(.callout).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 6)
                            Spacer()
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button(L("开始扫描", "Start Scan")) { Task { await junk.scan() } }
                        .controlSize(.large)
                    Spacer()
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 18)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
    }

    private var results: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // 提示条在自己的框里从上方滑出，不压到别的内容上
                // 没有提示条时这一格高度为 0，下面用负间距抵掉，顶部不多出空白
                VStack(spacing: 0) {
                    if let r = junk.lastRemoval {
                        RemovalBanner(result: r, movedToTrash: junk.lastRemovalMovedToTrash) { withClickMotion { junk.lastRemoval = nil } }
                            .padding(.bottom, 16)
                            .transition(.banner)
                    }
                }
                .frame(maxWidth: .infinity)
                .clipped()
                .padding(.bottom, -16)
                if let r = junk.result {
                    let found = L("共找到 \(Fmt.bytes(r.totalSize))", "\(Fmt.bytes(r.totalSize)) found")
                    let selected = L("已选 \(Fmt.bytes(junk.selectedSize))", "\(Fmt.bytes(junk.selectedSize)) selected")
                    HStack(alignment: .firstTextBaseline) {
                        Text(found)
                            .font(.title2.bold()).monospacedDigit()
                            .rollingNumber(found, value: Double(r.totalSize))
                        Spacer()
                        Text(selected)
                            .foregroundStyle(.secondary).monospacedDigit()
                            .rollingNumber(selected, value: Double(junk.selectedSize))
                    }
                    if !r.issues.isEmpty {
                        FullDiskAccessBanner(unreadableCount: r.issues.count, offersAccess: model.security?.fullDiskAccess == false)
                    }
                    let categories = JunkCategory.allCases.filter { !r.items(in: $0).isEmpty }
                    GroupPanel {
                        if categories.isEmpty {
                            PanelRow(showDivider: false) {
                                Label(L("未找到可清理的文件", "No junk found"), systemImage: Tone.ok.symbol).foregroundStyle(.secondary)
                            }
                            .transition(.opacity)
                        }
                        ForEach(Array(categories.enumerated()), id: \.element) { index, c in
                            categoryBlock(c, items: r.items(in: c), last: index == categories.count - 1)
                                .transition(.opacity)
                        }
                    }
                    // 清理后整类删光时，这一块淡出，下面的跟着收上来
                    .valueMotion(categories)
                }
            }
            // 删除结果提示条出现、关闭时从上方滑入滑出
            .valueMotion(junk.lastRemoval != nil)
            .padding(.horizontal, 26)
            .padding(.vertical, 18)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
        }
        .disabled(junk.phase == .cleaning)
    }

    /// 一类里超过这么多项时展开不做动画（几百行一起排版会卡）。
    static let animatedExpandLimit = 200

    private func categoryBlock(_ c: JunkCategory, items: [JunkItem], last: Bool) -> some View {
        let isOpen = ui.junkExpanded.contains(c)
        let total = items.reduce(0) { $0 + $1.size }
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Toggle(isOn: Binding(
                    get: { junk.selectionState(of: c) ?? true },
                    set: { junk.setCategory(c, selected: $0) })) { EmptyView() }
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .accessibilityLabel(L("选择全部\(c.title)", "Select all \(c.title)"))
                Button {
                    // 项目太多（几百行一起排版）时直接展开，不做动画
                    if items.count > Self.animatedExpandLimit {
                        ui.junkExpanded.formSymmetricDifference([c])
                    } else {
                        withClickMotion { ui.junkExpanded.formSymmetricDifference([c]) }
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: symbol(for: c)).frame(width: 20).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.title)
                            Text(L("\(items.count) 项 · \(c.detail)", "\(items.count) items · \(c.detail)"))
                                .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Text(Fmt.bytes(total)).fontWeight(.semibold).monospacedDigit()
                            .rollingNumber(Fmt.bytes(total), value: Double(total))
                        Image(systemName: "chevron.right")
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(isOpen ? L("收起明细", "Collapse") : L("展开明细", "Expand"))
            }
            .padding(.vertical, 8)
            if isOpen {
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        Divider().padding(.leading, 30)
                        HStack(spacing: 10) {
                            Toggle(isOn: Binding(
                                get: { junk.selected.contains(item.id) },
                                set: { if $0 { junk.selected.insert(item.id) } else { junk.selected.remove(item.id) } })) { EmptyView() }
                                .toggleStyle(.checkbox)
                                .labelsHidden()
                                .accessibilityLabel(item.name)
                            FileIcon(url: item.url, size: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name).lineLimit(1)
                                Text(Fmt.path(item.url)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Text(Fmt.bytes(item.size)).monospacedDigit().foregroundStyle(.secondary)
                        }
                        .padding(.leading, 30)
                        .padding(.vertical, 5)
                        .contextMenu {
                            Button(L("在访达中显示", "Show in Finder")) { Finder.reveal([item.url]) }
                        }
                    }
                }
                .padding(.bottom, 6)
                .transition(.reveal(animated: !reduceMotion && items.count <= Self.animatedExpandLimit))
            }
            if !last { Divider() }
        }
    }

    private func symbol(for c: JunkCategory) -> String {
        switch c {
        case .userCaches: return "internaldrive"
        case .userLogs: return "doc.plaintext"
        case .xcodeJunk: return "hammer"
        case .developerCaches: return "shippingbox"
        case .browserCaches: return "globe"
        case .installerFiles: return "opticaldiscdrive"
        case .trash: return "trash"
        }
    }
}
