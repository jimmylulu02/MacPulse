import SwiftUI
import AppKit
import PulseCore

// MARK: - 应用卸载

struct UninstallerView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var apps: UninstallerModel { model.apps }
    private var confirmQuit: Bool {
        get { model.ui.uninstallConfirmQuit }
        nonmutating set { model.ui.uninstallConfirmQuit = newValue }
    }

    var body: some View {
        @Bindable var apps = apps
        HStack(spacing: 0) {
            appList
                .frame(minWidth: 260, idealWidth: 300, maxWidth: 360)
            Divider()
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .searchable(text: $apps.search, placement: .toolbar, prompt: L("搜索应用", "Search Apps"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Picker(L("排序", "Sort"), selection: $apps.sort) {
                    ForEach(AppSort.allCases) { Text($0.label).tag($0) }
                }
                .help(L("应用列表排序", "Sort apps"))
            }
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await apps.load() } } label: {
                    Label(L("重新读取", "Reload"), systemImage: "arrow.clockwise")
                }
                .disabled(apps.loading)
            }
        }
        .task { if !apps.loaded { await apps.load() } }
        .alert(L("先退出「\(apps.pending?.app.name ?? "")」？", "Quit “\(apps.pending?.app.name ?? "")” first?"), isPresented: Bindable(model.ui).uninstallConfirmQuit) {
            Button(L("退出并卸载", "Quit and Uninstall")) {
                if let job = apps.pending { Task { await apps.run(job) } }
            }
            Button(L("取消", "Cancel"), role: .cancel) { apps.pending = nil }
        } message: {
            Text(L("未保存的内容可能会丢失。", "Unsaved changes may be lost."))
        }
    }

    private var appList: some View {
        ZStack {
            if apps.loading && apps.apps.isEmpty {
                ScanProgressView(title: L("正在读取已安装的应用…", "Reading installed apps…"), progress: apps.progress)
                    .transition(.opacity)
            } else {
                List(apps.visibleApps, selection: Binding(get: { apps.selectedID }, set: { id in Task { await apps.select(id) } })) { app in
                    HStack(spacing: 10) {
                        FileIcon(url: app.url, size: 28)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(app.name).lineLimit(1)
                            Text(apps.sort == .lastUsed
                                 ? L("上次使用：\(Fmt.relative(app.lastUsed))", "Last used: \(Fmt.relative(app.lastUsed).lowercased())")
                                 : Fmt.bytes(app.size))
                                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    .padding(.vertical, 2)
                    .tag(app.id)
                }
                .listStyle(.inset)
                .transition(.opacity)
            }
        }
        // 读取完成时进度淡出、列表淡入
        .valueMotion(apps.loading && apps.apps.isEmpty)
    }

    /// 动画曲线：减弱动态效果时为 nil。
    private var motion: Animation? { PanelMotion.value(reduceMotion: reduceMotion) }

    /// 三种警告是否显示（出现、关掉时淡入淡出；换应用清掉时直接消失）。
    private var warningsShown: [Bool] {
        [apps.sharedIdentifierWarning && !apps.leftovers.isEmpty, apps.quitFailedAppName != nil,
         apps.lastRemoval.map { !$0.failures.isEmpty } ?? false]
    }

    // 三个分支放在同一个容器里，这样提示条能单独从上方滑入，而不是整块一起移动
    private var detail: some View {
        ZStack(alignment: .top) {
            if let r = apps.lastRemoval, apps.selectedApp == nil {
                RemovalBanner(result: r, movedToTrash: true) { withClickMotion { apps.lastRemoval = nil } }
                    .padding(20)
                    .transition(.banner)
            } else if let app = apps.selectedApp {
                appDetail(app)
                    // 换一个应用就是新的一页：总大小不从上一个应用滚过来
                    .id(app.id)
                    .transition(.opacity)
            } else {
                ContentUnavailableView(L("选择一个应用", "Select an App"), systemImage: "square.grid.2x2")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func appDetail(_ app: InstalledApp) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    FileIcon(url: app.url, size: 64)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(app.name).font(.title2.bold())
                        Text([app.version.map { L("版本 \($0)", "Version \($0)") }, app.bundleIdentifier, app.isAppStore ? "App Store" : nil]
                            .compactMap { $0 }.joined(separator: " · "))
                            .foregroundStyle(.secondary)
                        Text(L("上次使用：\(Fmt.relative(app.lastUsed))", "Last used: \(Fmt.relative(app.lastUsed).lowercased())"))
                            .foregroundStyle(.secondary)
                    }
                }
                SectionTitle(title: L("将一并移到废纸篓", "Will Be Moved to the Trash"),
                             trailing: L("共 \(Fmt.bytes(apps.removalSize))", "\(Fmt.bytes(apps.removalSize)) total"),
                             trailingValue: Double(apps.removalSize))
                GroupPanel {
                    PanelRow(showDivider: !apps.leftovers.isEmpty || apps.loadingLeftovers) {
                        Toggle(isOn: .constant(true)) { EmptyView() }.toggleStyle(.checkbox).labelsHidden().disabled(true)
                        FileIcon(url: app.url, size: 16)
                        Text(L("应用", "Application"))
                        Spacer()
                        Text(Fmt.bytes(app.size)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    if apps.loadingLeftovers {
                        PanelRow(showDivider: false) { ProgressView().controlSize(.small); Text(L("正在查找相关文件…", "Finding related files…")).foregroundStyle(.secondary) }
                    }
                    ForEach(Array(apps.leftovers.enumerated()), id: \.element.id) { index, item in
                        PanelRow(showDivider: index < apps.leftovers.count - 1) {
                            Toggle(isOn: Binding(
                                get: { apps.leftoverSelection.contains(item.id) },
                                set: { if $0 { apps.leftoverSelection.insert(item.id) } else { apps.leftoverSelection.remove(item.id) } })) { EmptyView() }
                                .toggleStyle(.checkbox).labelsHidden()
                                .accessibilityLabel(item.url.lastPathComponent)
                            FileIcon(url: item.url, size: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(item.kind)
                                    if item.matchedByName {
                                        Text(L("按名称匹配，请确认", "Matched by name. Verify this item."))
                                            .font(.caption).foregroundStyle(.orange)
                                    } else if !UninstallerModel.isExclusive(item, to: app) {
                                        Text(L("可能是相关组件，请确认", "Possibly a related component. Verify this item."))
                                            .font(.caption).foregroundStyle(.orange)
                                    }
                                }
                                Text(Fmt.path(item.url)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Text(Fmt.bytes(item.size)).monospacedDigit().foregroundStyle(.secondary)
                        }
                        .contextMenu { Button(L("在访达中显示", "Show in Finder")) { Finder.reveal([item.url]) } }
                    }
                }
                HStack {
                    Button(L("在访达中显示", "Show in Finder")) { Finder.reveal([app.url]) }
                    Spacer()
                    Button(role: .destructive) {
                        guard let job = apps.prepareUninstall() else { return }
                        if !apps.runningInstances(of: job.app).isEmpty { confirmQuit = true }
                        else { Task { await apps.run(job) } }
                    } label: {
                        Text(apps.uninstalling ? L("正在卸载…", "Uninstalling…") : L("卸载", "Uninstall"))
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(apps.loadingLeftovers || apps.uninstalling || apps.loading)
                }
                if apps.sharedIdentifierWarning && !apps.leftovers.isEmpty {
                    Label(L("「\(app.name)」的另一副本可能也在使用资源库中的这些数据", "Another copy of “\(app.name)” may also use this Library data"),
                          systemImage: Tone.warning.symbol)
                        .foregroundStyle(.orange)
                        .transition(.opacity)
                }
                if let name = apps.quitFailedAppName {
                    Label(L("「\(name)」未退出，因此未卸载", "“\(name)” did not quit, so it was not uninstalled"),
                          systemImage: Tone.warning.symbol)
                        .foregroundStyle(.orange)
                        .transition(.opacity)
                }
                if let r = apps.lastRemoval, !r.failures.isEmpty {
                    RemovalBanner(result: r) { withClickMotion { apps.lastRemoval = nil } }
                        .transition(.opacity)
                }
            }
            .padding(22)
            // 相关文件找完时淡入；换应用（开始查找）时直接换，不做动画
            .animation(apps.loadingLeftovers ? nil : motion, value: apps.loadingLeftovers)
            .animation(apps.loadingLeftovers ? nil : motion, value: warningsShown)
        }
    }
}

// MARK: - 启动项

struct LaunchItemsView: View {
    @Environment(AppModel.self) private var model
    private var launch: LaunchItemsModel { model.launch }
    private var pendingRemove: LaunchItem? {
        get { model.ui.launchPendingRemove }
        nonmutating set { model.ui.launchPendingRemove = newValue }
    }

    var body: some View {
        ZStack {
            if launch.loading && launch.items.isEmpty {
                ProgressView(L("正在读取启动项…", "Reading startup items…")).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            } else {
                List {
                    if let err = launch.errorMessage {
                        Label(err, systemImage: Tone.warning.symbol).foregroundStyle(.orange)
                            .transition(.opacity)
                    }
                    Section {
                        Button(L("打开「登录项与扩展」", "Open Login Items & Extensions")) { NSWorkspace.shared.open(SystemSettings.loginItems) }
                            .buttonStyle(AccentLinkStyle())
                            .listRowSeparator(.hidden)
                    }
                    ForEach([LaunchItemScope.userAgent, .globalAgent, .globalDaemon], id: \.self) { scope in
                        let items = launch.items.filter { $0.scope == scope }
                        if !items.isEmpty {
                            Section(scope.title) {
                                ForEach(items) { item in row(item) }
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .transition(.opacity)
            }
        }
        // 读取完成时进度淡出、列表淡入
        .valueMotion(launch.loading && launch.items.isEmpty)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await launch.scan() } } label: { Label(L("重新读取", "Reload"), systemImage: "arrow.clockwise") }
                    .disabled(launch.loading)
            }
        }
        .task { if !launch.loaded { await launch.scan() } }
        .confirmationDialog(removeTitle,
                            isPresented: Binding(get: { pendingRemove != nil }, set: { if !$0 { pendingRemove = nil } })) {
            Button(L("停止并移除", "Stop and Remove"), role: .destructive) {
                if let item = pendingRemove { Task { await launch.remove(item) } }
                pendingRemove = nil
            }
            Button(L("取消", "Cancel"), role: .cancel) { pendingRemove = nil }
        } message: {
            Text(removeMessage)
        }
    }

    private var removeTitle: String {
        guard let item = pendingRemove else { return "" }
        let name = launch.owner(of: item).name
        return L("移除「\(name)」的此启动项？", "Remove this startup item of “\(name)”?")
    }

    private var removeMessage: String {
        guard let item = pendingRemove else { return "" }
        return L("配置文件将移到废纸篓，放回原处并重新登录即可恢复。\n\(item.plistURL.path)",
                 "Its configuration file will move to the Trash.\nPut it back and log in again to undo.\n\(item.plistURL.path)")
    }

    private func row(_ item: LaunchItem) -> some View {
        let owner = launch.owner(of: item)
        let details = [owner.component,
                       item.runAtLoad ? L("登录时运行", "Runs at login") : nil,
                       item.keepAlive ? L("常驻", "Keep-alive") : nil].compactMap { $0 }
        return HStack(alignment: .center, spacing: 10) {
            ownerIcon(owner, risky: !item.risks.isEmpty)
            VStack(alignment: .leading, spacing: 2) {
                Text(owner.name).fontWeight(.medium).lineLimit(1)
                if !details.isEmpty {
                    Text(details.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        .truncationMode(.middle)
                }
                // 有风险或没能核实属于哪个应用时，写出它实际运行的程序
                if LaunchItemOwnerResolver.showsProgramPath(item, owner: owner) {
                    Text(item.programPath ?? L("（未指定程序）", "(no program specified)"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                HStack(spacing: 8) {
                    Text(signatureText(item.signature)).font(.caption).foregroundStyle(.secondary)
                    ForEach(item.risks, id: \.self) { risk in
                        Text(riskText(risk)).font(.caption.weight(.medium)).foregroundStyle(.orange)
                    }
                }
            }
            Spacer()
            Menu {
                Text(item.label)
                Divider()
                Button(L("在访达中显示配置文件", "Show File in Finder")) { Finder.reveal([item.plistURL]) }
                if let p = item.programPath, item.programExists {
                    Button(L("在访达中显示程序", "Show Program in Finder")) { Finder.reveal([URL(fileURLWithPath: p)]) }
                }
                if item.scope == .userAgent {
                    Divider()
                    Button(L("停止并移除…", "Stop and Remove…")) { pendingRemove = item }
                } else {
                    // 其他范围的启动项要管理员权限，这里移除不了
                    Divider()
                    Button(L("打开「登录项与扩展」", "Open Login Items & Extensions")) { NSWorkspace.shared.open(SystemSettings.loginItems) }
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 28)
                .accessibilityLabel(L("\(owner.fullName) 的操作", "Actions for \(owner.fullName)"))
        }
        .padding(.vertical, 3)
        .help("\(item.label)\n\(item.programPath ?? L("（未指定程序）", "(no program specified)"))\n\(item.plistURL.path)")
    }

    /// 应用图标；没有应用时用符号。有风险时右下角加一个橙色提示。
    private func ownerIcon(_ owner: LaunchItemOwner, risky: Bool) -> some View {
        ZStack(alignment: .bottomTrailing) {
            if let url = owner.appURL {
                Image(nsImage: launch.icon(for: url)).resizable().interpolation(.high)
            } else {
                RoundedRectangle(cornerRadius: 7)
                    .fill(.fill.tertiary)
                    .overlay {
                        Image(systemName: owner.kind == .tool ? "terminal" : "gearshape.2")
                            .font(.system(size: 15)).foregroundStyle(.secondary)
                    }
                    .padding(2)
            }
            if risky {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.white, .orange)
                    .offset(x: 3, y: 3)
            }
        }
        .frame(width: 32, height: 32)
        .accessibilityHidden(true)
    }

    private func signatureText(_ s: CodeSignature) -> String {
        switch s {
        case .apple: return L("Apple 签名", "Signed by Apple")
        case .developerID(let team): return L("开发者签名 \(team)", "Developer ID \(team)")
        case .adHoc: return L("临时签名", "Ad-hoc signed")
        case .unsigned: return L("未签名", "Unsigned")
        case .unknown: return L("签名未知", "Signature unknown")
        }
    }

    private func riskText(_ r: LaunchItemRisk) -> String {
        switch r {
        case .missingExecutable: return L("程序已不存在", "Program missing")
        case .unsigned: return L("未签名", "Unsigned")
        case .suspiciousLocation(let why): return L("位置可疑：\(why)", "Suspicious location: \(why)")
        }
    }
}

// MARK: - 安全

struct SecurityView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                GroupPanel {
                    item(L("系统完整性保护（SIP）", "System Integrity Protection"),
                         L("防止系统文件被更改", "Protects system files from changes"),
                         model.security?.sipEnabled, url: nil,
                         offHint: L("只能在恢复模式中开启", "Can only be turned on in Recovery"))
                    item("Gatekeeper",
                         L("阻止来源不明的应用", "Blocks apps from unidentified developers"),
                         model.security?.gatekeeperEnabled, url: SystemSettings.privacy)
                    item("FileVault",
                         L("加密整个磁盘", "Encrypts your disk"),
                         model.security?.fileVaultOn, url: SystemSettings.fileVault)
                    item(L("防火墙", "Firewall"),
                         L("阻止未经允许的传入连接", "Blocks unauthorized incoming connections"),
                         model.security?.firewallEnabled, url: SystemSettings.firewall)
                    item(L("完全磁盘访问权限（MacPulse）", "Full Disk Access (MacPulse)"),
                         L("扫描废纸篓等受保护的位置时需要", "Required to scan the Trash and other protected locations"),
                         model.security?.fullDiskAccess, url: SystemSettings.fullDiskAccess, last: true)
                }
                // 「正在检查…」变成开启/关闭、开关状态变了时淡入淡出；同样的结果再读一次不动
                .valueMotion(model.securityLoading)
                .valueMotion(model.security)
                let risky = model.launch.items.filter { !$0.risks.isEmpty }
                if !risky.isEmpty {
                    SectionTitle(title: L("需要检查的启动项", "Startup Items to Review"), trailing: "\(risky.count)", trailingValue: Double(risky.count))
                    GroupPanel {
                        ForEach(Array(risky.prefix(5).enumerated()), id: \.element.id) { index, i in
                            let owner = model.launch.owner(of: i)
                            PanelRow(showDivider: index < min(risky.count, 5) - 1) {
                                Image(systemName: Tone.warning.symbol).foregroundStyle(.orange)
                                Text(owner.name).lineLimit(1)
                                if let component = owner.component {
                                    Text(component).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                                Button(L("查看", "Review")) { model.selection = .launchItems }.buttonStyle(AccentLinkStyle())
                            }
                            .help("\(i.label)\n\(i.programPath ?? L("（未指定程序）", "(no program specified)"))\n\(i.plistURL.path)")
                        }
                    }
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 18)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await model.refreshSecurity(); await model.launch.scan() } } label: {
                    Label(L("重新检查", "Check Again"), systemImage: "arrow.clockwise")
                }
                .disabled(model.securityLoading)
            }
        }
        .task { if !model.launch.loaded { await model.launch.scan() } }
    }

    private func item(_ title: String, _ detail: String, _ on: Bool?, url: URL?, offHint: String? = nil, last: Bool = false) -> some View {
        PanelRow(showDivider: !last) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 8)
            Spacer(minLength: 16)
            VStack(alignment: .trailing, spacing: 4) {
                if let on {
                    // 开启 ↔ 关闭时图标替换、文字淡入淡出
                    Label(on ? L("开启", "On") : L("关闭", "Off"), systemImage: on ? Tone.ok.symbol : Tone.warning.symbol)
                        .foregroundStyle(on ? Tone.ok.color : Tone.warning.color)
                        .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
                        .transition(.opacity)
                } else {
                    Text(model.securityLoading ? L("正在检查…", "Checking…") : L("无法读取", "Unavailable")).foregroundStyle(.secondary)
                        .contentTransition(.opacity)
                        .transition(.opacity)
                }
                if on == false, let url {
                    Button(L("打开设置", "Open Settings")) { NSWorkspace.shared.open(url) }.buttonStyle(AccentLinkStyle())
                }
                if on == false, let offHint {
                    Text(offHint).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - 维护

struct MaintenanceView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var expandedOutput: Set<MaintenanceTask> {
        get { model.ui.maintenanceExpandedOutput }
        nonmutating set { model.ui.maintenanceExpandedOutput = newValue }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                GroupPanel {
                    ForEach(Array(MaintenanceTask.allCases.enumerated()), id: \.element) { index, task in
                        taskRow(task, last: index == MaintenanceTask.allCases.count - 1)
                    }
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 18)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
    }

    private func taskRow(_ task: MaintenanceTask, last: Bool) -> some View {
        let running = model.maintenance.running.contains(task)
        let record = model.maintenance.records[task]
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(task.title)
                        if task.requiresAdmin {
                            Label(L("需要管理员密码", "Administrator password required"), systemImage: "lock")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text(task.detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let record {
                        HStack(spacing: 6) {
                            if record.outcome.cancelledByUser {
                                Label(L("已取消", "Cancelled"), systemImage: "minus.circle").foregroundStyle(.secondary)
                            } else if record.outcome.succeeded {
                                Label(L("完成于 \(Fmt.time(record.date))", "Completed at \(Fmt.time(record.date))"), systemImage: Tone.ok.symbol).foregroundStyle(Tone.ok.color)
                            } else {
                                Label(L("未完成", "Not completed"), systemImage: Tone.warning.symbol).foregroundStyle(Tone.warning.color)
                            }
                            if !record.outcome.output.isEmpty {
                                Button(expandedOutput.contains(task) ? L("收起输出", "Hide Output") : L("查看输出", "Show Output")) {
                                    withClickMotion { if expandedOutput.contains(task) { expandedOutput.remove(task) } else { expandedOutput.insert(task) } }
                                }
                                .buttonStyle(AccentLinkStyle())
                            }
                        }
                        .font(.callout)
                        .transition(.opacity)
                    }
                }
                .padding(.vertical, 10)
                Spacer()
                // 按钮和转圈叠在同一个位置互相淡换，宽度不跳
                ZStack(alignment: .trailing) {
                    if running {
                        ProgressView().controlSize(.small)
                            .transition(.opacity)
                    } else {
                        Button(L("运行", "Run")) { Task { await model.maintenance.run(task) } }
                            .transition(.opacity)
                    }
                }
            }
            if let record, expandedOutput.contains(task) {
                Text(record.outcome.output)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 6))
                    .padding(.bottom, 10)
                    .transition(.reveal(animated: !reduceMotion))
            }
            if !last { Divider() }
        }
        // 开始、结束运行时按钮和转圈互相淡入淡出，「完成于…」这一行同时淡入（结果和运行状态在同一刻更新）
        .valueMotion(running)
    }
}
