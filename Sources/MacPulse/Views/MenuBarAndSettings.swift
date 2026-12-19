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
    @Environment(\.dismiss) private var dismiss
    /// 拆成两个进程后，面板是自己做的窗口，关面板用这个（MenuBarExtra 里是 dismiss）。
    @Environment(\.closePanel) private var closePanel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 换页时，「AI 额度」「测速」两个玻璃按钮变形成子页左上角的返回按钮（同一个 glassEffectID）。
    @Namespace private var glass

    var body: some View {
        // 同一个容器里的玻璃一起渲染，带同一 ID 的玻璃在换页时变形过去。
        // spacing 小于按钮之间的距离，平时相邻的按钮不会粘在一起。
        GlassEffectContainer(spacing: 2) {
            ZStack(alignment: .top) {
                switch model.panelPage {
                case .status:
                    statusPage.transition(pageTransition(from: .leading))
                case .ai:
                    subpage(L("AI 额度", "AI Quota"), glassID: .ai) { AIQuotaList() }
                        .transition(pageTransition(from: .trailing))
                case .speed:
                    subpage(L("网速测试", "Speed Test"), glassID: .speed) {
                        SpeedTestCompact {
                            showMain()
                            model.selection = .speedTest
                        }
                    }
                    .transition(pageTransition(from: .trailing))
                }
            }
        }
        .padding(14)
        .frame(width: 320)
        .onDisappear { model.panelPage = .status }
        // 看不看得见只听面板窗口的遮挡状态（同主窗口；收起再打开时同一个探针照实再报）
        .onWindowVisibilityChange { model.reportPanel(probe: $0, visible: $1) }
        .environment(\.liveReadings, model.panelVisible)
    }

    /// 换页：新页从行进方向移进来 8 点并淡入；旧页很快淡出（退出比进入短），两页的文字不会叠在一起太久。
    /// 减弱动态效果时只淡入淡出。
    private func pageTransition(from edge: HorizontalEdge) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(insertion: .opacity.combined(with: .offset(x: edge == .leading ? -8 : 8)),
                           removal: .opacity.animation(PanelMotion.exit))
    }

    /// 读数（百分比、网速、开机时长、进程排名）变了时的动画。面板收起后 SwiftUI 不销毁它，
    /// 这时读数直接换，不在看不见的面板里逐帧画滚动的数字。
    private var readingMotion: Animation? {
        PanelMotion.value(reduceMotion: reduceMotion || !model.panelVisible)
    }

    /// 玻璃按钮的变形 ID：打开「减弱动态效果」时不给 ID，换页只淡入淡出，不变形。
    private func morphID(_ page: AppModel.PanelPage) -> AppModel.PanelPage? {
        reduceMotion ? nil : page
    }

    private var glassTransition: GlassEffectTransition {
        reduceMotion ? .identity : .matchedGeometry
    }

    private func go(_ page: AppModel.PanelPage) {
        withAnimation(PanelMotion.page(reduceMotion: reduceMotion)) { model.panelPage = page }
    }

    /// 面板里的子页：左上角一个圆形玻璃返回按钮（由首页对应的按钮变形而来）。
    private func subpage<Content: View>(_ title: String, glassID: AppModel.PanelPage,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    go(.status)
                } label: {
                    Image(systemName: "chevron.left").fontWeight(.semibold).frame(width: 16, height: 16)
                }
                .buttonStyle(SmallGlassButtonStyle(shape: Circle(), size: CGSize(width: 28, height: 28),
                                                   morph: .init(id: morphID(glassID), namespace: glass, transition: glassTransition)))
                .accessibilityLabel(L("返回", "Back"))
                Text(title).font(.headline)
                Spacer()
            }
            sectionBreak
            content()
        }
    }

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
                        // 面板看不见时（收起后 SwiftUI 不销毁它）不在后台一直画重复的符号动画，同读数（见 liveReadings）
                        .symbolEffect(.pulse, isActive: model.smartScan == .running && !reduceMotion && model.panelVisible)
                }
                .buttonStyle(PanelButtonStyle(prominent: true))
                .disabled(model.smartScan == .running)
                Button {
                    go(.ai)
                } label: {
                    Label(L("AI 额度", "AI Quota"), systemImage: "sparkles")
                }
                .buttonStyle(PanelButtonStyle(morph: .init(id: morphID(.ai), namespace: glass, transition: glassTransition)))
            }
            .padding(.top, 10)
            sectionBreak
            if let s = model.snapshot {
                section {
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
                }
                // 网络单独一段，只放网络相关的内容
                sectionBreak
                section { network(s.network) }
                sectionBreak
                section {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(L("CPU 占用最高", "Top CPU"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.bottom, 2)
                        ForEach(model.panelProcesses) { p in
                            pair(p.name, Fmt.cpu(p.cpuPercent), primaryKey: true)
                        }
                    }
                    // 排名变化时各行滑到新位置，不是一下子跳
                    .animation(readingMotion, value: model.panelProcesses.map(\.id))
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 120)
            }
            // 底部：横跨整个面板的「打开主窗口」
            Button {
                showMain()
            } label: {
                Text(L("打开主窗口", "Open MacPulse"))
            }
            .buttonStyle(PanelButtonStyle())
            .padding(.top, 12)
        }
    }

    /// 段与段之间的留白（每段在自己的卡片上，不再用分隔线）。
    private var sectionBreak: some View { Color.clear.frame(height: 10) }

    /// 一段内容放在一张毛玻璃卡片上。
    private func section<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content().panelCard()
    }

    /// 网络：标题行右边一个小的「测速」按钮；下面一行是实时速率；测过的话，再下面一行小字显示上次测速结果。
    private func network(_ n: NetworkUsage) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(L("网络", "Network") + (n.connectionType.map { " · \($0)" } ?? ""))
                    .foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    go(.speed)
                } label: {
                    Label(model.speed.running ? L("正在测速…", "Testing…") : L("测速", "Speed Test"), systemImage: "speedometer")
                        .symbolEffect(.variableColor.iterative, isActive: model.speed.running && !reduceMotion && model.panelVisible)
                        .font(.caption)
                }
                .buttonStyle(SmallGlassButtonStyle(shape: Capsule(), size: nil,
                                                   morph: .init(id: morphID(.speed), namespace: glass, transition: glassTransition)))
            }
            .frame(height: 24)
            // 按显示出来的文字触发动画：文字没变就不动，任何一边变了都会动
            let rates = "↓ \(Fmt.rate(n.downloadBytesPerSecond))   ↑ \(Fmt.rate(n.uploadBytesPerSecond))"
            Text(rates)
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(readingMotion, value: rates)
            if let r = model.speed.latest {
                let last = L("上次测速 ↓\(Fmt.bitrate(r.downloadBitsPerSecond)) ↑\(Fmt.bitrate(r.uploadBitsPerSecond))",
                             "Last test ↓\(Fmt.bitrate(r.downloadBitsPerSecond)) ↑\(Fmt.bitrate(r.uploadBitsPerSecond))")
                // 测完新结果时数字按位滚动
                Text(last)
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                    .rollingNumber(last)
            }
        }

    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.info?.modelName ?? "Mac").font(.headline)
                let n = model.attentionCount
                Label(n == 0 ? L("一切正常", "No issues") : L("\(n) 项需要注意", "Attention needed: \(n)"),
                      systemImage: n == 0 ? Tone.ok.symbol : Tone.warning.symbol)
                    .foregroundStyle(n == 0 ? Tone.ok.color : Tone.warning.color)
                    .font(.callout)
                    // 状态变了（正常 ↔ 需要注意）时图标替换、文字淡入淡出
                    .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
                    .animation(readingMotion, value: n)
                // 开机时长不是占用率，作为这台 Mac 的状态信息放在标题下面。
                // 第一次读数还没回来时先显示「—」占住这一行，读数到了下面的内容不会被往下推
                let up = model.snapshot.map { Fmt.uptime($0.uptime) } ?? "—"
                Text(L("已开机 \(up)", "Uptime \(up)"))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                    .contentTransition(.numericText())
                    .animation(readingMotion, value: up)
            }
            Spacer()
            Menu {
                Button(L("设置…", "Settings…")) {
                    if AgentLink.isSplit {
                        WindowOpener.showSettings()
                        closePanel()
                    } else {
                        NSApp.activate()
                        openSettings()
                        dismiss()
                    }
                }
                Divider()
                Button(L("退出 MacPulse", "Quit MacPulse")) { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .padding(5)
            .softHover(Circle(), strength: 0.1)
            .padding(-5)
            .accessibilityLabel(L("设置和退出", "Settings and Quit"))
        }
    }

    private func meter(_ title: String, _ value: Double, tone: Tone? = nil) -> some View {
        GridRow {
            Text(title).lineLimit(1).fixedSize()
            LevelBar(value: value, tone: tone)
            Text(Fmt.percent(value)).fontWeight(.semibold).monospacedDigit().frame(width: 44, alignment: .trailing)
                // 数字按位滚动到新值
                .contentTransition(.numericText(value: value))
        }
        .frame(height: 26)
        // 显示的百分比变了，进度条和数字一起平滑地变过去（减弱动态效果时直接变）；
        // 读数只差零点几、显示的数字没变时不做动画，面板开着时省一点 CPU
        .animation(readingMotion, value: Fmt.percent(value))
    }

    private func pair(_ key: String, _ value: String, primaryKey: Bool = false) -> some View {
        HStack {
            Text(key).foregroundStyle(primaryKey ? .primary : .secondary).lineLimit(1)
            Spacer()
            Text(value).monospacedDigit()
                .contentTransition(.numericText())
                .animation(readingMotion, value: value)
        }
        .frame(height: 22)
    }

    /// 打开主窗口并收起面板：面板的层级比普通窗口高，不收起就一直挡在主窗口上面。
    private func showMain() {
        if AgentLink.isSplit {
            WindowOpener.openMain()
            closePanel()
            return
        }
        openWindow(id: "main")
        NSApp.activate()
        dismiss()
    }
}

