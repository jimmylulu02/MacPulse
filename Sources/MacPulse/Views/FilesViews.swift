import SwiftUI
import PulseCore

// MARK: - 大文件与旧文件

struct LargeFilesView: View {
    @Environment(AppModel.self) private var model
    @Environment(Prefs.self) private var prefs
    private var large: LargeFilesModel { model.large }
    private var ui: UIState { model.ui }

    var body: some View {
        @Bindable var large = large
        Group {
            if large.scanning {
                ScanProgressView(title: L("正在查找大文件…", "Looking for large files…"), progress: large.progress) { large.cancel() }
            } else if !large.scanned {
                ContentUnavailableView {
                    Label(L("查找占地方的大文件", "Find Large Files"), systemImage: "doc.text.magnifyingglass")
                } description: {
                    Text(L("在你的家目录里找出 \(prefs.largeFileThresholdMB) MB 以上的文件，按大小和上次打开时间排好，方便你决定留哪些。不会扫描「资源库」和废纸篓。",
                           "Finds files over \(prefs.largeFileThresholdMB) MB in your home folder, sorted by size and when you last opened them. Library and Trash are skipped."))
                } actions: {
                    Button(L("开始查找", "Start")) { Task { await large.scan(thresholdMB: prefs.largeFileThresholdMB) } }
                        .controlSize(.large)
                }
            } else {
                VStack(spacing: 0) {
                    filterBar
                    if let r = large.lastRemoval {
                        RemovalBanner(result: r, movedToTrash: prefs.removalChoice == .trash) { large.lastRemoval = nil }
                            .padding(.horizontal, 16).padding(.bottom, 8)
                    }
                    table
                }
            }
        }
        .toolbar {
            if large.scanned && !large.scanning {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await large.scan(thresholdMB: prefs.largeFileThresholdMB) } } label: {
                        Label(L("重新查找", "Rescan"), systemImage: "arrow.clockwise")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { Finder.reveal(large.selectedFiles.map(\.url)) } label: {
                        Label(L("在访达中显示", "Show in Finder"), systemImage: "folder")
                    }
                    .disabled(large.selection.isEmpty)
                }
                ToolbarSpacer(.fixed)
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        let targets = large.selectedFiles
                        if prefs.removalChoice == .delete { large.pendingDelete = targets; ui.largeConfirmDelete = true }
                        else { Task { await large.remove(targets, choice: prefs.removalChoice) } }
                    } label: {
                        Text(removeTitle).monospacedDigit()
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(large.selectedFiles.isEmpty || large.removing)
                }
            }
        }
        .confirmationDialog(L("永久删除 \(large.pendingDelete.count) 个文件（\(Fmt.bytes(large.pendingDelete.reduce(0) { $0 + $1.size }))）？",
                              "Delete \(large.pendingDelete.count) files (\(Fmt.bytes(large.pendingDelete.reduce(0) { $0 + $1.size }))) permanently?"),
                            isPresented: Bindable(ui).largeConfirmDelete) {
            Button(L("删除", "Delete"), role: .destructive) {
                let targets = large.pendingDelete
                large.pendingDelete = []
                Task { await large.remove(targets, choice: .delete) }
            }
            Button(L("取消", "Cancel"), role: .cancel) { large.pendingDelete = [] }
        } message: {
            Text(L("删除后无法恢复。", "This can’t be undone."))
        }
    }

    private var removeTitle: String {
        let size = Fmt.bytes(large.selectedFiles.reduce(UInt64(0)) { $0 + $1.size })
        return prefs.removalChoice == .trash
            ? L("移到废纸篓（\(size)）", "Move to Trash (\(size))")
            : L("删除（\(size)）", "Delete (\(size))")
    }

    private var filterBar: some View {
        @Bindable var large = large
        return HStack(spacing: 14) {
            Picker(L("类型", "Kind"), selection: $large.kindFilter) {
                Text(L("全部类型", "All Kinds")).tag(FileKind?.none)
                Divider()
                ForEach(FileKind.allCases, id: \.self) { k in Text(k.title).tag(FileKind?.some(k)) }
            }
            .fixedSize()
            Toggle(L("只看一年以上没打开过的", "Not opened in over a year"), isOn: $large.onlyUnopenedForAYear)
            Spacer()
            let visible = large.visibleFiles
            Text(L("\(visible.count) 个文件 · \(Fmt.bytes(visible.reduce(UInt64(0)) { $0 + $1.size }))",
                   "\(visible.count) files · \(Fmt.bytes(visible.reduce(UInt64(0)) { $0 + $1.size }))"))
                .foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var table: some View {
        @Bindable var large = large
        return Table(large.visibleFiles, selection: $large.selection, sortOrder: $large.sortOrder) {
            TableColumn(L("名称", "Name"), value: \.url.lastPathComponent) { f in
                HStack(spacing: 8) {
                    FileIcon(url: f.url)
                    Text(f.url.lastPathComponent).lineLimit(1)
                }
                .help(Fmt.path(f.url))
            }
            .width(min: 180, ideal: 260)
            TableColumn(L("大小", "Size"), value: \.size) { f in
                Text(Fmt.bytes(f.size)).monospacedDigit()
            }
            .width(min: 70, ideal: 90)
            TableColumn(L("类型", "Kind")) { f in Text(f.kind.title) }
                .width(min: 60, ideal: 80)
            TableColumn(L("上次打开", "Last Opened")) { f in
                Text(Fmt.relative(f.lastOpened ?? f.modified)).foregroundStyle(.secondary)
            }
            .width(min: 90, ideal: 120)
            TableColumn(L("位置", "Location")) { f in
                Text(Fmt.path(f.url.deletingLastPathComponent()))
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            let targets = large.visibleFiles.filter { ids.contains($0.id) }
            Button(L("在访达中显示", "Show in Finder")) { Finder.reveal(targets.map(\.url)) }
            Button(prefs.removalChoice == .trash ? L("移到废纸篓", "Move to Trash") : L("删除…", "Delete…")) {
                if prefs.removalChoice == .delete { large.pendingDelete = targets; ui.largeConfirmDelete = true }
                else { Task { await large.remove(targets, choice: prefs.removalChoice) } }
            }
            .disabled(large.removing)
        } primaryAction: { ids in
            Finder.reveal(large.files.filter { ids.contains($0.id) }.map(\.url))
        }
    }
}

// MARK: - 空间透镜

struct SpaceLensView: View {
    @Environment(AppModel.self) private var model
    @Environment(Prefs.self) private var prefs
    private var space: SpaceLensModel { model.space }
    private var ui: UIState { model.ui }
    private var pendingDelete: FolderNode? {
        get { ui.spacePendingDelete }
        nonmutating set { ui.spacePendingDelete = newValue }
    }

    var body: some View {
        Group {
            if space.trail.isEmpty {
                ContentUnavailableView {
                    Label(L("看看空间都去哪了", "See What’s Using Space"), systemImage: "chart.pie")
                } description: {
                    Text(L("逐层算出每个文件夹占了多少空间，点进去一层层往下看。家目录第一次分析可能要一分钟左右。",
                           "Measures every folder so you can drill down to what takes space. The first pass over your home folder can take about a minute."))
                } actions: {
                    Button(L("分析家目录", "Analyze Home Folder")) { Task { await space.start() } }
                        .controlSize(.large)
                    Button(L("选择其他文件夹…", "Choose Another Folder…")) { Task { await space.chooseFolder() } }
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    breadcrumb
                    if let r = space.lastRemoval {
                        RemovalBanner(result: r, movedToTrash: prefs.removalChoice == .trash) { space.lastRemoval = nil }
                            .padding(.horizontal, 16).padding(.bottom, 8)
                    }
                    if space.scanning {
                        ScanProgressView(title: L("正在计算大小…", "Measuring…"), progress: space.progress) { space.cancel() }
                    } else if let node = space.node {
                        list(node)
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await space.chooseFolder() } } label: {
                    Label(L("选择文件夹", "Choose Folder"), systemImage: "folder.badge.gearshape")
                }
            }
        }
        .confirmationDialog(L("删除「\(pendingDelete?.name ?? "")」？", "Delete “\(pendingDelete?.name ?? "")”?"),
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            Button(prefs.removalChoice == .trash ? L("移到废纸篓", "Move to Trash") : L("永久删除", "Delete Permanently"), role: .destructive) {
                if let n = pendingDelete { Task { await space.remove(n, choice: prefs.removalChoice) } }
                pendingDelete = nil
            }
            Button(L("取消", "Cancel"), role: .cancel) { pendingDelete = nil }
        } message: {
            if let n = pendingDelete {
                Text(L("\(Fmt.path(n.url))，共 \(Fmt.bytes(n.size))。", "\(Fmt.path(n.url)), \(Fmt.bytes(n.size))."))
            }
        }
    }

    private var breadcrumb: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(space.trail.enumerated()), id: \.offset) { index, url in
                    if index > 0 { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary) }
                    Button(index == 0 ? Fmt.path(url) : url.lastPathComponent) {
                        Task { await space.go(toTrailIndex: index) }
                    }
                    .buttonStyle(.borderless)
                    .fontWeight(index == space.trail.count - 1 ? .semibold : .regular)
                    .disabled(space.scanning)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private func list(_ node: FolderNode) -> some View {
        let maxSize = max(node.children.first?.size ?? 1, 1)
        return List {
            Section {
                ForEach(node.children) { child in
                    row(child, maxSize: maxSize)
                }
            } header: {
                Text(L("\(node.children.count) 项，共 \(Fmt.bytes(node.size))", "\(node.children.count) items, \(Fmt.bytes(node.size)) total"))
                    .monospacedDigit()
            }
        }
        .listStyle(.inset)
    }

    private func row(_ child: FolderNode, maxSize: UInt64) -> some View {
        let canOpen = child.isDirectory && !child.isPackage
        return HStack(spacing: 10) {
            FileIcon(url: child.url, size: 20)
            Text(child.name).lineLimit(1).frame(minWidth: 140, maxWidth: 260, alignment: .leading)
            GeometryReader { geo in
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.accentColor.opacity(canOpen ? 0.75 : 0.45))
                    .frame(width: max(2, geo.size.width * CGFloat(Double(child.size) / Double(maxSize))))
                    .frame(maxHeight: .infinity, alignment: .center)
            }
            .frame(height: 8)
            Text(Fmt.bytes(child.size)).monospacedDigit().frame(width: 80, alignment: .trailing)
            Image(systemName: "chevron.right").foregroundStyle(.secondary).opacity(canOpen ? 1 : 0).frame(width: 12)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if canOpen { Task { await space.open(child) } } }
        .contextMenu {
            if canOpen { Button(L("打开", "Open")) { Task { await space.open(child) } } }
            Button(L("在访达中显示", "Show in Finder")) { Finder.reveal([child.url]) }
            Divider()
            Button(prefs.removalChoice == .trash ? L("移到废纸篓…", "Move to Trash…") : L("删除…", "Delete…")) { pendingDelete = child }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(canOpen ? .isButton : [])
        .accessibilityAction(named: L("打开", "Open")) { if canOpen { Task { await space.open(child) } } }
    }
}
