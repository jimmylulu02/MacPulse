import SwiftUI
import AppKit
import PulseCore

// MARK: - 应用卸载

struct UninstallerView: View {
    @Environment(AppModel.self) private var model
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
            Text(L("这个应用正在运行，卸载前需要退出。未保存的内容可能会丢失。", "The app is running and needs to quit first. Unsaved work may be lost."))
        }
    }

    private var appList: some View {
        Group {
            if apps.loading && apps.apps.isEmpty {
                ScanProgressView(title: L("正在读取已安装的应用…", "Reading installed apps…"), progress: apps.progress)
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
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let r = apps.lastRemoval, apps.selectedApp == nil {
            VStack {
                RemovalBanner(result: r, movedToTrash: true) { apps.lastRemoval = nil }
                Spacer()
            }
            .padding(20)
        } else if let app = apps.selectedApp {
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
                    SectionTitle(title: L("会一起移到废纸篓", "Will Move to the Trash"),
                                 trailing: L("共 \(Fmt.bytes(apps.removalSize))", "\(Fmt.bytes(apps.removalSize)) total"))
                    GroupPanel {
                        PanelRow(showDivider: !apps.leftovers.isEmpty || apps.loadingLeftovers) {
                            Toggle(isOn: .constant(true)) { EmptyView() }.toggleStyle(.checkbox).labelsHidden().disabled(true)
                            FileIcon(url: app.url, size: 16)
                            Text(L("应用本体", "Application"))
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
                                            Text(L("按名称匹配，请确认", "Matched by name — check it"))
                                                .font(.caption).foregroundStyle(.orange)
                                        } else if !UninstallerModel.isExclusive(item, to: app) {
                                            Text(L("可能是相关组件，请确认", "Possibly a related component — check it"))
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
                    if apps.sharedIdentifierWarning {
                        Label(L("还装着另一份同样标识的「\(app.name)」，资源库里的数据是它们共用的，所以一项都没有默认勾选。",
                                "Another copy of “\(app.name)” with the same identifier is installed. Its Library data is shared, so nothing is preselected."),
                              systemImage: Tone.warning.symbol)
                            .foregroundStyle(.orange)
                    }
                    if let name = apps.quitFailedAppName {
                        Label(L("「\(name)」没有退出，卸载没有执行。请先在应用里保存并退出，再试一次。",
                                "“\(name)” didn’t quit, so nothing was removed. Save your work and quit it, then try again."),
                              systemImage: Tone.warning.symbol)
                            .foregroundStyle(.orange)
                    }
                    if let r = apps.lastRemoval, !r.failures.isEmpty {
                        RemovalBanner(result: r) { apps.lastRemoval = nil }
                    }
                }
                .padding(22)
            }
        } else {
            ContentUnavailableView(L("选择一个应用", "Select an App"), systemImage: "square.grid.2x2",
                                   description: Text(L("卸载时会把应用和它留在「资源库」里的设置、缓存一起移到废纸篓，可以随时放回。",
                                                       "Uninstalling moves the app and its settings and caches in Library to the Trash. You can put them back anytime.")))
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
        Group {
            if launch.loading && launch.items.isEmpty {
                ProgressView(L("正在读取启动项…", "Reading startup items…")).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if let err = launch.errorMessage {
                        Label(err, systemImage: Tone.warning.symbol).foregroundStyle(.orange)
                    }
                    Section {
                        Text(L("这些是开机或登录时自动在后台运行的程序。被标了风险的不一定是坏东西，但值得看一眼：比如程序已经被删了（卸载残留），或者没有签名。只有「当前用户」的启动项可以在这里移除；其他的需要管理员权限，请在「系统设置 › 通用 › 登录项与扩展」里管理。",
                               "These programs run in the background at startup or login. A flag doesn’t mean it’s harmful, but it’s worth a look — for example, its program was deleted, or it isn’t signed. Only items for the current user can be removed here; manage others in System Settings › General › Login Items & Extensions."))
                            .foregroundStyle(.secondary)
                        Button(L("打开「登录项与扩展」", "Open Login Items & Extensions")) { NSWorkspace.shared.open(SystemSettings.loginItems) }
                            .buttonStyle(.link)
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
            }
        }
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
        return L("移除「\(name)」的这个启动项？", "Remove this startup item of “\(name)”?")
    }

    private var removeMessage: String {
        guard let item = pendingRemove else { return "" }
        return L("会先停止这个后台程序（\(item.label)），再把它的配置文件移到废纸篓。放回原处并重新登录即可恢复。\n配置文件：\(item.plistURL.path)",
                 "The background program (\(item.label)) stops and its file moves to the Trash. Put it back and log in again to restore it.\nFile: \(item.plistURL.path)")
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
                    Text(item.programPath ?? L("（没有写明程序）", "(no program specified)"))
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
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 28)
                .accessibilityLabel(L("\(owner.fullName) 的操作", "Actions for \(owner.fullName)"))
        }
        .padding(.vertical, 3)
        .help("\(item.label)\n\(item.programPath ?? L("（没有写明程序）", "(no program specified)"))\n\(item.plistURL.path)")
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageIntro(text: L("macOS 自带的几道防线现在的状态。这里只读取状态，不会替你修改任何安全设置。",
                                  "The state of macOS’s built-in protections. MacPulse only reads them and never changes your security settings."))
                GroupPanel {
                    item(L("系统完整性保护（SIP）", "System Integrity Protection"),
                         L("防止系统文件被改动。除非你在做底层开发，否则应保持开启。只能在恢复模式里修改。",
                           "Protects system files from modification. Keep it on unless you do low-level development. Can only be changed in Recovery."),
                         model.security?.sipEnabled, url: nil)
                    item("Gatekeeper",
                         L("只允许打开来自 App Store 和已认证开发者的应用。", "Only allows apps from the App Store and identified developers."),
                         model.security?.gatekeeperEnabled, url: SystemSettings.privacy)
                    item("FileVault",
                         L("加密整个磁盘，电脑丢了别人也读不到数据。", "Encrypts your disk so data stays private if your Mac is lost."),
                         model.security?.fileVaultOn, url: SystemSettings.fileVault)
                    item(L("防火墙", "Firewall"),
                         L("阻止其他设备未经允许连到你的 Mac。在公共网络上尤其建议开启。", "Blocks unwanted incoming connections. Recommended on public networks."),
                         model.security?.firewallEnabled, url: SystemSettings.firewall)
                    item(L("完全磁盘访问权限（MacPulse）", "Full Disk Access (MacPulse)"),
                         L("开启后 MacPulse 才能扫描废纸篓、邮件附件等受保护的位置。重新编译或更新 MacPulse 后可能需要重新开启。",
                           "Lets MacPulse scan protected places such as the Trash. You may need to turn it on again after MacPulse is rebuilt or updated."),
                         model.security?.fullDiskAccess, url: SystemSettings.fullDiskAccess, last: true)
                }
                let risky = model.launch.items.filter { !$0.risks.isEmpty }
                if !risky.isEmpty {
                    SectionTitle(title: L("需要看一眼的启动项", "Startup Items to Review"), trailing: "\(risky.count)")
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
                                Button(L("查看", "Review")) { model.selection = .launchItems }.buttonStyle(.link)
                            }
                            .help("\(i.label)\n\(i.programPath ?? L("（没有写明程序）", "(no program specified)"))\n\(i.plistURL.path)")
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

    private func item(_ title: String, _ detail: String, _ on: Bool?, url: URL?, last: Bool = false) -> some View {
        PanelRow(showDivider: !last) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 8)
            Spacer(minLength: 16)
            VStack(alignment: .trailing, spacing: 4) {
                switch on {
                case .some(true): Label(L("开启", "On"), systemImage: Tone.ok.symbol).foregroundStyle(Tone.ok.color)
                case .some(false): Label(L("关闭", "Off"), systemImage: Tone.warning.symbol).foregroundStyle(Tone.warning.color)
                case .none: Text(model.securityLoading ? L("检查中…", "Checking…") : L("无法读取", "Unavailable")).foregroundStyle(.secondary)
                }
                if on == false, let url {
                    Button(L("打开设置", "Open Settings")) { NSWorkspace.shared.open(url) }.buttonStyle(.link)
                }
            }
        }
    }
}

