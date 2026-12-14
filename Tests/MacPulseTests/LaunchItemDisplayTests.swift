import AppKit
import Foundation
import Observation
import Testing
@testable import MacPulse
@testable import PulseCore

// 「启动项」页显示的审查问题：只凭 Label 不认应用、有风险的排前面、读起来一样的行要能分开、切换语言后名字跟着变。

private func launchItem(_ label: String, program: String?, signature: CodeSignature = .unknown,
                        risks: [LaunchItemRisk] = [], scope: LaunchItemScope = .userAgent,
                        file: String? = nil) -> LaunchItem {
    LaunchItem(label: label, plistURL: URL(fileURLWithPath: "/Users/u/Library/LaunchAgents/\(file ?? label).plist"), scope: scope,
               programPath: program, programExists: program != nil, runAtLoad: true, keepAlive: false,
               signature: signature, risks: risks)
}

private let safari = URL(fileURLWithPath: "/Applications/Safari.app")
private let editor = URL(fileURLWithPath: "/Applications/Editor.app")
private let apps: (String) -> URL? = { id in
    switch id {
    case "com.apple.Safari": return safari
    case "com.vendor.editor": return editor
    default: return nil
    }
}
private let signatures: (URL) -> CodeIdentity = { url in
    switch url.path {
    case safari.path: return CodeIdentity(signature: .apple, identifier: "com.apple.Safari")
    case editor.path: return CodeIdentity(signature: .developerID(team: "TEAM111111"), identifier: "com.vendor.editor")
    case "/bin/bash": return CodeIdentity(signature: .apple, identifier: "com.apple.bash")
    case "/Library/Apple/SafariHelper": return CodeIdentity(signature: .apple, identifier: "com.apple.Safari.Helper")
    default: return .none
    }
}

private func resolve(_ item: LaunchItem) -> LaunchItemOwner {
    LaunchItemOwnerResolver.resolve(item, appForBundleID: apps, fileExists: { _ in false }, codeIdentity: signatures)
}

@Test func forgedLabelDoesNotBorrowAnotherAppsIconOrName() {
    // 审查给的例子：Label 写成 Safari 的，程序在 /tmp、没有签名
    let forged = launchItem("com.apple.Safari.helper", program: "/tmp/evil", signature: .unsigned,
                            risks: [.unsigned, .suspiciousLocation("/tmp")])
    let owner = resolve(forged)
    #expect(owner.appURL == nil)
    #expect(owner.kind != .app && !owner.verified)
    #expect(owner.name != "Safari")
    #expect(LaunchItemOwnerResolver.showsProgramPath(forged, owner: owner))

    // 别的开发者签名的程序冒充 Editor：团队对不上，也不认
    let otherTeam = launchItem("com.vendor.editor.helper", program: "/Library/Other/helper", signature: .developerID(team: "TEAM999999"))
    #expect(resolve(otherTeam).appURL == nil)
    // 临时签名同理
    #expect(resolve(launchItem("com.vendor.editor.helper", program: "/Library/Other/helper", signature: .adHoc)).appURL == nil)

    // Apple 自带的通用程序（/bin/bash）不能冒充 Apple 的应用
    let viaBash = launchItem("com.apple.Safari.helper", program: "/bin/bash", signature: .apple)
    #expect(resolve(viaBash).appURL == nil)
}

@Test func provenOwnersKeepTheAppIcon() {
    // (b) 和应用同一个开发者签名
    let sameTeam = resolve(launchItem("com.vendor.editor.UpdateAgent", program: "/Library/Vendor/updater",
                                      signature: .developerID(team: "TEAM111111")))
    #expect(sameTeam.appURL == editor && sameTeam.kind == .app && sameTeam.verified)
    #expect(sameTeam.name == "Editor" && sameTeam.component == "Update Agent")

    // (a) 程序就在这个应用包里（即使第 1 步因为文件不在没认出来）
    let inside = resolve(launchItem("com.vendor.editor.helper", program: "/Applications/Editor.app/Contents/Library/helper",
                                    signature: .unknown))
    #expect(inside.appURL == editor && inside.verified)

    // (c) 都是 Apple 签名，程序的签名标识符也是 Safari 的
    let apple = resolve(launchItem("com.apple.Safari.Helper", program: "/Library/Apple/SafariHelper", signature: .apple))
    #expect(apple.appURL == safari && apple.verified)

    // 核实过、没风险的行不用写程序路径；有风险的照样写
    let clean = launchItem("com.vendor.editor.UpdateAgent", program: "/Library/Vendor/updater", signature: .developerID(team: "TEAM111111"))
    #expect(!LaunchItemOwnerResolver.showsProgramPath(clean, owner: resolve(clean)))
    var risky = clean
    risky.risks = [.missingExecutable]
    #expect(LaunchItemOwnerResolver.showsProgramPath(risky, owner: resolve(risky)))
}

