import Foundation
import Testing
@testable import MacPulse
@testable import PulseCore

// AI 额度页的刷新规则和显示规则。查询全部是假的，不运行 agy 和 claude。

private actor FetchLog {
    private var counts: [AIProvider: Int] = [:]
    func record(_ provider: AIProvider) { counts[provider, default: 0] += 1 }
    func count(_ provider: AIProvider) -> Int { counts[provider] ?? 0 }
    func all() -> [Int] { AIProvider.allCases.map { counts[$0] ?? 0 } }
}

/// 一直等到 open() 才放行的闸门。
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if isOpen { return true }
                waiting.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let toResume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            defer { waiting = [] }
            return waiting
        }
        toResume.forEach { $0.resume() }
    }
}

@MainActor
private final class FakeClock {
    var now = ContinuousClock.now
}

@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(20)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@MainActor
@Test func quotaRefreshIsThrottledPerProviderOnAMonotonicClock() async {
    let log = FetchLog()
    let clock = FakeClock()
    let model = AIQuotaModel(fetch: { provider in
        await log.record(provider)
        return .failure(.noData)
    }, clock: { clock.now })

    model.refreshIfNeeded()
    #expect(model.loading == Set(AIProvider.allCases))
    #expect(model.allLoading)
    await model.waitUntilIdle()
    #expect(model.loading.isEmpty)
    #expect(await log.all() == [1, 1, 1])

    clock.now += .seconds(59)
    model.refreshIfNeeded()
    await model.waitUntilIdle()
    #expect(await log.all() == [1, 1, 1])

    clock.now += .seconds(2)
    model.refreshIfNeeded()
    await model.waitUntilIdle()
    #expect(await log.all() == [2, 2, 2])

    // 「刷新」按钮不受一分钟限制
    model.refresh(force: true)
    await model.waitUntilIdle()
    #expect(await log.all() == [3, 3, 3])
}

@MainActor
@Test func aProviderStillLoadingIsSkippedWhileTheOthersRefresh() async {
    let log = FetchLog()
    let clock = FakeClock()
    let claudeGate = Gate()
    let model = AIQuotaModel(fetch: { provider in
        await log.record(provider)
        if provider == .claude { await claudeGate.wait() }
        return .failure(.noData)
    }, clock: { clock.now })

    model.refreshIfNeeded()
    #expect(await eventually { model.loading == [.claude] })
    #expect(!model.allLoading)
    #expect(model.results[.claude] == nil)
    #expect(model.results[.codex] == .failure(.noData))

    // Claude 还在等（比如 claude 还没返回），刷新其他两家
    model.refresh(force: true)
    #expect(model.allLoading)
    #expect(await eventually { model.loading == [.claude] })
    #expect(await log.count(.claude) == 1)
    #expect(await log.count(.codex) == 2)
    #expect(await log.count(.gemini) == 2)

    // 一分钟后自动刷新也跳过还在查的 Claude
    clock.now += .seconds(61)
    model.refreshIfNeeded()
    #expect(await eventually { model.loading == [.claude] })
    #expect(await log.count(.claude) == 1)
    #expect(await log.count(.codex) == 3)

    claudeGate.open()
    await model.waitUntilIdle()
    #expect(model.results[.claude] == .failure(.noData))
    #expect(await log.count(.claude) == 1)
}

@MainActor
@Test func checkedAtIsSetWhenResultsArriveNotWhenTheRequestStarts() async {
    let gate = Gate()
    let model = AIQuotaModel(fetch: { _ in
        await gate.wait()
        return .failure(.noData)
    })
    model.refreshIfNeeded()
    try? await Task.sleep(for: .milliseconds(50))
    #expect(model.lastRefresh == nil)
    let opened = Date()
    gate.open()
    await model.waitUntilIdle()
    let checked = model.lastRefresh
    #expect(checked != nil)
    #expect(checked.map { $0 >= opened } == true)
}