// MARK: - 维护

struct MaintenanceView: View {
    @Environment(AppModel.self) private var model
    private var expandedOutput: Set<MaintenanceTask> {
        get { model.ui.maintenanceExpandedOutput }
        nonmutating set { model.ui.maintenanceExpandedOutput = newValue }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageIntro(text: L("系统自带的维护命令。标了「需要管理员密码」的会弹出系统密码框，MacPulse 不会看到你的密码。",
                                  "Built-in maintenance commands. Ones marked “Needs administrator password” show the system password dialog; MacPulse never sees your password."))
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
                            Label(L("需要管理员密码", "Needs administrator password"), systemImage: "lock")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text(task.detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let record {
                        HStack(spacing: 6) {
                            if record.outcome.cancelledByUser {
                                Label(L("已取消", "Cancelled"), systemImage: "minus.circle").foregroundStyle(.secondary)
                            } else if record.outcome.succeeded {
                                Label(L("完成于 \(Fmt.time(record.date))", "Done at \(Fmt.time(record.date))"), systemImage: Tone.ok.symbol).foregroundStyle(Tone.ok.color)
                            } else {
                                Label(L("没有完成", "Didn’t finish"), systemImage: Tone.warning.symbol).foregroundStyle(Tone.warning.color)
                            }
                            if !record.outcome.output.isEmpty {
                                Button(expandedOutput.contains(task) ? L("收起输出", "Hide Output") : L("查看输出", "Show Output")) {
                                    if expandedOutput.contains(task) { expandedOutput.remove(task) } else { expandedOutput.insert(task) }
                                }
                                .buttonStyle(.link)
                            }
                        }
                        .font(.callout)
                    }
                }
                .padding(.vertical, 10)
                Spacer()
                if running {
                    ProgressView().controlSize(.small)
                } else {
                    Button(L("运行", "Run")) { Task { await model.maintenance.run(task) } }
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
            }
            if !last { Divider() }
        }
    }
}
