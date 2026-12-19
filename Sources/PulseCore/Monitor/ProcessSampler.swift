import Darwin
import Foundation

final class ProcessSampler {
    private let lock = NSLock()
    private var previous: [pid_t: Usage] = [:]
    private var previousTime: UInt64?

    func topProcesses(limit: Int, sortBy: ProcessSort) -> [ProcessSample] {
        guard limit > 0 else { return [] }
        return lock.withLock {
            let now = mach_continuous_time()
            let seconds = previousTime.map { MonitorClock.elapsed(since: $0, until: now) } ?? 0
            var current: [pid_t: Usage] = [:]

            let measured = Self.processIDs().compactMap { pid -> ProcessSample? in
                guard let usage = Self.usage(pid) else { return nil }
                current[pid] = usage
                let percent: Double
                if seconds > 0, let old = previous[pid],
                   old.start == usage.start, usage.cpuTicks >= old.cpuTicks {
                    let cpuSeconds = MonitorClock.seconds(fromTicks: usage.cpuTicks - old.cpuTicks)
                    percent = cpuSeconds / seconds * 100
                } else {
                    percent = 0
                }
                return ProcessSample(pid: pid, name: "", cpuPercent: percent, memoryBytes: usage.memory,
                                     user: nil, executablePath: nil, startTime: usage.start)
            }

            previous = current
            previousTime = now
            var names: [uid_t: String] = [:]
            return measured.sorted { left, right in
                if sortBy == .cpu && left.cpuPercent != right.cpuPercent {
                    return left.cpuPercent > right.cpuPercent
                }
                if left.memoryBytes != right.memoryBytes { return left.memoryBytes > right.memoryBytes }
                return left.pid < right.pid
            }.prefix(limit).map { metrics in
                var process = metrics
                let pid = process.pid
                process.executablePath = Self.executablePath(pid)
                process.name = Self.displayName(Self.processName(pid)
                    ?? process.executablePath.map { URL(fileURLWithPath: $0).lastPathComponent }
                    ?? String(pid), executablePath: process.executablePath)
                if let uid = Self.bsdInfo(pid)?.pbi_uid {
                    if let cached = names[uid] {
                        process.user = cached
                    } else if let name = Self.userName(uid) {
                        names[uid] = name
                        process.user = name
                    }
                }
                return process
            }
        }
    }

    /// MacPulse 的界面进程的程序文件叫 MacPulseUI（应用包里只能有一个 Contents/MacOS/MacPulse，那是菜单栏常驻进程），
    /// 进程列表里照以前一样显示成「MacPulse」。只认应用包里 Contents/MacOS/MacPulseUI 这个位置。
    static func displayName(_ name: String, executablePath: String?) -> String {
        guard let executablePath, executablePath.hasSuffix(".app/Contents/MacOS/MacPulseUI"),
              name == "MacPulseUI" || name == "MacPulse" else { return name }
        return "MacPulse"
    }

    /// 结束了会注销整个图形会话的程序。
    static let criticalExecutables = [
        "/System/Library/CoreServices/loginwindow.app",
        "/sbin/launchd",
    ]
    static let criticalNames: Set<String> = ["loginwindow", "launchd"]

    static func terminate(pid: Int32, force: Bool, expectedStart: UInt64? = nil) -> Bool {
        guard pid > 1, pid != getpid(), bsdInfo(pid)?.pbi_uid == getuid() else { return false }
        if let expectedStart, startTime(pid) != expectedStart { return false }
        guard !ProcessControl.isCritical(executablePath: executablePath(pid), name: processName(pid)) else { return false }
        return kill(pid, force ? SIGKILL : SIGTERM) == 0
    }

    static func startTime(_ pid: pid_t) -> UInt64? { usage(pid)?.start }
    static func currentExecutablePath(_ pid: pid_t) -> String? { executablePath(pid) }


    private struct Usage {
        let cpuTicks: UInt64
        let start: UInt64
        let memory: UInt64
    }

    private static func processIDs() -> [pid_t] {
        let estimate = Int(proc_listallpids(nil, 0))
        guard estimate > 0 else { return [] }
        var capacity = estimate + 64
        for _ in 0..<3 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let count = pids.withUnsafeMutableBytes { buffer in
                Int(proc_listallpids(buffer.baseAddress, Int32(buffer.count)))
            }
            guard count > 0 else { return [] }
            if count < capacity { return pids.prefix(count).filter { $0 > 0 } }
            capacity *= 2
        }
        return []
    }

    private static func usage(_ pid: pid_t) -> Usage? {
        var data = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &data) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard status == 0 else { return nil }
        return Usage(cpuTicks: data.ri_user_time + data.ri_system_time, start: data.ri_proc_start_abstime,
                     memory: data.ri_phys_footprint)
    }

    private static func bsdInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var data = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &data, size) == size else { return nil }
        return data
    }

    private static func processName(_ pid: pid_t) -> String? {
        var name = [UInt8](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        let length = name.withUnsafeMutableBytes { proc_name(pid, $0.baseAddress, UInt32($0.count)) }
        guard length > 0 else { return nil }
        let text = String(decoding: name.prefix(Int(length)).prefix { $0 != 0 }, as: UTF8.self)
        return text.isEmpty ? nil : text
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = path.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        guard length > 0 else { return nil }
        return String(decoding: path.prefix(Int(length)).prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func userName(_ uid: uid_t) -> String? {
        var bufferSize = max(1024, sysconf(_SC_GETPW_R_SIZE_MAX))
        while bufferSize <= 1_048_576 {
            var buffer = [CChar](repeating: 0, count: bufferSize)
            var entry = passwd()
            var result: UnsafeMutablePointer<passwd>?
            let (status, user) = buffer.withUnsafeMutableBufferPointer { scratch -> (Int32, String?) in
                let status = getpwuid_r(uid, &entry, scratch.baseAddress, scratch.count, &result)
                guard status == 0, result != nil, let name = entry.pw_name else { return (status, nil) }
                return (status, String(cString: name))
            }
            if status != ERANGE { return user }
            bufferSize *= 2
        }
        return nil
    }
}
