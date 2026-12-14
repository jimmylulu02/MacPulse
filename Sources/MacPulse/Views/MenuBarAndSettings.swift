import SwiftUI
import AppKit
import ServiceManagement
import PulseCore

// MARK: - 菜单栏面板
// HIG（the-menu-bar.md › Menu bar extras）建议优先用菜单；这里要实时刷新的数据和容量条放不进菜单，所以用面板。

struct MenuBarPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Group {
            switch model.panelPage {
            case .status: statusPage
            case .ai: subpage(L("AI 额度", "AI Quota")) { AIQuotaList() }
            case .speed: subpage(L("网速测试", "Speed Test")) {
                SpeedTestCompact {
                    showMain()
                    model.selection = .speedTest
                }
            }
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear {
            model.panelVisible = true
            Task { await model.sampleNow() }
        }
        .onDisappear {
            model.panelVisible = false
            model.panelPage = .status
        }
    }

    /// 面板里的子页：左上角返回。
    private func subpage<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    model.panelPage = .status
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(L("返回", "Back"))
                Text(title).font(.headline)
                Spacer()
            }
            Divider().padding(.vertical, 8)
            content()
        }
    }

    /// 面板里按钮的圆角。
    static let buttonShape = ButtonBorderShape.roundedRectangle(radius: 12)

    private var statusPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            // 顶部：智能扫描、AI 额度
            HStack(spacing: 8) {
                Button {
                    showMain()
                    model.selection = .overview
                    model.runSmartScan()
                } label: {
                    Label(model.smartScan == .running ? L("正在扫描…", "Scanning…") : L("智能扫描", "Smart Scan"),
                          systemImage: "sparkle.magnifyingglass")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(model.smartScan == .running)
                Button {
                    model.panelPage = .ai
                } label: {
                    Label(L("AI 额度", "AI Quota"), systemImage: "sparkles").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
            }
            .controlSize(.large)
            .buttonBorderShape(Self.buttonShape)
            .padding(.top, 10)
            Divider().padding(.vertical, 10)
            if let s = model.snapshot {
                // Grid：标签列按最长的标签自动定宽，英文的 Memory、Battery 不会被截断
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 0) {
                    meter(L("CPU", "CPU"), s.cpu.total)
                    // GPU 也是占用率，和 CPU 放在一起（读不到时不显示）
                    if let g = s.gpu.utilization { meter("GPU", g) }
                    meter(L("内存", "Memory"), model.memoryFraction, tone: model.memoryIsStrained ? .warning : Tone.load(model.memoryFraction, warn: 0.97, critical: 1.1))
                    meter(L("磁盘", "Disk"), model.diskFraction, tone: Tone.load(model.diskFraction, warn: 0.85, critical: 0.95))
                    if let b = s.battery {
                        meter(L("电池", "Battery"), b.level, tone: b.level < 0.1 ? .critical : b.level < 0.2 ? .warning : .ok)
                    }
                }
                // 网络单独一段，只放网络相关的内容
                Divider().padding(.vertical, 8)
                network(s.network)
                Divider().padding(.vertical, 8)
                Text(L("CPU 占用最高", "Top CPU"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 2)
                ForEach(model.panelProcesses) { p in
                    pair(p.name, Fmt.cpu(p.cpuPercent), primaryKey: true)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 120)
            }
            // 底部：横跨整个面板的「打开主窗口」
            Button {
                showMain()
            } label: {
                Text(L("打开主窗口", "Open MacPulse")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .buttonBorderShape(Self.buttonShape)
            .padding(.top, 12)
        }
    }

    /// 网络：标题行右边一个小的「测速」按钮；下面一行是实时速率；测过的话，再下面一行小字显示上次测速结果。
    private func network(_ n: NetworkUsage) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(L("网络", "Network") + (n.connectionType.map { " · \($0)" } ?? ""))
                    .foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    model.panelPage = .speed
                } label: {
                    Label(model.speed.running ? L("测速中…", "Testing…") : L("测速", "Speed Test"), systemImage: "speedometer")
                        .font(.caption)
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .buttonBorderShape(.capsule)
            }
            .frame(height: 24)
            Text("↓ \(Fmt.rate(n.downloadBytesPerSecond))   ↑ \(Fmt.rate(n.uploadBytesPerSecond))").monospacedDigit()
            if let r = model.speed.latest {
                Text(L("上次测速 ↓\(Fmt.bitrate(r.downloadBitsPerSecond)) ↑\(Fmt.bitrate(r.uploadBitsPerSecond))",
                       "Last test ↓\(Fmt.bitrate(r.downloadBitsPerSecond)) ↑\(Fmt.bitrate(r.uploadBitsPerSecond))"))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
        }
        .padding(.bottom, 2)
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.info?.modelName ?? "Mac").font(.headline)
                let n = model.attentionCount
                Label(n == 0 ? L("一切正常", "All good") : L("\(n) 项需要注意", "\(n) need attention"),
                      systemImage: n == 0 ? Tone.ok.symbol : Tone.warning.symbol)
                    .foregroundStyle(n == 0 ? Tone.ok.color : Tone.warning.color)
                    .font(.callout)
                // 开机时长不是占用率，作为这台 Mac 的状态信息放在标题下面。
                // 第一次读数还没回来时先显示「—」占住这一行，读数到了下面的内容不会被往下推
                let up = model.snapshot.map { Fmt.uptime($0.uptime) } ?? "—"
                Text(L("已开机 \(up)", "Up \(up)"))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
            Spacer()
            Menu {
                Button(L("设置…", "Settings…")) {
                    NSApp.activate()
                    openSettings()
                }
                Divider()
                Button(L("退出 MacPulse", "Quit MacPulse")) { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(L("设置和退出", "Settings and Quit"))
        }
    }

    private func meter(_ title: String, _ value: Double, tone: Tone? = nil) -> some View {
        GridRow {
            Text(title).lineLimit(1).fixedSize()
            LevelBar(value: value, tone: tone)
            Text(Fmt.percent(value)).fontWeight(.semibold).monospacedDigit().frame(width: 44, alignment: .trailing)
        }
        .frame(height: 26)
    }

    private func pair(_ key: String, _ value: String, primaryKey: Bool = false) -> some View {
        HStack {
            Text(key).foregroundStyle(primaryKey ? .primary : .secondary).lineLimit(1)
            Spacer()
            Text(value).monospacedDigit()
        }
        .frame(height: 22)
    }

    private func showMain() {
        openWindow(id: "main")
        NSApp.activate()
    }
}

