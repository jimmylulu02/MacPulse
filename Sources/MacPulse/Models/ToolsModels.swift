import Foundation
import Observation
import PulseCore

// MARK: - AI 额度

@MainActor
@Observable
final class AIQuotaModel {
    private(set) var results: [AIProvider: Result<AIQuota, AIQuotaError>] = [:]
    private(set) var loading: Set<AIProvider> = []
    private(set) var lastRefresh: Date?
    private let reader = AIQuotaReader()

    /// 打开额度页时调用。一分钟内重复打开不再查（Claude 的接口有频率限制）；点「刷新」时 force。
    func refresh(force: Bool = false) async {
        guard loading.isEmpty else { return }
        if !force, let last = lastRefresh, Date().timeIntervalSince(last) < 60 { return }
        lastRefresh = Date()
        loading = Set(AIProvider.allCases)
        let reader = self.reader
        await withTaskGroup(of: (AIProvider, Result<AIQuota, AIQuotaError>).self) { group in
            for provider in AIProvider.allCases {
                group.addTask {
                    switch provider {
                    case .claude: return (provider, await reader.claude())
                    case .codex: return (provider, await reader.codex())
                    case .gemini: return (provider, await reader.gemini())
                    }
                }
            }
            // 谁先回来先显示谁
            for await (provider, result) in group {
                results[provider] = result
                loading.remove(provider)
            }
        }
    }

    /// 测试和截图用：直接放入结果，不去查询。
    func setResults(_ values: [AIProvider: Result<AIQuota, AIQuotaError>], at date: Date) {
        results = values
        lastRefresh = date
    }

    static func message(for error: AIQuotaError, provider: AIProvider) -> String {
        switch (error, provider) {
        case (.notInstalled, .claude):
            return L("没找到 Claude Code 的登录信息，先在 Claude Code 里登录一次", "No Claude Code sign-in found. Sign in to Claude Code first.")
        case (.notInstalled, .codex):
            return L("这台 Mac 上没有找到 Codex", "Codex isn’t installed on this Mac")
        case (.notInstalled, .gemini):
            return L("没有找到 Antigravity 命令行工具（agy）", "The Antigravity command-line tool (agy) wasn’t found")
        case (.noData, .codex):
            return L("还没有额度记录，用一次 Codex 后再看", "No usage recorded yet. Use Codex once, then check again.")
        case (.noData, _):
            return L("暂时没有额度数据", "No usage data yet")
        case (.failed(let reason), _):
            return reason
        }
    }
}

// MARK: - 网速测试

@MainActor
@Observable
final class SpeedTestModel {
    /// 测速记录，存在偏好设置里，最多 20 条。
    struct Record: Codable, Identifiable, Equatable {
        var id = UUID()
        let date: Date
        let download: Double
        let upload: Double
        let rpm: Double?
        let latency: Double?
        let connection: String
        let interface: String?
    }

    static let seconds = 15
    private static let historyKey = "speedTestHistory"

    private(set) var running = false
    private(set) var startedAt: Date?
    private(set) var latest: SpeedTestResult?
    private(set) var errorMessage: String?
    private(set) var history: [Record] = []
    private(set) var wifi: WiFiStatus?
    private(set) var wifiLoaded = false
    /// true：只走 Wi-Fi 测（插着网线时系统默认会走有线）。
    var onlyWiFi = false
    private var task: Task<Void, Never>?

    /// 真正测速、读 Wi-Fi 的函数。测试里换成假的，不会真的去测。
    typealias Runner = @Sendable (_ maxSeconds: Int, _ interface: String?) async -> Result<SpeedTestResult, SpeedTestError>
    private let runner: Runner
    private let wifiReader: @Sendable () -> WiFiStatus?
    private let defaults: UserDefaults

    /// Wi-Fi 连着，可以选「只测 Wi-Fi」。
    var canChooseWiFi: Bool { wifi?.connected == true }

