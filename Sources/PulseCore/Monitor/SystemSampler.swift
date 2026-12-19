import Darwin
import Foundation

final class SystemSampler {
    private let lock = NSLock()
    private var previousCPU: [CPUTicks]?
    private var previousDisk: (counters: IOCounters, time: UInt64)?
    private var previousNetwork: (counters: [String: IOCounters], time: UInt64)?

    static let systemInfo: SystemInfo = {
        let process = ProcessInfo.processInfo
        let model = readSysctlString("hw.model") ?? tr("未知机型", "Unknown Model")
        let totalCores = Int(readSysctl("hw.ncpu", as: Int32(0)) ?? Int32(process.processorCount))
        let efficiencyCores = Int(readSysctl("hw.perflevel1.physicalcpu", as: Int32(0)) ?? 0)
        let performanceCores = readSysctl("hw.perflevel0.physicalcpu", as: Int32(0)).map(Int.init)
            ?? readSysctl("hw.physicalcpu", as: Int32(0)).map(Int.init)
            ?? max(0, totalCores - efficiencyCores)
        let version = process.operatingSystemVersion
        let build = readSysctlString("kern.osversion").map { " (\($0))" } ?? ""

        return SystemInfo(
            modelIdentifier: model,
            modelName: MonitorHardware.productName() ?? inferredModelName(model),
            chip: readSysctlString("machdep.cpu.brand_string") ?? tr("未知处理器", "Unknown Processor"),
            performanceCores: performanceCores, efficiencyCores: efficiencyCores, totalCores: totalCores,
            physicalMemory: physicalMemory,
            osVersion: "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)\(build)",
            // 用 gethostname：ProcessInfo.hostName 会去解析网络名称，网络不好时要等好几秒
            hostName: localHostName() ?? process.hostName, bootDate: SystemSampler.bootDate
        )
    }()

    /// 采样只用到内存总量和开机时间，单独算：systemInfo 里的主机名（hostName）要查网络名称，
    /// 有时要等好几秒，不能挡住第一次读数（界面进程按需启动，第一次读数要快）。
    static let physicalMemory: UInt64 = readSysctl("hw.memsize", as: UInt64(0)) ?? ProcessInfo.processInfo.physicalMemory

    static let bootDate: Date = {
        let bootTime = readSysctl("kern.boottime", as: timeval()).map {
            TimeInterval($0.tv_sec) + TimeInterval($0.tv_usec) / 1_000_000
        }
        return bootTime.map(Date.init(timeIntervalSince1970:))
            ?? Date().addingTimeInterval(-MonitorClock.seconds(fromTicks: mach_continuous_time()))
    }()

    func sample() -> SystemSnapshot {
        lock.withLock {
            let timestamp = Date()
            let host = mach_host_self()
            defer { mach_port_deallocate(mach_task_self_, host) }

            let cpu = sampleCPU(host: host)
            let diskIO = sampleDiskIO()
            let network = sampleNetwork()
            return SystemSnapshot(
                timestamp: timestamp, cpu: cpu, memory: Self.memory(host: host, total: Self.physicalMemory),
                disks: MonitorHardware.volumes(), diskIO: diskIO,
                battery: MonitorHardware.battery(), network: network,
                gpu: MonitorHardware.gpu(), thermal: Self.thermal(),
                uptime: max(0, timestamp.timeIntervalSince(Self.bootDate))
            )
        }
    }

