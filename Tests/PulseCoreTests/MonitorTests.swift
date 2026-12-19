import Darwin
import Foundation
import Testing
@testable import PulseCore

@Test func systemMonitorSamplesLiveValues() async throws {
    let monitor = SystemMonitor()
    let initial = monitor.sample()
    #expect(initial.cpu.total == 0)
    #expect(initial.cpu.idle == 0)
    #expect(initial.cpu.perCore.allSatisfy { $0 == 0 })
    #expect(initial.diskIO == DiskIOUsage(readBytesPerSecond: 0, writeBytesPerSecond: 0))
    #expect(initial.network.downloadBytesPerSecond == 0)
    #expect(initial.network.uploadBytesPerSecond == 0)

    try await Task.sleep(for: .milliseconds(40))
    let snapshot = monitor.sample()
    let info = monitor.systemInfo()
    #expect(info == monitor.systemInfo())
    #expect(info.totalCores > 0)
    #expect(info.physicalMemory > 0)
    #expect(snapshot.uptime > 0)
    #expect(snapshot.cpu.perCore.count == info.totalCores)
    #expect(snapshot.cpu.perCore.allSatisfy { (0...1).contains($0) })
    for fraction in [snapshot.cpu.user, snapshot.cpu.system, snapshot.cpu.idle, snapshot.cpu.total] {
        #expect((0...1).contains(fraction))
    }
    #expect(snapshot.cpu.loadAverage.count == 3)
    #expect(snapshot.cpu.loadAverage.allSatisfy { $0 >= 0 })

    let memory = snapshot.memory
    #expect(memory.total == info.physicalMemory)
    #expect(memory.used > 0)
    #expect(memory.used == memory.app + memory.wired + memory.compressed)
    #expect(memory.used <= memory.total)
    #expect(memory.used + memory.cached + memory.free <= memory.total)
    #expect(memory.swapUsed <= memory.swapTotal)
    #expect(snapshot.disks.first?.mountPoint == "/")
    #expect(snapshot.disks.allSatisfy { $0.total > 0 && $0.available <= $0.total })
    #expect(snapshot.disks.allSatisfy { !$0.mountPoint.hasPrefix("/System/Volumes/") })
    #expect(snapshot.diskIO.readBytesPerSecond >= 0)
    #expect(snapshot.diskIO.writeBytesPerSecond >= 0)
    #expect(snapshot.network.downloadBytesPerSecond >= 0)
    #expect(snapshot.network.uploadBytesPerSecond >= 0)
    if let battery = snapshot.battery { #expect((0...1).contains(battery.level)) }
    if let gpu = snapshot.gpu.utilization { #expect((0...1).contains(gpu)) }
}

@Test func systemMonitorSampleLatencyAfterWarmup() {
    let monitor = SystemMonitor()
    _ = monitor.sample()
    _ = monitor.sample()

    // 用中位数判断：并行跑其他测试时偶尔有一次慢不算问题（采样在后台线程，不卡界面）。
    let clock = ContinuousClock()
    let times = (0..<5).map { _ in clock.measure { _ = monitor.sample() } }.sorted()
    #expect(times[2] < .milliseconds(50), "sample() median \(times[2]), all \(times)")
}

@Test func systemMonitorListsCurrentProcessAndRefusesToTerminateIt() throws {
    let monitor = SystemMonitor()
    let clock = ContinuousClock()
    let start = clock.now
    let processes = monitor.topProcesses(limit: .max, sortBy: .memory)
    let elapsed = start.duration(to: clock.now)
    #expect(elapsed < .milliseconds(300), "topProcesses took \(elapsed)")
    let current = try #require(processes.first { $0.pid == getpid() })
    #expect(!current.name.isEmpty)
    #expect(current.memoryBytes > 0)
    #expect(current.cpuPercent == 0)
    #expect(zip(processes, processes.dropFirst()).allSatisfy { $0.memoryBytes >= $1.memoryBytes })

    let busiest = monitor.topProcesses(limit: 5, sortBy: .cpu)
    #expect(busiest.count <= 5)
    #expect(zip(busiest, busiest.dropFirst()).allSatisfy { $0.cpuPercent >= $1.cpuPercent })
    #expect(monitor.topProcesses(limit: 0, sortBy: .memory).isEmpty)
    #expect(!ProcessControl.terminate(pid: 1, force: true))
    #expect(!ProcessControl.terminate(pid: getpid(), force: false))
    #expect(!ProcessControl.terminate(pid: 0, force: false))
}

/// MacPulse 的界面进程（程序文件叫 MacPulseUI）在进程列表里照以前显示成「MacPulse」；别的进程名字不变。
@Test func windowProcessIsListedAsMacPulse() {
    let ui = "/Applications/MacPulse.app/Contents/MacOS/MacPulseUI"
    #expect(ProcessSampler.displayName("MacPulseUI", executablePath: ui) == "MacPulse")
    #expect(ProcessSampler.displayName("MacPulse", executablePath: "/Applications/MacPulse.app/Contents/MacOS/MacPulse") == "MacPulse")
    #expect(ProcessSampler.displayName("MacPulseUI", executablePath: "/tmp/MacPulseUI") == "MacPulseUI")
    #expect(ProcessSampler.displayName("MacPulseUI", executablePath: nil) == "MacPulseUI")
    #expect(ProcessSampler.displayName("Safari", executablePath: "/Applications/Safari.app/Contents/MacOS/Safari") == "Safari")
    #expect(ProcessSampler.displayName("other", executablePath: ui) == "other")
}
