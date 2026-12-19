import AppKit
import Foundation
import PulseCore
import Testing
@testable import MacPulse

/// 拆成两个进程（菜单栏常驻 agent + 按需启动的界面）后的检查。

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func source(_ path: String) throws -> String {
    try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
}

// MARK: 启动参数

@Test func launchArgumentsFromTheAgentAreParsed() {
    let l = AgentLink.Launch.parse(["MacPulseUI", "--agent-pid", "4242", "--risky", "3", "--panel", "{{1457, 1408}, {67, 33}}",
                                    "--t0", "1797638509516.6"])
    #expect(l.isSplit)
    #expect(l.agentPID == 4242)
    #expect(l.risky == 3)
    #expect(l.panelFrame == NSRect(x: 1457, y: 1408, width: 67, height: 33))
    #expect(l.t0 == 1797638509516.6)
    #expect(!l.main && !l.activate && !l.settings)

    let main = AgentLink.Launch.parse(["MacPulseUI", "--agent-pid", "77", "--main"])
    #expect(main.main && main.panelFrame == nil)
    let settings = AgentLink.Launch.parse(["MacPulseUI", "--agent-pid", "77", "--settings"])
    #expect(settings.settings && !settings.main)
}

@Test func runningWithoutTheAgentKeepsTheOldSingleProcessApp() {
    // swift run、测试：没有 agent，照旧用 MenuBarExtra
    #expect(!AgentLink.Launch.parse(["MacPulse"]).isSplit)
    #expect(!AgentLink.isSplit)
    // 写错的参数一律当作没有
    let bad = AgentLink.Launch.parse(["MacPulseUI", "--agent-pid", "1", "--risky", "-2", "--panel", "garbage", "--agent-pid"])
    #expect(bad.agentPID == nil && bad.risky == nil && bad.panelFrame == nil)
}

// MARK: 消息核对

private let key = Data((0..<32).map { UInt8($0 * 7 & 0xff) })

private func signed(_ name: String, pid: Int, seq: UInt64, body: String, key: Data = key) -> [AnyHashable: Any] {
    ["pid": pid, "seq": seq, "body": body, "mac": MessageAuth.mac(key: key, name: name, pid: pid, seq: seq, body: body)]
}

private let agentPath = "/Applications/MacPulse.app/Contents/MacOS/MacPulse"

private func check(_ name: String, _ info: [AnyHashable: Any]?, expectedPID: pid_t? = 500, lastSeq: UInt64 = 0,
                   path: String? = agentPath) -> [String: Any]? {
    MessageAuth.verify(name: name, info: info, key: key, expectedPID: expectedPID, expectedPath: agentPath,
                       lastSeq: lastSeq, pathOf: { _ in path })?.body
}

