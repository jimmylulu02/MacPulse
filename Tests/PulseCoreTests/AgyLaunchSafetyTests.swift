import Darwin
import Foundation
import Testing
@testable import PulseCore

// agy 运行前检查它所在的各层目录、取消时不再等输出、Codex 日志从新到旧找。
// 全部用临时文件夹和临时签名的替身，不运行真的 agy。

private let safetyNow = Date(timeIntervalSince1970: 1_797_230_000)
private let stubRequirement = #"identifier "agy-launch-safety-test""#

/// 临时主目录，权限固定为 755。
private func makeSafetyHome(in parent: URL = FileManager.default.temporaryDirectory) throws -> URL {
    let home = parent.appendingPathComponent("agy-safety-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    try setMode(0o755, home)
    return home
}

/// 删掉临时主目录。先去掉测试加的 ACL（拒绝删除的条目会挡住删除）。
private func removeSafetyHome(_ home: URL) {
    runChmod(["-R", "-N", home.path])
    try? FileManager.default.removeItem(at: home)
}

private func setMode(_ mode: Int, _ url: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
}

private func makeFolder(_ url: URL, mode: Int = 0o755) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try setMode(mode, url)
}

@discardableResult
private func runChmod(_ arguments: [String]) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/chmod")
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return -1 }
    process.waitUntilExit()
    return process.terminationStatus
}

/// 给文件或目录加一条 ACL，例如 "everyone allow add_file"。
private func addACL(_ entry: String, to url: URL) throws {
    guard runChmod(["+a", entry, url.path]) == 0 else { throw CocoaError(.fileWriteUnknown) }
}

/// 写一个临时签名的 agy 替身（不运行它的测试也要签名，这样只剩权限会出问题）。
private func writeSignedStub(_ body: String = "echo hi", at url: URL) throws {
    try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: url)
    try setMode(0o755, url)
    try adHocSignForTesting(url, identifier: "agy-launch-safety-test")
}

/// ~/.gemini/bin/agy，各层都是 755。
@discardableResult
private func installStub(in home: URL) throws -> URL {
    let bin = home.appendingPathComponent(".gemini/bin", isDirectory: true)
    try makeFolder(home.appendingPathComponent(".gemini", isDirectory: true))
    try makeFolder(bin)
    let agy = bin.appendingPathComponent("agy")
    try writeSignedStub(at: agy)
    return agy
}

private func agyPath(in home: URL) -> String {
    home.appendingPathComponent(".gemini/bin/agy").path
}

private func realPath(_ path: String) throws -> String {
    let pointer = try #require(realpath(path, nil))
    defer { free(pointer) }
    return String(cString: pointer)
}

// MARK: - G1-1 agy 所在的目录

@Test func agyLaunchCheckRejectsAGroupWritableBinFolder() throws {
    let home = try makeSafetyHome()
    defer { removeSafetyHome(home) }
    try installStub(in: home)
    #expect(AIQuotaReader.isTrustedAgy(at: agyPath(in: home), requirement: stubRequirement) == .trusted)

    let bin = home.appendingPathComponent(".gemini/bin")
    for mode in [0o775, 0o757, 0o777] {
        try setMode(mode, bin)
        #expect(AIQuotaReader.isTrustedAgy(at: agyPath(in: home), requirement: stubRequirement) == .unsafePermissions)
    }
}

@Test func agyLaunchCheckRejectsAnOtherWritableFolderHigherUp() throws {
    let home = try makeSafetyHome()
    defer { removeSafetyHome(home) }
    try installStub(in: home)
    try setMode(0o757, home.appendingPathComponent(".gemini"))
    #expect(AIQuotaReader.isTrustedAgy(at: agyPath(in: home), requirement: stubRequirement) == .unsafePermissions)
    try setMode(0o755, home.appendingPathComponent(".gemini"))
    try setMode(0o775, home)
    #expect(AIQuotaReader.isTrustedAgy(at: agyPath(in: home), requirement: stubRequirement) == .unsafePermissions)
}

