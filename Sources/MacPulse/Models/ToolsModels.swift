import Foundation
import Observation
import PulseCore

// MARK: - AI 额度

@MainActor
@Observable
final class AIQuotaModel {
    typealias Fetch = @Sendable (AIProvider) async -> Result<AIQuota, AIQuotaError>

    /// 同一个来源一分钟内不重复查（各家的接口有频率限制）。
    static let throttleSeconds: Duration = .seconds(60)

    private(set) var results: [AIProvider: Result<AIQuota, AIQuotaError>] = [:]
    private(set) var loading: Set<AIProvider> = []
    /// 最近一次拿到结果的时间（「查询于 …」）。
    private(set) var lastRefresh: Date?

    private let fetch: Fetch
    private let clock: @MainActor () -> ContinuousClock.Instant
    /// 查询由模型自己持有：页面关掉也不会被取消，回来后结果照样显示。
    @ObservationIgnored private var tasks: [AIProvider: Task<Void, Never>] = [:]
    /// 每个来源上次拿到结果的时刻（单调时钟，改系统时间不影响）。
    @ObservationIgnored private var answeredAt: [AIProvider: ContinuousClock.Instant] = [:]
    /// 已经因为「重置时间到了」补查过的那个重置时间，同一个时间只补查一次。
    @ObservationIgnored private var refreshedForReset: [AIProvider: Date] = [:]

    /// Gemini 的套餐名要单独查，而且较慢，所以记下来：平时一天查一次，还没查到就一小时一次。
    /// 点「刷新」会重新查（一分钟内不重复），换了账户或套餐点一下就更新。
    private(set) var geminiPlan: String?
    @ObservationIgnored private var geminiPlanCheckedAt: Date?
    @ObservationIgnored private var planRequested = false
    @ObservationIgnored private var planTask: Task<Void, Never>?
    private let fetchGeminiPlan: @Sendable () async -> String?
    private let defaults: UserDefaults?

    /// 不传 fetchGeminiPlan 就不查套餐名，测试里不会运行真的 agy。
    init(fetch: @escaping Fetch = { await AIQuotaModel.read($0) },
         fetchGeminiPlan: @escaping @Sendable () async -> String? = { nil },
         defaults: UserDefaults? = nil,
         clock: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.fetch = fetch
        self.fetchGeminiPlan = fetchGeminiPlan
        self.defaults = defaults
        self.clock = clock
        geminiPlan = defaults?.string(forKey: "geminiPlan")
        geminiPlanCheckedAt = defaults?.object(forKey: "geminiPlanCheckedAt") as? Date
        // 先显示上次查到的额度（像「天气」先显示上次的天气），打开页面时再在后台查新的
        let cached = Self.loadCache(from: defaults, now: Date())
        results = cached.mapValues { .success($0.quota) }
        cachedAt = cached.mapValues(\.checkedAt)
        lastRefresh = cached.values.map(\.checkedAt).max()
    }

    // MARK: 上次的结果

    nonisolated private static let cacheKey = "aiQuotaCache"

    /// 每家各自存：额度和它自己查到的时间（不和别家混在一起）。
    struct CacheEntry: Codable, Equatable {
        var quota: AIQuota
        var checkedAt: Date
    }

    /// 正在显示的是上次存下的数据（还没查到新的）：来源 → 那份数据查到的时间。
    private(set) var cachedAt: [AIProvider: Date] = [:]

    /// 读上次存下的额度。读不出来、内容不对（比例不在 0～1、来源对不上、时间在将来）的条目丢掉；
    /// 已经过了重置时间的窗口也不显示：不知道重置后又用了多少，不能当成剩 100%。
    nonisolated static func loadCache(from defaults: UserDefaults?, now: Date) -> [AIProvider: CacheEntry] {
        guard let data = defaults?.data(forKey: cacheKey),
              let entries = try? JSONDecoder().decode([AIProvider: CacheEntry].self, from: data) else { return [:] }
        var valid: [AIProvider: CacheEntry] = [:]
        for (provider, var entry) in entries
        where entry.quota.provider == provider && entry.checkedAt <= now.addingTimeInterval(300) {
            guard entry.quota.windows.allSatisfy({ $0.remainingFraction.isFinite && (0...1).contains($0.remainingFraction) })
            else { continue }
            entry.quota.windows.removeAll { ($0.resetsAt ?? .distantFuture) <= now }
            if !entry.quota.windows.isEmpty { valid[provider] = entry }
        }
        return valid
    }

