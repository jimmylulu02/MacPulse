import AppKit
import Foundation
import Testing
@testable import MacPulse
@testable import PulseCore

/// 第八轮（第七轮复核的建议）：晚到的 exiting、按退出状态判断界面崩溃、打包恢复成配对的一套、
/// 卸载残留的默认勾选和「应用已经不在跑」的例外、agent 菜单里扫描时变灰。

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func source(_ path: String) throws -> String {
    try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
}

private func body(of signature: String, in text: String, length: Int = 1500) throws -> Substring {
    let start = try #require(text.range(of: signature), "\(signature)")
    return text[start.upperBound...].prefix(length)
}

private func tempDir(_ tag: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-r8-\(tag)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@discardableResult
private func run(_ path: String, _ args: [String], cwd: URL? = nil) throws -> (status: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    if let cwd { p.currentDirectoryURL = cwd }
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

// MARK: - 1、2：界面怎么退出的（AgentCore.h 的 ClassifyUIExit、WatchExitStatus，直接用 clang 编进测试程序）

private let harnessSource = #"""
#include "AgentCore.h"
#include <dispatch/dispatch.h>
#include <stdio.h>

int main(int argc, char **argv) {
    if (strcmp(argv[1], "classify") == 0) {
        int sigs[] = { 0, -1, SIGSEGV, SIGABRT, SIGBUS, SIGTERM, SIGKILL, SIGINT, SIGHUP };
        for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++)
            for (int announced = 0; announced < 2; announced++)
                for (int marker = 0; marker < 2; marker++)
                    printf("%d %d %d %d\n", sigs[i], announced, marker, (int)ClassifyUIExit(sigs[i], announced, marker));
        return 0;
    }
    // watch <pid>：和 agent 一样用 kqueue 等它退出，用 dispatch 的 READ 源接事件，报出退出信号
    alarm(10);
    pid_t pid = atoi(argv[2]);
    int kq = WatchExitStatus(pid);
    if (kq < 0) { printf("unavailable\n"); return 0; }
    printf("ready\n");
    fflush(stdout);
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)kq, 0, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    dispatch_source_set_event_handler(src, ^{
        int sig = -2;
        if (!ReadExitSignal(kq, &sig)) return;
        printf("signal %d\n", sig);
        fflush(stdout);
        exit(0);
    });
    dispatch_resume(src);
    dispatch_main();
}
"""#

private let harness: URL? = {
    guard let dir = try? tempDir("harness") else { return nil }
    let c = dir.appendingPathComponent("harness.c")
    let exe = dir.appendingPathComponent("mp-agentcore-r8")
    guard (try? harnessSource.write(to: c, atomically: true, encoding: .utf8)) != nil,
          let r = try? run("/usr/bin/clang", ["-DAGENT_CORE_TEST", "-O0", "-Wall", "-Werror", "-I", root.appendingPathComponent("Agent").path,
                                               c.path, "-o", exe.path]),
          r.status == 0 else { return nil }
    return exe
}()

/// 拿得到退出状态时先看信号：SIGKILL 以外的信号都算崩溃（栈溢出在别的线程上时留不下标记）；SIGKILL 没有标记是被强制退出。
/// 拿不到退出状态时只看标记。正常退出却没说一声的先等晚到的 exiting：拿得到状态的等不到也照常，拿不到的等不到才当作被强制退出。
@Test func uiExitIsClassifiedBySignalFirst() throws {
    let exe = try #require(harness, "clang 编不出测试程序")
    let out = try run(exe.path, ["classify"]).output
    var table: [String: Int] = [:]
    for line in out.split(separator: "\n") {
        let f = line.split(separator: " ").map(String.init)
        table["\(f[0]) \(f[1]) \(f[2])"] = Int(f[3])
    }
    let clean = 0, crashed = 1, forceQuit = 2, waitClean = 3, waitQuit = 4
    for sig in [SIGSEGV, SIGABRT, SIGBUS] {
        for a in 0...1 { for m in 0...1 { #expect(table["\(sig) \(a) \(m)"] == crashed, "signal \(sig)") } }
    }
    // kill（SIGTERM）和强制退出一样：没有崩溃标记就整个应用一起退出（以前单进程时 kill 就是退出）
    #expect(table["15 0 0"] == forceQuit && table["15 1 0"] == forceQuit)
    #expect(table["15 0 1"] == crashed && table["15 1 1"] == crashed)
    #expect(table["9 0 0"] == forceQuit && table["9 1 0"] == forceQuit)
    #expect(table["9 0 1"] == crashed && table["9 1 1"] == crashed)
    #expect(table["2 0 0"] == forceQuit && table["1 0 0"] == forceQuit)
    #expect(table["0 1 0"] == clean && table["0 1 1"] == clean)
    #expect(table["0 0 0"] == waitClean && table["0 0 1"] == waitClean)
    #expect(table["-1 1 0"] == clean)
    #expect(table["-1 0 1"] == crashed && table["-1 1 1"] == crashed)
    #expect(table["-1 0 0"] == waitQuit)
}

/// --adopt-ui 时界面不是 agent 的子进程：kqueue 的 NOTE_EXITSTATUS 照样拿得到它被哪个信号结束（同一个用户）。
@Test func adoptedUIExitStatusComesFromKqueue() throws {
    let exe = try #require(harness, "clang 编不出测试程序")
    for (signal, expected) in [(SIGSEGV, SIGSEGV), (SIGKILL, SIGKILL), (SIGABRT, SIGABRT), (0, 0)] {
        // 被观察的进程是测试进程的子进程，不是测试程序的
        let target = Process()
        target.executableURL = URL(fileURLWithPath: "/bin/sh")
        target.arguments = ["-c", signal == 0 ? "sleep 1; exit 3" : "sleep 30"]
        try target.run()
        defer { if target.isRunning { kill(target.processIdentifier, SIGKILL) }; target.waitUntilExit() }
        let watcher = Process()
        watcher.executableURL = exe
        watcher.arguments = ["watch", "\(target.processIdentifier)"]
        let pipe = Pipe()
        watcher.standardOutput = pipe
        try watcher.run()
        let first = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        #expect(first.hasPrefix("ready"), "\(first)")
        if signal != 0 { kill(target.processIdentifier, signal) }
        let rest = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        watcher.waitUntilExit()
        #expect((first + rest).contains("signal \(expected)\n"), "\(signal): \(first + rest)")
    }
}

/// agent 用退出状态判断，并把「没说一声」的退出先挂起一会儿：晚到的 exiting / relaunch 照收（宽限窗口和 relaunch 一样），
/// 等的期间要拉起的界面等定了再拉；自己拉起的界面（NSTask）和 --adopt-ui 的界面（kqueue）都一样。
@Test func lateExitingIsHonouredInBothModes() throws {
    let agent = try source("Agent/MacPulseAgent.m")
    // 晚到的 exiting：用 verifiedLate（只认刚退出的那个会话），还在等就按「说过了」收下交接
    let exiting = try body(of: "- (void)uiExiting:(NSNotification *)n {", in: agent, length: 1400)
    #expect(exiting.contains("u = [self verifiedLate:n];"))
    #expect(exiting.contains("if (_exitPending && _pendingPid == _lastPid) {\n        [self resolvePendingExit:gen announced:YES];"))
    #expect(exiting.contains("if (gen && !_stampPid && [self takeHistoryBackFrom:_lastPid generation:gen])"))
    // 晚到的 relaunch 也一样
    let relaunch = try body(of: "- (void)uiRelaunch:(NSNotification *)n {", in: agent, length: 1200)
    #expect(relaunch.contains("_relaunchAfterUI = YES;\n        [self resolvePendingExit:gen announced:YES];"))
    // 没说一声：挂起 UI_EXIT_GRACE 秒（0.5～1 秒），用 run loop 的定时器
    let grace = try #require(agent.range(of: "#define UI_EXIT_GRACE "))
    let value = Double(agent[grace.upperBound...].prefix { $0 != " " && $0 != "\n" }) ?? 0
    #expect(value >= 0.5 && value <= 1.0)
    let exited = try body(of: "- (void)uiExited:(pid_t)pid signal:(int)sig {", in: agent, length: 3400)
    #expect(exited.contains("if (kind == UIExitWaitThenClean || kind == UIExitWaitThenQuit) {"))
    #expect(exited.contains("_pendingQuit = kind == UIExitWaitThenQuit;"))
    #expect(exited.contains("[NSRunLoop.mainRunLoop addTimer:_exitTimer forMode:mode];"))
    // 宽限窗口在挂起之前就记好了（晚到的消息靠它核对）
    let window = try #require(exited.range(of: "_lastUntil = NowMs() + 3000;"))
    let pending = try #require(exited.range(of: "_exitPending = YES;"))
    #expect(window.lowerBound < pending.lowerBound)
    // 等不到时：只有拿不到退出状态的才当作被强制退出
    let resolve = try body(of: "- (void)resolvePendingExit:(uint64_t)gen announced:(BOOL)announced {", in: agent, length: 600)
    #expect(resolve.contains("if (!announced && _pendingQuit) {"))
    #expect(resolve.contains("[self finishUIExit:_pendingPid generation:gen quickCrash:NO];"))
    // 等的期间点了图标等：先记下，定了再拉（这期间 _uiPid 是 0，晚到的消息才核对得了）
    #expect(try body(of: "- (void)launchUI:(NSArray<NSString *> *)args {", in: agent, length: 300)
        .contains("if (_exitPending) { _deferredLaunch = args; return; }"))
    #expect(try body(of: "- (void)finishUIExit:(pid_t)pid generation:(uint64_t)gen quickCrash:(BOOL)quickCrash {", in: agent, length: 1200)
        .contains("if (deferred) [self launchUI:deferred];"))
    // 两种模式都带退出信号：自己拉起的看 NSTask，--adopt-ui 的用 kqueue（拿不到时 -1，只看标记）
    #expect(agent.contains("int sig = task.terminationReason == NSTaskTerminationReasonUncaughtSignal ? task.terminationStatus : 0;"))
    let watch = try body(of: "- (void)watchAdoptedUI:(pid_t)pid {", in: agent, length: 1500)
    #expect(watch.contains("int kq = WatchExitStatus(pid);") && watch.contains("ReadExitSignal(kq, &sig)"))
    #expect(watch.contains("[weak onMain:@[@(pid), @(-1)]]"))
    #expect(try body(of: "- (void)adoptUI:(pid_t)pid {", in: agent, length: 1500).contains("[self watchAdoptedUI:pid];"))
    // 界面这边：先存好两个文件、再发 exiting，0.15 秒后退出（agent 那边不能依赖先收到消息）
    let link = try source("Sources/MacPulse/Support/AgentLink.swift")
    #expect(link.contains("DispatchQueue.main.asyncAfter(deadline: .now() + 0.15)"))
}

/// sigaltstack 只装在主线程上：别的线程栈溢出时留不下标记。这个限制写在代码旁边，判断不只靠标记。
@Test func crashMarkerLimitIsDocumented() throws {
    let core = try source("Agent/AgentCore.h")
    let install = try #require(core.range(of: "static __attribute__((unused)) void InstallCrashHandlersNamed("))
    let doc = core[..<install.lowerBound].suffix(700)
    #expect(doc.contains("sigaltstack 是按线程的") && doc.contains("ClassifyUIExit"))
}

// MARK: - 3：打包被打断后恢复成配对的一套

private struct FakeBuild {
    let dir: URL
    let binA: URL, binB: URL, dsymA: URL, dsymB: URL

    static func make() throws -> FakeBuild {
        let dir = try tempDir("swap")
        let src = dir.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        var bins: [URL] = []
        var dsyms: [URL] = []
        for (i, name) in ["A", "B"].enumerated() {
            let c = src.appendingPathComponent("\(name).c")
            try "int main(void) { return \(i + 40); }\n".write(to: c, atomically: true, encoding: .utf8)
            let bin = src.appendingPathComponent(name)
            #expect(try run("/usr/bin/clang", ["-O0", c.path, "-o", bin.path]).status == 0)
            let dsym = src.appendingPathComponent("\(name).dSYM")
            try run("/usr/bin/dsymutil", [bin.path, "-o", dsym.path])
            bins.append(bin); dsyms.append(dsym)
        }
        return FakeBuild(dir: dir, binA: bins[0], binB: bins[1], dsymA: dsyms[0], dsymB: dsyms[1])
    }

    func app(_ name: String, binary: URL) throws {
        let macos = dir.appendingPathComponent("\(name)/Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: binary, to: macos.appendingPathComponent("MacPulseUI"))
    }

    func dsym(_ name: String, from: URL) throws {
        try FileManager.default.copyItem(at: from, to: dir.appendingPathComponent(name))
    }

    func reset() throws {
        for name in ["MacPulse.app", "MacPulse.app.old", "MacPulse.app.dSYM", "MacPulse.app.dSYM.old"] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    func uuid(_ path: String) throws -> String {
        try run("/usr/bin/dwarfdump", ["--uuid", dir.appendingPathComponent(path).path]).output
            .split(separator: " ").dropFirst().first.map(String.init) ?? ""
    }

    func recover() throws -> Int32 {
        try run("/bin/bash", [root.appendingPathComponent("scripts/recover_swap.sh").path], cwd: dir).status
    }

    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) }
}

/// 换新包的每一步被打断后，恢复出来的应用包和 dSYM 都是同一次编译的（UUID 一样），.old 不留；对不上的 dSYM 删掉。
@Test func interruptedSwapRestoresAppAndDsymTogether() throws {
    let b = try FakeBuild.make()
    defer { try? FileManager.default.removeItem(at: b.dir) }
    let ui = "MacPulse.app/Contents/MacOS/MacPulseUI"
    let dwarfA = "MacPulse.app.dSYM/Contents/Resources/DWARF/A"
    let uuidA = try run("/usr/bin/dwarfdump", ["--uuid", b.binA.path]).output.split(separator: " ")[1]
    let uuidB = try run("/usr/bin/dwarfdump", ["--uuid", b.binB.path]).output.split(separator: " ")[1]
    #expect(uuidA != uuidB)

    // 旧的都挪开了，新的应用包放进来了，新 dSYM 还没放：两样都放回旧的（以前会把旧 dSYM 配上新应用包）
    try b.app("MacPulse.app.old", binary: b.binA); try b.dsym("MacPulse.app.dSYM.old", from: b.dsymA)
    try b.app("MacPulse.app", binary: b.binB)
    #expect(try b.recover() == 0)
    #expect(try b.uuid(ui) == String(uuidA) && b.uuid(dwarfA) == String(uuidA))
    #expect(!b.exists("MacPulse.app.old") && !b.exists("MacPulse.app.dSYM.old"))

    // 两样新的都放进来了、核对失败后放回旧的时被打断：整套放回旧的
    try b.reset()
    try b.app("MacPulse.app.old", binary: b.binA); try b.dsym("MacPulse.app.dSYM.old", from: b.dsymA)
    try b.app("MacPulse.app", binary: b.binB); try b.dsym("MacPulse.app.dSYM", from: b.dsymB)
    #expect(try b.recover() == 0)
    #expect(try b.uuid(ui) == String(uuidA) && b.uuid(dwarfA) == String(uuidA))

    // 只挪开了旧应用包（dSYM 还在原处）
    try b.reset()
    try b.app("MacPulse.app.old", binary: b.binA); try b.dsym("MacPulse.app.dSYM", from: b.dsymA)
    #expect(try b.recover() == 0)
    #expect(try b.uuid(ui) == String(uuidA) && b.uuid(dwarfA) == String(uuidA))

    // 原本没有 dSYM，新应用包和新 dSYM 都放进来了、还没删 .old：旧应用包放回，新 dSYM 和它对不上，删掉
    try b.reset()
    try b.app("MacPulse.app.old", binary: b.binA)
    try b.app("MacPulse.app", binary: b.binB); try b.dsym("MacPulse.app.dSYM", from: b.dsymB)
    #expect(try b.recover() == 0)
    #expect(try b.uuid(ui) == String(uuidA) && !b.exists("MacPulse.app.dSYM"))

    // 换完了，只差删 .dSYM.old：留下新的一套，旧 dSYM 删掉
    try b.reset()
    try b.app("MacPulse.app", binary: b.binB); try b.dsym("MacPulse.app.dSYM", from: b.dsymB)
    try b.dsym("MacPulse.app.dSYM.old", from: b.dsymA)
    #expect(try b.recover() == 0)
    #expect(try b.uuid(ui) == String(uuidB) && b.uuid("MacPulse.app.dSYM/Contents/Resources/DWARF/B") == String(uuidB))
    #expect(!b.exists("MacPulse.app.dSYM.old"))

    // 没被打断：配对的一套原样不动；对不上的 dSYM 删掉
    try b.reset()
    try b.app("MacPulse.app", binary: b.binA); try b.dsym("MacPulse.app.dSYM", from: b.dsymA)
    #expect(try b.recover() == 0)
    #expect(b.exists("MacPulse.app.dSYM"))
    try FileManager.default.removeItem(at: b.dir.appendingPathComponent("MacPulse.app.dSYM"))
    try b.dsym("MacPulse.app.dSYM", from: b.dsymB)
    #expect(try b.recover() == 0)
    #expect(b.exists("MacPulse.app") && !b.exists("MacPulse.app.dSYM"))

    // 新的一套完整放好、签名核对通过，只是删 .old 时被打断（.old 删了一半）：留着新的，删了一半的 .old 绝不盖回去
    try b.reset()
    try b.app("MacPulse.app", binary: b.binB)
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "MacPulseUI", "CFBundleIdentifier": "com.macpulse.swaptest",
                                                          "CFBundlePackageType": "APPL"], format: .xml, options: 0)
        .write(to: b.dir.appendingPathComponent("MacPulse.app/Contents/Info.plist"))
    #expect(try run("/usr/bin/codesign", ["--force", "--sign", "-", b.dir.appendingPathComponent("MacPulse.app").path]).status == 0)
    try b.dsym("MacPulse.app.dSYM", from: b.dsymB)
    try FileManager.default.createDirectory(at: b.dir.appendingPathComponent("MacPulse.app.old/Contents"), withIntermediateDirectories: true)
    try b.dsym("MacPulse.app.dSYM.old", from: b.dsymA)
    #expect(try b.recover() == 0)
    #expect(try b.uuid(ui) == String(uuidB) && b.exists("MacPulse.app.dSYM"))
    #expect(!b.exists("MacPulse.app.old") && !b.exists("MacPulse.app.dSYM.old"))

    // .old 是符号链接：不动，停下
    try b.reset()
    try FileManager.default.createSymbolicLink(at: b.dir.appendingPathComponent("MacPulse.app.old"), withDestinationURL: b.dir.appendingPathComponent("src"))
    #expect(try b.recover() != 0)
    #expect(b.exists("src/A.c"))

    // 打包脚本在编译前、在已核对过的 build 目录里调用它
    let script = try source("scripts/build_app.sh")
    let resolve = try #require(script.range(of: "\ncd -P build\n"))
    let call = try #require(script.range(of: "bash \"$ROOT/scripts/recover_swap.sh\"\n"))
    let compile = try #require(script.range(of: "OBJ=obj"))
    #expect(resolve.lowerBound < call.lowerBound && call.lowerBound < compile.lowerBound)
    #expect(!script.contains("mv ./MacPulse.app.dSYM.old ./MacPulse.app.dSYM"))
}

// MARK: - 5、6：卸载残留

private func app(_ id: String?, path: String = "/Applications/Editor.app") -> InstalledApp {
    InstalledApp(url: URL(fileURLWithPath: path), name: "Editor", bundleIdentifier: id, version: nil, size: 1, lastUsed: nil, isAppStore: false)
}

private func identity(_ inode: UInt64, regular: Bool = false) -> FileIdentity {
    FileIdentity(device: 1, inode: inode, type: UInt16(regular ? S_IFREG : S_IFDIR), size: regular ? 10 : nil,
                 modifiedSeconds: regular ? 1 : nil, modifiedNanoseconds: regular ? 0 : nil)
}

/// 重新读取（或界面重新打开）后，身份变了的项目按这次的默认规则重新勾：默认勾的（例如被原子改写的偏好设置）勾回来，
/// 手动勾的不带过去；没变的照用户之前的选择。
@MainActor
@Test func changedLeftoversKeepTheirTickOnlyIfTickedBeforeAndByDefault() {
    let prefs = "/L/Preferences/com.vendor.editor.plist"      // 专属：默认勾
    let caches = "/L/Caches/com.vendor.editor"                 // 专属：默认勾
    let byName = "/L/Application Support/Editor"               // 按名字匹配：默认不勾
    let old = app("com.vendor.editor")
    let before = [prefs: identity(1, regular: true), caches: identity(2), byName: identity(3)]
    let m = UninstallerModel()
    m.apps = [old]
    m.selectedID = old.id
    m.leftovers = [AppLeftover(url: URL(fileURLWithPath: prefs), kind: "x", size: 1),
                   AppLeftover(url: URL(fileURLWithPath: caches), kind: "x", size: 1),
                   AppLeftover(url: URL(fileURLWithPath: byName), kind: "x", size: 1, matchedByName: true)]
    // select() 刚按现在的身份算出的默认勾选
    m.leftoverSelection = Set(m.leftovers.filter { UninstallerModel.isExclusive($0, to: old) }.map(\.id))
    #expect(m.leftoverSelection == [prefs, caches])
    // 应用把偏好设置原子改写了（inode 变了）；按名字匹配的那个目录也换过了
    m.leftoverIdentities = [prefs: identity(91, regular: true), caches: identity(2), byName: identity(93)]
    // 之前：用户手动勾了按名字匹配的、取消了 caches；prefs 原来默认勾着
    let snapshot = UninstallerModel.CarrySnapshot(appID: old.id, previousApp: old, ids: [prefs, caches, byName],
                                                  selection: [prefs, byName], hadLeftovers: true, identities: before)
    m.applyCarry(snapshot, selectGeneration: m.leftoverGeneration)
    #expect(m.leftoverSelection == [prefs], "prefs 按默认勾；caches 照用户取消；换过的 byName 手动勾不带过去")

    // 用户之前把 prefs 取消了，它又被改写：保持不勾。用户取消的绝不重新勾上，否则卸载时会把用户不想删的文件移到废纸篓
    let m2 = UninstallerModel()
    m2.apps = [old]
    m2.selectedID = old.id
    m2.leftovers = m.leftovers
    m2.leftoverSelection = [prefs, caches]
    m2.leftoverIdentities = m.leftoverIdentities
    let unticked = UninstallerModel.CarrySnapshot(appID: old.id, previousApp: old, ids: [prefs, caches, byName],
                                                  selection: [caches], hadLeftovers: true, identities: before)
    m2.applyCarry(unticked, selectGeneration: m2.leftoverGeneration)
    #expect(m2.leftoverSelection == [caches])
}

/// 删残留的那一刻应用（按 bundle id）没在跑：被它改写过的普通文件（同一路径、同一个卷、还是普通文件）按现在的样子删，
/// 不管是 MacPulse 请它退出的，还是用户选好之后自己退出的。换过的目录、符号链接、属于另一个装着的应用的照样不删。
@MainActor
@Test func rewrittenPrefsAreRemovedWhenTheAppIsNoLongerRunning() throws {
    let dir = try tempDir("notrunning")
    defer { try? FileManager.default.removeItem(at: dir) }
    let prefs = dir.appendingPathComponent("Preferences/com.x.app.plist")
    let support = dir.appendingPathComponent("Application Support/com.x.app")
    let helper = dir.appendingPathComponent("Preferences/com.x.app.helper.plist")
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: prefs.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("a".utf8).write(to: prefs)
    try Data("h".utf8).write(to: helper)
    let scanned = FileIdentity.snapshot([prefs, support, helper])
    let target = InstalledApp(url: URL(fileURLWithPath: "/Applications/X.app"), name: "X", bundleIdentifier: "com.x.app",
                              version: nil, size: 1, lastUsed: nil, isAppStore: false)
    let installed = [InstalledIdentifier(url: URL(fileURLWithPath: "/Applications/H.app"), resolvedPath: "/Applications/H.app",
                                         identifier: "com.x.app.helper")]
    func plan(_ urls: [URL], notRunning: Bool) -> (keep: [URL], expected: [String: FileIdentity], refused: [RemovalFailure]) {
        UninstallerModel.leftoverRemovalPlan(urls, scanned: scanned, app: target, appPath: "/Applications/X.app", installed: installed,
                                             sharedWarningAcknowledged: false, appNotRunning: notRunning)
    }

    // 用户自己退出应用时它原子改写了偏好设置
    try Data("rewritten on quit".utf8).write(to: prefs, options: .atomic)
    #expect(plan([prefs], notRunning: false).keep.isEmpty, "应用还在跑：变了就不删")
    let ok = plan([prefs], notRunning: true)
    #expect(ok.keep == [prefs] && ok.expected[prefs.path] == FileIdentity.of(prefs), "记下的是现在的身份，删的时候再核对")
    // 目录换过了：不删
    try FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    #expect(plan([support], notRunning: true).keep.isEmpty)
    // 属于另一个装着的应用：不删
    #expect(plan([helper], notRunning: true).refused.map(\.url) == [helper])
    // 换成符号链接：不删
    try FileManager.default.removeItem(at: prefs)
    try FileManager.default.createSymbolicLink(at: prefs, withDestinationURL: support)
    #expect(plan([prefs], notRunning: true).keep.isEmpty)

    // 「没在跑」按 bundle id 看（任何一份拷贝在跑都不算）；读不到 bundle id 的只认 MacPulse 刚请它退出的
    let model = UninstallerModel()
    var running: Set<String> = ["com.x.app"]
    model.isBundleIDRunning = { running.contains($0) }
    #expect(!model.targetNotRunning(target, quitByUs: true))
    running = []
    #expect(model.targetNotRunning(target, quitByUs: false), "用户自己退出的也算")
    let unnamed = app(nil, path: dir.appendingPathComponent("Nameless.app").path)
    #expect(!model.targetNotRunning(unnamed, quitByUs: false))
    #expect(model.targetNotRunning(unnamed, quitByUs: true))

    // 卸载时紧挨着删残留之前现查（应用本体移走之后、核对计划之前）
    let feature = try source("Sources/MacPulse/Models/FeatureModels.swift")
    let uninstall = try body(of: "private func uninstall(_ job: PendingUninstall, appWasQuit: Bool) async {", in: feature, length: 3400)
    let moved = try #require(uninstall.range(of: "Cleaner.remove([appURL], mode: .moveToTrash, stillValid:"))
    let check = try #require(uninstall.range(of: "let notRunning = targetNotRunning(app, quitByUs: appWasQuit)"))
    let remove = try #require(uninstall.range(of: "FileIdentity.verifiedRemove(plan.keep, expected: plan.expected, mode: .moveToTrash)"))
    #expect(moved.lowerBound < check.lowerBound && check.lowerBound < remove.lowerBound)
    #expect(!feature.contains("appWasQuit: appWasQuit)"))
}

// MARK: - 7：agent 菜单里的「智能扫描」在扫描时变灰

@MainActor
@Test func agentMenuGreysOutSmartScanWhileItRuns() throws {
    let model = AppModel.shared
    let saved = model.smartScan
    defer { model.smartScan = saved }
    model.smartScan = .idle
    #expect((AgentBridge.shared.currentState()["smartScan"] as? Bool) == false)
    model.smartScan = .running
    #expect((AgentBridge.shared.currentState()["smartScan"] as? Bool) == true)
    model.smartScan = .finished(Date())
    #expect((AgentBridge.shared.currentState()["smartScan"] as? Bool) == false)

    let agent = try source("Agent/MacPulseAgent.m")
    #expect(try body(of: "- (void)uiStateMessage:(NSNotification *)n {", in: agent, length: 900)
        .contains(#"_smartScanRunning = [u[@"smartScan"] boolValue];"#))
    let validate = try body(of: "- (BOOL)validateMenuItem:(NSMenuItem *)item {", in: agent, length: 300)
    #expect(validate.contains(#"[item.representedObject isEqual:@"smartScan"]"#) && validate.contains("return ![self smartScanBusy];"))
    #expect(agent.contains("- (BOOL)smartScanBusy { return _uiPid && _smartScanRunning; }"))
    // 界面退出了就不再灰（没人在扫描了）
    #expect(try body(of: "- (void)uiExited:(pid_t)pid signal:(int)sig {", in: agent, length: 3400).contains("_smartScanRunning = NO;"))
    // 和界面自己的菜单一样
    #expect(try source("Sources/MacPulse/MacPulseApp.swift").contains(".disabled(model.smartScan == .running)"))
}