@Test func agyLaunchCheckRejectsABinSymlinkToAGroupWritableFolder() throws {
    let home = try makeSafetyHome()
    defer { removeSafetyHome(home) }
    let shared = home.appendingPathComponent("shared", isDirectory: true)
    try makeFolder(shared, mode: 0o775)
    try writeSignedStub(at: shared.appendingPathComponent("agy"))
    try makeFolder(home.appendingPathComponent(".gemini", isDirectory: true))
    try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".gemini/bin"), withDestinationURL: shared)
    #expect(AIQuotaReader.isTrustedAgy(at: agyPath(in: home), requirement: stubRequirement) == .unsafePermissions)

    // 对照：目标目录改成只有自己能写就可以
    try setMode(0o755, shared)
    #expect(AIQuotaReader.isTrustedAgy(at: agyPath(in: home), requirement: stubRequirement) == .trusted)
}

@Test func agyLaunchCheckFollowsABinSymlinkToASafeFolderAndReturnsTheRealPath() throws {
    let home = try makeSafetyHome()
    defer { removeSafetyHome(home) }
    let target = home.appendingPathComponent("elsewhere/real-bin", isDirectory: true)
    try makeFolder(home.appendingPathComponent("elsewhere", isDirectory: true))
    try makeFolder(target)
    try writeSignedStub(at: target.appendingPathComponent("agy"))
    try makeFolder(home.appendingPathComponent(".gemini", isDirectory: true))
    try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".gemini/bin"), withDestinationURL: target)

    let expected = try realPath(target.path) + "/agy"
    let (check, resolved) = AIQuotaReader.checkAgy(at: agyPath(in: home), requirement: stubRequirement)
    #expect(check == .trusted)
    #expect(resolved == expected)
    #expect(resolved?.contains(".gemini") == false)

    // 原路径上的目录也要检查：链接所在的 ~/.gemini 别人能写，就能把链接换掉
    try setMode(0o775, home.appendingPathComponent(".gemini"))
    #expect(AIQuotaReader.checkAgy(at: agyPath(in: home), requirement: stubRequirement).check == .unsafePermissions)
}

@Test func agyLaunchCheckRejectsAnACLThatLetsOthersAddOrDeleteFiles() throws {
    let home = try makeSafetyHome()
    defer { removeSafetyHome(home) }
    try installStub(in: home)
    let bin = home.appendingPathComponent(".gemini/bin")
    try addACL("everyone allow add_file,delete_child", to: bin)
    #expect(AIQuotaReader.isTrustedAgy(at: agyPath(in: home), requirement: stubRequirement) == .unsafePermissions)

    // 去掉后恢复；加在更上层的目录也不行
    #expect(runChmod(["-N", bin.path]) == 0)
    #expect(AIQuotaReader.isTrustedAgy(at: agyPath(in: home), requirement: stubRequirement) == .trusted)
    try addACL("everyone allow add_subdirectory", to: home.appendingPathComponent(".gemini"))
    #expect(AIQuotaReader.isTrustedAgy(at: agyPath(in: home), requirement: stubRequirement) == .unsafePermissions)
}

@Test func agyLaunchCheckIgnoresAnACLThatOnlyDenies() throws {
    let home = try makeSafetyHome()
    defer { removeSafetyHome(home) }
    try installStub(in: home)
    // 和 macOS 主目录自带的那条一样
    try addACL("everyone deny delete", to: home.appendingPathComponent(".gemini/bin"))
    try addACL("everyone deny delete", to: home)
    #expect(AIQuotaReader.isTrustedAgy(at: agyPath(in: home), requirement: stubRequirement) == .trusted)
}

@Test func agyLaunchCheckRejectsAnACLThatLetsOthersWriteTheFile() throws {
    let home = try makeSafetyHome()
    defer { removeSafetyHome(home) }
    let agy = try installStub(in: home)
    try addACL("everyone allow write", to: agy)
    #expect(AIQuotaReader.isTrustedAgy(at: agy.path, requirement: stubRequirement) == .unsafePermissions)
    #expect(runChmod(["-N", agy.path]) == 0)
    #expect(AIQuotaReader.isTrustedAgy(at: agy.path, requirement: stubRequirement) == .trusted)
    try addACL("everyone allow delete", to: agy)
    #expect(AIQuotaReader.isTrustedAgy(at: agy.path, requirement: stubRequirement) == .unsafePermissions)
}