    /// 存档里每个来源已经过了的最近一次重置时间（loadCache 会把这些窗口去掉，所以单独读）。
    /// 恢复「一分钟内不重复查」的节流时用：节流是在重置之前记下的，重置后就不能再拦着不查。
    nonisolated static func passedResets(from defaults: UserDefaults?, now: Date) -> [AIProvider: Date] {
        guard let data = defaults?.data(forKey: cacheKey),
              let entries = try? JSONDecoder().decode([AIProvider: CacheEntry].self, from: data) else { return [:] }
        var out: [AIProvider: Date] = [:]
        for (provider, entry) in entries where entry.quota.provider == provider {
            if let last = entry.quota.windows.compactMap(\.resetsAt).filter({ $0 <= now }).max() { out[provider] = last }
        }
        return out
    }

    /// 查到新结果后更新存档：成功就换成这次的；没装（卸载了）就删掉；其他失败保留上次那份。
    private func updateCache(_ provider: AIProvider, with result: Result<AIQuota, AIQuotaError>, at date: Date) {
        guard let defaults else { return }
        var entries = Self.loadCache(from: defaults, now: date)
        switch result {
        case .success(let quota): entries[provider] = CacheEntry(quota: quota, checkedAt: date)
        case .failure(.notInstalled): entries[provider] = nil
        case .failure: return
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: Self.cacheKey)
    }

    /// 名字旁边显示的套餐；拿不到为 nil。
    func planLabel(for quota: AIQuota) -> String? {
        AIQuota.planLabel(quota.plan ?? (quota.provider == .gemini ? geminiPlan : nil))
    }

    /// 查到 Gemini 额度之后调用：额度先显示，套餐名随后补上。
    func refreshGeminiPlanIfNeeded(requested: Bool = false, now: Date = Date()) {
        guard !shuttingDown, planTask == nil else { return }
        let interval: TimeInterval = requested ? 60 : geminiPlan == nil ? 3600 : 86400
        // 记录的时间在将来（改过系统时间）也重新查
        if let last = geminiPlanCheckedAt, last <= now, now.timeIntervalSince(last) < interval { return }
        let fetchGeminiPlan = self.fetchGeminiPlan
        planTask = Task { [weak self] in
            let plan = await fetchGeminiPlan()
            self?.finishGeminiPlan(plan, at: now, cancelled: Task.isCancelled)
        }
    }

    private func finishGeminiPlan(_ plan: String?, at date: Date, cancelled: Bool) {
        planTask = nil
        guard !cancelled else { return }
        geminiPlanCheckedAt = date
        defaults?.set(date, forKey: "geminiPlanCheckedAt")
        // 这次没查到就保留上次的
        guard let plan else { return }
        geminiPlan = plan
        defaults?.set(plan, forKey: "geminiPlan")
    }

    nonisolated static func read(_ provider: AIProvider) async -> Result<AIQuota, AIQuotaError> {
        let reader = AIQuotaReader()
        switch provider {
        case .claude: return await reader.claude()
        case .codex: return await reader.codex()
        case .gemini: return await reader.gemini()
        }
    }

    /// 有查询还没结束（包括后台查套餐名）。退出前看这个，不看 loading。
    var isBusy: Bool { !tasks.isEmpty || planTask != nil }

    /// 三个来源都在查的时候才不能点「刷新」。
    var allLoading: Bool { AIProvider.allCases.allSatisfy(loading.contains) }

    /// 打开额度页时调用，不会因为页面消失而中断。正在查的来源跳过；一分钟内查过的不再查，
    /// 除非它显示的重置时间已经过了。
    func refreshIfNeeded(now: Date = Date()) {
        for provider in AIProvider.allCases where !loading.contains(provider) {
            if startIfResetPassed(provider, now: now) { continue }
            if let last = answeredAt[provider], clock() - last < Self.throttleSeconds { continue }
            start(provider)
        }
    }

    /// 页面开着时定时调用：只补查重置时间已经过了的来源（每个重置时间最多一次）。
    func refreshExpiredWindows(now: Date = Date()) {
        for provider in AIProvider.allCases where !loading.contains(provider) {
            _ = startIfResetPassed(provider, now: now)
        }
    }

    /// 点「刷新」：不管一分钟的限制，但正在查的来源不重复查。
    func refresh(force: Bool = false) {
        guard force else { return refreshIfNeeded() }
        planRequested = true
        for provider in AIProvider.allCases where !loading.contains(provider) {
            start(provider)
        }
    }

    /// 测试用：等当前所有查询结束。
    func waitUntilIdle() async {
        while let task = tasks.values.first ?? planTask {
            await task.value
        }
    }

    /// 退出时用：取消所有正在进行的查询（agy、claude 命令会跟着结束）。
    func cancelAll() {
        shuttingDown = true
        for task in tasks.values { task.cancel() }
        planTask?.cancel()
    }