// MARK: - 设置

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab(L("通用", "General"), systemImage: "gearshape") { GeneralSettings().frame(height: 480) }
            Tab(L("清理", "Cleaning"), systemImage: "trash") { CleaningSettings().frame(height: 340) }
        }
        .frame(width: 520)
    }
}

private struct GeneralSettings: View {
    @Environment(Prefs.self) private var prefs
    @Environment(AppModel.self) private var model
    private var launchAtLogin: Bool {
        get { model.ui.launchAtLogin }
        nonmutating set { model.ui.launchAtLogin = newValue }
    }
    private var loginError: String? {
        get { model.ui.loginError }
        nonmutating set { model.ui.loginError = newValue }
    }

    var body: some View {
        @Bindable var prefs = prefs
        Form {
            Picker(L("语言", "Language"), selection: $prefs.language) {
                ForEach(AppLanguage.allCases) { Text($0.label).tag($0) }
            }
            Text(L("切换后立即生效。「编辑」「窗口」等系统菜单会在下次打开 MacPulse 时切换。",
                   "Takes effect right away. System menus such as Edit and Window switch the next time you open MacPulse."))
                .font(.callout).foregroundStyle(.secondary)

            Section(L("菜单栏", "Menu Bar")) {
                Toggle(L("在菜单栏显示 MacPulse", "Show MacPulse in the menu bar"), isOn: $prefs.showMenuBarExtra)
                Picker(L("图标旁显示", "Next to the icon"), selection: $prefs.menuBarMetric) {
                    ForEach(MenuBarMetric.allCases) { Text($0.label).tag($0) }
                }
                .disabled(!prefs.showMenuBarExtra)
            }

            Section(L("监控", "Monitoring")) {
                Picker(L("刷新频率", "Refresh"), selection: $prefs.refreshInterval) {
                    Text(L("每秒", "Every second")).tag(1.0)
                    Text(L("每 2 秒", "Every 2 seconds")).tag(2.0)
                    Text(L("每 5 秒", "Every 5 seconds")).tag(5.0)
                }
                Text(L("窗口和面板都关着时，自动放慢到每 5 秒一次以省电。", "When no window or panel is open, MacPulse slows to every 5 seconds to save power."))
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section(L("启动", "Startup")) {
                Toggle(L("登录时自动打开", "Open at login"), isOn: Binding(
                    get: { launchAtLogin },
                    set: { on in
                        loginError = nil
                        do {
                            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        } catch {
                            loginError = error.localizedDescription
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }))
                if let loginError {
                    Text(loginError).font(.callout).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { launchAtLogin = SMAppService.mainApp.status == .enabled }
    }
}

private struct CleaningSettings: View {
    @Environment(Prefs.self) private var prefs

    var body: some View {
        @Bindable var prefs = prefs
        Form {
            Section {
                Picker(L("清理方式", "When cleaning"), selection: $prefs.removalChoice) {
                    ForEach(RemovalChoice.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.radioGroup)
                Text(L("「移到废纸篓」更安全，但要清空废纸篓后才会释放空间。清空废纸篓本身始终是永久删除，会先问你。",
                       "Moving to the Trash is safer, but space is freed only after you empty the Trash. Emptying the Trash is always permanent and asks first."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section(L("大文件", "Large Files")) {
                Picker(L("至少多大才列出", "Minimum size"), selection: $prefs.largeFileThresholdMB) {
                    ForEach(Prefs.thresholdOptions, id: \.self) { mb in
                        Text(mb >= 1000 ? "1 GB" : "\(mb) MB").tag(mb)
                    }
                }
            }
            Section(L("记录", "History")) {
                LabeledContent(L("删除记录", "Removal log")) {
                    Button(L("在访达中显示", "Show in Finder")) {
                        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacPulse")
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        Finder.reveal([dir])
                    }
                }
                Text(L("每次清理都会记下删了什么、多大、成功与否。", "Every cleanup records what was removed, its size and whether it worked."))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