@Test func realSignaturesAreRead() {
    // 只读签名，不运行任何东西
    let ls = LaunchItemOwnerResolver.codeIdentity(at: URL(fileURLWithPath: "/bin/ls"))
    #expect(ls.signature == .apple)
    #expect(ls.identifier?.hasPrefix("com.apple.") == true)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-sig-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let script = dir.appendingPathComponent("tool")
    try? "#!/bin/sh\necho hi\n".write(to: script, atomically: true, encoding: .utf8)
    #expect(LaunchItemOwnerResolver.codeIdentity(at: script) == .none)
}

@Test func riskyItemsStayFirstThenOwnerNameThenLabel() {
    let a = launchItem("com.zeta.sync", program: "/Library/Z/sync")
    let b = launchItem("com.alpha.agent", program: "/Library/A/agent")
    let c = launchItem("com.alpha.agent2", program: "/Library/A/agent2")
    let r = launchItem("com.zulu.helper", program: nil, risks: [.missingExecutable])
    let owners: [String: LaunchItemOwner] = [
        a.id: LaunchItemOwner(name: "Zeta", component: nil, appURL: nil, kind: .vendor),
        b.id: LaunchItemOwner(name: "Alpha", component: nil, appURL: nil, kind: .vendor),
        c.id: LaunchItemOwner(name: "Alpha", component: nil, appURL: nil, kind: .vendor),
        r.id: LaunchItemOwner(name: "Zulu", component: nil, appURL: nil, kind: .vendor),
    ]
    let sorted = LaunchItemsModel.sorted([a, c, r, b], owners: owners)
    #expect(sorted.map(\.label) == ["com.zulu.helper", "com.alpha.agent", "com.alpha.agent2", "com.zeta.sync"])
}

@Test func rowsThatWouldReadTheSameGetTheLabelTail() {
    let none: (String) -> URL? = { _ in nil }
    // 两个启动项跑的是同一个辅助程序：都会显示成「Grammarly Desktop · Grammarly Desktop Helper」，用 Label 里不一样的那段区分
    let helper = "/Applications/Grammarly Desktop.app/Contents/Library/LaunchAgents/Grammarly Desktop Helper.app/Contents/MacOS/Grammarly Desktop Helper"
    let x = launchItem("com.grammarly.ProjectLlama.Shepherd", program: helper)
    let y = launchItem("com.grammarly.ProjectLlama.UpdateService", program: helper)
    // 另一个分组里只有一个，不用改
    let z = launchItem("com.grammarly.ProjectLlama.Shepherd", program: helper, scope: .globalAgent, file: "global-shepherd")
    let owners = LaunchItemOwnerResolver.resolveAll([x, y, z]) {
        LaunchItemOwnerResolver.resolve($0, appForBundleID: none, fileExists: { _ in true }, codeIdentity: { _ in .none })
    }
    let ox = owners[x.id]!, oy = owners[y.id]!, oz = owners[z.id]!
    #expect(ox.name == "Grammarly Desktop" && oy.name == "Grammarly Desktop")
    #expect(ox.component == L("Grammarly Desktop Helper（Shepherd）", "Grammarly Desktop Helper (Shepherd)"))
    #expect(oy.component == L("Grammarly Desktop Helper（Update Service）", "Grammarly Desktop Helper (Update Service)"))
    #expect(oz.component == "Grammarly Desktop Helper")

    // 同名的命令行脚本：只拿不一样的那段（local / me），不重复共有的结尾
    let w1 = launchItem("local.ccusage-web", program: "/opt/homebrew/bin/node")
    let w2 = launchItem("com.me.ccusage-web", program: "/opt/homebrew/bin/node")
    let ws = LaunchItemOwnerResolver.resolveAll([w1, w2]) {
        LaunchItemOwnerResolver.resolve($0, appForBundleID: none, fileExists: { _ in false }, codeIdentity: { _ in .none })
    }
    #expect(ws[w1.id]!.component == L("通过 node 运行（local）", "Runs via node (local)"))
    #expect(ws[w2.id]!.component == L("通过 node 运行（me）", "Runs via node (me)"))

    // Label 一模一样的两个文件：用文件名区分
    let p = launchItem("com.example.same", program: nil, file: "com.example.same")
    let q = launchItem("com.example.same", program: nil, file: "com.example.same copy")
    let pq = LaunchItemOwnerResolver.resolveAll([p, q]) {
        LaunchItemOwnerResolver.resolve($0, appForBundleID: none, fileExists: { _ in false }, codeIdentity: { _ in .none })
    }
    #expect(pq[p.id]!.component != pq[q.id]!.component)
    #expect(pq[q.id]!.component?.contains("com.example.same copy") == true)
    // 读屏用的完整名字里也带上小字
    #expect(pq[q.id]!.fullName.contains(pq[q.id]!.component!))
}