// MARK: - 设置

struct SettingsView: View {
    @Environment(Prefs.self) private var prefs
    @Environment(AppModel.self) private var model

    var body: some View {
        // 高度正好放下内容；「登录时自动打开」失败时底下多一行说明。
        // 英文的「清理方式」选项更长，会排成两行，窗口要高一些
        TabView {
            Tab(L("通用", "General"), systemImage: "gearshape") { GeneralSettings().frame(height: model.ui.loginError == nil ? 560 : 615) }
            Tab(L("清理", "Cleaning"), systemImage: "trash") { CleaningSettings().frame(height: prefs.isChinese ? 270 : 315) }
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
            // 像系统设置里给应用换语言：菜单栏要重新打开才变，给一个「重新打开」按钮
            if prefs.menusNeedRelaunch {
                LabeledContent {
                    if Relaunch.isAvailable {
                        Button(L("重新打开", "Relaunch")) { Relaunch.now() }
                    }
                } label: {
                    Text(L("菜单栏在重新打开后切换", "The menu bar changes after relaunch"))
                        .foregroundStyle(.secondary)
                }
            }

            Section(L("外观", "Appearance")) {
                LabeledContent(L("配色", "Accent Color")) { AccentPicker(prefs: prefs) }
            }

            Section(L("菜单栏", "Menu Bar")) {
                Toggle(L("在菜单栏显示 MacPulse", "Show MacPulse in the menu bar"), isOn: $prefs.showMenuBarExtra)
                Picker(L("图标旁显示", "Next to the icon"), selection: $prefs.menuBarMetric) {
                    ForEach(MenuBarMetric.allCases) { Text($0.label).tag($0) }
                }
                .disabled(!prefs.showMenuBarExtra)
            }

            Section(L("监控", "Monitoring")) {
                Picker(L("窗口打开时的刷新频率", "Refresh while open"), selection: $prefs.refreshInterval) {
                    Text(L("每秒", "Every second")).tag(1.0)
                    Text(L("每 2 秒", "Every 2 seconds")).tag(2.0)
                    Text(L("每 5 秒", "Every 5 seconds")).tag(5.0)
                }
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

            Section(L("反馈", "Feedback")) {
                LabeledContent(L("报告问题", "Report a Problem")) {
                    Link(L("在 GitHub 上报告…", "Report on GitHub…"), destination: Feedback.bugReportURL())
                }
                LabeledContent(L("建议新功能", "Suggest a Feature")) {
                    Link(L("在 GitHub 上建议…", "Suggest on GitHub…"), destination: Feedback.featureRequestURL())
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { launchAtLogin = SMAppService.mainApp.status == .enabled }
    }
}

/// 一排色块加一个取色器，下面写着当前选的颜色名（和「系统设置 › 外观」的排法一致）。
private struct AccentPicker: View {
    let prefs: Prefs

    private var choices: [AccentChoice] {
        AccentChoice.swatches + (prefs.customAccentHex.isEmpty ? [] : [.custom])
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 8) {
                ForEach(choices) { swatch($0) }
                ColorPicker(L("选取颜色", "Choose Color"), selection: Binding(
                    get: { Color(nsColor: AccentColor.parse(prefs.customAccentHex) ?? prefs.accentNSColor) },
                    set: { picked in
                        guard let hex = AccentColor.hex(NSColor(picked)) else { return }
                        prefs.customAccentHex = hex
                        prefs.accent = .custom
                    }), supportsOpacity: false)
                    .labelsHidden()
                    .help(L("选取颜色", "Choose Color"))
            }
            Text(prefs.accent.label).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func swatch(_ choice: AccentChoice) -> some View {
        let selected = prefs.accent == choice
        return Button {
            prefs.accent = choice
        } label: {
            Circle()
                .fill(Color(nsColor: choice.nsColor(customHex: prefs.customAccentHex)))
                .overlay { Circle().strokeBorder(.primary.opacity(0.2), lineWidth: 1) }
                // 跟随系统和蓝色常常是同一个颜色，用图标区分
                .overlay {
                    if choice == .system {
                        Image(systemName: "circle.lefthalf.filled").resizable().foregroundStyle(.white.opacity(0.85)).padding(4)
                    }
                }
                .frame(width: 18, height: 18)
                .padding(3)
                .overlay { if selected { Circle().strokeBorder(.primary, lineWidth: 2) } }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(choice.label)
        .accessibilityLabel(choice.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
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
            }
            Section(L("大文件", "Large Files")) {
                Picker(L("最小文件大小", "Minimum file size"), selection: $prefs.largeFileThresholdMB) {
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
            }
        }
        .formStyle(.grouped)
    }
}
