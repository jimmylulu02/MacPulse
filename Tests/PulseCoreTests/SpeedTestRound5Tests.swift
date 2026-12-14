import Darwin
import Foundation
import Testing
@testable import PulseCore

// 测速：输出上限、进程结束后的收尾等待、出错代码的安全转换。
// 都用 /bin/sh 写的假工具或测试自己写的管道，不会真的跑 networkQuality。

private let fakeJSON = #"{"dl_throughput":1000000,"ul_throughput":500000,"other":{"interface-type":{"wifi":3}}}"#

private let generalFailure = SpeedTestError.failed(tr("测速失败，请检查网络连接",
                                                      "The speed test failed. Check your network connection."))

/// 单调时钟上过了多少秒。
private func seconds(since start: DispatchTime) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
}

/// 测试线程往管道里一点点写数据，直到 stop() 或写满 limit 秒。
private final class SlowWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private let done = DispatchSemaphore(value: 0)

    init(descriptor: Int32, first: String, limit: TimeInterval) {
        // 读的一端关掉后再写也不会收到 SIGPIPE（否则会结束整个测试进程）
        _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
        Thread.detachNewThread { [self] in
            defer { done.signal() }
            let giveUp = DispatchTime.now() + limit
            _ = first.utf8CString.withUnsafeBufferPointer { write(descriptor, $0.baseAddress, $0.count - 1) }
            while !isStopped, DispatchTime.now() < giveUp {
                var space = UInt8(ascii: " ")
                guard write(descriptor, &space, 1) == 1 else { return }
                usleep(20_000)
            }
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    func stop() {
        lock.withLock { stopped = true }
        _ = done.wait(timeout: .now() + 5)
    }
}

@Test func readingStopsSoonAfterTheToolExitsEvenIfSomethingKeepsWriting() throws {
    // 进程已经结束，但管道另一头每 20 毫秒还写一个字节（像留在后台的子进程）。
    // 旧代码只有在 100 毫秒内没有数据时才开始计收尾时间，会一直读到写的一方停下（3 秒）。
    let exited = Process()
    exited.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try exited.run()
    exited.waitUntilExit()

    let pipe = Pipe()
    let writer = SlowWriter(descriptor: pipe.fileHandleForWriting.fileDescriptor, first: fakeJSON, limit: 3)
    defer {
        writer.stop()
        try? pipe.fileHandleForWriting.close()
        try? pipe.fileHandleForReading.close()
    }

    let started = DispatchTime.now()
    let data = try #require(try SpeedTest.readOutput(pipe.fileHandleForReading, from: exited,
                                                      until: .now() + 20, cancellation: SpeedTest.Cancellation(),
                                                      drainTime: 0.3))
    #expect(seconds(since: started) < 1.5)
    let text = String(decoding: data, as: UTF8.self)
    #expect(text.hasPrefix(fakeJSON))
}

@Test func runReturnsTheFirstResultWhenAChildKeepsPrintingAfterTheToolExits() async throws {
    // 结果先打印出来，然后后台子进程每隔一会儿再打一个空格，前后约 4 秒；主进程马上退出。
    // 结果照用（后面的空格不影响 JSON），而且不用等子进程停下。
    // 管道读的一端关掉后，子进程下一次写会收到 SIGPIPE 结束；循环本身也有上限，不会长时间残留。
    let writer = "i=0; while [ $i -lt 100 ]; do printf ' ' || exit 0; /bin/sleep 0.04; i=$((i+1)); done"
    let script = "printf '%s' '\(fakeJSON)'; (\(writer)) & exit 0"
    let started = DispatchTime.now()
    let result = try await SpeedTest.run(executable: "/bin/sh", arguments: ["-c", script], timeout: 20).get()
    #expect(seconds(since: started) < 3.5)
    #expect(result.downloadBitsPerSecond == 1_000_000)
    #expect(result.uploadBitsPerSecond == 500_000)
}

@Test func outputOverOneMebibyteIsAFailureEvenIfItStartsWithAResult() async {
    // 合法的 JSON 后面跟着 2 MB 空格：旧代码全读进来，解析也能通过；现在超过 1 MiB 就当失败。
    let script = "printf '%s' '\(fakeJSON)'; /usr/bin/head -c 2000000 /dev/zero | /usr/bin/tr '\\000' ' '; exit 0"
    let started = DispatchTime.now()
    let result = await SpeedTest.run(executable: "/bin/sh", arguments: ["-c", script], timeout: 20)
    #expect(result == .failure(generalFailure))
    #expect(seconds(since: started) < 10)
}