private final class Flag: @unchecked Sendable {
    var on: Bool
    init(_ on: Bool) { self.on = on }
}

@MainActor
@Test func ownerNamesFollowTheInterfaceLanguage() async throws {
    let chinese = Flag(true)
    let model = LaunchItemsModel()
    model.currentLanguageIsChinese = { chinese.on }
    model.resolveOwner = { _ in
        LaunchItemOwner(name: chinese.on ? "谷歌软件更新" : "Google Software Update", component: nil, appURL: nil, kind: .vendor)
    }
    let item = launchItem("com.google.keystone.agent", program: nil)
    await model.show([item])
    #expect(model.owner(of: item).name == "谷歌软件更新")

    // 切到英文：重算一遍
    chinese.on = false
    await model.relabelIfLanguageChanged()
    #expect(model.owner(of: item).name == "Google Software Update")

    // 切回中文：界面读名字时自己发现语言变了，在后台重算
    chinese.on = true
    _ = model.owner(of: item)
    for _ in 0..<500 {
        if model.owner(of: item).name == "谷歌软件更新" { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(model.owner(of: item).name == "谷歌软件更新")
}

@Test func adHocProgramWithABorrowedTeamIsNotTrusted() throws {
    // 临时签名里填了 Google 的 Team ID：读出来是临时签名，不是 Google 签名
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-forge-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let tool = dir.appendingPathComponent("helper")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: tool)
    let sign = Process()
    sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    sign.arguments = ["--force", "--sign", "-", "--team-identifier", "EQHXZ8M8AV", tool.path]
    sign.standardOutput = FileHandle.nullDevice
    sign.standardError = FileHandle.nullDevice
    try sign.run()
    sign.waitUntilExit()
    try #require(sign.terminationStatus == 0)
    #expect(LaunchItemOwnerResolver.codeIdentity(at: tool).signature == .adHoc)
}

/// 一个可以从别的线程打开的闸门，用来把两次后台计算排成固定的先后顺序。
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var entered = false
    var hasEntered: Bool { lock.withLock { entered } }
    func enterAndWait() {
        lock.withLock { entered = true }
        semaphore.wait()
    }
    func open() { semaphore.signal() }
}

@MainActor
@Test func languageRelabelStartedDuringAReloadDoesNotOverwriteTheNewList() async throws {
    let chinese = Flag(true)
    let model = LaunchItemsModel()
    model.currentLanguageIsChinese = { chinese.on }
    let old = launchItem("com.vendor.old", program: nil)
    let new = launchItem("com.vendor.new", program: nil)
    model.resolveOwner = { LaunchItemOwner(name: "\($0.label) zh", component: nil, appURL: nil, kind: .vendor) }
    await model.show([old])

    // 切到英文；接下来重新读取（新列表）和按语言重算（旧列表）同时进行，重新读取先算完
    chinese.on = false
    let newGate = Gate(), oldGate = Gate()
    model.resolveOwner = { item in
        (item.label == new.label ? newGate : oldGate).enterAndWait()
        return LaunchItemOwner(name: "\(item.label) en", component: nil, appURL: nil, kind: .vendor)
    }
    let reload = Task { await model.show([new]) }
    for _ in 0..<500 where !newGate.hasEntered { try await Task.sleep(for: .milliseconds(10)) }
    let relabel = Task { await model.relabelIfLanguageChanged() }
    for _ in 0..<500 where !oldGate.hasEntered { try await Task.sleep(for: .milliseconds(10)) }
    try #require(newGate.hasEntered && oldGate.hasEntered)
    newGate.open()
    await reload.value
    oldGate.open()
    await relabel.value

    #expect(model.items.map(\.label) == [new.label])
    #expect(model.owner(of: new).name == "com.vendor.new en")
}

@MainActor
@Test func iconCacheDoesNotTriggerRedraws() {
    let model = LaunchItemsModel()
    let changed = Flag(false)
    withObservationTracking {
        _ = model.icon(for: URL(fileURLWithPath: "/Applications"))
    } onChange: {
        changed.on = true
    }
    _ = model.icon(for: URL(fileURLWithPath: "/System"))
    #expect(!changed.on)
}
