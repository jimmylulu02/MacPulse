import Foundation
import Testing
@testable import MacPulse
@testable import PulseCore

// 退出前收尾（测速、AI 额度查询）和 Wi-Fi 读数的先后顺序。
// 全部用假的测速、假的查询和假的 Wi-Fi 读数，不会真的测速、运行 agy 或 claude。

@MainActor
private func makeDefaults() throws -> (UserDefaults, String) {
    let suite = "MacPulseTests.quit.\(UUID().uuidString)"
    return (try #require(UserDefaults(suiteName: suite)), suite)
}

/// 单调时钟上过了多少秒。
private func seconds(since start: ContinuousClock.Instant) -> Double {
    let elapsed = ContinuousClock.now - start
    return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
}

private func wifi(_ name: String) -> WiFiStatus {
    WiFiStatus(interfaceName: name, poweredOn: true, connected: true, ssid: nil, rssi: -50, noise: -90,
               transmitRateMbps: 866, channel: 36, band: "5 GHz", channelWidthMHz: 80,
               standard: nil, signal: .excellent)
}

/// 一直等到 open() 才放行的闸门（不理会任务取消）。最多等 limit 秒后自己打开，测试出错也不会一直挂着。
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(autoOpenAfter limit: TimeInterval = 10) {
        DispatchQueue.global().asyncAfter(deadline: .now() + limit) { [weak self] in self?.open() }
    }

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

/// 线程安全的计数器。
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
    var current: Int { lock.withLock { value } }
}

@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(20)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

// MARK: - Wi-Fi 读数

@MainActor
@Test func aSlowerOlderWiFiReadingDoesNotOverwriteANewerOne() async throws {
    let (defaults, suite) = try makeDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let calls = Counter()
    let release = DispatchSemaphore(value: 0)
    // 第一次读数卡住，直到第二次读完才放行（最多 10 秒）
    let reader: @Sendable () -> WiFiStatus? = {
        if calls.next() == 1 {
            _ = release.wait(timeout: .now() + 10)
            return wifi("old0")
        }
        return wifi("new1")
    }
    let model = SpeedTestModel(defaults: defaults, runner: { _, _ in .failure(.cancelled) }, wifiReader: reader)

    let first = Task { await model.refreshWiFi() }
    #expect(await eventually { calls.current == 1 })
    await model.refreshWiFi()
    #expect(model.wifi?.interfaceName == "new1")
    #expect(model.wifiLoaded)

    release.signal()
    await first.value
    // 较早发出、较晚回来的读数被丢掉
    #expect(model.wifi?.interfaceName == "new1")
    #expect(model.wifiLoaded)
}

@MainActor
@Test func aSingleWiFiReadingIsApplied() async throws {
    let (defaults, suite) = try makeDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = SpeedTestModel(defaults: defaults, runner: { _, _ in .failure(.cancelled) },
                               wifiReader: { wifi("en0") })
    #expect(!model.wifiLoaded)
    await model.refreshWiFi()
    #expect(model.wifi?.interfaceName == "en0")
    #expect(model.wifiLoaded)
}

// MARK: - 退出前停掉测速

@MainActor
@Test func stopAndWaitGivesUpAfterTheTimeoutWhenTheTestIgnoresCancelling() async throws {
    let (defaults, suite) = try makeDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let gate = Gate(autoOpenAfter: 10)
    // 不理会取消的假测速：要等闸门打开（最多 10 秒）才结束
    let model = SpeedTestModel(defaults: defaults, runner: { _, _ in
        await gate.wait()
        return .failure(.cancelled)
    }, wifiReader: { nil })

    model.start()
    #expect(model.running)
    let started = ContinuousClock.now
    await model.stopAndWait(timeout: .milliseconds(500))
    let elapsed = seconds(since: started)
    #expect(elapsed >= 0.45)
    #expect(elapsed < 3)
    #expect(model.running)

    // 收尾：放行假测速，等它结束
    gate.open()
    #expect(await eventually { !model.running })
}

@MainActor
@Test func stopAndWaitReturnsAsSoonAsTheTestStops() async throws {
    let (defaults, suite) = try makeDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = SpeedTestModel(defaults: defaults, runner: { _, _ in
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        return .failure(.cancelled)
    }, wifiReader: { nil })

    model.start()
    #expect(model.running)
    let started = ContinuousClock.now
    await model.stopAndWait(timeout: .seconds(10))
    #expect(seconds(since: started) < 3)
    #expect(!model.running)
    #expect(model.errorMessage == nil)
}

@MainActor
@Test func stopAndWaitWhenNothingIsRunningReturnsRightAway() async throws {
    let (defaults, suite) = try makeDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = SpeedTestModel(defaults: defaults, runner: { _, _ in .failure(.cancelled) }, wifiReader: { nil })
    let started = ContinuousClock.now
    await model.stopAndWait(timeout: .seconds(10))
    #expect(seconds(since: started) < 1)
    #expect(!model.running)
}

// MARK: - 退出前停掉 AI 额度查询

@MainActor
@Test func cancelAllStopsQuotaQueriesAndWaitReturnsPromptly() async {
    // 假查询一直等到被取消（像 agy 命令那样随取消结束）
    let model = AIQuotaModel(fetch: { _ in
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        return .failure(.noData)
    })
    model.refresh(force: true)
    #expect(model.loading == Set(AIProvider.allCases))

    let started = ContinuousClock.now
    model.cancelAll()
    let finished = await model.waitUntilIdle(timeout: .seconds(10))
    #expect(finished)
    #expect(seconds(since: started) < 3)
    #expect(model.loading.isEmpty)
    // 被取消的查询不算结果
    #expect(model.results.isEmpty)
}

@MainActor
@Test func waitingForQuotaQueriesGivesUpAfterTheTimeout() async {
    let gate = Gate(autoOpenAfter: 10)
    // 不理会取消的假查询：要等闸门打开才结束
    let model = AIQuotaModel(fetch: { _ in
        await gate.wait()
        return .failure(.noData)
    })
    model.refresh(force: true)
    model.cancelAll()

    let started = ContinuousClock.now
    let finished = await model.waitUntilIdle(timeout: .milliseconds(500))
    let elapsed = seconds(since: started)
    #expect(!finished)
    #expect(elapsed >= 0.45)
    #expect(elapsed < 3)
    #expect(!model.loading.isEmpty)

    gate.open()
    await model.waitUntilIdle()
    #expect(model.loading.isEmpty)
}

@MainActor
@Test func waitingForQuotaQueriesWhenIdleReturnsRightAway() async {
    let model = AIQuotaModel(fetch: { _ in .failure(.noData) })
    #expect(await model.waitUntilIdle(timeout: .seconds(10)))
}