    private func sampleCPU(host: host_t) -> CPUUsage {
        let current = Self.cpuTicks(host: host)
        let old = previousCPU
        previousCPU = current

        var loadAverage = [Double](repeating: 0, count: 3)
        loadAverage.withUnsafeMutableBufferPointer { buffer in
            _ = getloadavg(buffer.baseAddress, Int32(buffer.count))
        }

        guard let current, let old, old.count == current.count else {
            return CPUUsage(user: 0, system: 0, idle: 0,
                            perCore: [Double](repeating: 0, count: current?.count ?? 0), loadAverage: loadAverage)
        }

        var totalUser: UInt64 = 0
        var totalSystem: UInt64 = 0
        var totalIdle: UInt64 = 0
        let perCore = zip(current, old).map { now, before in
            // Mach per-core tick counters are 32-bit and can wrap.
            let user = UInt64(now.user &- before.user) + UInt64(now.nice &- before.nice)
            let system = UInt64(now.system &- before.system)
            let idle = UInt64(now.idle &- before.idle)
            totalUser += user
            totalSystem += system
            totalIdle += idle
            let total = user + system + idle
            return total > 0 ? Double(user + system) / Double(total) : 0
        }
        let total = Double(totalUser + totalSystem + totalIdle)
        return CPUUsage(user: total > 0 ? Double(totalUser) / total : 0,
                        system: total > 0 ? Double(totalSystem) / total : 0,
                        idle: total > 0 ? Double(totalIdle) / total : 0,
                        perCore: perCore, loadAverage: loadAverage)
    }

    private static func cpuTicks(host: host_t) -> [CPUTicks]? {
        var coreCount: natural_t = 0
        var data: processor_info_array_t?
        var valueCount: mach_msg_type_number_t = 0
        let result = host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &coreCount, &data, &valueCount)
        guard result == KERN_SUCCESS, let data else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: data)),
                          vm_size_t(valueCount) * vm_size_t(MemoryLayout<integer_t>.stride))
        }
        let valuesPerCore = Int(CPU_STATE_MAX)
        guard Int(coreCount) * valuesPerCore <= Int(valueCount) else { return nil }
        return (0..<Int(coreCount)).map { index in
            let base = index * valuesPerCore
            return CPUTicks(user: UInt32(bitPattern: data[base + Int(CPU_STATE_USER)]),
                            system: UInt32(bitPattern: data[base + Int(CPU_STATE_SYSTEM)]),
                            idle: UInt32(bitPattern: data[base + Int(CPU_STATE_IDLE)]),
                            nice: UInt32(bitPattern: data[base + Int(CPU_STATE_NICE)]))
        }
    }

    private static func memory(host: host_t, total: UInt64) -> MemoryUsage {
        var statistics = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        if result != KERN_SUCCESS { statistics = vm_statistics64_data_t() }
        let pageSize = UInt64(vm_kernel_page_size)
        let pages = UInt64(statistics.internal_page_count)
        let purgeable = UInt64(statistics.purgeable_count)
        let app = (pages - min(pages, purgeable)) * pageSize
        let wired = UInt64(statistics.wire_count) * pageSize
        let compressed = UInt64(statistics.compressor_page_count) * pageSize
        let cached = (UInt64(statistics.external_page_count) + purgeable) * pageSize
        let swap = readSysctl("vm.swapusage", as: xsw_usage())
        let pressure: MemoryPressure
        switch readSysctl("kern.memorystatus_vm_pressure_level", as: Int32(0)) {
        case 2: pressure = .warning
        case 4: pressure = .critical
        default: pressure = .normal
        }

        return MemoryUsage(total: total, used: app + wired + compressed, app: app, wired: wired,
                           compressed: compressed, cached: cached, free: UInt64(statistics.free_count) * pageSize,
                           swapUsed: swap?.xsu_used ?? 0, swapTotal: swap?.xsu_total ?? 0, pressure: pressure)
    }

    private func sampleDiskIO() -> DiskIOUsage {
        let now = mach_continuous_time()
        guard let current = MonitorHardware.diskCounters() else {
            previousDisk = nil
            return DiskIOUsage(readBytesPerSecond: 0, writeBytesPerSecond: 0)
        }
        let rate = previousDisk.map { current.rate(since: $0.counters, seconds: MonitorClock.elapsed(since: $0.time, until: now)) }
        previousDisk = (current, now)
        return DiskIOUsage(readBytesPerSecond: rate?.incoming ?? 0, writeBytesPerSecond: rate?.outgoing ?? 0)
    }

    private func sampleNetwork() -> NetworkUsage {
        let now = mach_continuous_time()
        let current = MonitorNetwork.counters()
        let totals = current?.values.reduce(IOCounters(), +) ?? IOCounters()
        var download = 0.0
        var upload = 0.0
        if let current, let old = previousNetwork {
            let seconds = MonitorClock.elapsed(since: old.time, until: now)
            for (name, counter) in current {
                guard let previous = old.counters[name] else { continue }
                let rate = counter.rate(since: previous, seconds: seconds)
                download += rate.incoming
                upload += rate.outgoing
            }
        }
        previousNetwork = current.map { ($0, now) }
        let primary = MonitorNetwork.primaryInterface()
        return NetworkUsage(downloadBytesPerSecond: download, uploadBytesPerSecond: upload,
                            totalReceived: totals.incoming, totalSent: totals.outgoing,
                            primaryInterface: primary, localIPv4: primary.flatMap(MonitorNetwork.ipv4),
                            connectionType: primary.flatMap(MonitorNetwork.connectionType))
    }

    private static func thermal() -> ThermalLevel {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .nominal
        }
    }

    private static func inferredModelName(_ model: String) -> String {
        let families = [
            ("MacBookPro", "MacBook Pro"), ("MacBookAir", "MacBook Air"), ("MacBook", "MacBook"),
            ("iMacPro", "iMac Pro"), ("iMac", "iMac"), ("Macmini", "Mac mini"),
            ("MacPro", "Mac Pro"), ("MacStudio", "Mac Studio")
        ]
        return families.first { model.hasPrefix($0.0) }?.1 ?? model
    }
}

