import Foundation
import Testing
@testable import MacPulse
@testable import PulseCore

// 第一轮审查退回的问题，每条一个测试拦住。

private func app(_ id: String?, path: String = "/Applications/Editor.app") -> InstalledApp {
    InstalledApp(url: URL(fileURLWithPath: path), name: "Editor", bundleIdentifier: id, version: nil,
                 size: 1, lastUsed: nil, isAppStore: false)
}

private func leftover(_ path: String, byName: Bool = false) -> AppLeftover {
    AppLeftover(url: URL(fileURLWithPath: path), kind: "x", size: 1, matchedByName: byName)
}

@MainActor
@Test func leftoverOfAnotherInstalledAppIsExcluded() {
    let stable = app("com.vendor.editor")
    let others = ["com.vendor.editor.beta", "com.other.app"]
    let home = "/Users/u/Library"
    #expect(UninstallerModel.belongsToAnotherApp(leftover("\(home)/Application Support/com.vendor.editor.beta"), target: stable, otherIdentifiers: others))
    #expect(UninstallerModel.belongsToAnotherApp(leftover("\(home)/Preferences/com.vendor.editor.beta.plist"), target: stable, otherIdentifiers: others))
    #expect(UninstallerModel.belongsToAnotherApp(leftover("\(home)/Caches/com.vendor.editor.beta.ShipIt"), target: stable, otherIdentifiers: others))
    #expect(!UninstallerModel.belongsToAnotherApp(leftover("\(home)/Caches/com.vendor.editor"), target: stable, otherIdentifiers: others))
    #expect(!UninstallerModel.belongsToAnotherApp(leftover("\(home)/Caches/com.vendor.editor.helper"), target: stable, otherIdentifiers: others))
}

@MainActor
@Test func onlyExclusiveLeftoversAreSelectedByDefault() {
    let a = app("com.vendor.editor")
    let lib = "/Users/u/Library"
    #expect(UninstallerModel.isExclusive(leftover("\(lib)/Caches/com.vendor.editor"), to: a))
    #expect(UninstallerModel.isExclusive(leftover("\(lib)/Preferences/com.vendor.editor.plist"), to: a))
    #expect(UninstallerModel.isExclusive(leftover("\(lib)/Saved Application State/com.vendor.editor.savedState"), to: a))
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Group Containers/ABCDE12345.com.vendor.editor"), to: a))
    #expect(UninstallerModel.isExclusive(leftover("\(lib)/Preferences/ByHost/com.vendor.editor.5A13A542-57FC-6A0D-8303-ABCDEF012345.plist"), to: a))
    // 前缀变体、按名字匹配的都要用户自己勾
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Caches/com.vendor.editor.helper"), to: a))
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Preferences/com.vendor.editor.beta.plist"), to: a))
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Application Support/Editor", byName: true), to: a))
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Caches/com.vendor.editor"), to: app(nil)))
}

@Test func replacedFileIsNotRemoved() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-identity-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("old.dmg")
    let other = dir.appendingPathComponent("other.dmg")
    try Data("a".utf8).write(to: file)
    try Data("b".utf8).write(to: other)

    let expected = FileIdentity.snapshot([file])
    // 原样：保留
    #expect(FileIdentity.partition([file], expected: expected).keep == [file])
    // 换成另一个同名文件：拒绝
    try FileManager.default.removeItem(at: file)
    try FileManager.default.moveItem(at: other, to: file)
    let swapped = FileIdentity.partition([file], expected: expected)
    #expect(swapped.keep.isEmpty)
    #expect(swapped.changed.count == 1)
    // 扫描时没记到的路径：也拒绝
    #expect(FileIdentity.partition([file], expected: [:]).keep.isEmpty)
}

@MainActor
@Test func runningInstancesMatchBundlePathNotJustIdentifier() {
    // 同一 bundle id 的另一份拷贝不算这一份在运行
    let model = UninstallerModel()
    let copy = app("com.apple.finder", path: "/Users/u/Applications/Finder.app")
    #expect(model.runningInstances(of: copy).isEmpty)
}

// 第二轮审查退回的问题

