import SwiftUI
import PulseCore

struct MainView: View {
    @Environment(\.appAccent) private var accent
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $model.selection) {
                sidebarItem(.overview)
                sidebarItem(.monitor)
                sidebarItem(.speedTest)
                Section(L("清理", "Clean Up")) {
                    sidebarItem(.junk, badge: model.junk.result.map { Fmt.bytes($0.totalSize) })
                    sidebarItem(.largeFiles)
                    sidebarItem(.spaceLens)
                }
                Section(L("管理", "Manage")) {
                    sidebarItem(.uninstaller)
                    sidebarItem(.launchItems, badge: launchBadge)
                    sidebarItem(.security, badge: securityBadge)
                    sidebarItem(.maintenance)
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
        } detail: {
            detail(for: model.selection ?? .overview)
                .navigationTitle((model.selection ?? .overview).title)
        }
        // 看不看得见只听窗口自己的遮挡状态（onAppear、onDisappear 都不直接算：窗口可能一打开就被挡住或屏幕锁着；
        // 切换语言重建时旧页的 onDisappear 晚于新页出现）。
        // 最小化、被挡住、切到别的桌面时也算看不见：放慢采样，读数换了也不做动画
        .onWindowVisibilityChange { model.reportMainWindow(probe: $0, visible: $1) }
        .environment(\.liveReadings, model.mainWindowVisible)
        .onChange(of: model.selection) { _, _ in
            Task { await model.sampleNow() }
        }
    }

    private var securityBadge: String? {
        guard let s = model.security else { return nil }
        let off = [s.sipEnabled, s.gatekeeperEnabled, s.fileVaultOn, s.firewallEnabled].filter { $0 == false }.count
        return off > 0 ? "\(off)" : nil
    }

    private var launchBadge: String? {
        let risky = model.launch.items.filter { !$0.risks.isEmpty }.count
        return risky > 0 ? "\(risky)" : nil
    }

    private func sidebarItem(_ section: AppSection, badge: String? = nil) -> some View {
        Label(section.title, systemImage: section.symbol)
            .frame(maxWidth: .infinity, alignment: .leading)
            .badge(badge.map { Text($0).monospacedDigit() })
            .listItemTint(accent)
            .listRowBackground(SidebarHoverGlass(selected: model.selection == section))
            .tag(section)
    }

    @ViewBuilder
    private func detail(for section: AppSection) -> some View {
        switch section {
        case .overview: OverviewView()
        case .monitor: MonitorView()
        case .speedTest: SpeedTestView()
        case .junk: JunkView()
        case .largeFiles: LargeFilesView()
        case .spaceLens: SpaceLensView()
        case .uninstaller: UninstallerView()
        case .launchItems: LaunchItemsView()
        case .security: SecurityView()
        case .maintenance: MaintenanceView()
        }
    }
}

// MARK: - 概览

