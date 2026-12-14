import SwiftUI
import PulseCore

struct JunkView: View {
    @Environment(AppModel.self) private var model
    @Environment(Prefs.self) private var prefs
    private var junk: JunkModel { model.junk }
    private var ui: UIState { model.ui }

    var body: some View {
        Group {
            switch junk.phase {
            case .idle:
                idle
            case .scanning:
                ScanProgressView(title: L("正在扫描系统垃圾…", "Scanning for junk…"), progress: junk.progress) { junk.cancel() }
            case .results, .cleaning:
                results
            }
        }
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
                        let items = junk.prepareClean()
                        guard !items.isEmpty else { return }
                        if items.contains(where: { $0.category == .trash }) || prefs.removalChoice == .delete {
                            ui.junkConfirmPermanent = true
                        } else {
                            Task { await junk.clean(items, choice: prefs.removalChoice) }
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
                if let items = junk.pendingClean { Task { await junk.clean(items, choice: prefs.removalChoice) } }
            }
            Button(L("取消", "Cancel"), role: .cancel) { junk.pendingClean = nil }
        } message: {
            Text(confirmMessage)
        }
    }

    /// 按实际动作分开算：永久删除的部分 / 移到废纸篓的部分。
    private var pendingSplit: (permanent: UInt64, toTrash: UInt64) {
        let items = junk.pendingClean ?? []
        let deleteAll = prefs.removalChoice == .delete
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
        let base = L("这些文件会被永久删除，无法恢复。", "These files will be deleted permanently. This can’t be undone.")
        guard rest > 0 else { return base }
        return base + L("其余 \(Fmt.bytes(rest)) 会移到废纸篓。", " The other \(Fmt.bytes(rest)) will move to the Trash.")
    }

    private var idle: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageIntro(text: L("找出可以安全删掉的缓存、日志、开发工具缓存和安装包。扫描只读取文件，不会删除任何东西；清理前你可以逐项勾选。",
                                  "Find caches, logs, developer caches and installers you can safely remove. Scanning only reads files; you choose what to clean."))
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
                if let r = junk.lastRemoval {
                    RemovalBanner(result: r, movedToTrash: junk.lastRemovalMovedToTrash) { junk.lastRemoval = nil }
                }
                if let r = junk.result {
                    HStack(alignment: .firstTextBaseline) {
                        Text(L("共找到 \(Fmt.bytes(r.totalSize))", "\(Fmt.bytes(r.totalSize)) found"))
                            .font(.title2.bold()).monospacedDigit()
                        Spacer()
                        Text(L("已选 \(Fmt.bytes(junk.selectedSize))", "\(Fmt.bytes(junk.selectedSize)) selected"))
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                    if !r.issues.isEmpty {
                        FullDiskAccessBanner(unreadableCount: r.issues.count)
                    }
                    GroupPanel {
                        let categories = JunkCategory.allCases.filter { !r.items(in: $0).isEmpty }
                        if categories.isEmpty {
                            PanelRow(showDivider: false) {
                                Label(L("没有找到可清理的文件", "No junk found"), systemImage: Tone.ok.symbol).foregroundStyle(.secondary)
                            }
                        }
                        ForEach(Array(categories.enumerated()), id: \.element) { index, c in
                            categoryBlock(c, items: r.items(in: c), last: index == categories.count - 1)
                        }
                    }
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 18)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
        }
        .disabled(junk.phase == .cleaning)
    }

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
                    if isOpen { ui.junkExpanded.remove(c) } else { ui.junkExpanded.insert(c) }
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
