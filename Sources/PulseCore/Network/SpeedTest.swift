import CoreFoundation
import Darwin
import Foundation

/// 用系统自带的 /usr/bin/networkQuality 测网速（苹果的测速服务器）。
public enum SpeedTest {
    /// 跑一次测速。interface 为 nil 时走系统当前的网络；给了接口名（例如 Wi-Fi 的 en0）就只走那个接口，
    /// 插着网线时也能单独测 Wi-Fi。任务被取消时结束测速进程并返回 .cancelled。
    public static func run(maxSeconds: Int = 15, interface: String? = nil) async -> Result<SpeedTestResult, SpeedTestError> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        if let interface, !isValidInterfaceName(interface) { return .failure(.unavailable) }
        let seconds = min(60, max(5, maxSeconds))
        let cancellation = Cancellation()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: runInBackground(seconds: seconds, interface: interface, cancellation: cancellation))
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
              let download = number(object["dl_throughput"]),
              let upload = number(object["ul_throughput"]) else { return nil }

        let other = object["other"] as? [String: Any]
        let counts = other?["interface-type"] as? [String: Any] ?? [:]
        let largest = counts.compactMap { key, value in
            number(value).map { (key: key, count: $0) }
        }.max { $0.count < $1.count }
        let connection = largest.flatMap { ConnectionKind(rawValue: $0.key) } ?? .other

        return SpeedTestResult(
            downloadBitsPerSecond: download,
            uploadBitsPerSecond: upload,
            responsivenessRPM: number(object["responsiveness"]),
            idleLatencyMilliseconds: number(object["base_rtt"]),
            interfaceName: object["interface_name"] as? String,
            connection: connection,
            date: date
        )
    }

    /// networkQuality 出错时 JSON 里带 error_code（NSURLError 的代码）。
    static func errorCode(json: Data) -> Int? {
        guard let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return nil }
        return number(object["error_code"]).map { Int($0) }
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

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    /// 接口名只允许字母和数字（en0、en7 这类），不接受别的参数形式。
    static func isValidInterfaceName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 16 && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII }
    }

    private static func runInBackground(seconds: Int, interface: String?, cancellation: Cancellation) -> Result<SpeedTestResult, SpeedTestError> {
        guard !cancellation.isCancelled else { return .failure(.cancelled) }
        let executable = "/usr/bin/networkQuality"
        guard FileManager.default.isExecutableFile(atPath: executable) else { return .failure(.unavailable) }

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-c", "-M", String(seconds)] + (interface.map { ["-I", $0] } ?? [])
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let finished = cancellation.finished
        process.terminationHandler = { _ in finished.signal() }

        let deadline = DispatchTime.now() + .seconds(seconds + 30)
        let failure = SpeedTestError.failed(tr("测速失败，请检查网络连接", "The speed test failed. Check your network connection."))
        do {
            try process.run()
            defer {
                if process.isRunning { process.terminate() }
                try? output.fileHandleForReading.close()
            }

            guard let data = try readOutput(output.fileHandleForReading, from: process, until: deadline, cancellation: cancellation),
                  finished.wait(timeout: deadline) == .success else {
                if cancellation.isCancelled { return .failure(.cancelled) }
                return .failure(.failed(tr("测速超时", "The speed test timed out")))
            }
            guard !cancellation.isCancelled else { return .failure(.cancelled) }
            guard process.terminationReason == .exit, process.terminationStatus == 0 else { return .failure(failure) }
            guard var result = parse(json: data, date: Date()) else {
                return .failure(errorCode(json: data).map { .failed(failureMessage(errorCode: $0)) } ?? failure)
            }
            if result.connection == .other, let name = result.interfaceName, name == WiFiInfo.current()?.interfaceName {
                result.connection = .wifi
            }
            return .success(result)
        } catch {
            return .failure(failure)
        }
    }

    private static func readOutput(_ handle: FileHandle, from process: Process, until deadline: DispatchTime,
                                   cancellation: Cancellation) throws -> Data? {
        let descriptor = handle.fileDescriptor
        var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 8192)
        var data = Data()

        // 边跑边读，每次最多等 100 毫秒，以便及时响应取消。
        while !cancellation.isCancelled {
            let now = DispatchTime.now()
            guard now < deadline else { return nil }
            let remaining = deadline.uptimeNanoseconds - now.uptimeNanoseconds
            let milliseconds = Int32(min(100, (remaining - 1) / 1_000_000 + 1))
            let ready = poll(&event, 1, milliseconds)
            if ready == 0 {
                if !process.isRunning { break }
                continue
            }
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
            data.append(contentsOf: buffer.prefix(count))
        }
        return cancellation.isCancelled ? nil : data
    }

    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        let finished = DispatchSemaphore(value: 0)

        var isCancelled: Bool { lock.withLock { cancelled } }

        func cancel() {
            lock.withLock { cancelled = true }
            finished.signal()
        }
    }
}
