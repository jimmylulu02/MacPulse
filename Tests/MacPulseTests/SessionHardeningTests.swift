import AppKit
import Foundation
import Testing
@testable import MacPulse

/// 两个进程之间的连接加固：会话密钥、退出确认、故意退出的标记、冒充 agent、单实例、缓存目录权限。

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func source(_ path: String) throws -> String {
    try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
}

/// 从某个声明开始的一段源码。
private func body(of signature: String, in text: String, length: Int = 1500) throws -> Substring {
    let start = try #require(text.range(of: signature), "\(signature)")
    return text[start.upperBound...].prefix(length)
}

private func tempDir(_ tag: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-\(tag)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private let agentPath = "/Applications/MacPulse.app/Contents/MacOS/MacPulse"

private func signed(_ name: String, pid: Int, seq: UInt64, body: String = "{}", key: Data) -> [AnyHashable: Any] {
    ["pid": pid, "seq": seq, "body": body, "mac": MessageAuth.mac(key: key, name: name, pid: pid, seq: seq, body: body)]
}

private func verify(_ name: String, _ info: [AnyHashable: Any], key: Data, pid: pid_t = 500, lastSeq: UInt64 = 0) -> Bool {
    MessageAuth.verify(name: name, info: info, key: key, expectedPID: pid, expectedPath: agentPath, lastSeq: lastSeq,
                       pathOf: { _ in agentPath }) != nil
}

// MARK: 1. 跨会话重放

/// 上一次界面会话录下的消息（同一个 agent、同一个进程号、序号也比新会话的 0 大）在新会话里对不上：每次会话一把新的消息密钥。
@Test func messagesFromAPreviousSessionAreRejected() {
    let first = AgentLink.randomKey(), second = AgentLink.randomKey()
    #expect(first != second && first.count == 32)
    // agent → 界面：第一次会话里的 toggle，序号 7
    let recorded = signed("toggle", pid: 500, seq: 7, key: first)
    #expect(verify("toggle", recorded, key: first))
    // 新的界面进程从序号 0 开始收：用第二次会话的密钥核对，录下的那条不认
    #expect(!verify("toggle", recorded, key: second, lastSeq: 0))
    #expect(verify("toggle", signed("toggle", pid: 500, seq: 1, key: second), key: second))

    // 界面 → agent，agent 被拉回来（--adopt-ui）以后：同一个界面进程号，新的 agent 序号从 0 开始，换了密钥也对不上
    let beforeAdopt = signed("quitAll", pid: 900, seq: 3, key: first)
    #expect(!verify("quitAll", beforeAdopt, key: second, pid: 900))
}

/// 两把密钥分开：存储密钥（签存下的状态）整个 agent 生命周期不变，消息密钥每次会话都换。
@Test func agentUsesAFreshSessionKeyPerLaunchAndAdoption() throws {
    let agent = try source("Agent/MacPulseAgent.m")
    let launch = try body(of: "- (void)launchUI:(NSArray<NSString *> *)args {", in: agent)
    #expect(launch.contains("arc4random_buf(_skey, KEY_BYTES);"))
    #expect(launch.contains("_recvSeq = 0;"))
    // 管道里交出两把：「MPS3」+ 存储密钥 + 消息密钥（+ 交接的戳、历史读数）
    let handoff = try body(of: "- (NSData *)handoff {", in: agent, length: 400)
    #expect(handoff.contains(#"dataWithBytes:"MPS3" length:4"#))
    #expect(handoff.contains("appendBytes:_key length:KEY_BYTES") && handoff.contains("appendBytes:_skey length:KEY_BYTES"))
    // 被拉回来时从管道读「MPA2」+ 存储密钥 + 新的消息密钥
    let adopt = try body(of: "- (void)adoptUI:(pid_t)pid {", in: agent)
    #expect(adopt.contains(#"memcmp(d.bytes, "MPA2", 4)"#))
    #expect(adopt.contains("memcpy(_skey, (const char *)d.bytes + 4 + KEY_BYTES, KEY_BYTES);"))
    // 存下的状态、历史读数、退出标记用存储密钥，通知只用消息密钥
    #expect(agent.contains("CCHmac(kCCHmacAlgSHA256, _key, KEY_BYTES, b, d.length - mac, want);"))
    #expect(!agent.contains("MacFor(_key"))

    let adoptData = AgentLink.adoptHandoff(key: Data(repeating: 1, count: 32), sessionKey: Data(repeating: 2, count: 32))
    #expect(adoptData.count == 4 + 64 && adoptData.prefix(4) == Data("MPA2".utf8))
    #expect(adoptData.suffix(32) == Data(repeating: 2, count: 32))
    // 界面这边：拉回 agent 时换新的消息密钥，序号重新开始
    let link = try source("Sources/MacPulse/Support/AgentLink.swift")
    let exited = try body(of: "private func agentExited(_ pid: pid_t) {", in: link, length: 3000)
    #expect(exited.contains("let newSessionKey = AgentLink.randomKey()"))
    #expect(exited.contains("sessionKey = newSessionKey") && exited.contains("recvSeq = 0"))
    #expect(link.contains("key: bridge.sessionKey, expectedPID: bridge.agentPID"))
}

// MARK: 2. 退出、重新打开的消息不丢

/// 界面退出前等 agent 回 ack（最多 0.5 秒）；agent 那边，界面刚退出的 3 秒内，它退出前发的 quitAll / relaunch 仍然认。
@Test func quitAllAndRelaunchAreAcknowledgedOrHonouredLate() throws {
    let link = try source("Sources/MacPulse/Support/AgentLink.swift")
    let wait = try body(of: "func postAndWaitForAck(_ name: String, _ info: [String: Any] = [:], timeout: TimeInterval = 0.5) -> Bool {", in: link, length: 500)
    #expect(wait.contains("kill(pid, 0) == 0"))
    #expect(wait.contains("ackedSeq >= seq"))
    #expect(link.contains(#"observe("ack")"#))

    let agent = try source("Agent/MacPulseAgent.m")
    let quit = try body(of: "- (void)uiQuitAll:(NSNotification *)n {", in: agent, length: 300)
    #expect(quit.contains("_quitAfterUI = YES; [self ack];"))
    #expect(quit.contains("[self verifiedLate:n]") && quit.contains("[NSApp terminate:nil]"))
    let relaunch = try body(of: "- (void)uiRelaunch:(NSNotification *)n {", in: agent, length: 700)
    #expect(relaunch.contains("_relaunchAfterUI = YES;") && relaunch.contains("[self ack];"))
    #expect(relaunch.contains("[self verifiedLate:n]") && relaunch.contains(#"[self launchUI:@[@"--main"]]"#))
    // 界面退出时记下这个会话（进程号、消息密钥、序号）宽限 3 秒
    let exited = try body(of: "- (void)uiExited:(pid_t)pid crashed:(BOOL)crashed {", in: agent, length: 2400)
    #expect(exited.contains("_lastPid = _uiPid;") && exited.contains("memcpy(_lastSkey, _skey, KEY_BYTES);"))
    #expect(exited.contains("_lastUntil = NowMs() + 3000;"))
    let late = try body(of: "- (NSDictionary *)verifiedLate:(NSNotification *)n {", in: agent, length: 300)
    #expect(late.contains("if (_uiPid || !_lastPid || NowMs() > _lastUntil) return nil;"))
    #expect(late.contains("key:_lastSkey"))
    // 进程已经退出（读不到程序文件）时只看签名；还开着却是别的程序文件，不认
    let check = try body(of: "- (NSDictionary *)check:(NSNotification *)n", in: agent, length: 1200)
    #expect(check.contains("if (path && ![path isEqualToString:_uiPath]) return nil;"))
    #expect(check.contains("info.pbi_status != SZOMB && !(info.pbi_flags & PROC_FLAG_INEXIT)"))
}

/// 等 ack 时转 run loop：条件满足马上返回，否则到点就放弃（不会卡住退出）。
@MainActor
@Test func waitingForTheAckIsBounded() {
    var start = Date()
    #expect(AgentBridge.spin(timeout: 0.5) { true })
    #expect(Date().timeIntervalSince(start) < 0.1)
    start = Date()
    #expect(!AgentBridge.spin(timeout: 0.3) { false })
    let waited = Date().timeIntervalSince(start)
    #expect(waited >= 0.29 && waited < 1.0)
    // run loop 里送来的东西（分布式通知也是从 run loop 送来的）把条件改了：等到为止
    var flag = false
    RunLoop.current.add(Timer(timeInterval: 0.1, repeats: false) { _ in flag = true }, forMode: .default)
    start = Date()
    #expect(AgentBridge.spin(timeout: 2) { flag })
    #expect(Date().timeIntervalSince(start) < 1.0)
}

// MARK: 3. 用户让 agent 退出时，看门狗不把它拉回来

@Test func quitMarkerIsSignedAndBoundToThePid() throws {
    let key = AgentLink.randomKey()
    let marker = AgentLink.quitMarker(pid: 4321, key: key)
    #expect(marker.count == 40 && marker.prefix(4) == Data("MPQ1".utf8))
    #expect(Array(marker[4..<8]) == [0xe1, 0x10, 0, 0])     // 4321，小端
    #expect(AgentLink.isQuitMarker(marker, pid: 4321, key: key))
    #expect(!AgentLink.isQuitMarker(marker, pid: 4322, key: key))           // 别的 agent（kill -9 后的那个不算）
    #expect(!AgentLink.isQuitMarker(marker, pid: 4321, key: AgentLink.randomKey()))
    var bad = marker; bad[20] ^= 1
    #expect(!AgentLink.isQuitMarker(bad, pid: 4321, key: key))
    #expect(!AgentLink.isQuitMarker(Data(), pid: 4321, key: key))

    // 读文件：对的才算，读到后删掉；没有文件（被 kill -9、崩溃）就照样把 agent 拉回来
    let dir = try tempDir("quit")
    defer { try? FileManager.default.removeItem(at: dir) }
    #expect(!AgentLink.agentQuitOnPurpose(pid: 4321, key: key, directory: dir))
    let file = dir.appendingPathComponent(AgentLink.quitMarkerName)
    try AgentLink.quitMarker(pid: 999, key: key).write(to: file)
    #expect(!AgentLink.agentQuitOnPurpose(pid: 4321, key: key, directory: dir))
    #expect(FileManager.default.fileExists(atPath: file.path))
    try marker.write(to: file)
    #expect(AgentLink.agentQuitOnPurpose(pid: 4321, key: key, directory: dir))
    #expect(!FileManager.default.fileExists(atPath: file.path))
    // 符号链接不跟
    let target = dir.appendingPathComponent("elsewhere")
    try marker.write(to: target)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
    #expect(!AgentLink.agentQuitOnPurpose(pid: 4321, key: key, directory: dir))
}

/// agent 写标记的格式和界面核对的一样；⌘Q 时先写标记再通知界面；看门狗先看标记再决定拉不拉回来。
@Test func agentWritesTheQuitMarkerBeforeExitingAndTheWatchdogHonoursIt() throws {
    let agent = try source("Agent/MacPulseAgent.m")
    let write = try body(of: "- (void)writeQuitMarker {", in: agent, length: 900)
    #expect(write.contains(#"memcpy(buf, "MPQ1", 4);"#))
    #expect(write.contains("int32_t pid = getpid();") && write.contains("memcpy(buf + 4, &pid, 4);"))
    #expect(write.contains("CCHmac(kCCHmacAlgSHA256, _key, KEY_BYTES, buf, 8, buf + 8);"))
    #expect(write.contains("O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600"))
    #expect(write.contains(#"renameat(dir, tmp, dir, "agent.quit")"#))
    // 退出时清理存下的状态（removeSessionFiles，包括 4.5 秒的保险路径）不能把标记一起删掉
    let remove = try body(of: "- (void)removeSessionFiles {", in: agent, length: 400)
    #expect(!remove.contains("agent.quit"))
    let terminate = try body(of: "- (NSApplicationTerminateReply)applicationShouldTerminate:", in: agent, length: 600)
    let marker = try #require(terminate.range(of: "[self writeQuitMarker];"))
    let quit = try #require(terminate.range(of: #"[self post:@"quit" body:nil];"#))
    #expect(marker.lowerBound < quit.lowerBound)

    let link = try source("Sources/MacPulse/Support/AgentLink.swift")
    let exited = try body(of: "private func agentExited(_ pid: pid_t) {", in: link, length: 3000)
    let check = try #require(exited.range(of: "AgentLink.agentQuitOnPurpose(pid: pid, key: key)"))
    let relaunch = try #require(exited.range(of: "task.arguments = [\"--adopt-ui\""))
    #expect(check.lowerBound < relaunch.lowerBound)
    #expect(exited.contains("NSApp.terminate(nil)"))
}

// MARK: 4. 冒充 agent 拉起界面

@Test func onlyThisBundlesAgentCanStartASplitWindowProcess() {
    let agent = "/Applications/MacPulse.app/Contents/MacOS/MacPulse"
    #expect(AgentLink.parentIsAgent(claimed: 500, parent: 500, parentPath: agent, agentExecutable: agent))
    // 父进程不是 --agent-pid 给的那个（随便一个程序拉起界面、冒用真 agent 的进程号）
    #expect(!AgentLink.parentIsAgent(claimed: 500, parent: 777, parentPath: agent, agentExecutable: agent))
    // 父进程号对，但程序文件不是本应用包里的 agent（另一份 MacPulse、别的程序）
    #expect(!AgentLink.parentIsAgent(claimed: 500, parent: 500, parentPath: "/tmp/evil", agentExecutable: agent))
    #expect(!AgentLink.parentIsAgent(claimed: 500, parent: 500, parentPath: "/Other/MacPulse.app/Contents/MacOS/MacPulse",
                                     agentExecutable: agent))
    #expect(!AgentLink.parentIsAgent(claimed: 500, parent: 500, parentPath: nil, agentExecutable: agent))
    #expect(!AgentLink.parentIsAgent(claimed: 500, parent: 500, parentPath: agent, agentExecutable: nil))
    #expect(!AgentLink.parentIsAgent(claimed: 1, parent: 1, parentPath: agent, agentExecutable: agent))
    // 测试进程自己：父进程不是 agent，所以就算带了 --agent-pid 也是单进程
    #expect(!AgentLink.parentIsAgent(claimed: getppid(), parent: getppid(), parentPath: AgentLink.executablePath(of: getppid()),
                                     agentExecutable: AgentLink.agentExecutable))
    #expect(!AgentLink.isSplit && AgentLink.handoff == nil)
}

