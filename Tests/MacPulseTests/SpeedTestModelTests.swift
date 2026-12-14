import Foundation
import Testing
@testable import MacPulse
@testable import PulseCore

// 网速测试模型：用假的测速函数和单独的偏好设置，不会真的测速，也不碰真实的记录。

private let historyKey = "speedTestHistory"

@MainActor
private func makeDefaults() throws -> (UserDefaults, String) {
    let suite = "MacPulseTests.speed.\(UUID().uuidString)"
    return (try #require(UserDefaults(suiteName: suite)), suite)
}

@MainActor
private func waitUntilFinished(_ model: SpeedTestModel) async throws {
    for _ in 0..<500 where model.running {
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// 一直等到被取消的假测速。
private let waitsForCancel: SpeedTestModel.Runner = { _, _ in
    while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
    return .failure(.cancelled)
}

@MainActor
@Test func clearingHistoryWhileTestingDropsTheShownResult() async throws {
    let (defaults, suite) = try makeDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let old = SpeedTestModel.Record(date: Date(timeIntervalSince1970: 1_000), download: 100e6, upload: 20e6, rpm: 900,
                                    latency: 20, connection: "wifi", interface: "en0")
    defaults.set(try JSONEncoder().encode([old]), forKey: historyKey)

    let model = SpeedTestModel(defaults: defaults, runner: waitsForCancel, wifiReader: { nil })
    #expect(model.latest?.downloadBitsPerSecond == 100e6)

    model.start()
    #expect(model.running)
    model.clearHistory()
    #expect(model.latest == nil)
    #expect(model.history.isEmpty)

    // 取消这次测速后，旧结果不会回来
    model.cancel()
    try await waitUntilFinished(model)
    #expect(!model.running)
    #expect(model.latest == nil)
    #expect(model.errorMessage == nil)
    #expect(defaults.data(forKey: historyKey) == nil)
}

@MainActor
@Test func clearingHistoryWhenIdleDropsTheShownResult() throws {
    let (defaults, suite) = try makeDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let old = SpeedTestModel.Record(date: Date(timeIntervalSince1970: 1_000), download: 50e6, upload: 10e6, rpm: nil,
                                    latency: nil, connection: "wired", interface: "en7")
    defaults.set(try JSONEncoder().encode([old]), forKey: historyKey)

    let model = SpeedTestModel(defaults: defaults, runner: waitsForCancel, wifiReader: { nil })
    #expect(model.latest != nil)
    model.clearHistory()
    #expect(model.latest == nil)
    #expect(defaults.data(forKey: historyKey) == nil)
}

@MainActor
@Test func aFinishedTestIsShownAndSaved() async throws {
    let (defaults, suite) = try makeDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let measured = SpeedTestResult(downloadBitsPerSecond: 300e6, uploadBitsPerSecond: 40e6, responsivenessRPM: 1200,
                                   idleLatencyMilliseconds: 12, interfaceName: "en0", connection: .wifi,
                                   date: Date(timeIntervalSince1970: 2_000))
    let model = SpeedTestModel(defaults: defaults, runner: { _, _ in .success(measured) }, wifiReader: { nil })
    model.start()
    try await waitUntilFinished(model)
    #expect(model.latest == measured)
    #expect(model.history.count == 1)
    #expect(defaults.data(forKey: historyKey) != nil)
}

@Test func progressNeverShowsNegativeTime() {
    let now = Date(timeIntervalSince1970: 10_000)
    #expect(SpeedTestProgress.elapsed(since: now.addingTimeInterval(5), at: now) == 0)
    #expect(SpeedTestProgress.elapsed(since: now.addingTimeInterval(-7), at: now) == 7)
    #expect(SpeedTestProgress.elapsed(since: nil, at: now) == 0)
}
