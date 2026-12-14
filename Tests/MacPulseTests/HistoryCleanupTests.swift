import Foundation
import Testing
@testable import MacPulse
@testable import PulseCore

// 旧版本存下的测速记录读回来时，按现在的规则检查。

@MainActor
@Test func savedHistoryFollowsTheSameRulesAsNewResults() throws {
    let suite = "mp-history-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let now = Date(timeIntervalSince1970: 1_797_240_000)
    let saved = [
        SpeedTestModel.Record(date: now, download: -5, upload: 100, rpm: 500, latency: 20, connection: "wifi", interface: "en0"),
        SpeedTestModel.Record(date: now, download: 600_000_000, upload: 300_000_000, rpm: -1, latency: -3,
                              connection: "wired", interface: "en7"),
        SpeedTestModel.Record(date: now, download: 1e300, upload: 1, rpm: nil, latency: nil, connection: "wired", interface: nil),
    ]
    defaults.set(try JSONEncoder().encode(saved), forKey: "speedTestHistory")

    let model = SpeedTestModel(defaults: defaults, runner: { _, _ in .failure(.cancelled) }, wifiReader: { nil })
    // 速率不对的两条丢掉；延迟、响应能力为负的那条保留，只去掉这两项
    #expect(model.history.count == 1)
    #expect(model.history.first?.download == 600_000_000)
    #expect(model.history.first?.rpm == nil && model.history.first?.latency == nil)
    #expect(model.latest?.idleLatencyMilliseconds == nil && model.latest?.responsivenessRPM == nil)
}
