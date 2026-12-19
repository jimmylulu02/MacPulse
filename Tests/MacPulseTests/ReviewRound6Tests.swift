import AppKit
import Foundation
import Testing
@testable import MacPulse
@testable import PulseCore

/// 第六轮审查（Codex）退回的问题：看门狗只在 agent 崩溃时拉它回来、FIFO 卡不住、恢复的卸载列表现查同 id 拷贝、
/// AI 额度不会一直「查询中」、磁盘估算不重复算可清除空间，以及几条建议。

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func source(_ path: String) throws -> String {
    try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
}

private func body(of signature: String, in text: String, length: Int = 1500) throws -> Substring {
    let start = try #require(text.range(of: signature), "\(signature)")
    return text[start.upperBound...].prefix(length)
}

private func tempDir(_ tag: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-r6-\(tag)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

// MARK: - agent 的 C 代码（Agent/AgentCore.h）：用 clang 编译一个小程序直接跑

private let harnessSource = #"""
#include "AgentCore.h"
#include <errno.h>
#include <stdio.h>

static void parseKey(const char *hex, unsigned char *out) {
    for (int i = 0; i < CORE_KEY_BYTES; i++) { unsigned v; sscanf(hex + 2 * i, "%2x", &v); out[i] = (unsigned char)v; }
}

int main(int argc, char **argv) {
    const char *mode = argv[1];
    if (strcmp(mode, "estimate") == 0) {
        // 磁盘 1000，上次精确查询：重要用途可用 130（13%，其中 80 是可清除空间），statfs 50
        printf("%.1f\n", EstimateImportantFree(50, 130, 50, 1000, 1000));     // 没变：13%（离 15% 1.5 个百分点以上，不用精确查）
        printf("%.1f\n", EstimateImportantFree(130, 130, 50, 1000, 1000));    // 可清除空间被清掉了：statfs 变成 130，要精确查（不能算成 210）
        printf("%.1f\n", EstimateImportantFree(45, 130, 50, 1000, 1000));     // 写了 5（0.5% 以内）：125
        printf("%.1f\n", EstimateImportantFree(54, 130, 50, 1000, 1000));     // 多了 4（0.5% 以内）：134
        printf("%.1f\n", EstimateImportantFree(56, 130, 50, 1000, 1000));     // 多了 6（超过 0.5%，分不清是删了文件还是清掉了可清除空间）：精确查
        printf("%.1f\n", EstimateImportantFree(70, 140, 50, 1000, 1000));     // 多了 20：精确查
        printf("%.1f\n", EstimateImportantFree(48, 140, 50, 1000, 1000));     // 138，离 15% 不到 1.5 个百分点：精确查
        printf("%.1f\n", EstimateImportantFree(30, 130, 50, 1000, 1000));     // 写了 20（超过 0.5%）：精确查
        printf("%.1f\n", EstimateImportantFree(50, 130, 50, 1000, 61000));    // 上次精确查询超过 60 秒：精确查
        printf("%.1f\n", EstimateImportantFree(50, 130, 50, 1000, -1));       // 要求重新查（界面刚退出、刚启动）
        printf("%.1f\n", EstimateImportantFree(50, -1, -1, 1000, 1000));      // 上次没查到
        printf("%.1f\n", EstimateImportantFree(500, 600, 500, 1000, 1000));   // 60%，没变
        return 0;
    }
    if (strcmp(mode, "fifo") == 0) {
        int dir = open(argv[2], O_RDONLY | O_DIRECTORY);
        alarm(5);   // 卡住的话 5 秒后被 SIGALRM 结束，测试看得出来
        if (mkfifoat(dir, "history.bin", 0600) != 0) { printf("mkfifo %d\n", errno); return 1; }
        printf("fifo %d\n", OpenOwnedRegularFileAt(dir, "history.bin", 65536));
        int w = openat(dir, "regular", O_WRONLY | O_CREAT | O_TRUNC, 0600);
        (void)write(w, "hello", 5); close(w);
        int fd = OpenOwnedRegularFileAt(dir, "regular", 65536);
        char buf[8] = {0};
        printf("regular %d %zd %s nonblock=%d\n", fd >= 0, read(fd, buf, 5), buf, (fcntl(fd, F_GETFL) & O_NONBLOCK) != 0);
        printf("toolarge %d\n", OpenOwnedRegularFileAt(dir, "regular", 4));
        symlinkat("regular", dir, "link");
        printf("link %d\n", OpenOwnedRegularFileAt(dir, "link", 65536));
        return 0;
    }
    // crash / abort / kill / exit：登记崩溃处理函数后崩溃、abort、等着被 kill -9、正常退出
    int dir = open(argv[2], O_RDONLY | O_DIRECTORY);
    unsigned char key[CORE_KEY_BYTES];
    parseKey(argv[3], key);
    PrepareCrashMarker(key, getpid());
    InstallCrashHandlers(dir);
    printf("ready %d\n", getpid());
    fflush(stdout);
    if (strcmp(mode, "crash") == 0) { volatile int *p = NULL; *p = 1; }
    if (strcmp(mode, "abort") == 0) abort();
    if (strcmp(mode, "kill") == 0) { for (;;) pause(); }
    return 0;
}
"""#

/// 编译一次，各个测试共用。
private let harness: URL? = {
    guard let dir = try? tempDir("harness") else { return nil }
    let c = dir.appendingPathComponent("harness.c")
    let exe = dir.appendingPathComponent("mp-agentcore-harness")
    guard (try? harnessSource.write(to: c, atomically: true, encoding: .utf8)) != nil else { return nil }
    let clang = Process()
    clang.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
    clang.arguments = ["-DAGENT_CORE_TEST", "-O0", "-w", "-I", root.appendingPathComponent("Agent").path, c.path, "-o", exe.path]
    guard (try? clang.run()) != nil else { return nil }
    clang.waitUntilExit()
    return clang.terminationStatus == 0 ? exe : nil
}()

/// 运行一次，返回（退出码或信号、标准输出、进程号）。
private func runHarness(_ args: [String], killAfterReady: Bool = false) throws -> (status: Int32, reason: Process.TerminationReason, output: String, pid: pid_t) {
    let exe = try #require(harness, "clang 编不出测试程序")
    let p = Process()
    p.executableURL = exe
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    try p.run()
    if killAfterReady {
        // 等它登记好处理函数（打印了 ready）再 kill -9
        let line = out.fileHandleForReading.availableData
        #expect(String(decoding: line, as: UTF8.self).hasPrefix("ready"))
        kill(p.processIdentifier, SIGKILL)
    }
    p.waitUntilExit()
    let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    return (p.terminationStatus, p.terminationReason, text, p.processIdentifier)
}

/// 磁盘估算：系统清掉可清除空间后不能把同一块空间算两次（13% 可用、8% 可清除，清掉后不能算成 21%）。
@Test func diskEstimateDoesNotCountPurgedSpaceTwice() throws {
    let lines = try runHarness(["estimate"]).output.split(separator: "\n").map(String.init)
    #expect(lines == ["130.0", "-1.0", "125.0", "134.0", "-1.0", "-1.0", "-1.0", "-1.0", "-1.0", "-1.0", "-1.0", "600.0"])
    // 旧的算法（statfs + 上次的可清除空间）不留了
    let agent = try source("Agent/MacPulseAgent.m")
    #expect(!agent.contains("_purgeable"))
    // 刚启动、界面刚退出时要求重新精确查询
    #expect(agent.contains("_lastExactDisk = -1;   // 刚可能清理过空间"))
}

/// history.bin、session.state 被换成 FIFO 时，不能卡在 open 上（没有写端的 FIFO，阻塞的 open 会一直等）。
@Test func agentDoesNotBlockOnAFifoInTheCacheDirectory() throws {
    let dir = try tempDir("fifo")
    defer { try? FileManager.default.removeItem(at: dir) }
    let run = try runHarness(["fifo", dir.path])
    #expect(run.reason == .exit && run.status == 0, "卡住了：\(run)")
    #expect(run.output.contains("fifo -1"))
    #expect(run.output.contains("regular 1 5 hello nonblock=0"))
    #expect(run.output.contains("toolarge -1"))
    #expect(run.output.contains("link -1"))
    let agent = try source("Agent/MacPulseAgent.m")
    #expect(try body(of: "- (void)takeHistoryBack {", in: agent, length: 400).contains(#"OpenOwnedRegularFileAt(dir, "history.bin", 64 * 1024)"#))
}

/// 崩溃时留下签过名的标记（格式和界面核对的一样）；被 kill -9（活动监视器的「强制退出」）、正常退出时没有。
@Test func crashMarkerIsWrittenOnlyWhenTheAgentCrashes() throws {
    let key = AgentLink.randomKey()
    for mode in ["crash", "abort"] {
        let dir = try tempDir(mode)
        defer { try? FileManager.default.removeItem(at: dir) }
        let run = try runHarness([mode, dir.path, hex(key)])
        // 测试版的处理函数用退出码报告信号（不真的崩溃，免得留下崩溃报告）
        let expected: [Int32] = mode == "crash" ? [100 + SIGSEGV, 100 + SIGBUS] : [100 + SIGABRT]
        #expect(run.reason == .exit && expected.contains(run.status), "\(mode): \(run)")
        let marker = try Data(contentsOf: dir.appendingPathComponent(AgentLink.crashMarkerName))
        #expect(AgentLink.isCrashMarker(marker, pid: run.pid, key: key), "\(mode)")
        #expect(AgentLink.agentCrashed(pid: run.pid, key: key, directory: dir))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(AgentLink.crashMarkerName).path))
    }
    for mode in ["kill", "exit"] {
        let dir = try tempDir(mode)
        defer { try? FileManager.default.removeItem(at: dir) }
        let run = try runHarness([mode, dir.path, hex(key)], killAfterReady: mode == "kill")
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(AgentLink.crashMarkerName).path), "\(mode)")
        #expect(!AgentLink.agentCrashed(pid: run.pid, key: key, directory: dir))
    }
}

@Test func crashMarkerIsSignedAndBoundToThePid() throws {
    let key = AgentLink.randomKey()
    let marker = AgentLink.crashMarker(pid: 4321, key: key)
    #expect(marker.count == 40 && marker.prefix(4) == Data("MPC1".utf8))
    #expect(Array(marker[4..<8]) == [0xe1, 0x10, 0, 0])
    #expect(AgentLink.isCrashMarker(marker, pid: 4321, key: key))
    #expect(!AgentLink.isCrashMarker(marker, pid: 4322, key: key))
    #expect(!AgentLink.isCrashMarker(marker, pid: 4321, key: AgentLink.randomKey()))
    // 退出标记不能当崩溃标记用（反过来也一样）
    #expect(!AgentLink.isCrashMarker(AgentLink.quitMarker(pid: 4321, key: key), pid: 4321, key: key))
    #expect(!AgentLink.isQuitMarker(marker, pid: 4321, key: key))
    let dir = try tempDir("crash-file")
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent(AgentLink.crashMarkerName)
    // 别的 agent 的标记：不认，也不删
    try AgentLink.crashMarker(pid: 999, key: key).write(to: file)
    #expect(!AgentLink.agentCrashed(pid: 4321, key: key, directory: dir))
    #expect(FileManager.default.fileExists(atPath: file.path))
}

/// 看门狗：有退出标记 → 一起退出；没有崩溃标记（被强制退出、退出标记没写成）→ 不拉回来，也一起退出；只有崩溃了才拉回来。
@Test func watchdogOnlyRelaunchesACrashedAgent() throws {
    let link = try source("Sources/MacPulse/Support/AgentLink.swift")
    let exited = try body(of: "private func agentExited(_ pid: pid_t) {", in: link, length: 3500)
    let quit = try #require(exited.range(of: "AgentLink.agentQuitOnPurpose(pid: pid, key: key)"))
    let crashed = try #require(exited.range(of: "guard AgentLink.agentCrashed(pid: pid, key: key) else {"))
    let relaunch = try #require(exited.range(of: "task.arguments = [\"--adopt-ui\""))
    #expect(quit.lowerBound < crashed.lowerBound && crashed.lowerBound < relaunch.lowerBound)
    let refused = exited[crashed.upperBound..<relaunch.lowerBound]
    #expect(refused.contains("terminating = true") && refused.contains("NSApp.terminate(nil)") && refused.contains("return"))

    let agent = try source("Agent/MacPulseAgent.m")
    // 处理函数在处理 --adopt-ui 之前就登记好；界面交回存储密钥后重新算标记
    let launched = try body(of: "- (void)applicationDidFinishLaunching:(NSNotification *)n {", in: agent, length: 4000)
    let install = try #require(launched.range(of: "InstallCrashHandlers(crashDir);"))
    let adopt = try #require(launched.range(of: "[self adoptUI:"))
    #expect(install.lowerBound < adopt.lowerBound)
    let adoptBody = try body(of: "- (void)adoptUI:(pid_t)pid {", in: agent, length: 900)
    let newKey = try #require(adoptBody.range(of: "memcpy(_key, (const char *)d.bytes + 4, KEY_BYTES);"))
    let prepare = try #require(adoptBody.range(of: "PrepareCrashMarker(_key, getpid());"))
    #expect(newKey.lowerBound < prepare.lowerBound)
    // 新的一次启动清掉旧的崩溃标记
    #expect(try body(of: "- (void)removeQuitMarker {", in: agent, length: 300).contains(#"unlinkat(dir, "agent.crash", 0);"#))
    // 崩溃信号都登记了；栈溢出时在单独的栈上运行
    let core = try source("Agent/AgentCore.h")
    #expect(core.contains("SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP, SIGSYS"))
    #expect(core.contains("sa.sa_flags = SA_ONSTACK;"))
    #expect(core.contains(#"openat(gCrashDir, "agent.crash", O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0600)"#))
}

// MARK: - 界面这边读 session.state、标记：FIFO 不卡、目录是符号链接时不读不删

@Test func sessionStateFifoDoesNotHangTheLaunch() throws {
    let dir = try tempDir("ui-fifo")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fifo = dir.appendingPathComponent(SessionStore.fileName)
    #expect(mkfifo(fifo.path, 0o600) == 0)
    let done = DispatchSemaphore(value: 0)
    let key = AgentLink.randomKey()
    Thread.detachNewThread {
        _ = SessionStore.load(key: key, directory: dir)
        _ = AgentLink.agentQuitOnPurpose(pid: 4321, key: key, directory: dir)
        done.signal()
    }
    let finished = done.wait(timeout: .now() + 3) == .success
    if !finished {
        // 卡住了：打开写端把它放出来，再报失败
        let w = open(fifo.path, O_WRONLY | O_NONBLOCK)
        if w >= 0 { close(w) }
    }
    #expect(finished, "读 session.state 卡在了 FIFO 上")
    #expect(FileManager.default.fileExists(atPath: fifo.path))
}

@Test func symlinkedCacheDirectoryIsNeitherReadNorCleaned() throws {
    let base = try tempDir("ui-link")
    defer { try? FileManager.default.removeItem(at: base) }
    let real = base.appendingPathComponent("real")
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let key = AgentLink.randomKey()
    let snapshot = SessionSnapshot(savedAt: Date(), selection: "junk", panelPage: "status", processSort: "cpu", smartScanFinished: nil,
                                   security: nil, junk: nil, large: nil, space: nil, apps: nil, launch: nil, maintenance: [],
                                   junkExpanded: [], maintenanceExpanded: [], speedError: nil, speedOnlyWiFi: false,
                                   aiAnswered: [:], aiRefreshedForReset: [:])
    let data = try #require(SessionStore.encode(snapshot, key: key))
    try data.write(to: real.appendingPathComponent(SessionStore.fileName))
    try AgentLink.quitMarker(pid: 4321, key: key).write(to: real.appendingPathComponent(AgentLink.quitMarkerName))
    let link = base.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    // 缓存目录本身被换成了符号链接：不读、不删
    #expect(SessionStore.load(key: key, directory: link) == nil)
    #expect(!AgentLink.agentQuitOnPurpose(pid: 4321, key: key, directory: link))
    #expect(FileManager.default.fileExists(atPath: real.appendingPathComponent(SessionStore.fileName).path))
    #expect(FileManager.default.fileExists(atPath: real.appendingPathComponent(AgentLink.quitMarkerName).path))
    // 真正的目录：照常读出、删掉
    #expect(SessionStore.load(key: key, directory: real)?.selection == "junk")
    #expect(AgentLink.agentQuitOnPurpose(pid: 4321, key: key, directory: real))
    #expect(try FileManager.default.contentsOfDirectory(atPath: real.path).isEmpty)
}

// MARK: - 恢复的卸载列表：同 id 的新拷贝要现查

private func makeApp(_ dir: URL, _ name: String, id: String) throws -> URL {
    let bundle = dir.appendingPathComponent("\(name).app")
    try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
    let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id, "CFBundleName": name], format: .xml, options: 0)
    try plist.write(to: bundle.appendingPathComponent("Contents/Info.plist"))
    return bundle
}

@MainActor
private func waitForLeftovers(_ model: UninstallerModel) async {
    for _ in 0..<250 where model.loadingLeftovers { try? await Task.sleep(for: .milliseconds(20)) }
}

/// 扫描应用后界面闲着退出，之后又装了同 bundle id 的另一份拷贝：恢复的是旧列表，但残留的默认勾选、卸载前的核对都现查一遍，
/// 共用的数据不会被默认勾上，也不会被删。
@MainActor
@Test func restoredUninstallerNoticesANewCopyWithTheSameIdentifier() async throws {
    let dir = try tempDir("dup")
    defer { try? FileManager.default.removeItem(at: dir) }
    let apps = dir.appendingPathComponent("Applications")
    let library = dir.appendingPathComponent("Library")
    try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
    let shared = library.appendingPathComponent("Application Support/com.vendor.dup-r6")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    try Data("settings".utf8).write(to: shared.appendingPathComponent("data"))
    let first = try makeApp(apps, "Editor", id: "com.vendor.dup-r6")
    let app = InstalledApp(url: first, name: "Editor", bundleIdentifier: "com.vendor.dup-r6", version: nil, size: 1, lastUsed: nil, isAppStore: false)
    let inventory = AppInventory(applicationDirectories: [apps], libraryRoot: library)

    // 对照：只有一份时，专属的数据默认勾上
    let alone = UninstallerModel(inventory: inventory)
    alone.apps = [app]
    await alone.select(app.id)
    #expect(!alone.sharedIdentifierWarning && alone.leftoverSelection.count == 1)

    // 界面退出期间又装了一份同 id 的拷贝（存下的列表里没有它）
    _ = try makeApp(apps, "Editor Beta", id: "com.vendor.dup-r6")
    let model = UninstallerModel(inventory: inventory)
    let identities = SessionSnapshot.Identity.list(FileIdentity.snapshot([first]))
    model.restore(.init(apps: [.init(app)], identities: identities, loaded: true, search: "", sort: "name", selectedID: app.id,
                        leftovers: [.init(AppLeftover(url: shared, kind: "Application Support", size: 8, matchedByName: false))],
                        leftoverSelection: [shared.path], sharedWarning: false, lastRemoval: nil, lastRemovedAppName: nil,
                        quitFailedAppName: nil))
    await waitForLeftovers(model)
    #expect(model.apps.count == 1)                       // 列表还是存下的那份
    #expect(model.leftovers.map { $0.url.resolvingSymlinksInPath().path } == [shared.resolvingSymlinksInPath().path])
    #expect(model.sharedIdentifierWarning)
    #expect(model.leftoverSelection.isEmpty)

    // 就算之前固定下来的清单里有共用数据（例如勾选是在拷贝装上之前做的），卸载前现查到拷贝就停下，什么都不删
    await model.run(UninstallerModel.PendingUninstall(app: app, leftoverURLs: [shared]))
    #expect(FileManager.default.fileExists(atPath: first.path))
    #expect(FileManager.default.fileExists(atPath: shared.path))
    #expect(model.sharedIdentifierWarning && model.leftoverSelection.isEmpty)
}

/// 启动项的内容摘要跟着界面状态一起存、一起恢复：恢复后移除前照样核对内容。
@Test func launchItemDigestSurvivesTheSessionRoundTrip() throws {
    let item = LaunchItem(label: "com.x.agent", plistURL: URL(fileURLWithPath: "/Users/u/Library/LaunchAgents/com.x.agent.plist"),
                          scope: .userAgent, programPath: "/tmp/x", programExists: true, runAtLoad: true, keepAlive: false,
                          signature: .unsigned, risks: [.unsigned], contentDigest: "abc123")
    let entry = SessionSnapshot.LaunchEntry(item)
    let data = try JSONEncoder().encode(entry)
    let back = try JSONDecoder().decode(SessionSnapshot.LaunchEntry.self, from: data)
    #expect(back.item?.contentDigest == "abc123")
    // 旧版本存下的（没有摘要）：恢复成 nil，移除时一律按「已更改」拒绝
    var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    json["digest"] = nil
    let old = try JSONDecoder().decode(SessionSnapshot.LaunchEntry.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(old.item != nil && old.item?.contentDigest == nil)
}

// MARK: - AI 额度：恢复后不会一直「查询中」

private actor Calls {
    var count = 0
    func add() { count += 1 }
}

/// 没装 Claude Code 时查到的是失败（不存进偏好设置）：界面闲着退出又打开后，不能只恢复节流时间而没有结果，
/// 那样页面一直显示「查询中」却不查。
@MainActor
@Test func restoredQuotaThrottleNeedsAResultToShow() async {
    let calls = Calls()
    let fetch: AIQuotaModel.Fetch = { _ in await calls.add(); return .failure(.notInstalled) }
    let first = AIQuotaModel(fetch: fetch)
    first.refreshIfNeeded()
    await first.waitUntilIdle()
    let answered = first.sessionAnswered()
    #expect(answered.count == AIProvider.allCases.count)

    let reopened = AIQuotaModel(fetch: fetch)
    reopened.restoreSession(answered: answered, refreshedForReset: [:])
    #expect(reopened.sessionAnswered().isEmpty)
    reopened.refreshIfNeeded()
    #expect(AIProvider.allCases.allSatisfy(reopened.loading.contains))
    await reopened.waitUntilIdle()
    #expect(await calls.count == 2 * AIProvider.allCases.count)
    if case .failure(.notInstalled)? = reopened.results[.claude] {} else { Issue.record("没有显示「未找到」") }
}

// MARK: - 建议：闲着退出的最后 0.15 秒、历史读数存不下

@Test func idleExitIsCancelledByLateCommandsAndNeedsTheHistorySaved() throws {
    let link = try source("Sources/MacPulse/Support/AgentLink.swift")
    let exit = try body(of: "private func exitForIdle() {", in: link, length: 1400)
    #expect(exit.contains("AgentBridge.shared.finishIdleExit()"))
    #expect(!exit.contains("{ NSApp.terminate(nil) }"))
    let finish = try body(of: "func finishIdleExit() {", in: link, length: 700)
    #expect(finish.contains("commandDuringIdleExit") && finish.contains("busyReasons()") && finish.contains("announce()"))
    let observe = try body(of: "private func observe(_ name: String", in: link, length: 900)
    #expect(observe.contains("bridge.commandDuringIdleExit = true"))
    for name in ["toggle", "showMain", "showSettings", "activate", "run"] {
        #expect(AgentBridge.commandNames.contains(name), "\(name)")
    }
    let save = try body(of: "func saveState() -> Bool {", in: link, length: 500)
    #expect(save.contains("let historyOK = SessionStore.writeAtomically(") && save.contains("return ok && historyOK"))
}

// MARK: - 建议：agent 的菜单也有扫描、切换页面、帮助

@Test func menuCommandNamesRoundTrip() {
    var all: [MenuCommand] = [.smartScan, .scanJunk, .findLarge, .reportProblem, .suggestFeature, .viewFeedback]
    all += AppSection.allCases.map(MenuCommand.section)
    for command in all { #expect(MenuCommand(name: command.name) == command, "\(command.name)") }
    #expect(MenuCommand(name: "section.bogus") == nil)
    #expect(MenuCommand(name: "deleteEverything") == nil)
    #expect(!MenuCommand.reportProblem.opensMainWindow && MenuCommand.scanJunk.opensMainWindow)
    // 启动参数 --run：认得的才收
    #expect(AgentLink.Launch.parse(["MacPulseUI", "--agent-pid", "77", "--main", "--run", "section.junk"]).run == "section.junk")
    #expect(AgentLink.Launch.parse(["MacPulseUI", "--agent-pid", "77", "--run", "rm -rf"]).run == nil)
}

@Test func agentMenuForwardsTheSameCommandsAsTheWindowProcess() throws {
    let agent = try source("Agent/MacPulseAgent.m")
    for name in ["smartScan", "scanJunk", "findLarge", "feedback.bug", "feedback.feature", "feedback.all"] {
        #expect(agent.contains("command:@\"\(name)\""), "\(name)")
        #expect(MenuCommand(name: name) != nil, "\(name)")
    }
    #expect(agent.contains(#"[self add:scan title:L(@"智能扫描", @"Smart Scan") command:@"smartScan" key:@"r"];"#))
    #expect(agent.contains(#"[self post:@"run" body:@{@"command": command}];"#))
    #expect(agent.contains(#"if (_pendingRun) { [self post:@"run" body:@{@"command": _pendingRun}]; _pendingRun = nil; }"#))
    #expect(agent.contains("NSApp.helpMenu = help;"))
    // 页面表和界面的 AppSection 一样（顺序、中英文名字）
    let model = try source("Sources/MacPulse/Models/AppModel.swift")
    let titles = try body(of: "var title: String {", in: model, length: 1200)
    var last = agent.startIndex
    for section in AppSection.allCases {
        let pattern = "case .\(section.rawValue): return L(\""
        let start = try #require(titles.range(of: pattern), "\(section)")
        let rest = titles[start.upperBound...]
        let zh = String(rest.prefix { $0 != "\"" })
        let enStart = try #require(rest.range(of: "\", \""))
        let en = String(rest[enStart.upperBound...].prefix { $0 != "\"" })
        let row = try #require(agent.range(of: "{ \"\(section.rawValue)\", \"\(zh)\", \"\(en)\" }"), "\(section)")
        #expect(row.lowerBound > last, "\(section) 的顺序")
        last = row.lowerBound
    }
    // 界面这边收到 run 照做
    let link = try source("Sources/MacPulse/Support/AgentLink.swift")
    #expect(link.contains(#"observe("run") { info in"#))
    #expect(link.contains("if let name = l.run, let command = MenuCommand(name: name) { AgentBridge.perform(command) }"))
}

// MARK: - 建议：测速进度条看不见时不走

@Test func speedTestProgressPausesWhileItsWindowIsHidden() throws {
    let views = try source("Sources/MacPulse/Views/ToolsViews.swift")
    let progress = try body(of: "struct SpeedTestProgress: View {", in: views, length: 1400)
    #expect(progress.contains("@Environment(\\.liveReadings) private var live"))
    #expect(progress.contains("TimelineView(.animation(minimumInterval: Self.tick, paused: !live))"))
    #expect(progress.contains(".animation(reduceMotion || !live ? nil : .linear(duration: Self.tick), value: progress)"))
    #expect(!progress.contains(".periodic("))
}