private struct CPUTicks {
    var user: UInt32
    var system: UInt32
    var idle: UInt32
    var nice: UInt32
}

struct IOCounters {
    var incoming: UInt64 = 0
    var outgoing: UInt64 = 0

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(incoming: lhs.incoming + rhs.incoming, outgoing: lhs.outgoing + rhs.outgoing)
    }

    func rate(since previous: Self, seconds: TimeInterval) -> (incoming: Double, outgoing: Double) {
        guard seconds > 0 else { return (0, 0) }
        let received = incoming >= previous.incoming ? Double(incoming - previous.incoming) / seconds : 0
        let sent = outgoing >= previous.outgoing ? Double(outgoing - previous.outgoing) / seconds : 0
        return (received, sent)
    }
}

enum MonitorClock {
    static let nanosecondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS, info.denom > 0 else { return 1 }
        return Double(info.numer) / Double(info.denom)
    }()

    static func seconds(fromTicks ticks: UInt64) -> TimeInterval {
        Double(ticks) * nanosecondsPerTick / 1_000_000_000
    }

    static func elapsed(since start: UInt64, until end: UInt64) -> TimeInterval {
        end >= start ? seconds(fromTicks: end - start) : 0
    }
}

private func readSysctl<Value>(_ name: String, as initialValue: Value) -> Value? {
    var value = initialValue
    var size = MemoryLayout<Value>.size
    let status = withUnsafeMutableBytes(of: &value) { bytes in
        sysctlbyname(name, bytes.baseAddress, &size, nil, 0)
    }
    return status == 0 && size == MemoryLayout<Value>.size ? value : nil
}

private func localHostName() -> String? {
    var buffer = [CChar](repeating: 0, count: 256)
    guard gethostname(&buffer, buffer.count) == 0 else { return nil }
    let name = String(cString: buffer)
    return name.isEmpty ? nil : name
}

private func readSysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
    var bytes = [UInt8](repeating: 0, count: size)
    let status = bytes.withUnsafeMutableBytes { sysctlbyname(name, $0.baseAddress, &size, nil, 0) }
    guard status == 0 else { return nil }
    return String(bytes: bytes.prefix(size).prefix { $0 != 0 }, encoding: .utf8)
}
