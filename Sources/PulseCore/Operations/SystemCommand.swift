import Darwin
import Foundation

struct SystemCommand: Equatable, Sendable {
    struct Result: Sendable {
        let succeeded: Bool
        let output: String
    }

    let executable: String
    let arguments: [String]

    func run(timeout: TimeInterval? = nil, englishOutput: Bool = false) async -> Result {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: runInBackground(timeout: timeout, englishOutput: englishOutput))
            }
        }
    }

    private func runInBackground(timeout: TimeInterval?, englishOutput: Bool) -> Result {
        let process = Process()
        let pipe = Pipe()
        let finished = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        if englishOutput {
            var environment = ProcessInfo.processInfo.environment
            environment["LC_ALL"] = "C"
            process.environment = environment
        }
        process.terminationHandler = { _ in finished.signal() }

        let deadline = timeout.map { DispatchTime.now() + $0 } ?? .distantFuture
        do {
            try process.run()
            let output = try Self.readOutput(pipe.fileHandleForReading, from: process, until: deadline)
            if let output, finished.wait(timeout: deadline) == .success {
                let succeeded = process.terminationReason == .exit && process.terminationStatus == 0
                return Result(succeeded: succeeded, output: output)
            }
            if process.isRunning { process.terminate() }
            return Result(succeeded: false, output: tr("命令执行超时", "Command timed out"))
        } catch {
            if process.isRunning { process.terminate() }
            return Result(succeeded: false, output: error.localizedDescription)
        }
    }

    private static func readOutput(_ handle: FileHandle, from process: Process,
                                   until deadline: DispatchTime) throws -> String? {
        let descriptor = handle.fileDescriptor
        var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 8192)
        var captured = Data()
        let captureLimit = 64 * 1024

        // Drain the combined pipe while the command runs so large output cannot block the child.
        while true {
            let now = DispatchTime.now()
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
}