struct OverviewView: View {
    @Environment(\.appAccent) private var accent
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.liveReadings) private var live

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                diskSection
                vitalsSection
                if case .finished = model.smartScan { scanResultSection.transition(.opacity) }
                HStack(alignment: .top, spacing: 22) {
                    securitySection
                    suggestionSection
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 18)
            .frame(maxWidth: 980, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await model.sampleNow(); await model.refreshSecurity() }
                } label: {
                    Label(L("刷新", "Refresh"), systemImage: "arrow.clockwise")
                }
                .help(L("立即刷新状态", "Refresh now"))
            }
            ToolbarSpacer(.fixed)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.runSmartScan()
                } label: {
                    Label(model.smartScan == .running ? L("正在扫描…", "Scanning…") : L("智能扫描", "Smart Scan"),
                          systemImage: "sparkle.magnifyingglass")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.glassProminent)
                .disabled(model.smartScan == .running)
                .help(L("扫描垃圾文件、启动项和安全设置（⌘R）", "Scan junk, startup items and security (⌘R)"))
            }
        }
    }

    // 机器名 + 状态一句话
    private var header: some View {
        HStack(alignment: .lastTextBaseline, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.info?.modelName ?? "Mac")
                    .font(.title.bold())
                if let info = model.info {
                    Text(machineLine(info))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            // 转圈和状态文字叠在同一个位置淡换，不并排挤一下
            ZStack(alignment: .trailing) { statusLine }
        }
    }

    private func machineLine(_ info: SystemInfo) -> String {
        var parts = [info.chip, L("\(Fmt.memory(info.physicalMemory)) 内存", "\(Fmt.memory(info.physicalMemory)) memory"), info.osVersion]
        if let up = model.snapshot?.uptime { parts.append(L("已开机 \(Fmt.uptime(up))", "uptime \(Fmt.uptime(up))")) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var statusLine: some View {
        if model.smartScan == .running {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(model.junk.progress?.phase ?? L("正在扫描…", "Scanning…"))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .transition(.opacity)
        } else {
            let n = model.attentionCount
            let text = n == 0 ? L("一切正常", "No issues") : L("\(n) 项需要注意", "Attention needed: \(n)")
            Label {
                Text(text).rollingNumber(text, value: Double(n))
            } icon: {
                // 正常 ↔ 需要注意时图标替换，和面板一样
                Image(systemName: n == 0 ? Tone.ok.symbol : Tone.warning.symbol)
                    .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
            }
            .foregroundStyle(n == 0 ? Tone.ok.color : Tone.warning.color)
            // 图标和颜色一起变（绿 ↔ 橙）
            .animation(PanelMotion.value(reduceMotion: reduceMotion || !live), value: n == 0)
            .fontWeight(.medium)
            .transition(.opacity)
        }
    }

    // 招牌：启动磁盘
    @ViewBuilder
    private var diskSection: some View {
        if let d = model.bootDisk {
            let reclaim = model.junk.result?.totalSize
            VStack(alignment: .leading, spacing: 9) {
                SectionTitle(title: L("启动磁盘", "Startup Disk"),
                             trailing: L("\(Fmt.bytes(d.total)) 中可用 \(Fmt.bytes(d.available))", "\(Fmt.bytes(d.available)) available of \(Fmt.bytes(d.total))"))
                DiskCapacityBar(total: d.total, available: d.available, reclaimable: reclaim)
                HStack(spacing: 22) {
                    legend(color: Color.secondary.opacity(0.75), title: L("已用", "Used"), value: Fmt.bytes(d.used - min(d.used, reclaim ?? 0)))
                    if let reclaim {
                        legend(color: accent, title: L("可回收", "Reclaimable"), value: Fmt.bytes(reclaim))
                    } else {
                        HStack(spacing: 6) {
                            Circle().strokeBorder(accent, style: StrokeStyle(lineWidth: 1.2, dash: [2, 2]))
                                .frame(width: 9, height: 9)
                            Text(L("可回收：扫描后显示", "Reclaimable: shown after a scan"))
                                .foregroundStyle(.secondary)
                        }
                    }
                    legend(color: Color.secondary.opacity(0.2), title: L("可用", "Available"), value: Fmt.bytes(d.available))
                }
                .monospacedDigit()
            }
        }
    }

    private func legend(color: Color, title: String, value: String) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 3).fill(color).frame(width: 9, height: 9)
            Text(title).foregroundStyle(.secondary)
            Text(value).fontWeight(.semibold).rollingNumber(value)
        }
    }

    // 体征
    private var vitalsSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            SectionTitle(title: L("系统状态", "System Status"),
                         trailing: L("每 \(Int(model.prefs.refreshInterval)) 秒更新", "Updates every \(Int(model.prefs.refreshInterval))s"))
            GroupPanel {
                if let s = model.snapshot {
                    vitalRow("cpu", L("CPU", "CPU"), s.cpu.total,
                             note: L("\(model.info?.totalCores ?? s.cpu.perCore.count) 核 · 负载 \(String(format: "%.2f", s.cpu.loadAverage.first ?? 0))",
                                     "\(model.info?.totalCores ?? s.cpu.perCore.count) cores · load \(String(format: "%.2f", s.cpu.loadAverage.first ?? 0))"))
                    vitalRow("memorychip", L("内存", "Memory"), model.memoryFraction,
                             tone: model.memoryIsStrained ? .warning : Tone.load(model.memoryFraction, warn: 0.97, critical: 1.1),
                             note: L("压力\(s.memory.pressure.label) · 交换 \(Fmt.memory(s.memory.swapUsed))",
                                     "Pressure \(s.memory.pressure.label.lowercased()) · swap \(Fmt.memory(s.memory.swapUsed))"))
                    if let g = s.gpu.utilization {
                        vitalRow("cpu.fill", "GPU", g, note: s.gpu.name ?? model.info?.chip ?? "", rollNote: false)
                    }
                    if let b = s.battery {
                        vitalRow(b.isCharging ? "battery.100percent.bolt" : "battery.75percent", L("电池", "Battery"), b.level,
                                 tone: b.level < 0.1 ? .critical : b.level < 0.2 ? .warning : .ok,
                                 note: batteryNote(b))
                    }
                    PanelRow(showDivider: false) {
                        Image(systemName: "thermometer.medium").frame(width: 20)
                        Text(L("温度状态", "Thermal")).frame(width: 84, alignment: .leading)
                        Spacer()
                        let tone: Tone = s.thermal == .nominal ? .ok : s.thermal == .fair ? .warning : .critical
                        Label(s.thermal.label, systemImage: tone.symbol)
                            .foregroundStyle(tone.color)
                    }
                } else {
                    PanelRow(showDivider: false) { ProgressView().controlSize(.small); Text(L("正在读取…", "Reading…")) }
                }
            }
        }
    }

    private func batteryNote(_ b: BatteryStatus) -> String {
        var parts: [String] = []
        if let h = b.health { parts.append(L("健康 \(Fmt.percent(h))", "health \(Fmt.percent(h))")) }
        if let c = b.cycleCount { parts.append(L("循环 \(c) 次", "\(c) cycles")) }
        if b.isPluggedIn, let w = b.adapterWatts { parts.append(L("\(w)W 供电", "\(w)W adapter")) }
        return parts.joined(separator: " · ")
    }

    /// rollNote：说明里是会变的读数（负载、交换）才滚动；GPU 型号这种不变的文字不滚。
    private func vitalRow(_ symbol: String, _ title: String, _ value: Double, tone: Tone? = nil, note: String,
                          rollNote: Bool = true) -> some View {
        PanelRow {
            Image(systemName: symbol).frame(width: 20).foregroundStyle(.secondary)
            Text(title).frame(width: 84, alignment: .leading)
            // 进度条自己会平滑地变到新读数；数字按位滚动，和面板一样
            LevelBar(value: value, tone: tone)
            Text(Fmt.percent(value)).fontWeight(.semibold).monospacedDigit().frame(width: 48, alignment: .trailing)
                .rollingNumber(Fmt.percent(value), value: value)
            Text(note).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).frame(width: 244, alignment: .leading)
                .rollingNumber(rollNote ? note : "")
        }
    }

    // 智能扫描结果
    private var scanResultSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            SectionTitle(title: L("扫描结果", "Scan Results"))
            GroupPanel {
                let junkSize = model.junk.result?.totalSize ?? 0
                PanelRow {
                    Image(systemName: "trash").frame(width: 20).foregroundStyle(.secondary)
                    Text(L("可清理的垃圾文件", "Junk files to clean"))
                    Spacer()
                    Text(Fmt.bytes(junkSize)).fontWeight(.semibold).monospacedDigit()
                        .rollingNumber(Fmt.bytes(junkSize), value: Double(junkSize))
                    Button(L("查看并清理", "Review and Clean")) { model.selection = .junk }
                }
                let risky = model.launch.items.filter { !$0.risks.isEmpty }.count
                PanelRow {
                    Image(systemName: "power").frame(width: 20).foregroundStyle(.secondary)
                    Text(L("需要检查的启动项", "Startup items to review"))
                    Spacer()
                    Text("\(risky)").fontWeight(.semibold).monospacedDigit()
                        .rollingNumber("\(risky)", value: Double(risky))
                    Button(L("查看", "Review")) { model.selection = .launchItems }
                }
                let off = [model.security?.sipEnabled, model.security?.gatekeeperEnabled, model.security?.fileVaultOn, model.security?.firewallEnabled]
                    .filter { $0 == false }.count
                PanelRow(showDivider: false) {
                    Image(systemName: "lock.shield").frame(width: 20).foregroundStyle(.secondary)
                    Text(L("未开启的安全设置", "Security settings off"))
                    Spacer()
                    Text("\(off)").fontWeight(.semibold).monospacedDigit()
                        .rollingNumber("\(off)", value: Double(off))
                    Button(L("查看", "Review")) { model.selection = .security }
                }
            }
        }
    }

    // 安全
    private var securitySection: some View {
        VStack(alignment: .leading, spacing: 9) {
            SectionTitle(title: L("安全", "Security"))
            GroupPanel {
                securityRow(L("系统完整性保护", "System Integrity Protection"), model.security?.sipEnabled)
                securityRow("FileVault", model.security?.fileVaultOn)
                securityRow(L("防火墙", "Firewall"), model.security?.firewallEnabled, last: true)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func securityRow(_ title: String, _ on: Bool?, last: Bool = false) -> some View {
        PanelRow(showDivider: !last) {
            Text(title)
            Spacer()
            // 查完时「正在检查…」淡出、结果淡入；开启 ↔ 关闭时图标替换
            securityState(on).valueMotion(on)
        }
    }

    @ViewBuilder
    private func securityState(_ on: Bool?) -> some View {
        if let on {
            let tone: Tone = on ? .ok : .warning
            Label {
                Text(on ? L("开启", "On") : L("关闭", "Off")).contentTransition(.opacity)
            } icon: {
                Image(systemName: tone.symbol)
                    .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
            }
            .foregroundStyle(tone.color)
            .transition(.opacity)
        } else {
            Text(model.securityLoading ? L("正在检查…", "Checking…") : L("未知", "Unknown"))
                .foregroundStyle(.secondary)
                .transition(.opacity)
        }
    }

    // 建议
    private var suggestionSection: some View {
        let issues = model.issues
        return VStack(alignment: .leading, spacing: 9) {
            SectionTitle(title: L("建议", "Suggestions"))
            GroupPanel {
                if issues.isEmpty {
                    PanelRow(showDivider: false) {
                        Label(L("暂无需要处理的事项", "No items need attention"), systemImage: Tone.ok.symbol)
                            .foregroundStyle(.secondary)
                    }
                    .transition(.opacity)
                } else {
                    ForEach(Array(issues.prefix(5).enumerated()), id: \.element.id) { index, issue in
                        PanelRow(showDivider: index < min(issues.count, 5) - 1) {
                            Image(systemName: issue.severity.tone.symbol)
                                .foregroundStyle(issue.severity.tone.color)
                                .accessibilityHidden(true)
                            Text(issue.title).lineLimit(2)
                            Spacer(minLength: 8)
                            Button(issue.actionTitle) { model.open(issue) }
                                .buttonStyle(AccentLinkStyle())
                        }
                        .transition(.opacity)
                    }
                }
            }
            // 显示的事项变了（多了、少了、清空）才淡入淡出；标题里的读数变了不动
            .valueMotion(issues.prefix(5).map(\.id))
        }
        .frame(maxWidth: .infinity)
    }
}
