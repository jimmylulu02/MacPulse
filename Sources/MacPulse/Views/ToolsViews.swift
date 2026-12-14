import SwiftUI
import AppKit
import PulseCore

// MARK: - AI 额度（菜单栏面板里的一页）

struct AIQuotaList: View {
    @Environment(AppModel.self) private var model
    private var ai: AIQuotaModel { model.ai }

    var body: some View {
        // 每 30 秒重画一次，让「x 分钟后重置」「x 分钟前的数据」跟着走
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 10) {
                // 每家一张毛玻璃卡片，和面板首页一样
                ForEach(AIProvider.allCases) { provider in
                    providerSection(provider, now: context.date).panelCard()
                }
                HStack {
                    Text(ai.lastRefresh.map { L("查询于 \(Fmt.time($0))", "Checked at \(Fmt.time($0))") } ?? "")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        ai.refresh(force: true)
                    } label: {
                        Label(L("刷新", "Refresh"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .disabled(ai.allLoading)
                }
            }
            // 显示中的重置时间过了，就补查那一家
            .onChange(of: context.date) { _, date in ai.refreshExpiredWindows(now: date) }
        }
        // 查询归模型所有，页面关掉不会中断
        .task { ai.refreshIfNeeded() }
    }

    @ViewBuilder
    private func providerSection(_ provider: AIProvider, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(provider.displayName).font(.headline)
                if case .success(let q)? = ai.results[provider], let plan = q.plan, !plan.isEmpty {
                    Text(plan.prefix(1).uppercased() + plan.dropFirst())
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(.fill.tertiary, in: Capsule())
                }
                Spacer()
                if ai.loading.contains(provider) { ProgressView().controlSize(.mini) }
            }
            switch ai.results[provider] {
            case .success(let q)?:
                ForEach(q.windows, id: \.kind) { window in
                    windowRow(window, now: now)
                }
                if provider == .codex {
                    // Codex 的数据是它最后一次请求时记下的
                    Text(L("数据来自 Codex 最近一次使用（\(Fmt.relative(q.asOf))）", "From Codex’s last request (\(Fmt.relative(q.asOf)))"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            case .failure(let error)?:
                Label(AIQuotaModel.message(for: error, provider: provider), systemImage: Tone.neutral.symbol)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case nil:
                Text(L("正在查询…", "Checking…")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// 显示的剩余比例：重置时间已经过了就按已重置（100%），不再显示旧的百分比。
    static func remainingShown(_ w: QuotaWindow, now: Date) -> Double {
        if let reset = w.resetsAt, reset <= now { return 1 }
        return w.remainingFraction
    }

    private func windowRow(_ w: QuotaWindow, now: Date) -> some View {
        let remaining = Self.remainingShown(w, now: now)
        let tone: Tone = remaining <= 0.1 ? .critical : remaining <= 0.25 ? .warning : .ok
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(w.kind == .fiveHour ? L("5 小时", "5-hour") : L("本周", "Weekly"))
                    .frame(width: 52, alignment: .leading)
                LevelBar(value: remaining, tone: tone)
                Text(L("剩 \(Fmt.percent(remaining))", "\(Fmt.percent(remaining)) left"))
                    .fontWeight(.semibold).monospacedDigit()
                    .frame(width: 70, alignment: .trailing)
            }
            if let reset = Fmt.resetText(w.resetsAt, now: now) {
                Text(reset).font(.caption).foregroundStyle(.secondary).padding(.leading, 60)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 网速测试（面板里的紧凑版）

struct SpeedTestCompact: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var openMain: () -> Void
    private var speed: SpeedTestModel { model.speed }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 结果（或进度、说明）放在一张毛玻璃卡片上；开始、结束测速时内容淡入淡出
            VStack(alignment: .leading, spacing: 10) {
                if speed.running {
                    SpeedTestProgress(startedAt: speed.startedAt).transition(.opacity)
                } else if let r = speed.latest {
                    SpeedTestNumbers(result: r, compact: true).transition(.opacity)
                } else {
                    Text(L("测一下当前网络的下载、上传速度和延迟。大约 15 秒，会用掉几百 MB 流量。",
                           "Measure your current download and upload speed and latency. Takes about 15 seconds and uses a few hundred MB of data."))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let err = speed.errorMessage {
                    Label(err, systemImage: Tone.warning.symbol).foregroundStyle(.orange).font(.callout)
                }
            }
            .panelCard()
            .animation(PanelMotion.value(reduceMotion: reduceMotion), value: speed.running)
            SpeedTestRoutePicker()
            HStack(spacing: 8) {
                Button {
                    speed.running ? speed.cancel() : speed.start()
                } label: {
                    Text(speed.running ? L("停止", "Stop") : speed.latest == nil ? L("开始测速", "Start Test") : L("再测一次", "Test Again"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                Button {
                    openMain()
                } label: {
                    Text(L("详细信息", "Details")).frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
            }
            .controlSize(.large)
            .buttonBorderShape(MenuBarPanel.buttonShape)
        }
        // 读一下 Wi-Fi 状态，连着 Wi-Fi 时才能在这里选「只测 Wi-Fi」
        .task { await speed.refreshWiFi() }
    }
}

/// 选测速走哪条网络：自动（系统当前用的）或只走 Wi-Fi。Wi-Fi 没连上时不显示。
struct SpeedTestRoutePicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let speed = model.speed
        if speed.canChooseWiFi {
            Picker(L("测速网络", "Network"), selection: Bindable(speed).onlyWiFi) {
                Text(L("自动", "Automatic")).tag(false)
                Text("Wi-Fi").tag(true)
            }
            .pickerStyle(.segmented)
            .disabled(speed.running)
            .fixedSize()
        }
    }
}

/// 测速进行中：networkQuality 只在结束时给结果，所以按时间估算进度。
struct SpeedTestProgress: View {
    let startedAt: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let elapsed = Self.elapsed(since: startedAt, at: context.date)
            let total = Double(SpeedTestModel.seconds + 3)
            VStack(alignment: .leading, spacing: 6) {
                Text(L("正在测速…", "Testing…")).font(.headline)
                ProgressView(value: min(elapsed / total, 0.97))
                Text(L("已用 \(Int(elapsed)) 秒，大约需要 \(Int(total)) 秒", "\(Int(elapsed)) s of about \(Int(total)) s"))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    /// 已经测了多少秒；系统时间往回调过时不会是负数。
    static func elapsed(since start: Date?, at now: Date) -> TimeInterval {
        max(0, start.map { now.timeIntervalSince($0) } ?? 0)
    }
}

struct SpeedTestNumbers: View {
    let result: SpeedTestResult
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 14) {
            HStack(spacing: compact ? 16 : 32) {
                bigNumber(L("下载", "Download"), Fmt.bitrate(result.downloadBitsPerSecond), symbol: "arrow.down.circle.fill")
                bigNumber(L("上传", "Upload"), Fmt.bitrate(result.uploadBitsPerSecond), symbol: "arrow.up.circle.fill")
            }
            if result.idleLatencyMilliseconds != nil || result.responsivenessRPM != nil {
                HStack(spacing: 6) {
                    if let ms = result.idleLatencyMilliseconds {
                        Text(L("延迟 \(Int(ms.rounded())) 毫秒", "Latency \(Int(ms.rounded())) ms"))
                    }
                    if let rpm = result.responsivenessRPM {
                        let (text, tone) = SpeedTestModel.responsivenessText(rpm)
                        // 只有前面有延迟时才加分隔点
                        if result.idleLatencyMilliseconds != nil { Text("·") }
                        Text(L("响应能力", "Responsiveness"))
                        Text(text).foregroundStyle(tone.color).fontWeight(.medium)
                        Text("(\(Int(rpm.rounded())) RPM)").foregroundStyle(.secondary)
                    }
                }
                .font(compact ? .callout : .body)
            }
            Text(L("\(SpeedTestModel.connectionText(result.connection))\(result.interfaceName.map { "（\($0)）" } ?? "") · \(Fmt.time(result.date)) 测得",
                   "\(SpeedTestModel.connectionText(result.connection))\(result.interfaceName.map { " (\($0))" } ?? "") · measured at \(Fmt.time(result.date))"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func bigNumber(_ title: String, _ value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: symbol).font(.caption).foregroundStyle(.secondary)
            Text(value).font(compact ? .title2.weight(.semibold) : .largeTitle.weight(.semibold)).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 网速测试（主窗口页面）

struct SpeedTestView: View {
    @Environment(AppModel.self) private var model
    private var speed: SpeedTestModel { model.speed }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageIntro(text: L("用 macOS 自带的测速工具（连接苹果的测速服务器）测当前网络的下载、上传速度和响应能力。一次大约 15 秒，会用掉几百 MB 流量，用手机热点时请留意。",
                                  "Uses macOS’s built-in tool (Apple’s test servers) to measure download and upload speed and responsiveness. A test takes about 15 seconds and uses a few hundred MB of data — keep that in mind on a hotspot."))
                GroupPanel {
                    VStack(alignment: .leading, spacing: 14) {
                        if speed.running {
                            SpeedTestProgress(startedAt: speed.startedAt)
                        } else if let r = speed.latest {
                            SpeedTestNumbers(result: r)
                        } else {
                            Text(L("还没有测过。", "No test yet.")).foregroundStyle(.secondary)
                        }
                        if let err = speed.errorMessage {
                            Label(err, systemImage: Tone.warning.symbol).foregroundStyle(.orange)
                        }
                        HStack(spacing: 16) {
                            Button {
                                speed.running ? speed.cancel() : speed.start()
                            } label: {
                                Text(speed.running ? L("停止", "Stop") : speed.latest == nil ? L("开始测速", "Start Test") : L("再测一次", "Test Again"))
                                    .frame(minWidth: 120)
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.large)
                            SpeedTestRoutePicker()
                        }
                    }
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                wifiSection
                historySection
            }
            .padding(20)
            .frame(maxWidth: 820, alignment: .leading)
        }
        .task {
            // 页面打开时每 5 秒刷新一次 Wi-Fi 信号
            while !Task.isCancelled {
                await speed.refreshWiFi()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    @ViewBuilder
    private var wifiSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "Wi-Fi")
            GroupPanel {
                if let w = speed.wifi {
                    if !w.poweredOn {
                        PanelRow(showDivider: false) { Text(L("Wi-Fi 已关闭", "Wi-Fi is off")).foregroundStyle(.secondary) }
                    } else if !w.connected {
                        PanelRow(showDivider: false) { Text(L("Wi-Fi 已打开，但没有连上网络", "Wi-Fi is on but not connected")).foregroundStyle(.secondary) }
                    } else {
                        if let ssid = w.ssid { row(L("网络", "Network"), ssid) }
                        if let s = w.signal {
                            let (text, tone) = SpeedTestModel.signalText(s)
                            PanelRow {
                                Text(L("信号", "Signal")).foregroundStyle(.secondary)
                                Spacer()
                                Text(text).foregroundStyle(tone.color).fontWeight(.medium)
                                if let rssi = w.rssi { Text("\(rssi) dBm").foregroundStyle(.secondary).monospacedDigit() }
                            }
                        }
                        if let rssi = w.rssi, let noise = w.noise {
                            row(L("噪声 / 信噪比", "Noise / SNR"), "\(noise) dBm · \(rssi - noise) dB")
                        }
                        if let rate = w.transmitRateMbps { row(L("连接速率", "Link Rate"), "\(Int(rate.rounded())) Mbps") }
                        if let ch = w.channel {
                            row(L("信道", "Channel"), [w.band, L("信道 \(ch)", "Channel \(ch)"), w.channelWidthMHz.map { "\($0) MHz" }]
                                .compactMap { $0 }.joined(separator: " · "))
                        }
                        if let std = w.standard { row(L("标准", "Standard"), std) }
                        PanelRow(showDivider: false) {
                            Text(L("接口", "Interface")).foregroundStyle(.secondary)
                            Spacer()
                            Text(w.interfaceName).monospaced()
                        }
                    }
                } else if speed.wifiLoaded {
                    PanelRow(showDivider: false) { Text(L("这台 Mac 没有 Wi-Fi", "This Mac has no Wi-Fi")).foregroundStyle(.secondary) }
                } else {
                    PanelRow(showDivider: false) { ProgressView().controlSize(.small) }
                }
            }
            if let r = speed.latest, r.connection != .wifi, speed.wifi?.connected == true {
                Text(L("上面的测速走的是\(SpeedTestModel.connectionText(r.connection))，不是 Wi-Fi：系统会优先用有线网络。想单独测 Wi-Fi，把「测速网络」选成 Wi-Fi。",
                       "The test above used \(SpeedTestModel.connectionText(r.connection)), not Wi-Fi — macOS prefers the wired connection. To test Wi-Fi alone, set Network to Wi-Fi."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var historySection: some View {
        if !speed.history.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    SectionTitle(title: L("最近的测速", "Recent Tests"))
                    Button(L("清除", "Clear")) { speed.clearHistory() }.buttonStyle(.borderless)
                }
                GroupPanel {
                    ForEach(Array(speed.history.prefix(10).enumerated()), id: \.element.id) { index, record in
                        PanelRow(showDivider: index < min(speed.history.count, 10) - 1) {
                            Text("\(Fmt.date(record.date)) \(Fmt.time(record.date))").foregroundStyle(.secondary).monospacedDigit()
                            Spacer()
                            Text("↓ \(Fmt.bitrate(record.download))").monospacedDigit()
                            Text("↑ \(Fmt.bitrate(record.upload))").monospacedDigit().frame(minWidth: 90, alignment: .trailing)
                            Text(SpeedTestModel.connectionText(ConnectionKind(rawValue: record.connection) ?? .other))
                                .foregroundStyle(.secondary).frame(minWidth: 70, alignment: .trailing)
                        }
                    }
                }
            }
        }
    }

    private func row(_ key: String, _ value: String) -> some View {
        PanelRow {
            Text(key).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
    }
}