    /// 开始退出后不再发起新的查询（例如页面上的定时补查）。
    @ObservationIgnored private(set) var shuttingDown = false

    /// 等所有查询结束，但最多等 timeout。返回 true 表示都结束了。
    @discardableResult
    func waitUntilIdle(timeout: Duration) async -> Bool {
        guard isBusy else { return true }
        // 两个任务赛跑：先到的那个决定结果，另一个的结果被忽略
        let (stream, done) = AsyncStream<Bool>.makeStream()
        Task { await self.waitUntilIdle(); done.yield(true) }
        let timer = Task { try? await Task.sleep(for: timeout); done.yield(false) }
        var finished = false
        for await value in stream { finished = value; break }
        timer.cancel()
        done.finish()
        return finished
    }

    /// 测试和截图用：直接放入结果，不去查询。
    func setResults(_ values: [AIProvider: Result<AIQuota, AIQuotaError>], at date: Date) {
        results = values
        cachedAt = [:]
        lastRefresh = date
    }

    private func startIfResetPassed(_ provider: AIProvider, now: Date) -> Bool {
        guard case .success(let quota)? = results[provider],
              let passed = quota.windows.compactMap(\.resetsAt).filter({ $0 <= now }).min(),
              refreshedForReset[provider] != passed else { return false }
        refreshedForReset[provider] = passed
        start(provider)
        return true
    }

    private func start(_ provider: AIProvider) {
        guard !shuttingDown else { return }
        loading.insert(provider)
        let fetch = self.fetch
        tasks[provider] = Task { [weak self] in
            let result = await fetch(provider)
            self?.finish(provider, with: result, cancelled: Task.isCancelled)
        }
    }

    private func finish(_ provider: AIProvider, with result: Result<AIQuota, AIQuotaError>, cancelled: Bool) {
        loading.remove(provider)
        tasks[provider] = nil
        // 被取消的查询（例如 App 退出）不算结果，保留原来显示的内容
        guard !cancelled else { return }
        let now = Date()
        results[provider] = result
        cachedAt[provider] = nil
        answeredAt[provider] = clock()
        lastRefresh = now
        updateCache(provider, with: result, at: now)
        if provider == .gemini {
            let requested = planRequested
            planRequested = false
            if case .success = result { refreshGeminiPlanIfNeeded(requested: requested) }
        }
    }

    static func message(for error: AIQuotaError, provider: AIProvider) -> String {
        switch (error, provider) {
        case (.notInstalled, .claude):
            return L("未找到 Claude Code 命令（claude）", "The Claude Code command (claude) was not found")
        case (.notInstalled, .codex):
            return L("此 Mac 上未找到 Codex", "Codex was not found on this Mac")
        case (.notInstalled, .gemini):
            return L("未找到 Antigravity 命令行工具（agy）", "The Antigravity command-line tool (agy) was not found")
        case (.noData, .codex):
            return L("使用 Codex 后才会显示额度数据", "Usage data appears after you use Codex")
        case (.noData, _):
            return L("暂无额度数据", "No usage data available")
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
    /// 读 Wi-Fi 的请求编号：只用最新一次请求的结果。
    @ObservationIgnored private var wifiRequest = 0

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
            // 旧版本存下的记录也按现在的规则检查：速率不对的整条不要，延迟、响应能力不对的只去掉那一项
            history = saved.compactMap(Self.cleaned)
        }
        // 重新打开后先显示上一次的结果
        latest = history.first.map(Self.result(from:))
    }

    /// 读回的记录按测速结果的同一条规则（SpeedTest.isValidReading）检查：
    /// 下载、上传不合规整条丢掉；延迟、响应能力不合规的当作没有。
    static func cleaned(_ r: Record) -> Record? {
        let valid = SpeedTest.isValidReading
        guard valid(r.download), valid(r.upload) else { return nil }
        return Record(id: r.id, date: r.date, download: r.download, upload: r.upload,
                      rpm: r.rpm.flatMap { valid($0) ? $0 : nil }, latency: r.latency.flatMap { valid($0) ? $0 : nil },
                      connection: r.connection, interface: r.interface)
    }

    static func result(from r: Record) -> SpeedTestResult {
        SpeedTestResult(downloadBitsPerSecond: r.download, uploadBitsPerSecond: r.upload, responsivenessRPM: r.rpm,
                        idleLatencyMilliseconds: r.latency, interfaceName: r.interface,
                        connection: ConnectionKind(rawValue: r.connection) ?? .other, date: r.date)
    }