@Test func aToolThatNeverStopsPrintingIsStoppedAtTheLimit() async {
    // 一直往外打字的工具：读到上限就停，结束它，按一般失败处理；不会读到超时，也不会占满内存。
    let started = DispatchTime.now()
    let result = await SpeedTest.run(executable: "/bin/sh", arguments: ["-c", "exec /usr/bin/yes"], timeout: 20)
    #expect(result == .failure(generalFailure))
    #expect(seconds(since: started) < 10)
}

@Test func readOutputThrowsWhenTheOutputPassesTheLimit() throws {
    let exited = Process()
    exited.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try exited.run()
    exited.waitUntilExit()

    let pipe = Pipe()
    defer { try? pipe.fileHandleForReading.close() }
    pipe.fileHandleForWriting.write(Data(repeating: UInt8(ascii: "x"), count: 101))
    try pipe.fileHandleForWriting.close()

    #expect(throws: SpeedTest.OutputTooLarge.self) {
        _ = try SpeedTest.readOutput(pipe.fileHandleForReading, from: exited, until: .now() + 5,
                                     cancellation: SpeedTest.Cancellation(), limit: 100)
    }
}

@Test func outputExactlyAtTheLimitIsKept() throws {
    let exited = Process()
    exited.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try exited.run()
    exited.waitUntilExit()

    let pipe = Pipe()
    defer { try? pipe.fileHandleForReading.close() }
    pipe.fileHandleForWriting.write(Data(repeating: UInt8(ascii: "x"), count: 100))
    try pipe.fileHandleForWriting.close()

    let data = try SpeedTest.readOutput(pipe.fileHandleForReading, from: exited, until: .now() + 5,
                                        cancellation: SpeedTest.Cancellation(), limit: 100)
    #expect(data?.count == 100)
}

@Test func errorCodesThatAreNotSmallWholeNumbersAreIgnored() {
    // 旧代码用 Int(Double)，遇到 1e20 这类超出范围的数会直接崩溃。
    #expect(SpeedTest.errorCode(json: Data(#"{"error_code":1e20}"#.utf8)) == nil)
    #expect(SpeedTest.errorCode(json: Data(#"{"error_code":-1e300}"#.utf8)) == nil)
    #expect(SpeedTest.errorCode(json: Data(#"{"error_code":1.5}"#.utf8)) == nil)
    #expect(SpeedTest.errorCode(json: Data(#"{"error_code":true}"#.utf8)) == nil)
    #expect(SpeedTest.errorCode(json: Data(#"{"error_code":"-1009"}"#.utf8)) == nil)
    #expect(SpeedTest.errorCode(json: Data(#"{"error_code":-1009}"#.utf8)) == -1009)
    #expect(SpeedTest.errorCode(json: Data(#"{"error_code":-1009.0}"#.utf8)) == -1009)
}

@Test func aHugeErrorCodeFromTheToolGivesTheGeneralFailure() async {
    let script = #"printf '%s' '{"error_code":1e20}'; exit 1"#
    let result = await SpeedTest.run(executable: "/bin/sh", arguments: ["-c", script], timeout: 20)
    #expect(result == .failure(generalFailure))
}

@Test func stopWaitsTheGracePeriodBeforeForceKilling() throws {
    // 等待改用单调时钟后，宽限时间仍然按秒计：先等满 grace，再强制结束。
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "trap '' TERM; echo ready; exec /bin/sleep 30"]
    process.standardOutput = output
    try process.run()
    defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
    // 等它装好「忽略 SIGTERM」再去结束它
    _ = output.fileHandleForReading.availableData

    let started = DispatchTime.now()
    SpeedTest.stop(process, grace: 0.5)
    let elapsed = seconds(since: started)
    #expect(elapsed >= 0.45)
    #expect(elapsed < 5)
    process.waitUntilExit()
    #expect(process.terminationReason == .uncaughtSignal)
    #expect(process.terminationStatus == SIGKILL)
}
