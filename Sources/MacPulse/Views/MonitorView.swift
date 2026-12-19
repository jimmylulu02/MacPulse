import SwiftUI
import Charts
import AppKit
import PulseCore

struct MonitorView: View {
    @Environment(\.appAccent) private var accent
    @Environment(\.accentCompanion) private var companion
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if let s = model.snapshot {
                    HStack(alignment: .top, spacing: 22) {
                        chartCard(title: "CPU", value: Fmt.percent(s.cpu.total), number: s.cpu.total,
                                  subtitle: L("用户 \(Fmt.percent(s.cpu.user)) · 系统 \(Fmt.percent(s.cpu.system))",
                                              "User \(Fmt.percent(s.cpu.user)) · System \(Fmt.percent(s.cpu.system))")) {
                            percentChart(\.cpu, label: "CPU")
                        }
                        chartCard(title: L("内存", "Memory"), value: Fmt.percent(model.memoryFraction), number: model.memoryFraction,
                                  subtitle: L("已用 \(Fmt.memory(s.memory.used)) / \(Fmt.memory(s.memory.total))",
                                              "\(Fmt.memory(s.memory.used)) of \(Fmt.memory(s.memory.total)) used")) {
                            percentChart(\.memory, label: L("内存", "Memory"))
                        }
                    }
                    HStack(alignment: .top, spacing: 22) {
                        chartCard(title: L("网络", "Network"),
                                  value: "↓ \(Fmt.rate(s.network.downloadBytesPerSecond))", number: s.network.downloadBytesPerSecond,
                                  subtitle: "↑ \(Fmt.rate(s.network.uploadBytesPerSecond))", detail: s.network.connectionType) {
                            rateChart(\.download, \.upload, labels: (L("下载", "Down"), L("上传", "Up")))
                        }
                        chartCard(title: L("磁盘读写", "Disk Activity"),
                                  value: L("读 \(Fmt.rate(s.diskIO.readBytesPerSecond))", "Read \(Fmt.rate(s.diskIO.readBytesPerSecond))"),
                                  number: s.diskIO.readBytesPerSecond,
                                  subtitle: L("写 \(Fmt.rate(s.diskIO.writeBytesPerSecond))", "Write \(Fmt.rate(s.diskIO.writeBytesPerSecond))")) {
                            rateChart(\.diskRead, \.diskWrite, labels: (L("读取", "Read"), L("写入", "Write")))
                        }
                    }
                    coresSection(s)
                    detailsSection(s)
                    processesSection
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 300)
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 18)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Picker(L("排序", "Sort"), selection: Binding(
                    get: { model.processSort == .cpu ? 0 : 1 },
                    set: { model.processSort = $0 == 0 ? .cpu : .memory; Task { await model.sampleNow() } })) {
                    Text(L("按 CPU", "By CPU")).tag(0)
                    Text(L("按内存", "By Memory")).tag(1)
                }
                .pickerStyle(.segmented)
                .help(L("进程列表的排序方式", "Sort the process list"))
            }
        }
        .alert(L("无法结束进程", "Could Not End Process"),
               isPresented: Binding(get: { model.ui.processActionError != nil }, set: { if !$0 { model.ui.processActionError = nil } })) {
            Button(L("好", "OK"), role: .cancel) { model.ui.processActionError = nil }
        } message: {
            Text(model.ui.processActionError ?? "")
        }
        .confirmationDialog(processActionTitle,
                            isPresented: Binding(get: { model.ui.processActionPending != nil }, set: { if !$0 { model.ui.processActionPending = nil } })) {
            Button(model.ui.processActionPending?.force == true ? L("强制退出", "Force Quit") : L("结束进程", "End Process"), role: .destructive) {
                if let action = model.ui.processActionPending {
                    if action.force { model.forceQuitProcess(action.process) } else { model.terminateProcess(action.process) }
                }
                model.ui.processActionPending = nil
            }
            Button(L("取消", "Cancel"), role: .cancel) { model.ui.processActionPending = nil }
        } message: {
            Text(model.ui.processActionPending?.force == true
                 ? L("未保存的内容将丢失。", "Unsaved changes will be lost.")
                 : L("未保存的内容可能会丢失。", "Unsaved changes may be lost."))
        }
    }

    // MARK: 图表

    /// number：大数字是百分比时传进来，数字按增减往上或往下滚。detail：靠右放的不变文字（连接类型），不跟着速率左右挪。
    private func chartCard<C: View>(title: String, value: String, number: Double? = nil, subtitle: String, detail: String? = nil,
                                    @ViewBuilder chart: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline).lineLimit(1)
                Spacer()
                Text(value).font(.title3.weight(.semibold)).monospacedDigit().lineLimit(1).rollingNumber(value, value: number)
            }
            HStack {
                Text(subtitle).monospacedDigit().lineLimit(1).rollingNumber(subtitle)
                if let detail {
                    Spacer(minLength: 8)
                    Text(detail).lineLimit(1)
                }
            }
            .foregroundStyle(.secondary)
            chart().frame(height: 120)
        }
        .padding(14)
        .background(.fill.quinary, in: RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: .infinity)
    }

    private func percentChart(_ key: KeyPath<HistoryPoint, Double>, label: String) -> some View {
        Chart(model.history) { p in
            AreaMark(x: .value(L("时间", "Time"), p.date), y: .value(label, p[keyPath: key] * 100))
                .foregroundStyle(accent.opacity(0.18))
            LineMark(x: .value(L("时间", "Time"), p.date), y: .value(label, p[keyPath: key] * 100))
                .foregroundStyle(accent)
                .lineStyle(StrokeStyle(lineWidth: 1.5))
        }
        .chartYScale(domain: 0...100)
        .chartYAxis { AxisMarks(values: [0, 50, 100]) { v in AxisGridLine(); AxisValueLabel { Text("\(v.as(Int.self) ?? 0)%") } } }
        .chartXAxis(.hidden)
        .accessibilityLabel(L("\(label) 最近几分钟的占用", "\(label) usage over the last few minutes"))
    }

    private func rateChart(_ a: KeyPath<HistoryPoint, Double>, _ b: KeyPath<HistoryPoint, Double>, labels: (String, String)) -> some View {
        Chart {
            ForEach(model.history) { p in
                LineMark(x: .value(L("时间", "Time"), p.date), y: .value("B/s", p[keyPath: a]), series: .value("s", labels.0))
                    .foregroundStyle(by: .value("s", labels.0))
                LineMark(x: .value(L("时间", "Time"), p.date), y: .value("B/s", p[keyPath: b]), series: .value("s", labels.1))
                    .foregroundStyle(by: .value("s", labels.1))
            }
        }
        .chartForegroundStyleScale([labels.0: accent, labels.1: companion])
        .chartYAxis { AxisMarks(values: .automatic(desiredCount: 3)) { v in AxisGridLine(); AxisValueLabel { Text(Fmt.rate(v.as(Double.self) ?? 0)) } } }
        .chartXAxis(.hidden)
        .chartLegend(position: .top, alignment: .trailing)
    }

    // MARK: 每核

    /// 各核心柱子的动画按 2% 一档比较；不是有限数的读数按 0 算。
    static func perCoreMotionKey(_ perCore: [Double]) -> [Int] {
        perCore.map { Int((min(max($0.isFinite ? $0 : 0, 0), 1) * 50).rounded()) }
    }

    private func coresSection(_ s: SystemSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            SectionTitle(title: L("每个核心", "Per Core"),
                         trailing: model.info.map { L("\($0.performanceCores) 性能核 + \($0.efficiencyCores) 能效核", "\($0.performanceCores) performance + \($0.efficiencyCores) efficiency") })
            Chart(Array(s.cpu.perCore.enumerated()), id: \.offset) { i, v in
                BarMark(x: .value(L("核心", "Core"), "\(i + 1)"), y: .value(L("占用", "Usage"), v * 100))
                    .foregroundStyle(Tone.load(v).color.gradient)
            }
            .chartYScale(domain: 0...100)
            .chartYAxis { AxisMarks(values: [0, 50, 100]) { v in AxisGridLine(); AxisValueLabel { Text("\(v.as(Int.self) ?? 0)%") } } }
            // 每根柱子平滑地长高、变矮；按 2% 一档比较，看不出来的抖动不做动画
            .valueMotion(MonitorView.perCoreMotionKey(s.cpu.perCore))
            .frame(height: 110)
            .padding(14)
            .background(.fill.quinary, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    // MARK: 详细数据

    private func detailsSection(_ s: SystemSnapshot) -> some View {
        HStack(alignment: .top, spacing: 22) {
            VStack(alignment: .leading, spacing: 9) {
                SectionTitle(title: L("内存明细", "Memory Details"))
                GroupPanel {
                    kv(L("应用内存", "App Memory"), Fmt.memory(s.memory.app))
                    kv(L("联动内存", "Wired"), Fmt.memory(s.memory.wired))
                    kv(L("被压缩", "Compressed"), Fmt.memory(s.memory.compressed))
                    kv(L("已缓存文件", "Cached Files"), Fmt.memory(s.memory.cached))
                    kv(L("交换", "Swap Used"), "\(Fmt.memory(s.memory.swapUsed)) / \(Fmt.memory(s.memory.swapTotal))")
                    kv(L("内存压力", "Pressure"), s.memory.pressure.label, last: true)
                }
            }
            .frame(maxWidth: .infinity)
            let cards = MonitorDetailCards(s)
            VStack(alignment: .leading, spacing: 9) {
                SectionTitle(title: cards.systemTitle)
                GroupPanel { rows(cards.systemRows) }
            }
            .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 9) {
                SectionTitle(title: cards.networkTitle)
                GroupPanel { rows(cards.networkRows) }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func rows(_ rows: [MonitorDetailCards.Row]) -> some View {
        ForEach(Array(rows.enumerated()), id: \.offset) { i, r in
            kv(r.key, r.value, last: i == rows.count - 1)
        }
    }

    private func kv(_ k: String, _ v: String, last: Bool = false) -> some View {
        PanelRow(showDivider: !last) {
            Text(k).foregroundStyle(.secondary)
            Spacer()
            Text(v).monospacedDigit().lineLimit(1).rollingNumber(v)
        }
    }

    private var processActionTitle: String {
        let name = model.ui.processActionPending?.process.name ?? ""
        return model.ui.processActionPending?.force == true
            ? L("强制退出「\(name)」？", "Force quit “\(name)”?")
            : L("结束进程「\(name)」？", "End process “\(name)”?")
    }

    // MARK: 进程

    private var processesSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            SectionTitle(title: model.processSort == .cpu ? L("CPU 占用最高的进程", "Top Processes by CPU") : L("内存占用最高的进程", "Top Processes by Memory"),
                         trailing: L("仅列出当前用户可读取的进程", "Only processes the current user can read"))
            GroupPanel {
                ForEach(Array(model.processes.prefix(15).enumerated()), id: \.element.id) { index, p in
                    PanelRow(showDivider: index < min(15, model.processes.count) - 1) {
                        processIcon(p).frame(width: 18, height: 18)
                        Text(p.name).lineLimit(1)
                        Spacer()
                        Text(Fmt.cpu(p.cpuPercent)).monospacedDigit().frame(width: 70, alignment: .trailing)
                            .foregroundStyle(model.processSort == .cpu ? .primary : .secondary)
                            .rollingNumber(Fmt.cpu(p.cpuPercent), value: p.cpuPercent)
                        Text(Fmt.memory(p.memoryBytes)).monospacedDigit().frame(width: 90, alignment: .trailing)
                            .foregroundStyle(model.processSort == .memory ? .primary : .secondary)
                            .rollingNumber(Fmt.memory(p.memoryBytes), value: Double(p.memoryBytes))
                        Menu {
                            if model.canQuitGracefully(p) {
                                Button(L("退出", "Quit")) { model.quitProcess(p) }
                            } else {
                                Button(L("结束进程…", "End Process…")) { model.ui.processActionPending = PendingProcessAction(process: p, force: false) }
                            }
                            Button(L("强制退出…", "Force Quit…")) { model.ui.processActionPending = PendingProcessAction(process: p, force: true) }
                            if let path = p.executablePath {
                                Divider()
                                Button(L("在访达中显示", "Show in Finder")) { Finder.reveal([URL(fileURLWithPath: path)]) }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .frame(width: 28)
                        .accessibilityLabel(L("\(p.name) 的操作", "Actions for \(p.name)"))
                        // 自己（界面进程和菜单栏的 agent）也不能从这里结束
                        .disabled(p.pid == getpid() || p.pid == AgentLink.currentAgentPID || p.user != NSUserName() || ProcessControl.isCritical(executablePath: p.executablePath, name: p.name))
                    }
                }
            }
        }
    }

    private func processIcon(_ p: ProcessSample) -> some View {
        let app = NSRunningApplication(processIdentifier: p.pid)
        return Group {
            if let icon = app?.icon {
                Image(nsImage: icon).resizable()
            } else {
                Image(systemName: "gearshape").foregroundStyle(.secondary)
            }
        }
    }
}

extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}

/// 主窗口「详细数据」右边两张卡的标题和行。
/// 开机时长、温度状态只放一处：没有电池时放在左边的「系统」卡（有电池时这张卡显示电池），
/// 有电池时放在「网络与系统」卡。
struct MonitorDetailCards {
    struct Row: Equatable {
        let key: String
        let value: String
    }

    let systemTitle: String
    let systemRows: [Row]
    let networkTitle: String
    let networkRows: [Row]

    init(_ s: SystemSnapshot) {
        let uptimeAndThermal = [
            Row(key: L("已开机", "Uptime"), value: Fmt.uptime(s.uptime)),
            Row(key: L("温度状态", "Thermal"), value: s.thermal.label),
        ]
        let network = [
            Row(key: L("接口", "Interface"), value: [s.network.primaryInterface, s.network.connectionType].compactMap { $0 }.joined(separator: " · ").ifEmpty("—")),
            Row(key: L("本机 IP", "Local IP"), value: s.network.localIPv4 ?? "—"),
            Row(key: L("累计接收", "Total Received"), value: Fmt.bytes(s.network.totalReceived)),
            Row(key: L("累计发送", "Total Sent"), value: Fmt.bytes(s.network.totalSent)),
        ]
        if let b = s.battery {
            systemTitle = L("电池", "Battery")
            systemRows = [
                Row(key: L("电量", "Charge"), value: Fmt.percent(b.level) + (b.isCharging ? L("（充电中）", " (charging)") : b.isPluggedIn ? L("（已接电源）", " (plugged in)") : "")),
                Row(key: L("最大容量", "Maximum Capacity"), value: b.health.map(Fmt.percent) ?? "—"),
                Row(key: L("循环次数", "Cycle Count"), value: b.cycleCount.map(String.init) ?? "—"),
                Row(key: L("电池状况", "Condition"), value: b.condition ?? "—"),
                Row(key: L("温度", "Temperature"), value: b.temperature.map { String(format: "%.1f °C", $0) } ?? "—"),
                Row(key: b.isCharging ? L("充满所需时间", "Time Until Full") : L("剩余时间", "Time Remaining"), value: b.timeRemainingMinutes.map(Fmt.minutes) ?? "—"),
            ]
            networkTitle = L("网络与系统", "Network and System")
            networkRows = network + uptimeAndThermal
        } else {
            systemTitle = L("系统", "System")
            systemRows = uptimeAndThermal
            networkTitle = L("网络", "Network")
            networkRows = network
        }
    }
}
