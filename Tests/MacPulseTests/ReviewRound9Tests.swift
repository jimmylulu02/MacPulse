import Foundation
import Testing
@testable import MacPulse
@testable import PulseCore

/// 第九轮（Codex 第三轮审查）：卸载残留「应用退出时改写」的例外收紧、删除前最后一刻核对身份、
/// 拿不到交接的界面直接退出、为界面拉起的 agent 认领失败时退出、dSYM 坏了不会让打包一直失败。

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func source(_ path: String) throws -> String {
    try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
}

private func tempDir(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MacPulseR9-\(name)-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// 应用没在运行时，只有应用自己改写过的（同一个 inode，或比扫描时新）才按现在的样子删；
/// 从别处挪过来的旧文件（mv 保留原来的修改时间）当作「扫描后已更改」，不删。
@Test func movedInOlderFileIsNotTakenForTheAppsRewrite() throws {
    let dir = try tempDir("movedin")
    defer { try? FileManager.default.removeItem(at: dir) }
    let prefs = dir.appendingPathComponent("Preferences/com.x.app.plist")
    try FileManager.default.createDirectory(at: prefs.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("a".utf8).write(to: prefs)
    let scanned = FileIdentity.snapshot([prefs])
    let app = InstalledApp(url: URL(fileURLWithPath: "/Applications/X.app"), name: "X", bundleIdentifier: "com.x.app",
                           version: nil, size: 1, lastUsed: nil, isAppStore: false)
    func plan() -> [URL] {
        UninstallerModel.leftoverRemovalPlan([prefs], scanned: scanned, app: app, appPath: "/Applications/X.app", installed: [],
                                             sharedWarningAcknowledged: false, appNotRunning: true).keep
    }

    // 别处一个更旧的文件被挪到这个路径上
    let other = dir.appendingPathComponent("unrelated.plist")
    try Data("unrelated".utf8).write(to: other)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -86_400)], ofItemAtPath: other.path)
    try FileManager.default.removeItem(at: prefs)
    try FileManager.default.moveItem(at: other, to: prefs)
    #expect(plan().isEmpty, "挪进来的旧文件不删")

    // 应用退出时原子改写（新 inode，修改时间更新）：照删
    try Data("rewritten on quit".utf8).write(to: prefs, options: .atomic)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 5)], ofItemAtPath: prefs.path)
    #expect(plan() == [prefs])

    // 修改时间的比较：秒相同时比纳秒，缺了的不算新
    func id(_ s: Int?, _ ns: Int?) -> FileIdentity {
        FileIdentity(device: 1, inode: 1, type: UInt16(S_IFREG), size: 1, modifiedSeconds: s, modifiedNanoseconds: ns)
    }
    #expect(UninstallerModel.isNewer(id(10, 2), than: id(10, 1)))
    #expect(!UninstallerModel.isNewer(id(10, 1), than: id(10, 1)))
    #expect(!UninstallerModel.isNewer(id(9, 999), than: id(10, 0)))
    #expect(!UninstallerModel.isNewer(id(nil, nil), than: id(10, 0)))
}

/// 恢复出来的扫描结果和卸载残留：Cleaner 算完大小之后、紧挨着删之前，再按记下的身份核对一次。
@Test func verifiedRemoveChecksIdentityAgainInsideCleaner() throws {
    let text = try source("Sources/MacPulse/Support/FileIdentity.swift")
    #expect(text.contains("Cleaner.remove(keep, mode: mode, stillValid:"))
    let cleaner = try source("Sources/PulseCore/Files/Cleaner.swift")
    let check = try #require(cleaner.range(of: "if let stillValid, !stillValid(url)"))
    let trash = try #require(cleaner.range(of: "try FileManager.default.trashItem(at: entry"))
    #expect(check.lowerBound < trash.lowerBound)
}

