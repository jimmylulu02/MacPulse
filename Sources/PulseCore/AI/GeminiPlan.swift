import Darwin
import Foundation

/// Gemini 的套餐名。`agy usage` 不带这一项，官方只在交互界面的状态栏数据里提供（字段 plan_tier），
/// 所以短暂启动一次 agy：给它一个只在这次有效、不保存的状态栏命令，取到套餐名就结束它。
/// 不发送任何消息，不消耗额度；状态栏数据里的邮箱等其他内容不保存。
enum GeminiPlan {
    /// 状态栏命令：只取 plan_tier 一项，先写临时文件再改名，读的一方不会读到一半。
    static func settings(output: String) throws -> String {
        let quoted = "'" + output.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
        let command = "/usr/bin/plutil -extract plan_tier raw -expect string -o \(quoted).part - && /bin/mv \(quoted).part \(quoted)"
        let data = try JSONSerialization.data(withJSONObject: [
            "statusLine": ["type": "command", "command": command, "enabled": true],
            // 用户可能给终端标题配了自己的脚本，这次不要触发它
            "title": ["enabled": false],
        ] as [String: Any])
        return String(decoding: data, as: UTF8.self)
    }

    static func read(executable: String, home: URL, timeout: Duration = .seconds(12)) async -> String? {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("macpulse-plan-" + UUID().uuidString, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("plan")
        guard let settings = try? settings(output: output.path) else { return nil }

        // agy 只有接在终端上才会显示状态栏，所以给它一个虚拟终端
        var master: Int32 = -1, slave: Int32 = -1
        var size = winsize(ws_row: 40, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &size) == 0 else { return nil }
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
        // 画面内容读出来就丢掉；不读的话 agy 会卡在输出上。
        // 读和关都归这一个 source 管：它停下之后才关 master，不会读到后来复用同一个编号的别的文件。
        let screen = DispatchSource.makeReadSource(fileDescriptor: master, queue: DispatchQueue(label: "gemini-plan-screen"))
        screen.setEventHandler { [master] in
            var buffer = [UInt8](repeating: 0, count: 8192)
            let count = Darwin.read(master, &buffer, buffer.count)
            if count == 0 || (count < 0 && errno != EAGAIN && errno != EINTR) { screen.cancel() }
        }
        screen.setCancelHandler { [master] in close(master) }
        screen.activate()
        defer { screen.cancel() }
        let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: false)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--settings", settings]
        process.environment = SystemCommand.minimalEnvironment(home: home, adding: [
            "TERM": "xterm-256color", "AGY_CLI_DISABLE_AUTO_UPDATE": "1",
        ])
        process.currentDirectoryURL = URL(fileURLWithPath: SystemCommand.emptyDirectory, isDirectory: true)
        process.standardInput = terminal
        process.standardOutput = terminal
        process.standardError = terminal
        defer { close(slave) }
        // 检查签名期间可能已经取消（例如 App 正在退出），那就不启动了
        guard !Task.isCancelled, (try? process.run()) != nil else { return nil }

        var plan: String?
        let deadline = ContinuousClock.now + timeout
        while plan == nil, process.isRunning, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            plan = (try? String(contentsOf: output, encoding: .utf8)).flatMap(clean)
        }
        await stop(process)
        guard !Task.isCancelled else { return nil }
        // 可能刚写完就结束了，再看一次
        return plan ?? (try? String(contentsOf: output, encoding: .utf8)).flatMap(clean)
    }

    /// 先请它退出，1 秒后还在就强制结束；它自己开的子进程（状态栏命令等）在同一个进程组里，一起结束。调用方被取消时也要走完，所以不用会被取消打断的等待。
    private static func stop(_ process: Process) async {
        let pid = process.processIdentifier
        // Process 会给子进程单独建一个进程组；万一不是，就只结束它自己，不能误伤 MacPulse 所在的组
        let target = getpgid(pid) == pid && pid != getpgrp() ? -pid : pid
        guard process.isRunning else { return }
        kill(target, SIGTERM)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                let deadline = DispatchTime.now() + 1
                while process.isRunning, DispatchTime.now() < deadline { usleep(20_000) }
                // 组长退出后组里可能还有别的进程；组已经空了这一句就什么也不做
                if target < 0 || process.isRunning { kill(target, SIGKILL) }
                process.waitUntilExit()
                continuation.resume()
            }
        }
    }

    /// "Google AI Pro" → "Pro"，和另外两家的写法一致。空的、太长的、带换行的都不要。
    static func clean(_ text: String) -> String? {
        var name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix("Google AI "), name.count > 10 { name = String(name.dropFirst(10)) }
        guard !name.isEmpty, name.count <= 30,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return name
    }
}