@MainActor
@Test func aPassedResetTimeRefreshesThatProviderOnceDespiteTheThrottle() async {
    let log = FetchLog()
    let clock = FakeClock()
    let start = Date()
    let reset = start.addingTimeInterval(60)
    // Codex 的数据来自本地日志，补查后可能还是同一个（已过的）重置时间
    let codex = AIQuota(provider: .codex, windows: [
        QuotaWindow(kind: .fiveHour, remainingFraction: 0.05, resetsAt: reset),
        QuotaWindow(kind: .weekly, remainingFraction: 0.5, resetsAt: start.addingTimeInterval(86_400)),
    ], asOf: start, plan: nil)
    let model = AIQuotaModel(fetch: { provider in
        await log.record(provider)
        return provider == .codex ? .success(codex) : .failure(.noData)
    }, clock: { clock.now })

    model.refreshIfNeeded(now: start)
    await model.waitUntilIdle()
    #expect(await log.all() == [1, 1, 1])

    // 还没到重置时间：一分钟内不再查
    model.refreshExpiredWindows(now: start.addingTimeInterval(30))
    model.refreshIfNeeded(now: start.addingTimeInterval(30))
    await model.waitUntilIdle()
    #expect(await log.all() == [1, 1, 1])

    // 过了重置时间：只补查 Codex，不管一分钟的限制
    model.refreshExpiredWindows(now: start.addingTimeInterval(61))
    await model.waitUntilIdle()
    #expect(await log.count(.codex) == 2)
    #expect(await log.count(.claude) == 1)
    #expect(await log.count(.gemini) == 1)

    // 同一个重置时间只补查一次
    model.refreshExpiredWindows(now: start.addingTimeInterval(91))
    model.refreshIfNeeded(now: start.addingTimeInterval(91))
    await model.waitUntilIdle()
    #expect(await log.count(.codex) == 2)
}

@MainActor
@Test func aWindowPastItsResetTimeShowsAsFullyReset() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let window = { (reset: Date?) in QuotaWindow(kind: .fiveHour, remainingFraction: 0.12, resetsAt: reset) }
    #expect(AIQuotaList.remainingShown(window(now.addingTimeInterval(-1)), now: now) == 1)
    #expect(AIQuotaList.remainingShown(window(now), now: now) == 1)
    #expect(AIQuotaList.remainingShown(window(now.addingTimeInterval(1)), now: now) == 0.12)
    #expect(AIQuotaList.remainingShown(window(nil), now: now) == 0.12)
    // 文案和进度条一致
    #expect(Fmt.resetText(now.addingTimeInterval(-1), now: now) == L("已重置", "Reset"))
    #expect(Fmt.resetText(now, now: now) == L("已重置", "Reset"))
    #expect(Fmt.resetText(now.addingTimeInterval(1), now: now) == L("即将重置", "Resets soon"))
}

@Test func resetTextDropsZeroMinutes() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(Fmt.resetText(now.addingTimeInterval(2 * 3600), now: now) == L("2 小时后重置", "Resets in 2 h"))
    #expect(Fmt.resetText(now.addingTimeInterval(2 * 3600 + 59), now: now) == L("2 小时后重置", "Resets in 2 h"))
    #expect(Fmt.resetText(now.addingTimeInterval(2 * 3600 + 60), now: now) == L("2 小时 1 分后重置", "Resets in 2 h 1 min"))
    #expect(Fmt.resetText(now.addingTimeInterval(59 * 60), now: now) == L("59 分钟后重置", "Resets in 59 min"))
}

// MARK: - 套餐

private actor PlanLog {
    var answers: [String?]
    var count = 0
    init(_ answers: [String?]) { self.answers = answers }
    func next() -> String? { count += 1; return answers.isEmpty ? nil : answers.removeFirst() }
}

private func quota(_ provider: AIProvider, plan: String? = nil) -> AIQuota {
    AIQuota(provider: provider, windows: [QuotaWindow(kind: .weekly, remainingFraction: 0.5, resetsAt: nil)], asOf: Date(), plan: plan)
}

