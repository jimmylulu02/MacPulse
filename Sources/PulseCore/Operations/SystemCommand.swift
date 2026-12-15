import Darwin
import Foundation

struct SystemCommand: Equatable, Sendable {
    struct Result: Sendable {
        let succeeded: Bool
        let output: String
    }

    let executable: String
    let arguments: [String]
    /// 不填就沿用 App 自己的环境变量和当前目录。
    var environment: [String: String]? = nil
    var directory: String? = nil

    /// 系统自带的空目录，只读：命令不会在里面找到项目文件，也不用每次新建目录。
    static let emptyDirectory = "/var/empty"

    /// 只带必要的环境变量：别的变量（例如 ANTHROPIC_API_KEY）会让命令改用另一种登录方式。
    static func minimalEnvironment(home: URL, adding extra: [String: String] = [:],
                                   inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var result = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "dumb"]
        for key in ["USER", "LOGNAME", "TMPDIR", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY",
                    "https_proxy", "http_proxy", "no_proxy"] {
            result[key] = inherited[key]
        }
        return result.merging(extra) { $1 }
    }

    /// 新加的三个选项默认都关着，关着时和原来的行为完全一样：
    /// - discardStandardError：错误输出直接丢掉，不混进 output（例如要解析 JSON 时）。
    /// - terminateOnCancel：调用方的任务被取消时结束这个命令。
    /// - killAfterTimeout：超时（或取消）后先请它退出，2 秒后还在就强制结束。
    func run(timeout: TimeInterval? = nil, englishOutput: Bool = false,
             discardStandardError: Bool = false, terminateOnCancel: Bool = false,
             killAfterTimeout: Bool = false) async -> Result {
        guard terminateOnCancel else {
            return await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: runInBackground(timeout: timeout, englishOutput: englishOutput,
                                                                   discardStandardError: discardStandardError,
                                                                   killAfterTimeout: killAfterTimeout))
                }
            }
        }
        let running = RunningProcess(killAfterGrace: killAfterTimeout)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: runInBackground(timeout: timeout, englishOutput: englishOutput,
                                                                   discardStandardError: discardStandardError,
                                                                   killAfterTimeout: killAfterTimeout,
                                                                   running: running))
                }
            }
        } onCancel: {
            running.cancel()
        }
    }

    private func runInBackground(timeout: TimeInterval?, englishOutput: Bool,
                                 discardStandardError: Bool = false, killAfterTimeout: Bool = false,
                                 running: RunningProcess? = nil) -> Result {
        let process = Process()
        let pipe = Pipe()
        let finished = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = discardStandardError ? FileHandle.nullDevice : pipe
        if let environment { process.environment = environment }
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true) }
        if englishOutput {
            var environment = self.environment ?? ProcessInfo.processInfo.environment
            environment["LC_ALL"] = "C"
            process.environment = environment
        }
        process.terminationHandler = { _ in finished.signal() }

        let deadline = timeout.map { DispatchTime.now() + $0 } ?? .distantFuture
        do {
            if running?.isCancelled == true { return Self.cancelledResult }
            try process.run()
            running?.attach(process)
            let output = try Self.readOutput(pipe.fileHandleForReading, from: process, until: deadline, running: running)
            if let output, finished.wait(timeout: deadline) == .success {
                if running?.isCancelled == true { return Self.cancelledResult }
                let succeeded = process.terminationReason == .exit && process.terminationStatus == 0
                return Result(succeeded: succeeded, output: output)
            }
            if process.isRunning { process.terminate() }
            if killAfterTimeout {
                // 不理会退出请求的命令：等 2 秒，还在就强制结束，再稍等它被回收。
                if finished.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    _ = finished.wait(timeout: .now() + 2)
                }
            }
            if running?.isCancelled == true { return Self.cancelledResult }
            return Result(succeeded: false, output: tr("命令执行超时", "Command timed out"))
        } catch {
            if process.isRunning { process.terminate() }
            return Result(succeeded: false, output: error.localizedDescription)
        }
    }

    /// 边跑边读输出。传了 running 时，每次 poll 醒来（最多等 100 毫秒）都看一下是否已取消：
    /// 取消后马上返回 nil，不再等后台子进程关掉管道。
    private static func readOutput(_ handle: FileHandle, from process: Process,
                                   until deadline: DispatchTime, running: RunningProcess? = nil) throws -> String? {
        let descriptor = handle.fileDescriptor
        var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 8192)
        var captured = Data()
        let captureLimit = 64 * 1024

        // 可取消的命令（agy）结束后最多再读 1 秒：后台还有进程一直往管道里写，也不会拖到超时。
        // 其他命令照旧。
        var drainDeadline: DispatchTime?

        // Drain the combined pipe while the command runs so large output cannot block the child.
        while true {
            if running?.isCancelled == true { return nil }
            let now = DispatchTime.now()
            if running != nil {
                if drainDeadline == nil, !process.isRunning { drainDeadline = now + 1 }
                if let drainDeadline, now >= drainDeadline {
                    // 收尾前把管道里已经有的再读一遍（不等），机器很忙时也不丢掉命令最后的输出
                    while captured.count < captureLimit, poll(&event, 1, 0) > 0 {
                        let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
                        guard count > 0 else { break }
                        captured.append(contentsOf: buffer.prefix(min(count, captureLimit - captured.count)))
                    }
                    break
                }
            }
            guard now < deadline else { return nil }
            let remaining = deadline.uptimeNanoseconds - now.uptimeNanoseconds
            let pollMilliseconds = Int32(min(100, (remaining - 1) / 1_000_000 + 1))
            let ready = poll(&event, 1, pollMilliseconds)
            if ready == 0 {
                // A descendant may still hold the pipe after the command exits.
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
            captured.append(contentsOf: buffer.prefix(min(count, captureLimit - captured.count)))
        }

        return String(decoding: captured, as: UTF8.self)
    }

    private static var cancelledResult: Result {
        Result(succeeded: false, output: tr("命令已取消", "Command was cancelled"))
    }
}

/// 正在运行的命令，供取消时结束它。可以从任意线程调用。
private final class RunningProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private let killAfterGrace: Bool

    init(killAfterGrace: Bool) {
        self.killAfterGrace = killAfterGrace
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    /// 命令启动后登记；如果在启动前后已经取消，立刻结束它。
    func attach(_ process: Process) {
        let stopNow = lock.withLock { () -> Bool in
            self.process = process
            return cancelled
        }
        if stopNow { stop(process) }
    }

    func cancel() {
        let started = lock.withLock { () -> Process? in
            cancelled = true
            return process
        }
        if let started { stop(started) }
    }

    private func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        guard killAfterGrace else { return }
        let pid = process.processIdentifier
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [self] in
            if lock.withLock({ self.process })?.isRunning == true { kill(pid, SIGKILL) }
        }
    }
}
