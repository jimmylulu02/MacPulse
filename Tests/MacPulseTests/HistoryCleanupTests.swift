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

/// 同一个数：新测出的结果收不收、读回的历史记录留不留，必须一致。
/// 每一项（下载、上传、延迟、响应能力）都走真正的历史读取（SpeedTestModel 初始化），和 SpeedTest.parse 比。
@MainActor
@Test func liveParsingAndHistoryLoadingAgreeOnEveryBoundary() throws {
    let values: [Double] = [0, 1, 999_999_999_999_999, 1e15, 2e15, -0.5, -1, 1e300]
    let when = Date(timeIntervalSince1970: 0)

    func load(_ record: SpeedTestModel.Record) throws -> SpeedTestModel.Record? {
        let suite = "mp-agree-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try JSONEncoder().encode([record]), forKey: "speedTestHistory")
        let model = SpeedTestModel(defaults: defaults, runner: { _, _ in .failure(.cancelled) }, wifiReader: { nil })
        #expect(model.history.count <= 1)
        return model.history.first
    }

    for value in values {
        // 下载
        let download = SpeedTest.parse(json: Data(#"{"dl_throughput":\#(value),"ul_throughput":1}"#.utf8), date: when)
        let loadedDownload = try load(.init(date: when, download: value, upload: 1, rpm: nil, latency: nil,
                                            connection: "wired", interface: nil))
        #expect((download != nil) == (loadedDownload != nil), "download \(value)")

        // 上传
        let upload = SpeedTest.parse(json: Data(#"{"dl_throughput":1,"ul_throughput":\#(value)}"#.utf8), date: when)
        let loadedUpload = try load(.init(date: when, download: 1, upload: value, rpm: nil, latency: nil,
                                          connection: "wired", interface: nil))
        #expect((upload != nil) == (loadedUpload != nil), "upload \(value)")

        // 延迟、响应能力（速率合规，整条会留下，只看这两项留不留）
        let extras = SpeedTest.parse(json: Data(#"{"dl_throughput":1,"ul_throughput":1,"base_rtt":\#(value),"responsiveness":\#(value)}"#.utf8),
                                     date: when)
        let loadedExtras = try load(.init(date: when, download: 1, upload: 1, rpm: value, latency: value,
                                          connection: "wired", interface: nil))
        #expect(extras != nil && loadedExtras != nil)
        #expect((extras?.idleLatencyMilliseconds != nil) == (loadedExtras?.latency != nil), "latency \(value)")
        #expect((extras?.responsivenessRPM != nil) == (loadedExtras?.rpm != nil), "rpm \(value)")
    }
}