@MainActor
@Test func geminiPlanIsRememberedAndRarelyAskedFor() async throws {
    let suite = "plan-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let log = PlanLog(["Pro", nil, "Ultra", "Free"])
    func make() -> AIQuotaModel {
        AIQuotaModel(fetch: { .success(quota($0)) }, fetchGeminiPlan: { await log.next() }, defaults: defaults)
    }
    let model = make()
    model.refreshIfNeeded()
    await model.waitUntilIdle()
    #expect(model.planLabel(for: quota(.gemini)) == "Pro")
    // 只补给 Gemini，别家没有就不显示
    #expect(model.planLabel(for: quota(.claude)) == nil)
    #expect(model.planLabel(for: quota(.codex, plan: "plus")) == "Plus")

    // 刚查过：点「刷新」、重开 App 都不再启动 agy
    model.refresh(force: true)
    await model.waitUntilIdle()
    let reopened = make()
    #expect(reopened.geminiPlan == "Pro")
    reopened.refreshIfNeeded()
    await reopened.waitUntilIdle()
    #expect(await log.count == 1)

    // 一天后再查；这次没查到，保留上次的
    reopened.refreshGeminiPlanIfNeeded(now: Date().addingTimeInterval(86_500))
    await reopened.waitUntilIdle()
    #expect(await log.count == 2)
    #expect(reopened.geminiPlan == "Pro")
    let later = Date().addingTimeInterval(2 * 86_600)
    reopened.refreshGeminiPlanIfNeeded(now: later)
    await reopened.waitUntilIdle()
    #expect(reopened.geminiPlan == "Ultra")
    // 换了账户点「刷新」：过了一分钟就重新查；平时不查
    reopened.refreshGeminiPlanIfNeeded(now: later.addingTimeInterval(61))
    await reopened.waitUntilIdle()
    #expect(reopened.geminiPlan == "Ultra")
    reopened.refreshGeminiPlanIfNeeded(requested: true, now: later.addingTimeInterval(61))
    await reopened.waitUntilIdle()
    #expect(reopened.geminiPlan == "Free")
}

@MainActor
@Test func geminiPlanIsNotAskedForWhenTheQuotaFailsOrWhileQuitting() async {
    let log = PlanLog(["Pro"])
    let failing = AIQuotaModel(fetch: { _ in .failure(.notInstalled) }, fetchGeminiPlan: { await log.next() })
    failing.refreshIfNeeded()
    await failing.waitUntilIdle()
    let quitting = AIQuotaModel(fetch: { .success(quota($0)) }, fetchGeminiPlan: { await log.next() })
    quitting.cancelAll()
    quitting.refreshGeminiPlanIfNeeded()
    await quitting.waitUntilIdle()
    #expect(await log.count == 0)
}

/// 额度都显示了、只剩套餐名还在查时退出：也要等它收尾，不留下 agy。
@MainActor
@Test func quittingWaitsForTheGeminiPlan() async {
    let model = AIQuotaModel(fetch: { .success(quota($0)) }, fetchGeminiPlan: {
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        return "Pro"
    })
    model.refreshIfNeeded()
    #expect(await eventually { model.loading.isEmpty && model.isBusy })
    model.cancelAll()
    #expect(await model.waitUntilIdle(timeout: .seconds(10)))
    #expect(!model.isBusy && model.geminiPlan == nil)
}

/// 用户说过：每次点开 AI 额度，Claude 和 Gemini 要加载一会才出现。上次查到的额度存下来，重新打开 App 后立刻显示。
@MainActor
@Test func lastQuotasShowRightAwayAfterRelaunch() async throws {
    let suite = "quota-cache-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = AIQuotaModel(fetch: { .success(quota($0)) }, defaults: defaults)
    first.refreshIfNeeded()
    await first.waitUntilIdle()

    // 「重新打开」：新的模型，还没查询，就已经有结果
    let gate = Gate()
    let second = AIQuotaModel(fetch: { provider in
        await gate.wait()
        return provider == .claude ? .failure(.failed("timeout")) : .success(quota(provider))
    }, defaults: defaults)
    for provider in AIProvider.allCases {
        guard case .success(let q)? = second.results[provider] else { Issue.record("no cached \(provider)"); continue }
        #expect(q.provider == provider)
    }
    #expect(second.lastRefresh != nil)
    // 打开页面时照样在后台查新的
    second.refreshIfNeeded()
    #expect(second.loading == Set(AIProvider.allCases))
    gate.open()
    await second.waitUntilIdle()

    // 这次 Claude 查失败了：下次打开仍显示上次成功的那份
    let third = AIQuotaModel(fetch: { .success(quota($0)) }, defaults: defaults)
    guard case .success? = third.results[.claude] else { Issue.record("claude cache lost"); return }
}

