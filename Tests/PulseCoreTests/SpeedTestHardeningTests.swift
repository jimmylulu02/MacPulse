import Darwin
import Foundation
import Testing
@testable import PulseCore

// 测速进程的收尾：都用 /bin/sh 写的假工具，不会真的跑 networkQuality。

private let fakeJSON = #"{"dl_throughput":1000000,"ul_throughput":500000,"other":{"interface-type":{"wifi":3}}}"#

private func tempFile() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("macpulse-speed-\(UUID().uuidString)")
}

/// 等进程真正结束（被回收）；最多等 limit 秒。
private func waitUntilStopped(_ process: Process, limit: TimeInterval = 3) {
    let giveUp = Date().addingTimeInterval(limit)
    while process.isRunning, Date() < giveUp { usleep(10_000) }
}

@Test func speedTestKeepsOutputWrittenAfterTheToolExits() async throws {
    // 进程自己马上退出，结果由还开着管道的子进程稍后写出：旧代码一发现进程退了就不读了，结果会丢。
    let script = "(sleep 0.4; printf '%s' '\(fakeJSON)') & exit 0"
    let result = try await SpeedTest.run(executable: "/bin/sh", arguments: ["-c", script], timeout: 20).get()
    #expect(result.downloadBitsPerSecond == 1_000_000)
    #expect(result.uploadBitsPerSecond == 500_000)
    #expect(result.connection == .wifi)
}

@Test func speedTestStopsWaitingWhenSomethingElseHoldsTheOutputOpen() async throws {
    // 结果已经写完，但后台还有个进程占着管道不放：读到的结果照用，最多再多等一秒左右。
    // 占着管道的进程只睡 4 秒，测试结束后不会留下长时间的残留进程。
    let script = "printf '%s' '\(fakeJSON)'; (exec /bin/sleep 4) & exit 0"
    let started = Date()
    let result = try await SpeedTest.run(executable: "/bin/sh", arguments: ["-c", script], timeout: 20).get()
    #expect(result.downloadBitsPerSecond == 1_000_000)
    #expect(Date().timeIntervalSince(started) < 3.5)
}

@Test func speedTestExplainsTheErrorCodeWhenTheToolExitsWithAnError() async {
    let script = #"printf '%s' '{"error_code":-1009}'; exit 1"#
    let result = await SpeedTest.run(executable: "/bin/sh", arguments: ["-c", script], timeout: 20)
    #expect(result == .failure(.failed(SpeedTest.failureMessage(errorCode: -1009))))
}

@Test func speedTestGivesTheGeneralFailureWhenAFailedRunSaysNothingUseful() async {
    let result = await SpeedTest.run(executable: "/bin/sh", arguments: ["-c", "printf 'oops'; exit 3"], timeout: 20)
    guard case .failure(.failed(let reason)) = result else {
        Issue.record("expected a failure, got \(result)")
        return
    }
    #expect(reason != SpeedTest.failureMessage(errorCode: -1009))
    #expect(!reason.isEmpty)
}

@Test func speedTestRejectsAnInvalidInterfaceWithAClearMessage() async {
    // 名字不合法时在启动任何进程之前就返回
    for name in ["", "en0 -c", "en0;ls", "-I"] {
        let result = await SpeedTest.run(maxSeconds: 5, interface: name)
        #expect(result != .failure(.unavailable))
        guard case .failure(.failed(let reason)) = result else {
            Issue.record("expected a failure for \(name), got \(result)")
            continue
        }
        #expect(!reason.isEmpty)
    }
}

@Test func cancellingBeforeLaunchNeverStartsTheTool() async throws {
    let marker = tempFile()
    defer { try? FileManager.default.removeItem(at: marker) }
    let cancellation = SpeedTest.Cancellation()
    cancellation.cancel()
    let result = SpeedTest.runProcess(executable: "/usr/bin/touch", arguments: [marker.path], timeout: 5,
                                      cancellation: cancellation)
    #expect(result == .failure(.cancelled))
    try await Task.sleep(for: .milliseconds(300))
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}

@Test func cancellationTerminatesTheAttachedProcessRightAway() throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sleep")
    process.arguments = ["30"]
    try process.run()
    defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }

    let cancellation = SpeedTest.Cancellation()
    #expect(cancellation.attach(process))
    cancellation.cancel()
    waitUntilStopped(process)
    #expect(!process.isRunning)
    #expect(process.terminationReason == .uncaughtSignal)
    #expect(process.terminationStatus == SIGTERM)
}

@Test func aProcessLaunchedJustAfterCancellingIsRefused() throws {
    // 取消发生在「已启动、还没登记」之间：登记时要告诉调用方马上结束它。
    let cancellation = SpeedTest.Cancellation()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sleep")
    process.arguments = ["30"]
    try process.run()
    defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }

    cancellation.cancel()
    #expect(!cancellation.attach(process))
    SpeedTest.stop(process)
    waitUntilStopped(process)
    #expect(!process.isRunning)
}

@Test func stopForceKillsAToolThatIgnoresTheQuitSignal() throws {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "trap '' TERM; echo ready; exec /bin/sleep 30"]
    process.standardOutput = output
    try process.run()
    defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
    // 等它装好「忽略 SIGTERM」再去结束它
    _ = output.fileHandleForReading.availableData

    let started = Date()
    SpeedTest.stop(process, grace: 0.5)
    #expect(Date().timeIntervalSince(started) < 5)
    waitUntilStopped(process)
    #expect(!process.isRunning)
    #expect(process.terminationReason == .uncaughtSignal)
    #expect(process.terminationStatus == SIGKILL)
}

@Test func cancellingTheTaskEndsTheRunningTool() async throws {
    let pidFile = tempFile()
    defer { try? FileManager.default.removeItem(at: pidFile) }
    let script = "echo $$ > '\(pidFile.path)'; exec /bin/sleep 30"
    let task = Task { await SpeedTest.run(executable: "/bin/sh", arguments: ["-c", script], timeout: 60) }

    var pid: pid_t?
    for _ in 0..<500 {
        if let text = try? String(contentsOf: pidFile, encoding: .utf8),
           let value = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            pid = value
            break
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    let child = try #require(pid)

    task.cancel()
    let result = await task.value
    #expect(result == .failure(.cancelled))
    // 进程已经结束并被回收
    let giveUp = Date().addingTimeInterval(3)
    while kill(child, 0) == 0, Date() < giveUp { try await Task.sleep(for: .milliseconds(10)) }
    #expect(kill(child, 0) == -1)
}

@Test func wifiLinkRateOfZeroMeansUnknown() {
    #expect(WiFiInfo.positive(0) == nil)
    #expect(WiFiInfo.positive(-1) == nil)
    #expect(WiFiInfo.positive(866.7) == 866.7)
}