/// 拆开运行时拿不到交接（旧版 agent 用旧格式拉起了新界面）：界面直接退出，不留一个没有密钥、退不掉的进程；
/// agent 不在了又核对不了它的标记时，界面也一起退出。
@Test func splitUIWithoutHandoffQuits() throws {
    let main = try source("Sources/MacPulse/MacPulseApp.swift")
    let read = try #require(main.range(of: "AgentLink.readHandoff()"))
    let guardRange = try #require(main.range(of: "guard AgentLink.handoff != nil else"))
    let start = try #require(main.range(of: "MacPulseWindowsApp.main()"))
    #expect(read.lowerBound < guardRange.lowerBound && guardRange.lowerBound < start.lowerBound)
    let link = try source("Sources/MacPulse/Support/AgentLink.swift")
    let exited = try #require(link.range(of: "private func agentExited(_ pid: pid_t) {"))
    let body = link[exited.upperBound...].prefix(900)
    #expect(body.contains("guard let key, let path = AgentLink.agentExecutable else {"))
    #expect(body.contains("NSApp.terminate(nil)"))
    #expect(AgentLink.parseHandoff(Data("MPS2".utf8) + Data(count: 200)) == nil, "旧格式不认")
}

/// 为界面拉起来的 agent（--adopt-ui）认领失败（界面已经不在了或请求不对）：退出，不留下没人要的 agent。
@Test func failedAdoptionQuitsTheAgent() throws {
    let text = try source("Agent/MacPulseAgent.m")
    let start = try #require(text.range(of: "- (void)adoptUI:(pid_t)pid {"))
    let body = text[start.upperBound...].prefix(900)
    let fail = try #require(body.range(of: "invalid --adopt-ui request, quitting"))
    let exitCall = try #require(body.range(of: "exit(0);"))
    let accept = try #require(body.range(of: "memcpy(_key"))
    #expect(fail.lowerBound < exitCall.lowerBound && exitCall.lowerBound < accept.lowerBound)
}

/// dSYM 里的符号文件坏了（读不出 UUID）：当作对不上删掉，恢复脚本照常结束，打包不会从此一直失败。
@Test func damagedDsymDoesNotStopRecovery() throws {
    let dir = try tempDir("baddsym")
    defer { try? FileManager.default.removeItem(at: dir) }
    let macos = dir.appendingPathComponent("MacPulse.app/Contents/MacOS")
    try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macos.appendingPathComponent("MacPulseUI"))
    let dwarf = dir.appendingPathComponent("MacPulse.app.dSYM/Contents/Resources/DWARF")
    try FileManager.default.createDirectory(at: dwarf, withIntermediateDirectories: true)
    try Data("not a mach-o file".utf8).write(to: dwarf.appendingPathComponent("MacPulseUI"))

    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/bash")
    p.arguments = [root.appendingPathComponent("scripts/recover_swap.sh").path]
    p.currentDirectoryURL = dir
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try p.run()
    p.waitUntilExit()
    #expect(p.terminationStatus == 0)
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("MacPulse.app.dSYM").path))
    #expect(FileManager.default.fileExists(atPath: macos.appendingPathComponent("MacPulseUI").path))
}

/// 每个删除入口都在 Cleaner 里、紧挨着删之前再核对一次：卸载的应用包（bundle id 和 inode）、启动项（身份和内容）。
@Test func everyRemovalPathChecksRightBeforeRemoval() throws {
    let uninstall = try source("Sources/MacPulse/Models/FeatureModels.swift")
    #expect(uninstall.contains("await Cleaner.remove([appURL], mode: .moveToTrash, stillValid: { url in"))
    #expect(!uninstall.contains("await Cleaner.remove([appURL], mode: .moveToTrash) }"))
    let launch = try source("Sources/PulseCore/Operations/LaunchItems.swift")
    #expect(launch.contains("Cleaner.remove([item.plistURL], mode: .moveToTrash, stillValid: { url in"))
    #expect(launch.contains("identity(of: url) == before && contentStillMatches(item)"))
    let recover = try source("scripts/recover_swap.sh")
    #expect(recover.contains("if out=\"$(dwarfdump --uuid \"$@\" 2>/dev/null)\"; then"))
}