@Test func agyLaunchCheckAllowsAStickyGroupWritableFolder() throws {
    let home = try makeSafetyHome()
    defer { removeSafetyHome(home) }
    try installStub(in: home)
    let gemini = home.appendingPathComponent(".gemini")
    for mode in [0o1775, 0o1777] {
        try setMode(mode, gemini)
        var info = stat()
        #expect(lstat(gemini.path, &info) == 0 && info.st_mode & S_ISVTX != 0)
        #expect(AIQuotaReader.isTrustedAgy(at: agyPath(in: home), requirement: stubRequirement) == .trusted)
    }
}

@Test func agyLaunchCheckAcceptsAFolderInsideTheSharedTmpFolder() throws {
    // /tmp 指向 /private/tmp，后者人人可写但带粘滞位
    let home = try makeSafetyHome(in: URL(fileURLWithPath: "/tmp", isDirectory: true))
    defer { removeSafetyHome(home) }
    try installStub(in: home)
    let (check, resolved) = AIQuotaReader.checkAgy(at: agyPath(in: home), requirement: stubRequirement)
    #expect(check == .trusted)
    #expect(resolved?.hasPrefix("/private/tmp/") == true)
}

@Test func agyLaunchCheckStillTrustsTheRealInstallWithoutRunningIt() {
    // 只看文件和签名，不运行。这台机器上装了 agy 时才检查。
    let real = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/bin/agy").path
    guard FileManager.default.fileExists(atPath: real) else { return }
    #expect(AIQuotaReader.isTrustedAgy(at: real) == .trusted)
}

@Test func geminiReaderRunsTheResolvedAgyPath() async throws {
    let home = try makeSafetyHome()
    defer { removeSafetyHome(home) }
    let target = home.appendingPathComponent("elsewhere/real-bin", isDirectory: true)
    try makeFolder(home.appendingPathComponent("elsewhere", isDirectory: true))
    try makeFolder(target)
    let marker = home.appendingPathComponent("launched-as")
    let json = #"{"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":0.4,"reset_time":"2027-01-01T00:00:00Z"}]}]}}}"#
    try writeSignedStub("printf '%s' \"$0\" > '\(marker.path)'\necho '\(json)'", at: target.appendingPathComponent("agy"))
    try makeFolder(home.appendingPathComponent(".gemini", isDirectory: true))
    try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".gemini/bin"), withDestinationURL: target)

    var reader = AIQuotaReader(home: home)
    reader.agyRequirement = stubRequirement
    let quota = try await reader.gemini(now: safetyNow).get()
    #expect(quota.windows.first?.remainingFraction == 0.4)
    // 运行时用的是解析后的路径，而不是经过 ~/.gemini/bin 链接的原路径。
    // Process 会把开头的 /private 去掉（/var/folders/… 仍是同一个目录）
    let launchedAs = try String(contentsOf: marker, encoding: .utf8)
    let expected = try realPath(target.path) + "/agy"
    // 按字节比（String 的 == 会忽略 Unicode 写法的差别）
    #expect(launchedAs.utf8.elementsEqual((URL(fileURLWithPath: expected).path as NSString).standardizingPath.utf8))
    #expect(!launchedAs.contains(".gemini"))
    #expect(try realPath(launchedAs) == expected)
}

// MARK: - G1-2 取消时不再等输出

private func readPIDs(_ url: URL) -> [pid_t] {
    ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
        .split(whereSeparator: \.isNewline)
        .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
}

private func waitUntil(timeout: TimeInterval = 20, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@Test func systemCommandStopsReadingWhenCancelledEvenIfAChildKeepsThePipeOpen() async throws {
    let home = try makeSafetyHome()
    defer { removeSafetyHome(home) }
    let pidFile = home.appendingPathComponent("pids")
    // 后台子进程继承了输出管道、不理会结束请求，一直往管道里写：命令本身被结束后，管道一直有数据、不会关。
    // 管道关掉后它写不进去，自己就会退出
    let script = #"(trap '' TERM; exec /usr/bin/yes tick) & echo $! >> "$1"; echo $$ >> "$1"; wait"#
    let command = SystemCommand(executable: "/bin/sh", arguments: ["-c", script, "sh", pidFile.path])
    defer {
        for pid in readPIDs(pidFile) { kill(pid, SIGKILL) }
    }

    let task = Task { await command.run(timeout: 30, terminateOnCancel: true) }
    #expect(await waitUntil { readPIDs(pidFile).count == 2 })
    let cancelledAt = Date()
    task.cancel()
    let result = await task.value
    // 修之前要一直读到 30 秒超时才返回
    #expect(Date().timeIntervalSince(cancelledAt) < 10)
    #expect(!result.succeeded)
    #expect(result.output == tr("命令已取消", "Command was cancelled"))
}

// MARK: - G1-3 Codex 日志从新到旧找

private func codexLogLine(used: Int) -> String {
    #"{"timestamp":"2026-12-14T08:59:03Z","payload":{"rate_limits":{"primary":{"used_percent":\#(used),"window_minutes":300,"resets_at":1797248046}}}}"#
}

private func writeCodexFile(_ url: URL, used: Int, modified: Date) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(codexLogLine(used: used).utf8).write(to: url)
    try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
}

