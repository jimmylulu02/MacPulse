import AppKit
import Foundation
import Testing
@testable import MacPulse
@testable import PulseCore

// 退出：回复只发一次；即使主队列被占着（退出是在主队列回调里发起的），保险路径也能按时回复。

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

@MainActor
@Test func quitReplyIsSentOnlyOnce() {
    let sent = Counter()
    let reply = QuitReply { sent.add() }
    #expect(reply.fire())
    #expect(!reply.fire())
    #expect(sent.value == 1 && reply.hasFired)
}

@MainActor
@Test func failSafeReplyRunsWhileTheMainQueueIsBusy() {
    // 这个测试本身就在主队列的一个任务里执行：像 AppKit 等退出回复时那样转 run loop，
    // 排在主队列上的任务这时跑不了，保险路径要照样能回复。
    let sent = Counter()
    let reply = QuitReply { sent.add() }
    var mainQueueTaskRan = false
    Task { @MainActor in mainQueueTaskRan = true }
    QuitReply.fireFromRunLoop(reply, after: 0.2)
    let deadline = Date().addingTimeInterval(5)
    while !reply.hasFired, Date() < deadline {
        _ = RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.05))
    }
    #expect(reply.hasFired && sent.value == 1)
    #expect(!mainQueueTaskRan)   // 证明测试确实处在「主队列排不上」的情形
}

@MainActor
@Test func noNewSpeedTestStartsAfterQuittingBegins() async {
    let runs = Counter()
    let model = SpeedTestModel(defaults: UserDefaults(suiteName: "mp-quit-\(UUID().uuidString)")!,
                               runner: { _, _ in runs.add(); return .failure(.cancelled) },
                               wifiReader: { nil })
    await model.stopAndWait(timeout: .milliseconds(100))
    model.start()
    #expect(!model.running)
    #expect(runs.value == 0)
}

@Test func rowsStillReadingTheSameShowTheirPlistPath() {
    // 刻意构造：补了文件名之后还和第三行撞上
    func item(_ label: String, file: String) -> LaunchItem {
        LaunchItem(label: label, plistURL: URL(fileURLWithPath: "/Users/u/Library/LaunchAgents/\(file).plist"), scope: .userAgent,
                   programPath: nil, programExists: false, runAtLoad: true, keepAlive: false, signature: .unknown, risks: [])
    }
    let a = item("com.v.app.alpha", file: "a-file"), b = item("com.v.app.beta", file: "b-file")
    let c = item("com.v.other", file: "c-file"), d = item("com.v.third", file: "d-file")
    let owners: [String: LaunchItemOwner] = [
        a.id: LaunchItemOwner(name: "Foo", component: nil, appURL: nil, kind: .vendor),
        b.id: LaunchItemOwner(name: "Foo", component: nil, appURL: nil, kind: .vendor),
        c.id: LaunchItemOwner(name: "Foo", component: "alpha", appURL: nil, kind: .vendor),
        d.id: LaunchItemOwner(name: "Foo", component: "a-file", appURL: nil, kind: .vendor),
    ]
    let result = LaunchItemOwnerResolver.disambiguated(owners, items: [a, b, c, d])
    let shown = [a, b, c, d].map { result[$0.id]?.fullName ?? "" }
    #expect(Set(shown).count == 4)
}

@MainActor
@Test func beginShutdownCancelsARunningSpeedTestRightAway() async {
    let cancelled = Counter()
    let model = SpeedTestModel(defaults: UserDefaults(suiteName: "mp-quit-\(UUID().uuidString)")!,
                               runner: { _, _ in
                                   // 等到被取消为止（最多 10 秒）
                                   for _ in 0..<1000 where !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
                                   if Task.isCancelled { cancelled.add() }
                                   return .failure(.cancelled)
                               },
                               wifiReader: { nil })
    model.start()
    #expect(model.running)
    model.beginShutdown()
    for _ in 0..<300 where model.running { try? await Task.sleep(for: .milliseconds(10)) }
    #expect(!model.running && cancelled.value == 1)
    model.start()
    #expect(!model.running)
}