@Test func inPlaceOverwriteIsDetected() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-overwrite-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("export.mov")
    try Data(repeating: 1, count: 1000).write(to: file)
    let expected = FileIdentity.snapshot([file])
    // 原地改写（O_TRUNC，inode 不变）：大小或修改时间变了也要拒绝
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: 0)
    try handle.write(contentsOf: Data(repeating: 2, count: 10))
    try handle.close()
    #expect(FileIdentity.of(file)?.inode == expected[file.path]?.inode)
    #expect(FileIdentity.partition([file], expected: expected).keep.isEmpty)
}

@MainActor
@Test func suffixesAreOnlyStrippedInTheirOwnDirectory() {
    let stable = app("com.vendor.editor")
    let lib = "/Users/u/Library"
    // 另一个已安装应用的 id 恰好以 .savedState 结尾：按原名也要认出来
    #expect(UninstallerModel.belongsToAnotherApp(leftover("\(lib)/Application Support/com.vendor.editor.savedState"),
                                                  target: stable, otherIdentifiers: ["com.vendor.editor.savedState"]))
    // Application Support 里的目录不去扩展名，不算精确匹配
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Application Support/com.vendor.editor.savedState"), to: stable))
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Caches/com.vendor.editor.plist"), to: stable))
    // 与 bundle id 同名的共享容器也不默认勾
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Group Containers/com.vendor.editor"), to: stable))
}

// 第三轮审查退回的问题

@Test func fileChangedDuringScanIsNotTrusted() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-scan-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("render.mov")
    try Data(repeating: 1, count: 100).write(to: file)
    let current = try #require(FileIdentity.of(file)?.modifiedDate)
    // 扫描时读到的修改时间和现在不同：扫描途中被改过，不记身份，删除会被拒绝
    let stale = FileIdentity.snapshot([(url: file, scannedModified: current.addingTimeInterval(-3600))])
    #expect(stale.isEmpty)
    #expect(FileIdentity.partition([file], expected: stale).keep.isEmpty)
    let fresh = FileIdentity.snapshot([(url: file, scannedModified: current)])
    #expect(FileIdentity.partition([file], expected: fresh).keep == [file])
    // 前后两次身份不同的不保留
    let before = FileIdentity.snapshot([file])
    try Data(repeating: 2, count: 5).write(to: file)
    #expect(FileIdentity.stable(before: before, after: FileIdentity.snapshot([file])).isEmpty)
}

@MainActor
@Test func duplicateCopyAddedAfterSelectionBlocksUninstall() {
    let model = UninstallerModel()
    let a = app("com.vendor.editor", path: "/Applications/Editor.app")
    model.apps = [a]
    model.selectedID = a.id
    let item = leftover("/Users/u/Library/Application Support/com.vendor.editor")
    model.leftovers = [item]
    model.leftoverSelection = [item.id]
    // 重新读取后多了一份同 id 的拷贝，但勾选还是旧的
    model.apps.append(app("com.vendor.editor", path: "/Applications/Editor Beta.app"))
    #expect(model.prepareUninstall() == nil)
    #expect(model.leftoverSelection.isEmpty)
    #expect(model.sharedIdentifierWarning)
}

@Test func bundleWithSwappedContentsIsRejected() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-bundle-\(UUID().uuidString)")
    let bundle = dir.appendingPathComponent("A.app")
    try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let info = bundle.appendingPathComponent("Contents/Info.plist")
    try (["CFBundleIdentifier": "com.vendor.a"] as NSDictionary).write(to: info)
    let expected = try #require(FileIdentity.of(bundle))
    #expect(UninstallerModel.bundleStillMatches(bundle, expected: expected, bundleIdentifier: "com.vendor.a"))
    // 外层目录不变，只把里面换成另一个应用
    try (["CFBundleIdentifier": "com.vendor.b"] as NSDictionary).write(to: info)
    #expect(!UninstallerModel.bundleStillMatches(bundle, expected: expected, bundleIdentifier: "com.vendor.a"))
    // 换成指向别处的符号链接
    let other = dir.appendingPathComponent("B.app")
    try FileManager.default.moveItem(at: bundle, to: other)
    try FileManager.default.createSymbolicLink(at: bundle, withDestinationURL: other)
    #expect(!UninstallerModel.bundleStillMatches(bundle, expected: expected, bundleIdentifier: "com.vendor.b"))
}