@Test func failedParentCheckFallsBackToSingleProcessWithoutReadingState() throws {
    let link = try source("Sources/MacPulse/Support/AgentLink.swift")
    let launch = try body(of: "static let launch: Launch = {", in: link, length: 600)
    #expect(launch.contains("let parent = getppid()"))
    #expect(launch.contains("parentIsAgent(claimed: claimed, parent: parent, parentPath: executablePath(of: parent), agentExecutable: agentExecutable)"))
    #expect(launch.contains("return Launch()"))
    // 管道、session.state、history.bin 都只在核对通过（isSplit）时读
    #expect(try body(of: "static func readHandoff() {", in: link, length: 80).contains("guard isSplit else { return }"))
    let model = try source("Sources/MacPulse/Models/AppModel.swift")
    #expect(model.contains("if AgentLink.isSplit, let handoff = AgentLink.handoff {"))
    // agent 被界面拉回来时同样核对：父进程就是那个界面
    let agent = try source("Agent/MacPulseAgent.m")
    #expect(try body(of: "- (void)adoptUI:(pid_t)pid {", in: agent, length: 300).contains("getppid() != pid"))
}

// MARK: 5. 第二个 agent、核对签名后才删

/// 签名不对的 session.state 不删（可能是另一个 agent 的界面存的）；签名对的读回后删掉。
@Test func sessionStateIsOnlyDeletedAfterItVerifies() throws {
    let dir = try tempDir("load")
    defer { try? FileManager.default.removeItem(at: dir) }
    let key = AgentLink.randomKey()
    let snapshot = SessionSnapshot(savedAt: Date(), selection: "junk", panelPage: "status", processSort: "cpu", smartScanFinished: nil,
                                   security: nil, junk: nil, large: nil, space: nil, apps: nil, launch: nil, maintenance: [],
                                   junkExpanded: [], maintenanceExpanded: [], speedError: nil, speedOnlyWiFi: false,
                                   aiAnswered: [:], aiRefreshedForReset: [:])
    let data = try #require(SessionStore.encode(snapshot, key: key))
    #expect(SessionStore.writeAtomically(data, name: SessionStore.fileName, prefix: ".session-", directory: dir))
    let file = dir.appendingPathComponent(SessionStore.fileName)
    // 另一个 agent（另一把密钥）的界面来读：读不出，也不删
    #expect(SessionStore.load(key: AgentLink.randomKey(), stamp: .init(pid: 0, generation: 0), directory: dir) == nil)
    #expect(FileManager.default.fileExists(atPath: file.path))
    // 本来的那个：读出来，删掉
    #expect(SessionStore.load(key: key, stamp: .init(pid: 0, generation: 0), directory: dir)?.selection == "junk")
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func agentIsSingleInstanceAndVerifiesBeforeDeleting() throws {
    let agent = try source("Agent/MacPulseAgent.m")
    // history.bin：签名核对过才删
    let take = try body(of: "- (BOOL)takeHistoryBackFrom:(pid_t)expectedPid generation:(uint64_t)expectedGen {", in: agent, length: 1400)
    let verify = try #require(take.range(of: "if (!SameBytes(want, b + d.length - mac, mac))"))
    let unlink = try #require(take.range(of: #"unlinkat(dir, "history.bin", 0);"#))
    #expect(verify.lowerBound < unlink.lowerBound)
    #expect(take.components(separatedBy: "unlink").count == 2)
    // 单实例：缓存目录里的 agent.lock，flock 拿不到就请正在跑的那个打开主窗口，自己退出（之前不碰任何文件）
    let lock = try body(of: "static BOOL AcquireSingleInstanceLock(NSString *cacheDir, int waitMs) {", in: agent, length: 800)
    #expect(lock.contains(#"openat(dir, "agent.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0600)"#))
    #expect(lock.contains("!S_ISREG(st.st_mode)"))
    #expect(lock.contains("flock(fd, LOCK_EX | LOCK_NB)"))
    let main = try body(of: "int main(int argc, const char *argv[]) {", in: agent, length: 2400)
    let acquire = try #require(main.range(of: "AcquireSingleInstanceLock(CacheDirFor(bid)"))
    let app = try #require(main.range(of: "NSApplication.sharedApplication"))
    #expect(acquire.lowerBound < app.lowerBound)
    #expect(main.contains(".split.secondInstance") && main.contains("return 0;"))
    #expect(agent.contains(#"[self observe:@"secondInstance" sel:@selector(secondInstance:)];"#))
    // 新的一次启动（拿到了锁）才清掉核对不了的旧文件；被界面拉回来时不清
    let launched = try body(of: "- (void)applicationDidFinishLaunching:(NSNotification *)n {", in: agent, length: 4000)
    let adopt = try #require(launched.range(of: "[self adoptUI:"))
    let clean = try #require(launched.range(of: "[self removeSessionFiles];"))
    #expect(adopt.lowerBound < clean.lowerBound)
    #expect(launched.contains("[self removeQuitMarker];"))
}

// MARK: 6. 缓存目录每次写之前都设回 0700，不跟随符号链接

@Test func sessionDirectoryIsForcedTo0700AndMustNotBeASymlink() throws {
    let base = try tempDir("perm")
    defer { try? FileManager.default.removeItem(at: base) }
    let dir = base.appendingPathComponent("cache")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    #expect(SessionStore.writeAtomically(Data("x".utf8), name: "history.bin", prefix: ".history-", directory: dir))
    var st = stat()
    #expect(lstat(dir.path, &st) == 0 && st.st_mode & 0o777 == 0o700)
    #expect(lstat(dir.appendingPathComponent("history.bin").path, &st) == 0 && st.st_mode & 0o777 == 0o600)
    // 之后被改宽了：下次写时改回来
    chmod(dir.path, 0o777)
    #expect(SessionStore.writeAtomically(Data("y".utf8), name: "history.bin", prefix: ".history-", directory: dir))
    #expect(lstat(dir.path, &st) == 0 && st.st_mode & 0o777 == 0o700)
    // 目录换成指向别处的符号链接：不写，也不改那边的权限
    let elsewhere = base.appendingPathComponent("elsewhere")
    try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    let link = base.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)
    #expect(!SessionStore.writeAtomically(Data("z".utf8), name: "history.bin", prefix: ".history-", directory: link))
    #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    #expect(lstat(elsewhere.path, &st) == 0 && st.st_mode & 0o777 == 0o755)
    // 没有临时文件留下
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["history.bin"])
    // agent 也一样：打开目录不跟随符号链接，每次设回 0700
    let agent = try source("Agent/MacPulseAgent.m")
    let open = try body(of: "static int OpenCacheDir(NSString *dir) {", in: agent, length: 600)
    #expect(open.contains("O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC") && open.contains("fchmod(fd, 0700)"))
}