/// 存的内容坏了、比例不对、来源对不上，都不显示。
@Test func badQuotaCacheIsIgnored() throws {
    let suite = "quota-cache-bad-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(Data("not json".utf8), forKey: "aiQuotaCache")
    #expect(AIQuotaModel.loadCache(from: defaults, now: Date()).isEmpty)
    let bad = AIQuota(provider: .gemini, windows: [QuotaWindow(kind: .weekly, remainingFraction: 7, resetsAt: nil)], asOf: Date(), plan: nil)
    let entries: [AIProvider: AIQuotaModel.CacheEntry] = [
        .gemini: .init(quota: bad, checkedAt: Date()),
        .codex: .init(quota: quota(.claude), checkedAt: Date()),
        .claude: .init(quota: quota(.claude), checkedAt: Date().addingTimeInterval(86400)),
    ]
    defaults.set(try JSONEncoder().encode(entries), forKey: "aiQuotaCache")
    #expect(AIQuotaModel.loadCache(from: defaults, now: Date()).isEmpty)
}

/// 审查退回过：存下的窗口已经过了重置时间，不能显示成剩 100%（重置后可能又用了），直接不显示；
/// 每家记自己的查询时间，别家查成功不会把它「刷新」成今天的。
@MainActor
@Test func cachedQuotasKeepTheirOwnTimeAndHideExpiredWindows() async throws {
    let suite = "quota-cache-time-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let yesterday = Date().addingTimeInterval(-86400)
    let old = AIQuota(provider: .claude, windows: [
        QuotaWindow(kind: .fiveHour, remainingFraction: 0.2, resetsAt: yesterday.addingTimeInterval(3600)),
        QuotaWindow(kind: .weekly, remainingFraction: 0.6, resetsAt: Date().addingTimeInterval(5 * 86400)),
    ], asOf: yesterday, plan: nil)
    let entries: [AIProvider: AIQuotaModel.CacheEntry] = [.claude: .init(quota: old, checkedAt: yesterday),
                                                           .gemini: .init(quota: quota(.gemini), checkedAt: yesterday)]
    defaults.set(try JSONEncoder().encode(entries), forKey: "aiQuotaCache")

    // Claude 这次查失败、Codex 查成功；Gemini 卸载了
    let model = AIQuotaModel(fetch: { provider in
        switch provider {
        case .claude: return .failure(.failed("timeout"))
        case .codex: return .success(quota(.codex))
        case .gemini: return .failure(.notInstalled)
        }
    }, defaults: defaults)
    #expect(model.results[.gemini] != nil)
    guard case .success(let shown)? = model.results[.claude] else { Issue.record("no cached claude"); return }
    #expect(shown.windows.map(\.kind) == [.weekly])
    #expect(model.cachedAt[.claude] == yesterday)
    model.refreshIfNeeded()
    await model.waitUntilIdle()
    #expect(model.cachedAt.isEmpty)
    let saved = AIQuotaModel.loadCache(from: defaults, now: Date())
    #expect(saved[.claude]?.checkedAt == yesterday)
    #expect(saved[.codex] != nil)
    #expect(saved[.gemini] == nil)
}

/// 「查询于」：今天的只写时间，之前存下的带日期。
@MainActor @Test func checkedTextShowsTheDateForOlderResults() {
    let now = Date()
    let earlier = now.addingTimeInterval(-3 * 86400)
    #expect(AIQuotaList.checkedText(now, now: now).contains(Fmt.time(now)))
    #expect(!AIQuotaList.checkedText(now, now: now).contains(Fmt.date(now)))
    #expect(AIQuotaList.checkedText(earlier, now: now).contains(Fmt.date(earlier)))
}

/// 审查退回过：App 一直开着，存下的窗口在启动之后才过了重置时间，也不能显示成剩 100%。
@MainActor @Test func cachedWindowsThatExpireLaterAreHidden() {
    let now = Date()
    let q = AIQuota(provider: .claude, windows: [
        QuotaWindow(kind: .fiveHour, remainingFraction: 0.2, resetsAt: now.addingTimeInterval(-60)),
        QuotaWindow(kind: .weekly, remainingFraction: 0.6, resetsAt: now.addingTimeInterval(3600)),
    ], asOf: now, plan: nil)
    #expect(AIQuotaList.windowsShown(q, cached: true, now: now).map(\.kind) == [.weekly])
    // 刚查到的数据照旧：重置时间过了按已重置显示，并会自动补查
    #expect(AIQuotaList.windowsShown(q, cached: false, now: now).count == 2)
    let allExpired = AIQuota(provider: .claude, windows: [q.windows[0]], asOf: now, plan: nil)
    #expect(AIQuotaList.windowsShown(allExpired, cached: true, now: now).isEmpty)
}