@Test func processIdentityUsesStartTimeNotPath() throws {
    // 自己启动一个子进程做实验，结束的也只是它
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["30"]
    try child.run()
    defer { if child.isRunning { child.terminate() } }
    let pid = child.processIdentifier
    let start = try #require(ProcessControl.startTime(pid: pid))
    // 路径读不到（程序文件运行中被替换）也能认出是同一个进程
    let noPath = ProcessSample(pid: pid, name: "sleep", cpuPercent: 0, memoryBytes: 0, user: NSUserName(),
                               executablePath: nil, startTime: start)
    #expect(AppModel.isSameProcess(noPath))
    // 启动时刻对不上（pid 被复用）就拒绝；后端 terminate 也拒绝
    var reused = noPath
    reused.startTime = start &+ 1
    #expect(!AppModel.isSameProcess(reused))
    #expect(!ProcessControl.terminate(pid: pid, force: false, expectedStart: start &+ 1))
    #expect(child.isRunning)
    // 自己和会话关键进程一律拒绝
    #expect(!AppModel.isSameProcess(ProcessSample(pid: getpid(), name: "x", cpuPercent: 0, memoryBytes: 0, user: nil,
                                                  executablePath: nil, startTime: ProcessControl.startTime(pid: getpid()))))
    #expect(ProcessControl.isCritical(executablePath: nil, name: "loginwindow"))
    // 路径读得到时只看路径：用户自己叫 launchd 的小工具可以结束
    #expect(!ProcessControl.isCritical(executablePath: "/Users/u/bin/launchd", name: "launchd"))
    #expect(ProcessControl.isCritical(executablePath: "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow", name: "x"))
}

// 回归检查退回的问题

@Test func reloadKeepsTheUsersOwnTicks() {
    let a = "/L/Application Support/com.vendor.editor", b = "/L/Caches/com.vendor.editor", c = "/L/Preferences/com.vendor.editor.plist"
    // 用户取消了 a；重新读取后默认又会勾 a、b，新出现的 c 也默认勾
    let carried = UninstallerModel.carriedSelection(previousIDs: [a, b], previousSelection: [b],
                                                    newIDs: [a, b, c], newDefaults: [a, b, c], sharedData: false)
    #expect(carried == [b, c])
    // 之前勾了、现在不再列出的项目不保留
    #expect(UninstallerModel.carriedSelection(previousIDs: [a, b], previousSelection: [a, b],
                                              newIDs: [b], newDefaults: [b], sharedData: false) == [b])
    // 出现同 id 的拷贝：一项都不勾
    #expect(UninstallerModel.carriedSelection(previousIDs: [a], previousSelection: [a],
                                              newIDs: [a], newDefaults: [], sharedData: true).isEmpty)
}