    func start() {
        guard !running, !shuttingDown else { return }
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

    /// 开始退出后为 true，之后点「开始测速」不再起作用。
    @ObservationIgnored private(set) var shuttingDown = false

    /// 退出时用：取消测速并等它收尾，但最多等 timeout，不会一直卡住。
    /// 开始退出：不再开始新的测速，正在测的马上取消（取消回调会当场结束 networkQuality）。
    func beginShutdown() {
        shuttingDown = true
        task?.cancel()
    }

    func stopAndWait(timeout: Duration) async {
        // 开始退出后不再开始新的测速
        shuttingDown = true
        guard let task else { return }
        task.cancel()
        // 两个任务赛跑：测速收尾完成或时间到，哪个先到就不再等
        let (stream, done) = AsyncStream<Void>.makeStream()
        Task { await task.value; done.yield() }
        let timer = Task { try? await Task.sleep(for: timeout); done.yield() }
        for await _ in stream { break }
        timer.cancel()
        done.finish()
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
            errorMessage = L("此 Mac 上未找到系统自带的测速工具", "The built-in speed test tool was not found on this Mac")
        case .failure(.failed(let reason)):
            errorMessage = reason
        }
        Task { await refreshWiFi() }
    }

    /// 菜单栏和主窗口都会调用：较早发出、较晚回来的读数不能盖掉较新的读数。
    func refreshWiFi() async {
        wifiRequest += 1
        let request = wifiRequest
        let reader = wifiReader
        let status = await Task.detached(priority: .utility) { reader() }.value
        guard request == wifiRequest else { return }
        wifi = status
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
        if rpm >= 800 { return (L("良好", "Good"), .ok) }
        if rpm >= 300 { return (L("一般", "Fair"), .warning) }
        return (L("较差", "Poor"), .critical)
    }

    /// 测一次要花的时间和流量。
    static var costNote: String { L("约需 15 秒，将使用数百 MB 流量", "Takes about 15 seconds and uses several hundred MB of data") }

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
        case .excellent: return (L("极佳", "Excellent"), .ok)
        case .good: return (L("良好", "Good"), .ok)
        case .fair: return (L("一般", "Fair"), .warning)
        case .poor: return (L("较差", "Poor"), .critical)
        }
    }
}

// MARK: - 界面进程退出前保存、重新打开后恢复（见 SessionStore）

extension AIQuotaModel {
    /// 每个来源上次查到结果的时间（换算成钟表时间）：重新打开后一分钟内照样不重复查。
    func sessionAnswered(now: Date = Date()) -> [String: Date] {
        let current = clock()
        var out: [String: Date] = [:]
        for (provider, at) in answeredAt {
            let ago = current - at
            out[provider.rawValue] = now.addingTimeInterval(-(Double(ago.components.seconds) + Double(ago.components.attoseconds) / 1e18))
        }
        return out
    }

    func sessionRefreshedForReset() -> [String: Date] {
        Dictionary(uniqueKeysWithValues: refreshedForReset.map { ($0.key.rawValue, $0.value) })
    }

    func restoreSession(answered: [String: Date], refreshedForReset reset: [String: Date], now: Date = Date()) {
        let current = clock()
        let resets = Self.passedResets(from: defaults, now: now)
        for (raw, date) in answered {
            // 只给有结果可显示的来源恢复节流（结果来自偏好设置里存的上次额度）。上次查到的是「没装」之类的失败时
            // 结果不存，这里也就没有结果：恢复了节流，页面会一直显示「查询中」却不查，所以不恢复，打开页面时照常查
            guard let provider = AIProvider(rawValue: raw), answeredAt[provider] == nil, results[provider] != nil else { continue }
            // 时间在将来（改过系统时间）就不认，照常查
            let ago = now.timeIntervalSince(date)
            guard ago >= 0, ago.isFinite else { continue }
            // 上次查询之后这个来源的额度已经重置过了（存档里有窗口的重置时间在两者之间；正在显示的结果里也算）：
            // 节流不恢复，打开页面时照常查（一直开着时 startIfResetPassed 也会补查）
            var passed = resets[provider]
            if case .success(let quota)? = results[provider],
               let shown = quota.windows.compactMap(\.resetsAt).filter({ $0 <= now }).max() { passed = max(passed ?? shown, shown) }
            if let passed, passed > date { continue }
            answeredAt[provider] = current - .milliseconds(Int64(min(ago, 86_400) * 1000))
        }
        for (raw, date) in reset {
            guard let provider = AIProvider(rawValue: raw), refreshedForReset[provider] == nil else { continue }
            refreshedForReset[provider] = date
        }
    }
}

extension SpeedTestModel {
    var sessionError: String? { errorMessage }

    func restoreSession(error: String?, onlyWiFi only: Bool) {
        guard !running else { return }
        if errorMessage == nil { errorMessage = error }
        onlyWiFi = only
    }
}
