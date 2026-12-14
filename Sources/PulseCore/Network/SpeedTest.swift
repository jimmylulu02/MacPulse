import CoreFoundation
import Darwin
import Foundation

/// 用系统自带的 /usr/bin/networkQuality 测网速（苹果的测速服务器）。
public enum SpeedTest {
    /// 跑一次测速。interface 为 nil 时走系统当前的网络；给了接口名（例如 Wi-Fi 的 en0）就只走那个接口，
    /// 插着网线时也能单独测 Wi-Fi。任务被取消时立刻结束测速进程并返回 .cancelled。
    public static func run(maxSeconds: Int = 15, interface: String? = nil) async -> Result<SpeedTestResult, SpeedTestError> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        if let interface, !isValidInterfaceName(interface) {
            return .failure(.failed(tr("无法使用这个网络接口测速", "Can’t run the test on that network interface")))
        }
        let executable = "/usr/bin/networkQuality"
        guard FileManager.default.isExecutableFile(atPath: executable) else { return .failure(.unavailable) }
        let seconds = min(60, max(5, maxSeconds))
        let arguments = ["-c", "-M", String(seconds)] + (interface.map { ["-I", $0] } ?? [])
        return await run(executable: executable, arguments: arguments, timeout: TimeInterval(seconds + 30))
    }

    /// 在后台线程跑测速工具并解析输出。任务被取消时，取消回调里马上结束进程（不等后台线程发现）。
    /// 测试里用假的可执行文件代替 networkQuality。
    /// package：只给同一个包里的 App 用（调试版的「测速时退出」自检 QuitDrill），包外看不到。
    package static func run(executable: String, arguments: [String], timeout: TimeInterval) async -> Result<SpeedTestResult, SpeedTestError> {
        let cancellation = Cancellation()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: runProcess(executable: executable, arguments: arguments,
                                                              timeout: timeout, cancellation: cancellation))
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
        return Task.isCancelled ? .failure(.cancelled) : result
    }

    /// 解析 `networkQuality -c` 的 JSON 输出。
    public static func parse(json: Data, date: Date) -> SpeedTestResult? {
        guard let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              object["error_code"] == nil,
              let download = reading(object["dl_throughput"]),
              let upload = reading(object["ul_throughput"]) else { return nil }

        let other = object["other"] as? [String: Any]
        let counts = other?["interface-type"] as? [String: Any] ?? [:]
        let largest = counts.compactMap { key, value in
            number(value).map { (key: key, count: $0) }
        }.max { $0.count < $1.count }
        let connection = largest.flatMap { ConnectionKind(rawValue: $0.key) } ?? .other

        return SpeedTestResult(
            downloadBitsPerSecond: download,
            uploadBitsPerSecond: upload,
            responsivenessRPM: reading(object["responsiveness"]),
            idleLatencyMilliseconds: reading(object["base_rtt"]),
            interfaceName: object["interface_name"] as? String,
            connection: connection,
            date: date
        )
    }

    /// networkQuality 出错时 JSON 里带 error_code（NSURLError 的代码）。
    /// 不是整数或超出 Int 范围（例如 1e20）时当成没有代码，不能让转换崩溃。
    static func errorCode(json: Data) -> Int? {
        guard let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return nil }
        return number(object["error_code"]).flatMap { Int(exactly: $0) }
    }

    /// 把常见的出错代码说成人话。
    static func failureMessage(errorCode code: Int) -> String {
        switch code {
        case -1206 ... -1200:
            return tr("这个网络拦下了测速连接（证书不受信任）。可能要先在浏览器里登录这个网络，或者这个网络不允许这类连接。",
                      "This network blocked the test connection (untrusted certificate). You may need to sign in to the network in a browser first, or the network doesn’t allow this kind of connection.")
        case -1009, -1018, -1020:
            return tr("这个网络现在连不上互联网", "This network isn’t connected to the internet right now")
        case -1001:
            return tr("测速服务器没有回应，请稍后再试", "The test server didn’t respond. Try again later.")
        case -1003, -1004, -1005:
            return tr("连不上苹果的测速服务器，请检查网络连接", "Couldn’t reach Apple’s test servers. Check your network connection.")
        default:
            return tr("测速失败（代码 \(code)），请检查网络连接", "The speed test failed (code \(code)). Check your network connection.")
        }
    }

    /// 一项测速读数（速率、延迟、响应能力）是否有效：有限、不是负数、不大得离谱。
    /// 新测出的结果和读回的历史记录都按这一条判断。
    package static func isValidReading(_ value: Double) -> Bool {
        value.isFinite && value >= 0 && value < 1e15
    }

    private static func reading(_ value: Any?) -> Double? {
        number(value).flatMap { isValidReading($0) ? $0 : nil }
    }

    /// JSON 里的数字：不接受 true/false、无穷大、NaN 和大得离谱的值（界面会把它们转成整数显示）。
    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite && abs(double) < 1e15 ? double : nil
    }

    /// 接口名只允许字母和数字（en0、en7 这类），不接受别的参数形式。
    static func isValidInterfaceName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 16 && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII }
    }

    static func runProcess(executable: String, arguments: [String], timeout: TimeInterval,
                           cancellation: Cancellation) -> Result<SpeedTestResult, SpeedTestError> {
        // 已经取消了就不启动
        guard !cancellation.isCancelled else { return .failure(.cancelled) }

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let finished = cancellation.finished
        process.terminationHandler = { _ in finished.signal() }

        let deadline = DispatchTime.now() + timeout
        let failure = SpeedTestError.failed(tr("测速失败，请检查网络连接", "The speed test failed. Check your network connection."))
        do {
            try process.run()
        } catch {
            try? output.fileHandleForReading.close()
            return .failure(failure)
        }
        defer {
            stop(process)
            try? output.fileHandleForReading.close()
        }
        // 取消可能正好发生在启动的那一刻：登记时发现已经取消，就马上结束它（上面的 defer）。
        guard cancellation.attach(process) else { return .failure(.cancelled) }

        do {
            guard let data = try readOutput(output.fileHandleForReading, from: process, until: deadline, cancellation: cancellation),
                  finished.wait(timeout: deadline) == .success else {
                if cancellation.isCancelled { return .failure(.cancelled) }
                return .failure(.failed(tr("测速超时", "The speed test timed out")))
            }
            guard !cancellation.isCancelled else { return .failure(.cancelled) }
            // 出错退出时输出里通常也带 error_code，能说清原因就说清
            let reported = errorCode(json: data).map { SpeedTestError.failed(failureMessage(errorCode: $0)) }
            guard process.terminationReason == .exit, process.terminationStatus == 0 else { return .failure(reported ?? failure) }
            guard var result = parse(json: data, date: Date()) else { return .failure(reported ?? failure) }
            if result.connection == .other, let name = result.interfaceName, name == WiFiInfo.current()?.interfaceName {
                result.connection = .wifi
            }
            return .success(result)
        } catch {
            return .failure(failure)
        }
    }

    /// 结束进程：先请它退出（SIGTERM），过了 grace 秒还在就强制结束（SIGKILL）。
    /// 等待用单调时钟计时，改系统时间不会把等待拉长。
    static func stop(_ process: Process, grace: TimeInterval = 2) {
        guard process.isRunning else { return }
        process.terminate()
        let giveUp = DispatchTime.now() + grace
        while process.isRunning, DispatchTime.now() < giveUp { usleep(20_000) }
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGKILL)
        let reaped = DispatchTime.now() + 1.0
        while process.isRunning, DispatchTime.now() < reaped { usleep(10_000) }
    }

    /// 输出最多收 1 MiB（networkQuality 的 JSON 只有几 KB），超过就当测速失败。
    static let outputLimit = 1 << 20

    /// 输出超过上限时抛出。
    struct OutputTooLarge: Error {}

    static func readOutput(_ handle: FileHandle, from process: Process, until deadline: DispatchTime,
                           cancellation: Cancellation, drainTime: TimeInterval = 1,
                           limit: Int = outputLimit) throws -> Data? {
        let descriptor = handle.fileDescriptor
        var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 8192)
        var data = Data()
        // 进程结束后，输出可能还在管道里：继续读到 EOF；但别的进程占着管道时最多再等 drainTime 秒。
        var drainDeadline: DispatchTime?

        // 边跑边读，每次最多等 100 毫秒，以便及时响应取消。
        while !cancellation.isCancelled {
            let now = DispatchTime.now()
            // 每一轮都看进程是否已结束：一结束就开始计时，子进程一直往管道里写也拖不住
            if drainDeadline == nil, !process.isRunning { drainDeadline = now + drainTime }
            if let drainDeadline, now >= drainDeadline { break }
            guard now < deadline else { return nil }
            let end = drainDeadline.map { min($0, deadline) } ?? deadline
            let remaining = end.uptimeNanoseconds - now.uptimeNanoseconds
            let milliseconds = Int32(min(100, (remaining - 1) / 1_000_000 + 1))
            let ready = poll(&event, 1, milliseconds)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            // 输出多得不正常：不再读，免得占满内存
            guard data.count + count <= limit else { throw OutputTooLarge() }
            data.append(contentsOf: buffer.prefix(count))
        }
        return cancellation.isCancelled ? nil : data
    }

    /// 取消标记，同时记着正在跑的进程：取消时马上结束它。多个线程会同时访问，用锁保护。
    final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var process: Process?
        let finished = DispatchSemaphore(value: 0)

        var isCancelled: Bool { lock.withLock { cancelled } }

        /// 记下刚启动的进程。已经取消了就返回 false，调用方要马上结束这个进程。
        func attach(_ process: Process) -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                self.process = process
                return true
            }
        }

        func cancel() {
            let process = lock.withLock { () -> Process? in
                cancelled = true
                return self.process
            }
            // 先发 SIGTERM；还不退出的话，跑测速的后台线程收尾时会强制结束（stop）。
            if let process, process.isRunning { process.terminate() }
            finished.signal()
        }
    }
}
