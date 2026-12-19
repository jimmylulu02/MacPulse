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
                    Text(ai.lastRefresh.map { Self.checkedText($0, now: context.date) } ?? "")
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
                if case .success(let q)? = ai.results[provider], let plan = ai.planLabel(for: q) {
                    Text(plan)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(.fill.tertiary, in: Capsule())
                }
                Spacer()
                if ai.loading.contains(provider) { ProgressView().controlSize(.mini) }
            }
            let cached = ai.cachedAt[provider]
            switch ai.results[provider] {
            case .success(let q)? where !Self.windowsShown(q, cached: cached != nil, now: now).isEmpty:
                ForEach(Self.windowsShown(q, cached: cached != nil, now: now), id: \.kind) { window in
                    windowRow(window, now: now)
                }
                if let cached, provider != .codex {
                    // 还在查新的，先显示上次存下的：注明是多久以前的（时钟偏差时不会写成「之后」）
                    let ago = Fmt.relative(min(cached, now))
                    Text(L("\(ago)的数据", "As of \(ago.lowercased())"))
                        .font(.caption).foregroundStyle(.secondary)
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
            case nil, .success?:
                // 还没有结果，或存下的窗口都已过了重置时间：等新的
                Text(L("正在查询…", "Checking…")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// 要显示的窗口。显示的是上次存下的数据时，已经过了重置时间的窗口不显示：
    /// 不知道重置后又用了多少，不能显示成剩 100%（App 一直开着、重置时间在启动之后才过也一样）。
    static func windowsShown(_ quota: AIQuota, cached: Bool, now: Date) -> [QuotaWindow] {
        guard cached else { return quota.windows }
        return quota.windows.filter { ($0.resetsAt ?? .distantFuture) > now }
    }

    /// 「查询于 14:05」；不是今天查的（上次存下的结果）就带上日期。
    static func checkedText(_ date: Date, now: Date) -> String {
        let when = Calendar.current.isDate(date, inSameDayAs: now) ? Fmt.time(date) : "\(Fmt.date(date)) \(Fmt.time(date))"
        return L("查询于 \(when)", "Checked at \(when)")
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
                Text(L("剩余 \(Fmt.percent(remaining))", "\(Fmt.percent(remaining)) left"))
                    .fontWeight(.semibold).monospacedDigit()
                    .frame(width: 70, alignment: .trailing)
                    .rollingNumber(Fmt.percent(remaining), value: remaining)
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
                    Text(SpeedTestModel.costNote)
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
                    Text(speed.running ? L("停止", "Stop") : speed.latest == nil ? L("开始测速", "Start Test") : L("重新测速", "Test Again"))
                }
                .buttonStyle(PanelButtonStyle(prominent: true))
                Button {
                    openMain()
                } label: {
                    Text(L("详细信息", "Details"))
                }
                .buttonStyle(PanelButtonStyle())
            }
            if !speed.running && speed.latest != nil {
                Text(SpeedTestModel.costNote).font(.caption).foregroundStyle(.secondary)
            }
        }
        // 读一下 Wi-Fi 状态，连着 Wi-Fi 时才能在这里选「只测 Wi-Fi」
        .task { await speed.refreshWiFi() }
    }
}

/// 选测速走哪条网络：自动（系统当前用的）或只走 Wi-Fi。Wi-Fi 没连上时不显示。
struct SpeedTestRoutePicker: View {
    @Environment(\.appAccent) private var accent
    @Environment(AppModel.self) private var model

    var body: some View {
        let speed = model.speed
        if speed.canChooseWiFi {
            Picker(L("测速网络", "Network"), selection: Bindable(speed).onlyWiFi) {
                Text(L("自动", "Automatic")).tag(false)
                Text("Wi-Fi").tag(true)
            }
            .pickerStyle(.segmented)
            .tint(accent)
            .disabled(speed.running)
            .fixedSize()
        }
    }
}

/// 测速进行中：networkQuality 只在结束时给结果，所以按时间估算进度。
struct SpeedTestProgress: View {
    let startedAt: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 所在的窗口（主窗口或面板）看不看得见：关上、最小化、被挡住时进度条不走、不做动画（打开时一下子跳到当前进度）。
    @Environment(\.liveReadings) private var live

    /// 进度每隔多久算一次。
    static let tick: TimeInterval = 0.5