/// 分布式通知谁都能发：只认当前 agent（进程号对、程序文件在本应用包里）、用管道交来的密钥签过名、序号往前走的消息。
@Test func messagesFromAnyoneButTheOwnAgentAreRejected() {
    let good = signed("toggle", pid: 500, seq: 3, body: #"{"frame":"{{0, 0}, {1, 1}}"}"#)
    #expect(check("toggle", good)?["frame"] as? String == "{{0, 0}, {1, 1}}")
    // 别的进程号（另一份 MacPulse、随便一个程序）
    #expect(check("toggle", signed("toggle", pid: 501, seq: 3, body: "{}")) == nil)
    // 进程号对，但那个进程的程序文件不是本应用包里的 agent（进程号被重用、冒名）
    #expect(check("toggle", good, path: "/tmp/evil/MacPulse") == nil)
    #expect(check("toggle", good, path: nil) == nil)
    // 没有签名、签名不对、用别的密钥签的、签的是别的消息名
    var unsigned = good; unsigned["mac"] = nil
    #expect(check("toggle", unsigned) == nil)
    var forged = good; forged["mac"] = String(repeating: "0", count: 64)
    #expect(check("toggle", forged) == nil)
    #expect(check("toggle", signed("toggle", pid: 500, seq: 3, body: "{}", key: Data(repeating: 1, count: 32))) == nil)
    #expect(check("showMain", good) == nil)
    // 内容被改过
    var tampered = good; tampered["body"] = #"{"frame":"{{9, 9}, {1, 1}}"}"#
    #expect(check("toggle", tampered) == nil)
    // 录下来再发一遍（序号没往前走）
    #expect(check("toggle", good, lastSeq: 3) == nil)
    #expect(check("toggle", good, lastSeq: 2) != nil)
    // 还不知道 agent 是谁、内容不是 JSON 对象
    #expect(check("toggle", good, expectedPID: nil) == nil)
    #expect(check("toggle", signed("toggle", pid: 500, seq: 4, body: "[1]")) == nil)
    #expect(check("toggle", nil) == nil)
}

/// 两边算签名的方式一样：agent 是 C 写的，核对它用的格式和界面这边一致。
@Test func agentSignsMessagesTheSameWay() throws {
    let agent = try source("Agent/MacPulseAgent.m")
    #expect(agent.contains(#"[NSString stringWithFormat:@"%@\n%lld\n%llu\n%@", name, pid, seq, body]"#))
    #expect(agent.contains("CCHmac(kCCHmacAlgSHA256, key, KEY_BYTES"))
    #expect(agent.contains("MacFor(_skey, name, getpid(), seq, text)"))
    // agent 收消息时核对：进程号、程序文件路径、签名（这次会话的消息密钥）、序号
    #expect(agent.contains("pid != expected || seq <= lastSeq"))
    #expect(agent.contains("[self check:n pid:_uiPid key:_skey lastSeq:_recvSeq]"))
    #expect(agent.contains("if (path && ![path isEqualToString:_uiPath]) return nil;"))
    #expect(agent.contains("arc4random_buf(_key, KEY_BYTES)"))
    // 每个界面发来的消息都要先核对（测试钩子除外，只在 MACPULSE_TEST_HOOKS=1 时才听）
    for handler in ["uiReady", "uiStateMessage", "uiDock", "uiPanel", "uiQuitAll", "uiRelaunch", "uiExiting"] {
        let start = try #require(agent.range(of: "- (void)\(handler):(NSNotification *)n {"), "\(handler)")
        #expect(agent[start.upperBound...].prefix(80).contains("[self verified:n]"), "\(handler)")
    }
    // 已知的签名：两边各算一遍
    let mac = MessageAuth.mac(key: Data(repeating: 0x0b, count: 32), name: "ready", pid: 1234, seq: 1, body: "{}")
    #expect(mac.count == 64)
    #expect(MessageAuth.same(mac, mac) && !MessageAuth.same(mac, String(mac.dropLast()) + "0"))
}

@Test func handoffFromTheAgentIsParsed() {
    let session = Data(repeating: 0x5a, count: 32)
    let points: [HistoryCodec.Point] = [(1000, 0.5, 0.3, 0.2, 0.6, 10, 20, 30, 40, nil), (1005, 0.1, 0.05, 0.05, 0.6, 0, 0, 0, 0, 0.25)]
    let data = AgentLink.handoffData(key: key, sessionKey: session, stamp: .init(pid: 4321, generation: 7), history: points)
    #expect(data.prefix(4) == Data("MPS3".utf8))
    let h = AgentLink.parseHandoff(data)
    #expect(h?.key == key)
    #expect(h?.sessionKey == session)
    #expect(h?.stamp == AgentLink.Stamp(pid: 4321, generation: 7))
    // 没有完成过交接：戳是 0，界面不读 session.state
    #expect(AgentLink.parseHandoff(AgentLink.handoffData(key: key, sessionKey: session, stamp: nil, history: []))?.stamp == nil)
    #expect(h?.history.count == 2)
    #expect(h?.history.first?.gpu == nil && h?.history.last?.gpu == 0.25)
    // 不是 agent 的格式：没有密钥（界面照常运行，只是不保存状态、不退出）
    #expect(AgentLink.parseHandoff(Data("hello".utf8)) == nil)
    #expect(AgentLink.parseHandoff(Data()) == nil)
    // 旧格式（只有一把密钥 / 没有戳）不认
    var old = Data("MPS1".utf8); old.append(key); old.append(HistoryCodec.encodePoints(points))
    #expect(AgentLink.parseHandoff(old) == nil)
    var old2 = Data("MPS2".utf8); old2.append(key); old2.append(session); old2.append(HistoryCodec.encodePoints(points))
    #expect(AgentLink.parseHandoff(old2) == nil)
}

// MARK: 历史读数

@MainActor
@Test func historyRingMatchesTheAgent() throws {
    #expect(HistoryCodec.limit == AppModel.historyLimit)
    let agent = try source("Agent/MacPulseAgent.m")
    #expect(agent.contains("#define HISTORY_LIMIT \(AppModel.historyLimit)"))
    #expect(agent.contains("typedef struct { double date, cpu, user, sys, mem, down, up, dread, dwrite, gpu; } HistPoint;"))
    #expect(agent.contains("#define SAMPLE_INTERVAL 5.0"))
}

@Test func historyFileRoundTripsAndRejectsTampering() {
    let points: [HistoryCodec.Point] = (0..<200).map { i in
        (Double(i), 0.1, 0.05, 0.05, 0.5, 1, 2, 3, 4, i % 2 == 0 ? nil : 0.3)
    }
    let stamp = AgentLink.Stamp(pid: 4321, generation: 3)
    let file = HistoryCodec.signedFile(points, stamp: stamp, key: key)
    let read = try? #require(HistoryCodec.readSignedFile(file, key: key))
    #expect(read?.stamp == stamp)
    let back = read?.points
    #expect(back?.count == HistoryCodec.limit)
    #expect(back?.first?.date == 50)       // 只留最近 150 个
    #expect(back?.last?.gpu == 0.3)
    var bad = file; bad[10] ^= 1
    #expect(HistoryCodec.readSignedFile(bad, key: key) == nil)
    #expect(HistoryCodec.readSignedFile(file, key: Data(repeating: 9, count: 32)) == nil)
    // 非有限数不收
    let nan = HistoryCodec.signedFile([(Double.nan, 0, 0, 0, 0, 0, 0, 0, 0, nil)], stamp: stamp, key: key)
    #expect(HistoryCodec.readSignedFile(nan, key: key) == nil)
}

// MARK: 保存、恢复界面状态

private func tempDir(_ tag: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-\(tag)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func sampleSnapshot(dir: URL) -> SessionSnapshot {
    let file = dir.appendingPathComponent("a.log")
    let id = SessionSnapshot.Identity(path: file.path, FileIdentity(device: 1, inode: 2, type: UInt16(S_IFREG), size: 3,
                                                                     modifiedSeconds: 4, modifiedNanoseconds: 5))
    let junkItem = JunkItem(url: file, category: .userLogs, name: "a.log", size: 3, isDirectory: false, modified: Date(timeIntervalSince1970: 4),
                            selectedByDefault: true)
    let large = LargeFile(url: file, size: 3, modified: nil, lastOpened: nil, kind: .archive)
    let tree = FolderNode(url: dir, name: "dir", size: 3, isDirectory: true, isPackage: false,
                          children: [FolderNode(url: file, name: "a.log", size: 3, isDirectory: false, isPackage: false, children: [])])
    let app = InstalledApp(url: URL(fileURLWithPath: "/Applications/Thing.app"), name: "Thing", bundleIdentifier: "com.x.thing",
                           version: "1", size: 10, lastUsed: nil, isAppStore: false)
    let launch = LaunchItem(label: "com.x.agent", plistURL: URL(fileURLWithPath: "/Users/u/Library/LaunchAgents/com.x.agent.plist"),
                            scope: .userAgent, programPath: "/tmp/x", programExists: false, runAtLoad: true, keepAlive: false,
                            signature: .developerID(team: "ABCDE12345"), risks: [.missingExecutable, .suspiciousLocation("/tmp")])
    return SessionSnapshot(
        savedAt: Date(timeIntervalSince1970: 1_800_000_000), selection: "junk", panelPage: "status", processSort: "memory",
        smartScanFinished: Date(timeIntervalSince1970: 1_799_000_000),
        security: .init(SecurityStatus(sipEnabled: true, gatekeeperEnabled: false, fileVaultOn: nil, firewallEnabled: true, fullDiskAccess: false)),
        junk: .init(items: [.init(junkItem)], issues: [.init(path: "/x", reason: "denied")], selected: [junkItem.id], identities: [id],
                    lastRemoval: .init(RemovalResult(removed: [file], freedBytes: 9, failures: [RemovalFailure(url: file, reason: "r")])),
                    movedToTrash: true),
        large: .init(files: [.init(large)], selection: [large.id], kind: "archive", onlyOld: true, sortBySize: false, ascending: true,
                     threshold: 100, identities: [id], lastRemoval: nil),
        space: .init(trail: [SavedURL(dir)], node: .init(tree), identities: [id], lastRemoval: nil),
        apps: .init(apps: [.init(app)], identities: [], loaded: true, search: "th", sort: "size", selectedID: nil, leftovers: [],
                    leftoverSelection: [], sharedWarning: false, lastRemoval: nil, lastRemovedAppName: "Old", quitFailedAppName: nil),
        launch: .init(items: [.init(launch)], errorMessage: nil),
        maintenance: [.init(task: MaintenanceTask.allCases[0].rawValue, succeeded: true, cancelled: false, output: "done",
                            date: Date(timeIntervalSince1970: 1_799_500_000))],
        junkExpanded: [JunkCategory.userLogs.rawValue], maintenanceExpanded: [], speedError: "offline", speedOnlyWiFi: true,
        aiAnswered: ["claude": Date(timeIntervalSince1970: 1_799_999_990)], aiRefreshedForReset: [:])
}

@Test func sessionStateRoundTripsCompressedAndSigned() throws {
    let dir = try tempDir("session")
    defer { try? FileManager.default.removeItem(at: dir) }
    let snapshot = sampleSnapshot(dir: dir)
    let data = try #require(SessionStore.encode(snapshot, key: key))
    #expect(data.prefix(4) == Data("MPU1".utf8))
    let back = try #require(SessionStore.decode(data, key: key))
    #expect(back.selection == "junk" && back.processSort == "memory")
    #expect(back.security?.status.gatekeeperEnabled == false && back.security?.status.fileVaultOn == nil)
    #expect(back.junk?.items.first?.item?.url.path == dir.appendingPathComponent("a.log").path)
    #expect(back.junk?.identities.first?.identity == snapshot.junk?.identities.first?.identity)
    #expect(back.junk?.lastRemoval?.result.failures.first?.reason == "r")
    #expect(back.space?.node?.node.children.first?.name == "a.log")
    #expect(back.space?.node?.node.url.hasDirectoryPath == dir.hasDirectoryPath)
    #expect(back.space?.node?.node.children.first?.url.hasDirectoryPath == false)
    let item = try #require(back.launch?.items.first?.item)
    #expect(item.signature == .developerID(team: "ABCDE12345"))
    #expect(item.risks == [.missingExecutable, .suspiciousLocation("/tmp")])
    #expect(back.speedError == "offline" && back.speedOnlyWiFi)
    #expect(back.aiAnswered["claude"] == Date(timeIntervalSince1970: 1_799_999_990))

    // 被改过一个字节、用别的密钥、截断、版本不对：一律不用
    var bad = data; bad[bad.count - 5] ^= 0x40
    #expect(SessionStore.decode(bad, key: key) == nil)
    #expect(SessionStore.decode(data, key: Data(repeating: 3, count: 32)) == nil)
    #expect(SessionStore.decode(data.prefix(40), key: key) == nil)
    var old = snapshot; old.version = 0
    let oldData = try #require(SessionStore.encode(old, key: key))
    #expect(SessionStore.decode(oldData, key: key) == nil)
}

/// 存不下的（超过上限）不存：界面不退出，状态留在内存里。
@Test func oversizedSessionStateIsNotSaved() throws {
    let dir = try tempDir("big")
    defer { try? FileManager.default.removeItem(at: dir) }
    var s = sampleSnapshot(dir: dir)
    // 随机内容压缩不了：压缩后超过 4 MB
    var rng = SystemRandomNumberGenerator()
    let noise = Data((0..<(5 * 1024 * 1024)).map { _ in UInt8.random(in: 0...255, using: &rng) }).base64EncodedString()
    s.maintenance = [.init(task: MaintenanceTask.allCases[0].rawValue, succeeded: true, cancelled: false, output: noise, date: Date())]
    #expect(SessionStore.encode(s, key: key) == nil)
    #expect(SessionStore.maxStoredBytes == 4 * 1024 * 1024)
}

/// 恢复的扫描结果删除前照旧逐项核对：没动过的照常处理，被换掉的、恢复时没有身份记录的一律按「扫描后已更改」拒绝。
@MainActor
@Test func restoredJunkIsRevalidatedBeforeDeleting() async throws {
    let dir = try tempDir("restore-junk")
    defer { try? FileManager.default.removeItem(at: dir) }
    let same = dir.appendingPathComponent("same.log")
    let swapped = dir.appendingPathComponent("swapped.log")
    let unknown = dir.appendingPathComponent("unknown.log")
    for f in [same, swapped, unknown] { try Data("x".utf8).write(to: f) }
    let items = [same, swapped, unknown].map {
        JunkItem(url: $0, category: .userLogs, name: $0.lastPathComponent, size: 1, isDirectory: false, modified: nil, selectedByDefault: true)
    }
    // 「扫描」时记下身份（unknown 没记到），存盘、读回
    let ids = FileIdentity.snapshot([same, swapped])
    var snapshot = sampleSnapshot(dir: dir)
    snapshot.junk = .init(items: items.map(SessionSnapshot.JunkEntry.init), issues: [], selected: items.map(\.id),
                          identities: SessionSnapshot.Identity.list(ids), lastRemoval: nil, movedToTrash: false)
    let encoded = try #require(SessionStore.encode(snapshot, key: key))
    let restored = try #require(SessionStore.decode(encoded, key: key))

    // 界面退出期间，swapped 被换成了另一个同名文件
    let other = dir.appendingPathComponent("other.log")
    try Data("y".utf8).write(to: other)
    try FileManager.default.removeItem(at: swapped)
    try FileManager.default.moveItem(at: other, to: swapped)

    let junk = JunkModel()
    junk.restore(try #require(restored.junk))
    #expect(junk.phase == .results && junk.selected.count == 3)
    // 立即删除（测试目录在临时文件夹里，清理器本身也会因为「不在允许清理的范围内」拒绝 same.log：这里只看身份核对）
    await junk.clean(junk.prepareClean(choice: .delete))
    let failures = try #require(junk.lastRemoval).failures
    let changed = L("文件在扫描后已更改，请重新扫描", "The file changed after the scan. Scan again.")
    #expect(failures.first { $0.url.path == swapped.path }?.reason == changed)
    #expect(failures.first { $0.url.path == unknown.path }?.reason == changed)
    #expect(failures.first { $0.url.path == same.path }?.reason != changed)
    #expect(FileManager.default.fileExists(atPath: swapped.path) && FileManager.default.fileExists(atPath: unknown.path))
}

@MainActor
@Test func restoredLargeFilesAndSpaceLensKeepTheirIdentities() async throws {
    let dir = try tempDir("restore-large")
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("big.mov")
    try Data(repeating: 1, count: 100).write(to: file)
    let ids = FileIdentity.snapshot([file])
    let large = LargeFilesModel()
    large.restore(.init(files: [.init(LargeFile(url: file, size: 100, modified: nil, lastOpened: nil, kind: .video))], selection: [file.path],
                        kind: nil, onlyOld: false, sortBySize: true, ascending: false, threshold: 50,
                        identities: SessionSnapshot.Identity.list(ids), lastRemoval: nil))
    #expect(large.scanned && large.files.count == 1 && large.thresholdMB == 50)
    #expect(large.sessionState()?.identities.first?.identity == ids[file.path])
    // 原地改写过：拒绝
    try Data(repeating: 2, count: 10).write(to: file)
    await large.remove(large.files, choice: .delete)
    #expect(large.lastRemoval?.removed.isEmpty == true)
    #expect(FileManager.default.fileExists(atPath: file.path))

    let space = SpaceLensModel()
    let node = FolderNode(url: dir, name: "d", size: 10, isDirectory: true, isPackage: false,
                          children: [FolderNode(url: file, name: "big.mov", size: 10, isDirectory: false, isPackage: false, children: [])])
    // 没有身份记录：删除被拒绝
    space.restore(.init(trail: [SavedURL(dir)], node: .init(node), identities: [], lastRemoval: nil))
    #expect(space.node?.children.count == 1)
    await space.remove(try #require(space.node?.children.first), choice: .delete)
    #expect(FileManager.default.fileExists(atPath: file.path))
}

/// 恢复的应用列表：卸载前照旧核对应用包（卷、inode、bundle id）；没有身份记录、被换过的都拒绝。残留清单不照搬，重新找。
@MainActor
@Test func restoredAppsAreRevalidatedBeforeUninstalling() async throws {
    let dir = try tempDir("restore-apps")
    defer { try? FileManager.default.removeItem(at: dir) }
    let bundle = dir.appendingPathComponent("Thing.app")
    try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
    try #"<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.x.thing</string></dict></plist>"#
        .write(to: bundle.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
    let app = InstalledApp(url: bundle, name: "Thing", bundleIdentifier: "com.x.thing", version: nil, size: 1, lastUsed: nil, isAppStore: false)
    let model = UninstallerModel()
    model.restore(.init(apps: [.init(app)], identities: [], loaded: true, search: "", sort: "name", selectedID: nil, leftovers: [],
                        leftoverSelection: [], sharedWarning: false, lastRemoval: nil, lastRemovedAppName: nil, quitFailedAppName: nil))
    #expect(model.apps.count == 1 && model.loaded)
    // 没有身份记录：按「已被移动或替换」拒绝，什么都不删
    await model.run(UninstallerModel.PendingUninstall(app: app, leftoverURLs: []))
    #expect(model.lastRemoval?.removed.isEmpty == true && model.lastRemoval?.failures.count == 1)
    #expect(FileManager.default.fileExists(atPath: bundle.path))
    // 有身份记录、包里的 bundle id 被换掉：也拒绝
    let ids = FileIdentity.snapshot([bundle])
    let state = SessionSnapshot.Identity.list(ids)
    #expect(UninstallerModel.bundleStillMatches(bundle, expected: SessionSnapshot.Identity.map(state)[bundle.path]!, bundleIdentifier: "com.x.thing"))
    #expect(!UninstallerModel.bundleStillMatches(bundle, expected: SessionSnapshot.Identity.map(state)[bundle.path]!, bundleIdentifier: "com.y.other"))
    // 存下来的残留清单不照搬
    let source = try source("Sources/MacPulse/Models/FeatureModels.swift")
    let start = try #require(source.range(of: "func restore(_ s: SessionSnapshot.Apps) {"))
    let body = source[start.upperBound...].prefix(1600)
    #expect(body.contains("await select(id)") && !body.contains("leftovers = s.leftovers"))
}

@MainActor
@Test func restoredAIThrottleSurvivesTheRestart() {
    let model = AIQuotaModel()
    let now = Date()
    // 有结果可显示（上次存下的额度）的来源才恢复节流
    model.setResults([.claude: .success(AIQuota(provider: .claude, windows: [], asOf: now, plan: nil))], at: now)
    model.restoreSession(answered: ["claude": now.addingTimeInterval(-20), "bogus": now], refreshedForReset: [:], now: now)
    let back = model.sessionAnswered(now: now)
    #expect(abs((back["claude"] ?? .distantPast).timeIntervalSince(now.addingTimeInterval(-20))) < 1)
    #expect(back["bogus"] == nil)
    // 将来的时间（改过系统时间）不认
    let other = AIQuotaModel()
    other.setResults([.claude: .success(AIQuota(provider: .claude, windows: [], asOf: now, plan: nil))], at: now)
    other.restoreSession(answered: ["claude": now.addingTimeInterval(3600)], refreshedForReset: [:], now: now)
    #expect(other.sessionAnswered(now: now).isEmpty)
}

/// 退出前要么存下所有界面状态，要么不退出：正在等确认的删除、卸载、结束进程不存盘，有它们时界面留着。
@MainActor
@Test func pendingConfirmationsKeepTheWindowProcessAlive() throws {
    let model = AppModel.shared
    #expect(model.pendingConfirmation == nil)
    model.ui.largeConfirmDelete = true
    #expect(model.pendingConfirmation != nil)
    model.ui.largeConfirmDelete = false
    let link = try source("Sources/MacPulse/Support/AgentLink.swift")
    #expect(link.contains("if let pending = model.pendingConfirmation"))
    // 每一个确认框的状态都算在里面
    let app = try source("Sources/MacPulse/Models/AppModel.swift")
    let start = try #require(app.range(of: "var pendingConfirmation: String? {"))
    let body = app[start.upperBound...].prefix(600)
    for flag in ["junkConfirmPermanent", "largeConfirmDelete", "spacePendingDelete", "uninstallConfirmQuit",
                 "launchPendingRemove", "processActionPending"] {
        #expect(body.contains(flag), "\(flag)")
    }
}

// MARK: 菜单栏图标和「需要注意」

/// 菜单栏图标的百分比由 agent 用 C 重新实现，格式必须和 Fmt.percent 一样（四舍五入、非有限数按 0）。
@Test func agentPercentMatchesFmtPercent() throws {
    let agent = try source("Agent/MacPulseAgent.m")
    #expect(agent.contains("isfinite(fraction) ? fmin(fmax(0, fraction), 1000000) : 0"))
    #expect(agent.contains("round(v * 100)"))
    for (value, text) in [(0.0, "0%"), (0.125, "13%"), (0.994, "99%"), (0.995, "100%"), (Double.nan, "0%"), (-1, "0%")] {
        #expect(Fmt.percent(value) == text)
        let c = value.isFinite ? min(max(0, value), 1_000_000) : 0
        #expect("\(Int((c * 100).rounded()))%" == "\(Int(Foundation.round(c * 100)))%")
    }
}

/// agent 自己算「需要注意」时和 AppModel.issues 一样：只数 warning / critical。
@Test func agentAttentionRulesMatchTheApp() throws {
    let agent = try source("Agent/MacPulseAgent.m")
    let model = try source("Sources/MacPulse/Models/AppModel.swift")
    let sampler = try source("Sources/PulseCore/Monitor/SystemSampler.swift")
    let hardware = try source("Sources/PulseCore/Monitor/MonitorHardware.swift")
    // 磁盘：启动磁盘可用 < 15%（重要用途可用容量，读不到退回可用容量、statfs）
    #expect(model.contains("if free < 0.15 {") && agent.contains("return (double)avail / (double)total < 0.15;"))
    #expect(hardware.contains(".volumeAvailableCapacityForImportantUsage") && agent.contains("NSURLVolumeAvailableCapacityForImportantUsageKey"))
    #expect(agent.contains("if (important > 0) avail = important;") && agent.contains("else if (standard > 0) avail = standard;"))
    // 内存：(internal - purgeable) + wired + compressor；压力不是正常，或交换 > 内存的四分之一
    #expect(sampler.contains("let app = (pages - min(pages, purgeable)) * pageSize"))
    #expect(sampler.contains("used: app + wired + compressed"))
    #expect(agent.contains("(pages - MIN(pages, purgeable)) * page + (uint64_t)st.wire_count * page"))
    #expect(agent.contains("(uint64_t)st.compressor_page_count * page"))
    #expect(model.contains("m.pressure != .normal || m.swapUsed > m.total / 4") && agent.contains("swapUsed > _memTotal / 4"))
    #expect(sampler.contains("case 2: pressure = .warning") && sampler.contains("case 4: pressure = .critical"))
    #expect(agent.contains("level == 2 || level == 4"))
    // 电池、过热
    #expect(model.contains("h < 0.8") && agent.contains("(double)full / (double)design < 0.8;"))
    #expect(model.contains("t == .serious || t == .critical") && agent.contains("NSProcessInfoThermalStateSerious"))
    // 安全：四项各算一个；启动项有需要检查的算一个
    for phrase in ["system integrity protection status: disabled", "assessments disabled", "filevault is off", "firewall is disabled"] {
        #expect(agent.contains(phrase), "\(phrase)")
    }
    #expect(agent.contains("return _dynamicIssues + (_securityIssues > 0 ? _securityIssues : 0) + (_risky > 0 ? 1 : 0);"))
    // 垃圾文件、完全磁盘访问是 info，不算
    #expect(model.contains(#"id: "junk", severity: .info"#) && model.contains(#"id: "fda", severity: .info"#))
    #expect(model.contains("var attentionCount: Int { issues.filter { $0.severity != .info }.count }"))
    for (id, severity) in [("disk", "free < 0.05 ? .critical : .warning"), ("memory", "m.pressure == .critical ? .critical : .warning"),
                           ("battery", ".warning"), ("thermal", ".critical"), ("sip", ".critical"), ("gatekeeper", ".warning"),
                           ("filevault", ".warning"), ("firewall", ".warning"), ("launch", ".warning")] {
        #expect(model.contains("id: \"\(id)\", severity: \(severity)"), "\(id)")
    }
    // 只有这些会让图标变成「需要注意」
    let ids = model.components(separatedBy: "HealthIssue(").dropFirst().compactMap { part -> String? in
        guard let r = part.range(of: #"id: ""#) else { return nil }
        return String(part[r.upperBound...].prefix { $0 != "\"" })
    }
    #expect(Set(ids) == ["disk", "memory", "battery", "thermal", "sip", "gatekeeper", "filevault", "firewall", "launch", "junk", "fda"])
    // 菜单栏的两个符号
    let app = try source("Sources/MacPulse/MacPulseApp.swift")
    for symbol in ["gauge.with.dots.needle.67percent", "gauge.with.dots.needle.33percent"] {
        #expect(app.contains(symbol) && agent.contains(symbol), "\(symbol)")
    }
}

/// 磁盘快满时 agent 和以前的 AppModel 一样每次采样都精确判断（第七轮起不再用估算），不会比以前晚发现。
@Test func lowDiskCheckKeepsTheOldCadenceNearTheThreshold() throws {
    let agent = try source("Agent/MacPulseAgent.m")
    #expect(agent.contains("_diskLow = [self diskIsLow];"))
    #expect(agent.contains("- (BOOL)diskIsLow {\n    return [self exactDiskIsLow];\n}"))
}

/// 界面进程退出前要等长任务做完：每个会改文件或跑外部命令的模型状态都要算在里面。
@Test func longTasksKeepTheWindowProcessAlive() throws {
    let model = try source("Sources/MacPulse/Models/AppModel.swift")
    let start = try #require(model.range(of: "var hasLongTask: Bool {"))
    let body = model[start.upperBound...].prefix(700)
    for flag in ["smartScan == .running", "securityLoading", "junk.phase == .scanning", "junk.phase == .cleaning",
                 "large.scanning", "large.removing", "space.scanning", "space.removing", "apps.loading",
                 "apps.uninstalling", "apps.loadingLeftovers", "launch.loading", "launch.isRemoving",
                 "maintenance.running.isEmpty", "speed.running", "ai.isBusy"] {
        #expect(body.contains(flag), "\(flag)")
    }
}

/// 在前台但没有窗口、或被隐藏（⌘H）时也算闲着。
@Test func hiddenOrWindowlessActiveAppCountsAsIdle() throws {
    let link = try source("Sources/MacPulse/Support/AgentLink.swift")
    #expect(link.contains("if !windows.isEmpty && !NSApp.isHidden"))
    #expect(!link.contains("if NSApp.isActive { reasons"))
    #expect(link.contains("NSApp.yieldActivation(to: agent)"))
}

@MainActor
@Test func carriedRiskyLaunchItemsCountUntilTheWindowProcessScansAgain() {
    let model = AppModel.shared
    let before = model.carriedRiskyLaunchItems
    defer { model.carriedRiskyLaunchItems = before }
    #expect(!model.launch.loaded)
    model.carriedRiskyLaunchItems = 2
    #expect(model.issues.contains { $0.id == "launch" })
    #expect(model.riskyLaunchItemsIfKnown == -1)
    model.carriedRiskyLaunchItems = 0
    #expect(!model.issues.contains { $0.id == "launch" })
}

// MARK: 退出、重新打开、看门狗

/// 用户选了退出时 agent 要一起退；闲着自己退出时不能叫 agent 退。重新打开由 agent 负责。
@Test func quitAndRelaunchAreForwardedToTheAgent() throws {
    let link = try source("Sources/MacPulse/Support/AgentLink.swift")
    let start = try #require(link.range(of: "func willTerminate()"))
    let body = link[start.upperBound...].prefix(700)
    #expect(body.contains("Relaunch.requested"))
    #expect(body.contains("saveState()"))
    #expect(body.contains("postAndWaitForAck(\"relaunch\", stamp.map { [\"gen\": $0.generation] } ?? [:])"))
    #expect(body.contains("!exitingForIdle"))
    #expect(body.contains("postAndWaitForAck(\"quitAll\")"))
    let app = try source("Sources/MacPulse/MacPulseApp.swift")
    #expect(app.contains("if !AgentLink.isSplit { Relaunch.launchHelperIfRequested() }"))
    #expect(app.contains("AgentBridge.shared.noteTerminating()"))
}

/// agent 不在了界面把它拉回来（带着同一把密钥）；界面崩溃了 agent 收拾临时文件、交回程序坞图标。
@Test func watchdogsOnBothSides() throws {
    let link = try source("Sources/MacPulse/Support/AgentLink.swift")
    #expect(link.contains("DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit"))
    #expect(link.contains(#"task.arguments = ["--adopt-ui", "\(getpid())"]"#))
    #expect(link.contains("AgentLink.adoptHandoff(key: key, sessionKey: newSessionKey)"))
    #expect(link.contains("agentRelaunches.count < 3"))
    let agent = try source("Agent/MacPulseAgent.m")
    #expect(agent.contains("[self adoptUI:(pid_t)[args[adopt + 1] intValue]];"))
    #expect(agent.contains("![path isEqualToString:_uiPath]"))
    #expect(agent.contains("t.terminationHandler"))
    #expect(agent.contains("[self removeTempFiles];"))
    // ⌘Q 时 agent 等界面退出（NSTerminateLater）：退出可能是在主队列的回调里发起的，这期间主队列排不上。
    // 界面退出的消息和保险定时器都走主线程的 run loop，不走主队列（实测曾经因此卡住不退出）
    #expect(agent.contains("performSelectorOnMainThread:@selector(uiExitedNote:)"))
    #expect(agent.contains("[NSRunLoop.mainRunLoop addTimer:fallback forMode:mode];"))
    let terminate = try #require(agent.range(of: "- (NSApplicationTerminateReply)applicationShouldTerminate:"))
    #expect(!agent[terminate.upperBound...].prefix(1200).contains("dispatch_get_main_queue"))
    #expect(!agent.contains("dispatch_async(dispatch_get_main_queue(), ^{ [weak uiExited"))
}

/// 应用包里 agent 是 CFBundleExecutable，界面是 MacPulseUI；界面程序要先签名再签整个包。
@Test func buildScriptPackagesBothExecutables() throws {
    let script = try source("scripts/build_app.sh")
    #expect(script.contains("cp \"$AGENT_BIN\" \"$STAGE/Contents/MacOS/MacPulse\""))
    #expect(script.contains("cp \"$BIN\" \"$STAGE/Contents/MacOS/MacPulseUI\""))
    let signUI = try #require(script.range(of: "--identifier \"$BUNDLE_ID\" \"$STAGE/Contents/MacOS/MacPulseUI\""))
    let signApp = try #require(script.range(of: "codesign --force --sign - --timestamp=none \"$STAGE\"\n"))
    #expect(signUI.lowerBound < signApp.lowerBound)
    #expect(script.contains("<key>CFBundleExecutable</key><string>MacPulse</string>"))
    #expect(script.contains("-Wl,-dead_strip") && script.contains("strip -x \"$AGENT_BIN\""))
}

// MARK: 面板

/// 面板照着系统 MenuBarExtra(.window) 的窗口做（实测值见 StatusPanelWindow 的注释）。
@MainActor
@Test func panelMatchesTheSystemMenuBarExtraWindow() {
    #expect(StatusPanelWindow.cornerRadius == 16)
    #expect(StatusPanelWindow.gapBelowStatusItem == 2)
    let mask = StatusPanelWindow.cornerMask
    #expect(mask.size == NSSize(width: 33, height: 33))
    #expect(mask.capInsets.top == 16 && mask.capInsets.left == 16)
    // 左边和图标对齐，顶边在图标下 2 点；靠右边放不下时往左挪
    let status = NSRect(x: 1561, y: 1408, width: 59, height: 33)
    let f = StatusPanelController.frame(for: NSSize(width: 320, height: 455), statusFrame: status,
                                        screen: NSRect(x: 0, y: 0, width: 2560, height: 1440))
    #expect(f == NSRect(x: 1561, y: 951, width: 320, height: 455))
    let edge = StatusPanelController.frame(for: NSSize(width: 320, height: 455), statusFrame: NSRect(x: 2400, y: 1408, width: 59, height: 33),
                                           screen: NSRect(x: 0, y: 0, width: 2560, height: 1440))
    #expect(edge.maxX == 2560)
    // 和 MenuBarExtraWindow 一样：styleMask 0x8080、层级 101（isFloatingPanel 会改层级，审查时发现过被改回 0）
    let window = StatusPanelController.makeWindow(size: NSSize(width: 320, height: 455))
    #expect(window.styleMask.rawValue == 0x8080 | NSWindow.StyleMask.borderless.rawValue)
    #expect(window.level.rawValue == 101)
    #expect(window.collectionBehavior == [.canJoinAllApplications])
    #expect(window.hasShadow && !window.isOpaque && !window.hidesOnDeactivate && !window.isFloatingPanel && !window.becomesKeyOnlyIfNeeded)
}

/// Esc（和 ⌘.）不管焦点在哪个控件上都关面板。
@MainActor
@Test func escapeClosesThePanel() throws {
    func key(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                         characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }
    #expect(StatusPanelWindow.isCancelKey(key(53, "\u{1b}")))
    #expect(StatusPanelWindow.isCancelKey(key(47, ".", .command)))
    #expect(!StatusPanelWindow.isCancelKey(key(53, "\u{1b}", .shift)))
    #expect(!StatusPanelWindow.isCancelKey(key(0, "a")))
    let window = StatusPanelWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: true)
    var closed = 0
    window.onCancel = { closed += 1 }
    window.sendEvent(key(53, "\u{1b}"))
    #expect(closed == 1)
    #expect(window.canBecomeKey && !window.canBecomeMain)
}