@Test func codexReaderWalksTheNewestFoldersFirst() async throws {
    let home = try makeSafetyHome()
    defer { removeSafetyHome(home) }
    let sessions = home.appendingPathComponent(".codex/sessions", isDirectory: true)
    let old = safetyNow.addingTimeInterval(-60 * 86_400)
    // 旧的年、月、日文件夹很多，最新的日志只有一个
    for year in 2020...2025 {
        for index in 0..<3 {
            try writeCodexFile(sessions.appendingPathComponent("\(year)/01/01/rollout-\(year)-01-01T00-00-0\(index)-old.jsonl"),
                               used: 90, modified: old)
        }
    }
    for month in 1...11 {
        let name = String(format: "%02d", month)
        for index in 0..<3 {
            try writeCodexFile(sessions.appendingPathComponent("2026/\(name)/01/rollout-2026-\(name)-01T00-00-0\(index)-old.jsonl"),
                               used: 90, modified: old)
        }
    }
    for day in 1...13 {
        let name = String(format: "%02d", day)
        try writeCodexFile(sessions.appendingPathComponent("2026/12/\(name)/rollout-2026-12-\(name)T00-00-00-old.jsonl"),
                           used: 90, modified: old)
    }
    try writeCodexFile(sessions.appendingPathComponent("2026/12/14/rollout-2026-12-14T08-59-03-new.jsonl"),
                       used: 25, modified: safetyNow)

    // 从新到旧：2026、12、14、新日志，正好是第 4 项
    var reader = AIQuotaReader(home: home)
    reader.codexEntryLimit = 4
    #expect(try await reader.codex(now: safetyNow).get().windows.first?.remainingFraction == 0.75)
    reader.codexEntryLimit = 3
    #expect(await reader.codex(now: safetyNow) == .failure(.noData))
}

@Test func codexReaderDoesNotFollowSymlinkedOrHiddenFoldersInsideSessions() async throws {
    let home = try makeSafetyHome()
    defer { removeSafetyHome(home) }
    let sessions = home.appendingPathComponent(".codex/sessions", isDirectory: true)
    try makeFolder(sessions)
    let outside = home.appendingPathComponent("outside/2026", isDirectory: true)
    try writeCodexFile(outside.appendingPathComponent("12/14/rollout-a.jsonl"), used: 25, modified: safetyNow)
    try FileManager.default.createSymbolicLink(at: sessions.appendingPathComponent("2026"), withDestinationURL: outside)
    try writeCodexFile(sessions.appendingPathComponent(".hidden/rollout-b.jsonl"), used: 25, modified: safetyNow)
    #expect(await AIQuotaReader(home: home).codex(now: safetyNow) == .failure(.noData))
}

@Test func codexReaderAcceptsASymlinkedSessionsFolder() async throws {
    let home = try makeSafetyHome()
    defer { removeSafetyHome(home) }
    let moved = home.appendingPathComponent("moved-sessions", isDirectory: true)
    try writeCodexFile(moved.appendingPathComponent("2026/12/14/rollout-a.jsonl"), used: 25, modified: safetyNow)
    try makeFolder(home.appendingPathComponent(".codex", isDirectory: true))
    try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".codex/sessions"), withDestinationURL: moved)
    #expect(try await AIQuotaReader(home: home).codex(now: safetyNow).get().windows.first?.remainingFraction == 0.75)
}