    var body: some View {
        TimelineView(.animation(minimumInterval: Self.tick, paused: !live)) { context in
            let elapsed = Self.elapsed(since: startedAt, at: context.date)
            let total = Double(SpeedTestModel.seconds + 3)
            VStack(alignment: .leading, spacing: 6) {
                Text(L("正在测速…", "Testing…")).font(.headline)
                // 每次更新匀速走完一格，进度条连续往前走，不一格一格跳
                let progress = min(elapsed / total, 0.97)
                ProgressView(value: progress)
                    .animation(reduceMotion || !live ? nil : .linear(duration: Self.tick), value: progress)
                Text(L("已用 \(Int(elapsed)) 秒，约需 \(Int(total)) 秒", "\(Int(elapsed)) s of about \(Int(total)) s"))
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
                bigNumber(L("下载", "Download"), result.downloadBitsPerSecond, symbol: "arrow.down.circle.fill")
                bigNumber(L("上传", "Upload"), result.uploadBitsPerSecond, symbol: "arrow.up.circle.fill")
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

    private func bigNumber(_ title: String, _ bitsPerSecond: Double, symbol: String) -> some View {
        let value = Fmt.bitrate(bitsPerSecond)
        return VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: symbol).font(.caption).foregroundStyle(.secondary)
            Text(value).font(compact ? .title2.weight(.semibold) : .largeTitle.weight(.semibold)).monospacedDigit()
                .rollingNumber(value, value: bitsPerSecond)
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
                GroupPanel {
                    VStack(alignment: .leading, spacing: 14) {
                        // 开始、结束测速时进度、结果、说明淡入淡出，和面板一样
                        if speed.running {
                            SpeedTestProgress(startedAt: speed.startedAt).transition(.opacity)
                        } else if let r = speed.latest {
                            SpeedTestNumbers(result: r).transition(.opacity)
                        } else {
                            Text(SpeedTestModel.costNote).foregroundStyle(.secondary).transition(.opacity)
                        }
                        if let err = speed.errorMessage {
                            Label(err, systemImage: Tone.warning.symbol).foregroundStyle(.orange)
                        }
                        HStack(spacing: 16) {
                            Button {
                                speed.running ? speed.cancel() : speed.start()
                            } label: {
                                Text(speed.running ? L("停止", "Stop") : speed.latest == nil ? L("开始测速", "Start Test") : L("重新测速", "Test Again"))
                                    .contentTransition(.identity)
                                    .frame(minWidth: 120)
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.large)
                            SpeedTestRoutePicker()
                        }
                        if !speed.running && speed.latest != nil {
                            Text(SpeedTestModel.costNote).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                wifiSection
                historySection
            }
            // 开始、结束测速，第一次有记录、清除记录时，内容平滑地换过去
            .valueMotion([speed.running, speed.latest == nil, speed.history.isEmpty])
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
                        PanelRow(showDivider: false) { Text(L("Wi-Fi 已开启，但未连接网络", "Wi-Fi is on but not connected")).foregroundStyle(.secondary) }
                    } else {
                        if let ssid = w.ssid { row(L("网络", "Network"), ssid) }
                        if let s = w.signal {
                            let (text, tone) = SpeedTestModel.signalText(s)
                            PanelRow {
                                Text(L("信号", "Signal")).foregroundStyle(.secondary)
                                Spacer()
                                // 信号档位变了淡入淡出，dBm 读数按位滚动
                                Text(text).foregroundStyle(tone.color).fontWeight(.medium).rollingNumber(text)
                                if let rssi = w.rssi {
                                    Text("\(rssi) dBm").foregroundStyle(.secondary).monospacedDigit()
                                        .rollingNumber("\(rssi) dBm", value: Double(rssi))
                                }
                            }
                        }
                        if let rssi = w.rssi, let noise = w.noise {
                            row(L("噪声 / 信噪比", "Noise / SNR"), "\(noise) dBm · \(rssi - noise) dB", rolls: true)
                        }
                        if let rate = w.transmitRateMbps { row(L("连接速率", "Link Rate"), "\(Int(rate.rounded())) Mbps", rolls: true, number: rate) }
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
                    PanelRow(showDivider: false) { Text(L("此 Mac 上未找到 Wi-Fi 接口", "No Wi-Fi interface was found on this Mac")).foregroundStyle(.secondary) }
                } else {
                    PanelRow(showDivider: false) { ProgressView().controlSize(.small) }
                }
            }
            if let r = speed.latest, r.connection != .wifi, speed.wifi?.connected == true {
                Text(L("上述测速使用\(SpeedTestModel.connectionText(r.connection))，而非 Wi-Fi", "The test above used \(SpeedTestModel.connectionText(r.connection)), not Wi-Fi"))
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
                    Button(L("清除", "Clear")) { withClickMotion { speed.clearHistory() } }.buttonStyle(.borderless)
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
                        .transition(.opacity)
                    }
                }
                // 新测完的一条在顶上淡入，旧的平滑往下让
                .valueMotion(speed.history.prefix(10).map(\.id))
            }
            .transition(.opacity)
        }
    }

    /// rolls：值是会变的读数（信噪比、速率）才滚动；网络名、信道这种不滚。
    private func row(_ key: String, _ value: String, rolls: Bool = false, number: Double? = nil) -> some View {
        PanelRow {
            Text(key).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit().rollingNumber(rolls ? value : "", value: number)
        }
    }
}