@MainActor
@Test func reloadCarriesTicksOnlyForTheSameAppAndTheLatestScan() {
    let a = "/L/Application Support/com.vendor.editor", b = "/L/Caches/com.vendor.editor"
    let old = app("com.vendor.editor", path: "/Applications/Editor.app")
    let identities = [a: FileIdentity(device: 1, inode: 10, type: UInt16(S_IFDIR), size: nil, modifiedSeconds: nil, modifiedNanoseconds: nil),
                      b: FileIdentity(device: 1, inode: 11, type: UInt16(S_IFDIR), size: nil, modifiedSeconds: nil, modifiedNanoseconds: nil)]
    func model(selectedApp: InstalledApp) -> UninstallerModel {
        let m = UninstallerModel()
        m.apps = [selectedApp]
        m.selectedID = selectedApp.id
        m.leftovers = [leftover(a), leftover(b)]
        m.leftoverSelection = [a, b]          // select() 刚算出的默认勾选
        m.leftoverIdentities = identities     // select() 记下的身份（和上次一样：没换过东西）
        return m
    }
    // 用户之前取消了 a
    let snapshot = UninstallerModel.CarrySnapshot(appID: old.id, previousApp: old, ids: [a, b], selection: [b], hadLeftovers: true,
                                                  identities: identities)

    // 同一个应用、结果是本次重新读取算的：保留用户的选择
    let same = model(selectedApp: old)
    same.applyCarry(snapshot, selectGeneration: same.leftoverGeneration)
    #expect(same.leftoverSelection == [b])

    // 同一路径上换了东西（身份变了）：只有「之前勾着」并且「这次默认也勾」才勾。
    // 用户取消了的 a 换过了：绝不重新勾上（否则会把用户不想删的东西移到废纸篓）；没换过的 b 照用户的选择
    let swapped = model(selectedApp: old)
    swapped.leftoverIdentities[a] = FileIdentity(device: 1, inode: 99, type: UInt16(S_IFDIR), size: nil, modifiedSeconds: nil, modifiedNanoseconds: nil)
    swapped.applyCarry(snapshot, selectGeneration: swapped.leftoverGeneration)
    #expect(swapped.leftoverSelection == [b])

    // 之前勾着的 b 换过了：这次默认也勾 → 照旧勾着（例如应用原子改写了自己的偏好设置文件）
    let bothTicked = UninstallerModel.CarrySnapshot(appID: old.id, previousApp: old, ids: [a, b], selection: [a, b], hadLeftovers: true,
                                                    identities: identities)
    let rewritten = model(selectedApp: old)
    rewritten.leftoverIdentities[b] = FileIdentity(device: 1, inode: 98, type: UInt16(S_IFDIR), size: nil, modifiedSeconds: nil, modifiedNanoseconds: nil)
    rewritten.applyCarry(bothTicked, selectGeneration: rewritten.leftoverGeneration)
    #expect(rewritten.leftoverSelection == [a, b])

    // 之前勾着的 b 换过了，但这次默认不勾（例如换成了别的应用也在用的东西）→ 不勾
    let notDefault = model(selectedApp: old)
    notDefault.leftoverSelection = [a]
    notDefault.leftoverIdentities[b] = FileIdentity(device: 1, inode: 97, type: UInt16(S_IFDIR), size: nil, modifiedSeconds: nil, modifiedNanoseconds: nil)
    notDefault.applyCarry(bothTicked, selectGeneration: notDefault.leftoverGeneration)
    #expect(notDefault.leftoverSelection == [a])

    // 期间用户又选了一次，本次结果已被更新的一次取代：不动当前勾选
    let superseded = model(selectedApp: old)
    superseded.leftoverSelection = [a]
    superseded.applyCarry(snapshot, selectGeneration: superseded.leftoverGeneration - 1)
    #expect(superseded.leftoverSelection == [a])

    // 同一路径换成了 bundle id 不同的应用：旧勾选不带过去
    let replaced = model(selectedApp: app("com.vendor.editor2", path: "/Applications/Editor.app"))
    replaced.applyCarry(snapshot, selectGeneration: replaced.leftoverGeneration)
    #expect(replaced.leftoverSelection == [a, b])
}

// 启动项显示审查（C7）：两个都读不到 bundle id 的应用不算「同一个应用」，旧勾选不带过去
@MainActor
@Test func reloadDoesNotCarryTicksBetweenAppsWithoutBundleIDs() {
    let a = "/L/Application Support/Editor", b = "/L/Caches/Editor"
    let old = app(nil, path: "/Applications/Editor.app")
    let m = UninstallerModel()
    m.apps = [app(nil, path: "/Applications/Editor.app")]
    m.selectedID = old.id
    m.leftovers = [leftover(a), leftover(b)]
    m.leftoverSelection = [a, b]          // 新结果的默认勾选
    let snapshot = UninstallerModel.CarrySnapshot(appID: old.id, previousApp: old, ids: [a, b], selection: [b], hadLeftovers: true)
    m.applyCarry(snapshot, selectGeneration: m.leftoverGeneration)
    #expect(m.leftoverSelection == [a, b])
}
