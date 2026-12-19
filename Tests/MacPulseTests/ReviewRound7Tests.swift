import AppKit
import CrashMarker
import Foundation
import Testing
@testable import MacPulse
@testable import PulseCore

/// 第七轮审查（Codex 第二轮）退回的问题：卸载残留核对身份和归属、崩溃标记不打开标记文件本身、磁盘每次精确查询、
/// 交接带戳、界面算出项数前不报、界面被强制退出时 agent 一起退出，以及几条建议。

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func source(_ path: String) throws -> String {
    try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
}

private func body(of signature: String, in text: String, length: Int = 1500) throws -> Substring {
    let start = try #require(text.range(of: signature), "\(signature)")
    return text[start.upperBound...].prefix(length)
}

private func tempDir(_ tag: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-r7-\(tag)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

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

// MARK: - B1：卸载残留——扫描时记身份、删除前核对、现查装着的应用

private func installed(_ pairs: [(String, String)]) -> [InstalledIdentifier] {
    pairs.map { InstalledIdentifier(url: URL(fileURLWithPath: $0.0), resolvedPath: $0.0, identifier: $0.1) }
}

/// 删除前的核对：没有身份记录、文件不在了、换了东西的不删；属于另一个现在装着的应用的不删；
/// 同 id 的拷贝还在、又没显示过提醒时一项都不删，显示过提醒（用户看着提醒自己勾的）就照勾的删。
@Test func leftoverRemovalPlanChecksIdentityAndOwnership() throws {
    let dir = try tempDir("plan")
    defer { try? FileManager.default.removeItem(at: dir) }
    let support = dir.appendingPathComponent("Application Support/com.x.app")
    let helper = dir.appendingPathComponent("Application Support/com.x.app.helper")
    let prefs = dir.appendingPathComponent("Preferences/com.x.app.plist")
    for d in [support, helper] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    try FileManager.default.createDirectory(at: prefs.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("a".utf8).write(to: prefs)
    let scanned = FileIdentity.snapshot([support, helper, prefs])
    let app = InstalledApp(url: URL(fileURLWithPath: "/Applications/X.app"), name: "X", bundleIdentifier: "com.x.app",
                           version: nil, size: 1, lastUsed: nil, isAppStore: false)
    let alone = installed([("/Applications/Other.app", "com.other")])

    // 都没变：都删（按现在的身份，删除时每一项再核对一次）
    var plan = UninstallerModel.leftoverRemovalPlan([support, prefs], scanned: scanned, app: app, appPath: "/Applications/X.app",
                                                    installed: alone, sharedWarningAcknowledged: false, appNotRunning: false)
    #expect(plan.keep == [support, prefs] && plan.refused.isEmpty)
    #expect(plan.expected[support.path] == scanned[support.path])

    // 扫描后 com.x.app.helper 成了另一个装着的应用的 id：不删（列表是旧的也一样）
    plan = UninstallerModel.leftoverRemovalPlan([helper], scanned: scanned, app: app, appPath: "/Applications/X.app",
                                                installed: alone + installed([("/Applications/Helper.app", "com.x.app.helper")]),
                                                sharedWarningAcknowledged: false, appNotRunning: false)
    #expect(plan.keep.isEmpty && plan.refused.map(\.url) == [helper])

    // 没有身份记录：不删
    plan = UninstallerModel.leftoverRemovalPlan([support], scanned: [:], app: app, appPath: "/Applications/X.app",
                                                installed: alone, sharedWarningAcknowledged: false, appNotRunning: false)
    #expect(plan.keep.isEmpty && plan.refused.count == 1)

    // 同一路径上换成了另一个目录（例如另一个应用新建的）：不删
    try FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    plan = UninstallerModel.leftoverRemovalPlan([support], scanned: scanned, app: app, appPath: "/Applications/X.app",
                                                installed: alone, sharedWarningAcknowledged: false, appNotRunning: true)
    #expect(plan.keep.isEmpty && plan.refused.count == 1, "目录换过了，退出应用也不能当理由")

    // 偏好设置文件被改写（原子写入，inode 也变了）
    try Data("rewritten by the app".utf8).write(to: prefs, options: .atomic)
    plan = UninstallerModel.leftoverRemovalPlan([prefs], scanned: scanned, app: app, appPath: "/Applications/X.app",
                                                installed: alone, sharedWarningAcknowledged: false, appNotRunning: false)
    #expect(plan.keep.isEmpty, "应用还在跑时，文件变了就不删")
    // 应用没在运行（MacPulse 请它退出的、用户自己退出的都算）：它退出时改写自己的普通文件，同一个卷上、还是普通文件的按改写后的样子删
    plan = UninstallerModel.leftoverRemovalPlan([prefs], scanned: scanned, app: app, appPath: "/Applications/X.app",
                                                installed: alone, sharedWarningAcknowledged: false, appNotRunning: true)
    #expect(plan.keep == [prefs] && plan.expected[prefs.path] == FileIdentity.of(prefs))
    // 换成了符号链接：类型变了，不删
    try FileManager.default.removeItem(at: prefs)
    try FileManager.default.createSymbolicLink(at: prefs, withDestinationURL: dir)
    plan = UninstallerModel.leftoverRemovalPlan([prefs], scanned: scanned, app: app, appPath: "/Applications/X.app",
                                                installed: alone, sharedWarningAcknowledged: false, appNotRunning: true)
    #expect(plan.keep.isEmpty)

    // 还装着同 id 的另一份拷贝
    let freshScan = FileIdentity.snapshot([support])
    let withCopy = alone + installed([("/Applications/X Beta.app", "com.x.app"), ("/Applications/X.app", "com.x.app")])
    plan = UninstallerModel.leftoverRemovalPlan([support], scanned: freshScan, app: app, appPath: "/Applications/X.app",
                                                installed: withCopy, sharedWarningAcknowledged: false, appNotRunning: false)
    #expect(plan.keep.isEmpty, "没显示过提醒：一项都不删")
    plan = UninstallerModel.leftoverRemovalPlan([support], scanned: freshScan, app: app, appPath: "/Applications/X.app",
                                                installed: withCopy, sharedWarningAcknowledged: true, appNotRunning: false)
    #expect(plan.keep == [support], "提醒显示着、用户自己勾的：照删（和以前一样）")
    // 要卸载的这一份自己（同一路径）不算「另一份拷贝」
    plan = UninstallerModel.leftoverRemovalPlan([support], scanned: freshScan, app: app, appPath: "/Applications/X.app",
                                                installed: alone + installed([("/Applications/X.app", "com.x.app")]),
                                                sharedWarningAcknowledged: false, appNotRunning: false)
    #expect(plan.keep == [support])
}

/// 选中应用时给每项残留记身份，跟着界面状态存下；恢复后重新找残留，只有身份没变的项目才带上之前的勾选。
/// 删除前照样按扫描时的身份核对（卸载用的清单里带着身份）。
@MainActor
@Test func leftoverIdentitiesSurviveTheSessionAndGateCarriedTicks() async throws {
    let dir = try tempDir("carry")
    defer { try? FileManager.default.removeItem(at: dir) }
    let apps = dir.appendingPathComponent("Applications")
    let library = dir.appendingPathComponent("Library")
    try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
    let kept = library.appendingPathComponent("Caches/com.vendor.carry-r7")
    let swapped = library.appendingPathComponent("Application Support/com.vendor.carry-r7")
    for d in [kept, swapped] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    let bundle = try makeApp(apps, "Carry", id: "com.vendor.carry-r7")
    let app = InstalledApp(url: bundle, name: "Carry", bundleIdentifier: "com.vendor.carry-r7", version: nil, size: 1, lastUsed: nil, isAppStore: false)
    let inventory = AppInventory(applicationDirectories: [apps], libraryRoot: library)

    let first = UninstallerModel(inventory: inventory)
    first.apps = [app]
    await first.select(app.id)
    #expect(Set(first.leftoverIdentities.keys) == Set(first.leftovers.map(\.url.path)))
    #expect(first.leftoverSelection.count == 2)
    // 卸载用的清单带着扫描时的身份；没显示提醒
    let job = try #require(first.prepareUninstall())
    #expect(Set(job.leftoverIdentities.keys) == Set(job.leftoverURLs.map(\.path)) && !job.sharedWarningAcknowledged)
    first.pending = nil
    let saved = try #require(first.sessionState())
    #expect(saved.leftoverIdentities.count == 2)
    let data = try JSONEncoder().encode(saved)
    let back = try JSONDecoder().decode(SessionSnapshot.Apps.self, from: data)

    // 界面退出期间，其中一项被换成了另一个目录
    try FileManager.default.removeItem(at: swapped)
    try FileManager.default.createDirectory(at: swapped, withIntermediateDirectories: true)
    let model = UninstallerModel(inventory: inventory)
    model.restore(back)
    await waitForLeftovers(model)
    for _ in 0..<50 where model.leftovers.count < 2 { try? await Task.sleep(for: .milliseconds(20)) }
    #expect(model.leftovers.count == 2)
    let ticked = Set(model.leftoverSelection.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
    #expect(ticked.contains(kept.resolvingSymlinksInPath().path), "没变的照旧勾着")
    // 第八轮：换过的不按路径带之前的选择，按现在的身份重新套默认规则（它是专属这个应用的，默认勾）
    #expect(ticked.contains(swapped.resolvingSymlinksInPath().path), "换过的按默认规则勾")
    let fresh = try #require(model.leftovers.first { $0.url.resolvingSymlinksInPath().path == swapped.resolvingSymlinksInPath().path })
    #expect(model.leftoverIdentities[fresh.url.path] == FileIdentity.of(fresh.url), "记下的是换过之后的身份")
}

/// 提醒显示着时点「卸载」：清单记下「用户看着提醒勾的」，卸载前现查到同 id 的拷贝也不再拒绝（和以前一样）。
@MainActor
@Test func sharedWarningLetsTheUserProceedWithExplicitTicks() async throws {
    let dir = try tempDir("ack")
    defer { try? FileManager.default.removeItem(at: dir) }
    let apps = dir.appendingPathComponent("Applications")
    let library = dir.appendingPathComponent("Library")
    try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
    let shared = library.appendingPathComponent("Application Support/com.vendor.ack-r7")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    let bundle = try makeApp(apps, "Ack", id: "com.vendor.ack-r7")
    _ = try makeApp(apps, "Ack Beta", id: "com.vendor.ack-r7")
    let app = InstalledApp(url: bundle, name: "Ack", bundleIdentifier: "com.vendor.ack-r7", version: nil, size: 1, lastUsed: nil, isAppStore: false)
    let model = UninstallerModel(inventory: AppInventory(applicationDirectories: [apps], libraryRoot: library))
    model.apps = [app]
    await model.select(app.id)
    #expect(model.sharedIdentifierWarning && model.leftoverSelection.isEmpty)
    // 用户看着提醒自己勾上
    model.leftoverSelection = Set(model.leftovers.map(\.id))
    let job = try #require(model.prepareUninstall())
    #expect(job.sharedWarningAcknowledged && job.leftoverURLs.count == 1)
    model.pending = nil
    // run() 不再因为拷贝而停下（只有没显示过提醒时才停）
    let run = try body(of: "func run(_ job: PendingUninstall) async {", in: try source("Sources/MacPulse/Models/FeatureModels.swift"), length: 1600)
    #expect(run.contains("if !job.leftoverURLs.isEmpty, !job.sharedWarningAcknowledged {"))
    #expect(try source("Sources/MacPulse/Models/FeatureModels.swift").contains("await FileIdentity.verifiedRemove(plan.keep, expected: plan.expected, mode: .moveToTrash)"))
}

// MARK: - B2、B6：崩溃标记——不打开标记文件本身（硬链接不改写、FIFO 不卡），界面也有自己的

private let harnessSource = #"""
#include "AgentCore.h"
#include <errno.h>
#include <stdio.h>

static void parseKey(const char *hex, unsigned char *out) {
    for (int i = 0; i < CORE_KEY_BYTES; i++) { unsigned v; sscanf(hex + 2 * i, "%2x", &v); out[i] = (unsigned char)v; }
}

int main(int argc, char **argv) {
    const char *mode = argv[1];
    int dir = open(argv[2], O_RDONLY | O_DIRECTORY);
    unsigned char key[CORE_KEY_BYTES];
    parseKey(argv[3], key);
    alarm(5);   // 卡住的话 5 秒后被 SIGALRM 结束，测试看得出来
    if (strcmp(mode, "link") == 0) {
        // 有人把 agent.crash 做成了另一个文件的硬链接
        int v = openat(dir, "victim", O_WRONLY | O_CREAT | O_TRUNC, 0600);
        (void)write(v, "precious data", 13); close(v);
        if (linkat(dir, "victim", dir, "agent.crash", 0) != 0) { printf("link %d\n", errno); return 1; }
    } else if (strcmp(mode, "fifo") == 0) {
        // 有人把 agent.crash 换成了 FIFO（没有读端）
        if (mkfifoat(dir, "agent.crash", 0600) != 0) { printf("mkfifo %d\n", errno); return 1; }
    } else if (strcmp(mode, "symlink") == 0) {
        int v = openat(dir, "victim", O_WRONLY | O_CREAT | O_TRUNC, 0600);
        (void)write(v, "precious data", 13); close(v);
        symlinkat("victim", dir, "agent.crash");
    }
    PrepareCrashMarker(key, getpid());
    InstallCrashHandlers(dir);
    printf("ready %d\n", getpid());
    fflush(stdout);
    volatile int *p = NULL; *p = 1;
    return 0;
}
"""#

private let harness: URL? = {
    guard let dir = try? tempDir("harness") else { return nil }
    let c = dir.appendingPathComponent("harness.c")
    let exe = dir.appendingPathComponent("mp-agentcore-r7")
    guard (try? harnessSource.write(to: c, atomically: true, encoding: .utf8)) != nil else { return nil }
    let clang = Process()
    clang.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
    clang.arguments = ["-DAGENT_CORE_TEST", "-O0", "-w", "-I", root.appendingPathComponent("Agent").path, c.path, "-o", exe.path]
    guard (try? clang.run()) != nil else { return nil }
    clang.waitUntilExit()
    return clang.terminationStatus == 0 ? exe : nil
}()

/// 崩溃时 agent.crash 已经是另一个文件的硬链接、FIFO、符号链接：不卡住，链接到的文件一字不改，标记照样写好。
@Test func agentCrashMarkerIgnoresPlantedLinksAndFifos() throws {
    let exe = try #require(harness, "clang 编不出测试程序")
    let key = AgentLink.randomKey()
    for mode in ["link", "fifo", "symlink", "plain"] {
        let dir = try tempDir("plant-\(mode)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = Process()
        p.executableURL = exe
        p.arguments = [mode, dir.path, hex(key)]
        p.standardOutput = Pipe()
        try p.run()
        p.waitUntilExit()
        // 测试版的处理函数用退出码报告信号；被 alarm 的 SIGALRM 结束就是卡住了
        #expect(p.terminationReason == .exit && [100 + SIGSEGV, 100 + SIGBUS].contains(p.terminationStatus), "\(mode): \(p.terminationStatus)")
        let marker = dir.appendingPathComponent(AgentLink.crashMarkerName)
        var st = stat()
        #expect(lstat(marker.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && st.st_nlink == 1, "\(mode)")
        #expect(AgentLink.isCrashMarker(try Data(contentsOf: marker), pid: p.processIdentifier, key: key), "\(mode)")
        if mode == "link" || mode == "symlink" {
            #expect(try String(contentsOf: dir.appendingPathComponent("victim"), encoding: .utf8) == "precious data", "\(mode)")
        }
        // 没有留下临时文件
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(".crash-") }.isEmpty)
    }
}

/// 界面进程的崩溃标记：同一段 C 代码（Sources/CrashMarker），格式和 agent 核对的 ui.crash 一样，同样不怕硬链接和 FIFO。
@Test func uiCrashMarkerUsesTheSameSafeWriter() throws {
    let key = AgentLink.randomKey()
    let pid: pid_t = 4321
    let marker = AgentLink.uiCrashMarker(pid: pid, key: key)
    #expect(marker.count == 40 && marker.prefix(4) == Data("MPCU".utf8))
    #expect(!AgentLink.isCrashMarker(marker, pid: pid, key: key) && !AgentLink.isUICrashMarker(AgentLink.crashMarker(pid: pid, key: key), pid: pid, key: key))
    for mode in ["plain", "link", "fifo"] {
        let dir = try tempDir("ui-\(mode)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent(AgentLink.uiCrashMarkerName)
        let victim = dir.appendingPathComponent("victim")
        if mode == "link" {
            try Data("precious data".utf8).write(to: victim)
            try FileManager.default.linkItem(at: victim, to: target)
        } else if mode == "fifo" {
            #expect(mkfifo(target.path, 0o600) == 0)
        }
        let fd = open(dir.path, O_RDONLY | O_DIRECTORY)
        defer { close(fd) }
        key.withUnsafeBytes { MPUICrashMarkerPrepare(fd, $0.bindMemory(to: UInt8.self).baseAddress, Int32(key.count), pid) }
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { MPUICrashMarkerWriteNow(); done.signal() }
        let finished = done.wait(timeout: .now() + 3) == .success
        if !finished { let w = open(target.path, O_RDONLY | O_NONBLOCK); if w >= 0 { close(w) } }
        #expect(finished, "\(mode)：卡住了")
        #expect(AgentLink.isUICrashMarker(try Data(contentsOf: target), pid: pid, key: key), "\(mode)")
        if mode == "link" { #expect(try String(contentsOf: victim, encoding: .utf8) == "precious data") }
    }
    // 界面启动时（拿到存储密钥后、应用起来之前）登记；agent 核对的是同一个名字和格式
    let main = try source("Sources/MacPulse/MacPulseApp.swift")
    let read = try #require(main.range(of: "AgentLink.readHandoff()"))
    let install = try #require(main.range(of: "AgentLink.installUICrashMarker()"))
    let app = try #require(main.range(of: "MacPulseWindowsApp.main()"))
    #expect(read.lowerBound < install.lowerBound && install.lowerBound < app.lowerBound)
    let agent = try source("Agent/MacPulseAgent.m")
    let take = try body(of: "- (BOOL)takeUICrashMarker:(pid_t)pid {", in: agent, length: 900)
    #expect(take.contains(#"memcpy(want, "MPCU", 4);"#) && take.contains(#""ui.crash""#))
    #expect(try body(of: "- (void)removeQuitMarker {", in: agent, length: 400).contains(#"unlinkat(dir, "ui.crash", 0);"#))
    // 打包脚本把这段 C 编进界面程序
    let script = try source("scripts/build_app.sh")
    #expect(script.contains(#"-c "$CRASH_SOURCE" -o "./$OBJ/CrashMarker.o""#) && script.contains(#""./$OBJ/CrashMarker.o""#))
}

/// 界面被强制退出（没有崩溃标记）时 agent 也退出、不留状态；有崩溃标记时照旧留着。闲着退出、用户选了退出不受影响。
/// 第八轮：拿得到退出状态时按信号判断（见 ReviewRound8Tests.uiExitIsClassifiedBySignalFirst）。
@Test func agentQuitsWhenTheUIIsForceQuit() throws {
    let agent = try source("Agent/MacPulseAgent.m")
    let exited = try body(of: "- (void)uiExited:(pid_t)pid signal:(int)sig {", in: agent, length: 3400)
    #expect(exited.contains("BOOL announced = handoffDone || _quitAfterUI || _relaunchAfterUI;"))
    let check = try #require(exited.range(of: "BOOL marker = [self takeUICrashMarker:pid];"))
    let classify = try #require(exited.range(of: "UIExitKind kind = ClassifyUIExit(sig, announced, marker);"))
    let quit = try #require(exited.range(of: "if (kind == UIExitForceQuit) _quitAfterUI = YES;"))
    let cleanup = try #require(exited.range(of: "if (_quitAfterUI) {\n        [self quitWithUI];"))
    #expect(check.lowerBound < classify.lowerBound && classify.lowerBound < quit.lowerBound && quit.lowerBound < cleanup.lowerBound)
    #expect(try body(of: "- (void)quitWithUI {", in: agent, length: 200).contains("[self removeSessionFiles];"))
    // 自己拉起的界面：被信号结束时带上信号
    #expect(agent.contains("int sig = task.terminationReason == NSTaskTerminationReasonUncaughtSignal ? task.terminationStatus : 0;"))
}

// MARK: - B3：磁盘（见 ReviewRound6Tests.agentQueriesImportantUsageCapacityEverySample）

// MARK: - B4：交接带戳

/// history.bin 的格式和 agent 读的一样：「MPH2」、进程号在第 4 字节、第几次在第 8 字节、读数从第 16 字节起。
@Test func historyFileLayoutMatchesTheAgent() throws {
    let key = AgentLink.randomKey()
    let file = HistoryCodec.signedFile([(1, 0.1, 0.05, 0.05, 0.5, 1, 2, 3, 4, nil)], stamp: .init(pid: 0x01020304, generation: 9), key: key)
    #expect(file.prefix(4) == Data("MPH2".utf8))
    #expect(Array(file[4..<8]) == [4, 3, 2, 1])
    #expect(Array(file[8..<16]) == [9, 0, 0, 0, 0, 0, 0, 0])
    #expect(Array(file[16..<20]) == [1, 0, 0, 0])
    #expect(file.count == 16 + 4 + 80 + 32)
    let agent = try source("Agent/MacPulseAgent.m")
    let take = try body(of: "- (BOOL)takeHistoryBackFrom:(pid_t)expectedPid generation:(uint64_t)expectedGen {", in: agent, length: 1800)
    #expect(take.contains(#"memcmp(d.bytes, "MPH2", 4)"#) && take.contains("size_t head = 16"))
    #expect(take.contains("memcpy(&pid, b + 4, 4);") && take.contains("memcpy(&gen, b + 8, 8);"))
    #expect(take.contains("if (!expectedPid || pid != expectedPid || gen == 0 || gen != expectedGen) return NO;"))
    // 签名对得上就删（戳对不上的旧文件也删），删在核对戳之前
    let unlink = try #require(take.range(of: #"unlinkat(dir, "history.bin", 0);"#))
    let stampCheck = try #require(take.range(of: "pid != expectedPid"))
    #expect(unlink.lowerBound < stampCheck.lowerBound)
}

/// session.state 只在戳和 agent 交来的一样时才用；签名对、戳不对的旧文件删掉不用；agent 没交戳时什么都不用。
@Test func sessionStateNeedsTheStampTheAgentAccepted() throws {
    let dir = try tempDir("stamp")
    defer { try? FileManager.default.removeItem(at: dir) }
    let key = AgentLink.randomKey()
    var snapshot = SessionSnapshot(savedAt: Date(), selection: "junk", panelPage: "status", processSort: "cpu", smartScanFinished: nil,
                                   security: nil, junk: nil, large: nil, space: nil, apps: nil, launch: nil, maintenance: [],
                                   junkExpanded: [], maintenanceExpanded: [], speedError: nil, speedOnlyWiFi: false,
                                   aiAnswered: [:], aiRefreshedForReset: [:])
    snapshot.stampPID = 4321
    snapshot.stampGeneration = 2
    let file = dir.appendingPathComponent(SessionStore.fileName)
    func write() throws {
        let data = try #require(SessionStore.encode(snapshot, key: key))
        #expect(SessionStore.writeAtomically(data, name: SessionStore.fileName, prefix: ".session-", directory: dir))
    }
    // 旧的一次（第 1 次存的；例如闲着退出被取消后没删掉）：不用，删掉
    try write()
    #expect(SessionStore.load(key: key, stamp: .init(pid: 4321, generation: 1), directory: dir) == nil)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    // agent 没收下任何交接：不用
    try write()
    #expect(SessionStore.load(key: key, stamp: nil, directory: dir) == nil)
    // 对得上：用
    try write()
    #expect(SessionStore.load(key: key, stamp: .init(pid: 4321, generation: 2), directory: dir)?.selection == "junk")
    // 旧格式（版本 1）不认
    #expect(SessionSnapshot.currentVersion == 2)
    // 交接用的两个文件一起删
    try write()
    try Data("x".utf8).write(to: dir.appendingPathComponent("history.bin"))
    SessionStore.removeHandoffFiles(directory: dir)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
}

/// 交接的顺序：两个文件都写好才在 exiting / relaunch 里报戳；闲着退出被取消时删掉文件，agent 收到 ready 作废这次交接；
/// agent 只在交接完成时收 history.bin，并把戳交给下一个界面（只交一次）。
@Test func handoffIsStampedAndCancelledIdleExitsAreDropped() throws {
    let link = try source("Sources/MacPulse/Support/AgentLink.swift")
    let exit = try body(of: "private func exitForIdle() {", in: link, length: 1600)
    let save = try #require(exit.range(of: "guard let stamp = saveState() else {"))
    let post = try #require(exit.range(of: #"post("exiting", ["active": active, "hidden": NSApp.isHidden, "gen": stamp.generation])"#))
    #expect(save.lowerBound < post.lowerBound)
    let finish = try body(of: "func finishIdleExit() {", in: link, length: 900)
    let remove = try #require(finish.range(of: "SessionStore.removeHandoffFiles()"))
    let announce = try #require(finish.range(of: "announce()"))
    #expect(remove.lowerBound < announce.lowerBound)
    #expect(link.contains(#"postAndWaitForAck("relaunch", stamp.map { ["gen": $0.generation] } ?? [:])"#))

    let agent = try source("Agent/MacPulseAgent.m")
    #expect(try body(of: "- (void)uiReady:(NSNotification *)n {", in: agent, length: 300).contains("_exitingPid = 0; _exitingGen = 0;"))
    #expect(try body(of: "- (void)uiExiting:(NSNotification *)n {", in: agent, length: 300).contains("[self noteHandoff:u from:_uiPid];"))
    let exited = try body(of: "- (void)uiExited:(pid_t)pid signal:(int)sig {", in: agent, length: 3500)
    #expect(exited.contains("BOOL handoffDone = _exitingPid == pid && _exitingGen > 0;"))
    #expect(exited.contains("[self finishUIExit:pid generation:handoffDone ? handoffGen : 0 quickCrash:quickCrash];"))
    let finishExit = try body(of: "- (void)finishUIExit:(pid_t)pid generation:(uint64_t)gen quickCrash:(BOOL)quickCrash {", in: agent, length: 300)
    #expect(finishExit.contains("if (gen && [self takeHistoryBackFrom:pid generation:gen]) { _stampPid = pid; _stampGen = gen; }"))
    let handoff = try body(of: "- (NSData *)handoff {", in: agent, length: 600)
    #expect(handoff.contains("_stampPid = 0; _stampGen = 0;"))
    #expect(try source("Sources/MacPulse/Models/AppModel.swift").contains("SessionStore.load(key: handoff.key, stamp: handoff.stamp)"))
}

// MARK: - B5：项数算出来之前不报

@MainActor
@Test func attentionIsNotReportedBeforeTheFirstFullSample() throws {
    let model = AppModel.shared
    if !model.attentionReady {
        #expect(AgentBridge.shared.currentState()["attention"] == nil)
        #expect(AgentBridge.shared.currentState()["risky"] != nil)
    }
    let app = try source("Sources/MacPulse/Models/AppModel.swift")
    #expect(app.contains("var attentionReady: Bool { healthSnapshot != nil && security != nil }"))
    let agent = try source("Agent/MacPulseAgent.m")
    #expect(agent.contains("if (_uiPid && _haveUIAttention) return _uiState;"))
    let state = try body(of: "- (void)uiStateMessage:(NSNotification *)n {", in: agent, length: 900)
    #expect(state.contains(#"if ([u[@"attention"] isKindOfClass:NSNumber.class]) {"#))
    #expect(!agent.contains("_haveUIState"))
}

// MARK: - 建议

/// 进程列表里不能从 MacPulse 自己结束菜单栏的 agent（和界面自己一样）。
@Test func agentProcessIsProtectedLikeTheUIItself() throws {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["30"]
    try child.run()
    defer { child.terminate(); child.waitUntilExit() }
    let pid = child.processIdentifier
    let sample = ProcessSample(pid: pid, name: "sleep", cpuPercent: 0, memoryBytes: 0, user: NSUserName(),
                               executablePath: ProcessControl.executablePath(pid: pid), startTime: ProcessControl.startTime(pid: pid))
    let saved = AgentLink.currentAgentPID
    defer { AgentLink.currentAgentPID = saved }
    AgentLink.currentAgentPID = 0
    #expect(AppModel.isSameProcess(sample))
    AgentLink.currentAgentPID = pid
    #expect(!AppModel.isSameProcess(sample))
    #expect(try source("Sources/MacPulse/Views/MonitorView.swift").contains("p.pid == getpid() || p.pid == AgentLink.currentAgentPID"))
}

/// 打开、关上面板走和探针一样的路（叫醒采样循环、打开时立即采样）；面板看不见时不画重复的符号动画。
@Test func panelVisibilityGoesThroughTheSamplingWakeUp() throws {
    let panel = try source("Sources/MacPulse/Views/StatusPanel.swift")
    #expect(panel.contains("AppModel.shared.setPanelVisible(true)") && panel.contains("AppModel.shared.setPanelVisible(false)"))
    #expect(!panel.contains("panelVisible = true") && !panel.contains("panelVisible = false"))
    let menu = try source("Sources/MacPulse/Views/MenuBarAndSettings.swift")
    #expect(menu.contains("isActive: model.smartScan == .running && !reduceMotion && model.panelVisible"))
    #expect(menu.contains("isActive: model.speed.running && !reduceMotion && model.panelVisible"))
}

private actor Calls {
    var count = 0
    func add() { count += 1 }
}

/// AI 额度：上次查询之后这个来源的额度重置过（存档里的窗口重置时间在两者之间）时，不恢复「一分钟内不重复查」。
@MainActor
@Test func quotaThrottleOlderThanAResetIsNotRestored() async throws {
    let now = Date()
    let defaults = MemoryDefaults()
    let claude = AIQuota(provider: .claude, windows: [QuotaWindow(kind: .fiveHour, remainingFraction: 0.1, resetsAt: now.addingTimeInterval(-30)),
                                                      QuotaWindow(kind: .weekly, remainingFraction: 0.5, resetsAt: now.addingTimeInterval(86400))],
                         asOf: now.addingTimeInterval(-50), plan: nil)
    let codex = AIQuota(provider: .codex, windows: [QuotaWindow(kind: .weekly, remainingFraction: 0.5, resetsAt: now.addingTimeInterval(86400))],
                        asOf: now.addingTimeInterval(-40), plan: nil)
    let entries: [AIProvider: AIQuotaModel.CacheEntry] = [.claude: .init(quota: claude, checkedAt: now.addingTimeInterval(-50)),
                                                          .codex: .init(quota: codex, checkedAt: now.addingTimeInterval(-40))]
    defaults.set(try JSONEncoder().encode(entries), forKey: "aiQuotaCache")
    #expect(AIQuotaModel.passedResets(from: defaults, now: now)[.claude] == now.addingTimeInterval(-30))

    let calls = Calls()
    let model = AIQuotaModel(fetch: { provider in await calls.add(); return .success(AIQuota(provider: provider, windows: [], asOf: Date(), plan: nil)) },
                             defaults: defaults)
    #expect(model.results[.claude] != nil && model.results[.codex] != nil)
    // Claude 50 秒前查过，30 秒前重置了：节流不恢复；Codex 40 秒前查过、之后没重置：照旧一分钟内不查
    model.restoreSession(answered: ["claude": now.addingTimeInterval(-50), "codex": now.addingTimeInterval(-40)], refreshedForReset: [:], now: now)
    let restored = model.sessionAnswered(now: now)
    #expect(restored["claude"] == nil)
    #expect(restored["codex"] != nil)
    model.refreshIfNeeded(now: now)
    #expect(model.loading.contains(.claude) && !model.loading.contains(.codex))
    await model.waitUntilIdle()
}

/// 打包：新的应用包和 dSYM 都核对过（签名、UUID 一致）才一起换上；换的时候旧的先挪开，出错就放回去。
@Test func buildScriptSwapsAppAndDsymTogether() throws {
    let script = try source("scripts/build_app.sh")
    #expect(script.contains(#"ditto --noclone --hfsCompression "$DSYM.tmp" "$DSYM_NEW""#))
    #expect(!script.contains(#"rm -rf "./$STAGE" "./$NEW" "./$DSYM" "#), "旧的 dSYM 不能一开始就删")
    let verify = try #require(script.range(of: #"if [ -z "$UI_UUID" ] || [ "$UI_UUID" != "$DSYM_UUID" ]; then"#))
    let aside = try #require(script.range(of: #"mv "./$APP" "./$OLD""#))
    let place = try #require(script.range(of: #"mv "./$NEW" "./$APP""#))
    let placeDsym = try #require(script.range(of: #"mv "./$DSYM_NEW" "./$DSYM""#))
    let restore = try #require(script.range(of: #"if [ "$MOVED_APP" = 1 ]; then mv "./$OLD" "./$APP"; fi"#))
    let drop = try #require(script.range(of: #"rm -rf "./$OLD" "./$DSYM_OLD""#, options: .backwards))
    #expect(verify.lowerBound < aside.lowerBound && aside.lowerBound < place.lowerBound && place.lowerBound < placeDsym.lowerBound)
    #expect(placeDsym.lowerBound < restore.lowerBound && restore.lowerBound < drop.lowerBound)
    #expect(!script.contains(#"rm -rf "./$APP"\#nmv"#))
    // 上一次在换的那一瞬间被打断：先放回去（第八轮：两样一起放回，见 ReviewRound8Tests）
    #expect(script.contains("bash \"$ROOT/scripts/recover_swap.sh\"\n"))
}