    init(defaults: UserDefaults = .standard,
         runner: @escaping Runner = { await SpeedTest.run(maxSeconds: $0, interface: $1) },
         wifiReader: @escaping @Sendable () -> WiFiStatus? = { WiFiInfo.current() }) {
        self.defaults = defaults
        self.runner = runner
        self.wifiReader = wifiReader
        if let data = defaults.data(forKey: Self.historyKey),
           let saved = try? JSONDecoder().decode([Record].self, from: data) {
            history = saved
        }
        // 重新打开后先显示上一次的结果
        latest = history.first.map(Self.result(from:))
    }

    static func result(from r: Record) -> SpeedTestResult {
        SpeedTestResult(downloadBitsPerSecond: r.download, uploadBitsPerSecond: r.upload, responsivenessRPM: r.rpm,
                        idleLatencyMilliseconds: r.latency, interfaceName: r.interface,
                        connection: ConnectionKind(rawValue: r.connection) ?? .other, date: r.date)
    }

    func start() {
        guard !running else { return }
        running = true
        startedAt = Date()
        errorMessage = nil
        let interface = onlyWiFi && canChooseWiFi ? wifi?.interfaceName : nil
        let runner = self.runner
        task = Task { [weak self] in
            var result = await runner(SpeedTestModel.seconds, interface)
            // 指定了 Wi-Fi 接口时，结果一定是 Wi-Fi
            if interface != nil, case .success(var r) = result { r.connection = .wifi; result = .success(r) }
            self?.finish(result)
        }
    }

    func cancel() {
        task?.cancel()
    }

    private func finish(_ result: Result<SpeedTestResult, SpeedTestError>) {
        running = false
        startedAt = nil
        task = nil
        switch result {
        case .success(let r):
            latest = r
            history.insert(Record(date: r.date, download: r.downloadBitsPerSecond, upload: r.uploadBitsPerSecond,
                                  rpm: r.responsivenessRPM, latency: r.idleLatencyMilliseconds,
                                  connection: r.connection.rawValue, interface: r.interfaceName), at: 0)
            history = Array(history.prefix(20))
            if let data = try? JSONEncoder().encode(history) { defaults.set(data, forKey: Self.historyKey) }
        case .failure(.cancelled):
            break
        case .failure(.unavailable):
            errorMessage = L("这台 Mac 上没有系统自带的测速工具", "This Mac doesn’t have the built-in speed test tool")
        case .failure(.failed(let reason)):
            errorMessage = reason
        }
        Task { await refreshWiFi() }
    }

    func refreshWiFi() async {
        let reader = wifiReader
        wifi = await Task.detached(priority: .utility) { reader() }.value
        wifiLoaded = true
    }

    /// 清除记录时连同显示中的结果一起清掉；正在测的那次如果被取消，也不会把旧结果带回来。
    func clearHistory() {
        history = []
        latest = nil
        defaults.removeObject(forKey: Self.historyKey)
    }

    /// 响应能力（RPM）分档：越高越好。
    static func responsivenessText(_ rpm: Double) -> (String, Tone) {
        if rpm >= 800 { return (L("很好", "Good"), .ok) }
        if rpm >= 300 { return (L("一般", "Fair"), .warning) }
        return (L("较差", "Poor"), .critical)
    }

    static func connectionText(_ kind: ConnectionKind) -> String {
        switch kind {
        case .wifi: return "Wi-Fi"
        case .wired: return L("有线网络", "Ethernet")
        case .cellular: return L("蜂窝网络", "Cellular")
        case .other: return L("其他网络", "Other network")
        }
    }

    static func signalText(_ s: WiFiSignal) -> (String, Tone) {
        switch s {
        case .excellent: return (L("很好", "Excellent"), .ok)
        case .good: return (L("好", "Good"), .ok)
        case .fair: return (L("一般", "Fair"), .warning)
        case .poor: return (L("差", "Poor"), .critical)
        }
    }
}
