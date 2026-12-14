import Foundation
import Testing
@testable import MacPulse
@testable import PulseCore

// 第五轮审查：应用包里的链接按真实位置算、算名字期间来回切换语言要重算、整理后读起来一样的行用文件名区分。

private func r5Item(_ label: String, program: String?, signature: CodeSignature = .unknown,
                    scope: LaunchItemScope = .userAgent, file: String? = nil) -> LaunchItem {
    LaunchItem(label: label, plistURL: URL(fileURLWithPath: "/Users/u/Library/LaunchAgents/\(file ?? label).plist"), scope: scope,
               programPath: program, programExists: program != nil, runAtLoad: true, keepAlive: false,
               signature: signature, risks: [])
}

/// 在临时目录里做一个只有 Info.plist 和 MacOS 文件夹的应用包。
private func r5App(_ dir: URL, _ name: String, id: String) throws -> URL {
    let app = dir.appendingPathComponent("\(name).app")
    try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    try (["CFBundleIdentifier": id, "CFBundleName": name] as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"))
    return app
}

private func r5TempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-r5-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// MARK: - G3-1 应用包里的链接

@Test func symlinkInsideAnAppThatPointsOutsideDoesNotBorrowTheApp() throws {
    let fm = FileManager.default
    let dir = try r5TempDir()
    defer { try? fm.removeItem(at: dir) }
    let foo = try r5App(dir, "Foo", id: "com.v.foo")
    // Foo.app/Contents/MacOS/helper 其实是指向 /bin/bash 的链接
    let viaBash = foo.appendingPathComponent("Contents/MacOS/helper")
    try fm.createSymbolicLink(atPath: viaBash.path, withDestinationPath: "/bin/bash")
    // 另一个指向包外的普通文件
    let outside = dir.appendingPathComponent("outside/evil")
    try fm.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\n".utf8).write(to: outside)
    let viaOutside = foo.appendingPathComponent("Contents/MacOS/agent")
    try fm.createSymbolicLink(atPath: viaOutside.path, withDestinationPath: outside.path)

    let apps: (String) -> URL? = { $0 == "com.v.foo" ? foo : nil }
    let sigs: (URL) -> CodeIdentity = { url in
        url.path == "/bin/bash" ? CodeIdentity(signature: .apple, identifier: "com.apple.bash")
            : CodeIdentity(signature: .developerID(team: "TEAMFOO000"), identifier: "com.v.foo")
    }
    for (label, program, signature) in [("com.v.foo.helper", viaBash, CodeSignature.apple),
                                        ("com.v.foo.agent", viaOutside, CodeSignature.unsigned)] {
        let item = r5Item(label, program: program.path, signature: signature)
        let owner = LaunchItemOwnerResolver.resolve(item, appForBundleID: apps, codeIdentity: sigs)
        #expect(owner.appURL == nil, "\(label)")
        #expect(!owner.verified && owner.kind != .app, "\(label)")
        #expect(owner.name != "Foo", "\(label)")
        #expect(LaunchItemOwnerResolver.showsProgramPath(item, owner: owner), "\(label)")
        // 规则 (a)「程序就在这个应用包里」也不能被链接骗过
        #expect(!LaunchItemOwnerResolver.belongs(item, to: foo, appID: "com.v.foo", codeIdentity: { _ in .none }), "\(label)")
    }
}

@Test func symlinksThatStayInsideTheAppStillCount() throws {
    let fm = FileManager.default
    let dir = try r5TempDir()
    defer { try? fm.removeItem(at: dir) }
    let foo = try r5App(dir, "Foo", id: "com.v.foo")
    // 框架里常见的 Versions/Current → A
    let versions = foo.appendingPathComponent("Contents/Frameworks/X.framework/Versions")
    try fm.createDirectory(at: versions.appendingPathComponent("A/Helpers"), withIntermediateDirectories: true)
    try Data().write(to: versions.appendingPathComponent("A/Helpers/xhelper"))
    try fm.createSymbolicLink(atPath: versions.appendingPathComponent("Current").path, withDestinationPath: "A")
    let viaCurrent = versions.appendingPathComponent("Current/Helpers/xhelper")
    let item = r5Item("com.v.foo.xhelper", program: viaCurrent.path)

    let owner = LaunchItemOwnerResolver.resolve(item, appForBundleID: { _ in nil }, codeIdentity: { _ in .none })
    #expect(owner.name == "Foo" && owner.kind == .app && owner.verified)
    #expect(owner.appURL?.resolvingSymlinksInPath().path == foo.resolvingSymlinksInPath().path)
    #expect(!LaunchItemOwnerResolver.showsProgramPath(item, owner: owner))
    #expect(LaunchItemOwnerResolver.belongs(item, to: foo, appID: "com.v.foo", codeIdentity: { _ in .none }))

    // 应用本身是通过链接找到的（例如 Alias.app → Foo.app）：两边都按真实位置比，照样算在包里
    let main = foo.appendingPathComponent("Contents/MacOS/Foo")
    try Data().write(to: main)
    let alias = dir.appendingPathComponent("Alias.app")
    try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: foo.path)
    #expect(LaunchItemOwnerResolver.belongs(r5Item("com.v.foo", program: main.path), to: alias, appID: "com.v.foo",
                                            codeIdentity: { _ in .none }))
}

// MARK: - G3-2 算名字期间来回切换语言

private final class R5Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ value: Bool) { self.value = value }
    var on: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private final class R5Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count: Int
    init(_ count: Int = 0) { self.count = count }
    var value: Int { lock.withLock { count } }
    func add(_ n: Int = 1) { lock.withLock { count += n } }
}

@MainActor
@Test func languageSwitchedBackAndForthDuringAResolveIsRedoneOnce() async throws {
    let chinese = R5Flag(true)
    let stamp = R5Counter()
    let calls = R5Counter()
    let flippingPasses = R5Counter(2)
    let model = LaunchItemsModel()
    model.currentLanguageIsChinese = { chinese.on }
    model.languageStamp = { stamp.value }
    let a = r5Item("com.vendor.a", program: nil), b = r5Item("com.vendor.b", program: nil)
    let aLabel = a.label
    // 头两轮：算完 a 切到英文，算完 b 又切回中文——算出来 a 是中文、b 是英文，而最后的语言还是中文
    model.resolveOwner = { item in
        calls.add()
        let name = "\(item.label) \(chinese.on ? "中" : "en")"
        if flippingPasses.value > 0 {
            if item.label == aLabel {
                chinese.on = false
            } else {
                chinese.on = true
                flippingPasses.add(-1)
            }
            stamp.add()
        }
        return LaunchItemOwner(name: name, component: nil, appURL: nil, kind: .vendor)
    }
    await model.show([a, b])
    #expect(calls.value == 2)

    // 界面读名字时发现这批名字可能混杂，在后台重算；第一次重算期间又来回切换了一次，所以还要再算一次
    var settled = false
    for _ in 0..<1500 {
        if model.owner(of: a).name == "com.vendor.a 中", model.owner(of: b).name == "com.vendor.b 中" { settled = true; break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(settled)
    #expect(calls.value == 6)   // 读取一次 + 重算两次

    // 之后语言没再变：再怎么读名字也不会再重算
    for _ in 0..<5 { _ = model.owner(of: a); _ = model.owner(of: b) }
    try await Task.sleep(for: .milliseconds(300))
    #expect(calls.value == 6)
    #expect(model.owner(of: b).name == "com.vendor.b 中")
}

@Test func settingTheSameLanguageAgainIsNotCountedAsAChange() {
    // 只设成同一种语言，不改全局语言，不会影响并行的其他测试
    let before = PulseLanguage.changeCount
    PulseLanguage.isChinese = PulseLanguage.isChinese
    #expect(PulseLanguage.changeCount == before)
}

// MARK: - G3-3 整理后读起来一样的行

private func r5Resolve(_ items: [LaunchItem]) -> [String: LaunchItemOwner] {
    LaunchItemOwnerResolver.resolveAll(items) {
        LaunchItemOwnerResolver.resolve($0, appForBundleID: { _ in nil }, fileExists: { _ in false }, codeIdentity: { _ in .none })
    }
}

@Test func labelsThatReadTheSameAfterTidyingUseTheFileName() {
    // FooBar 和 Foo_Bar 整理后都读作「Foo Bar」
    let x = r5Item("com.v.app.FooBar", program: nil)
    let y = r5Item("com.v.app.Foo_Bar", program: nil)
    let owners = r5Resolve([x, y])
    let ox = owners[x.id]!, oy = owners[y.id]!
    #expect(ox.name == oy.name)
    #expect(ox.component != oy.component)
    #expect(ox.component == L("app Foo Bar（com.v.app.FooBar）", "app Foo Bar (com.v.app.FooBar)"))
    #expect(oy.component == L("app Foo Bar（com.v.app.Foo_Bar）", "app Foo Bar (com.v.app.Foo_Bar)"))
}

@Test func onlyTheRowsThatClashSwitchToTheFileName() {
    let same: (LaunchItem) -> LaunchItemOwner = { _ in LaunchItemOwner(name: "V", component: nil, appURL: nil, kind: .vendor) }
    let x = r5Item("com.v.app.FooBar", program: nil)
    let y = r5Item("com.v.app.Foo_Bar", program: nil)
    let z = r5Item("com.v.app.Baz", program: nil)
    let o = LaunchItemOwnerResolver.resolveAll([x, y, z], resolve: same)
    #expect(o[x.id]!.component == "com.v.app.FooBar")
    #expect(o[y.id]!.component == "com.v.app.Foo_Bar")
    #expect(o[z.id]!.component == "Baz")   // 本来就不一样的行不动

    // 换上的文件名恰好和另一行一样（文件叫 Baz.plist）：那一行也换成文件名，最后没有两行一样
    let x2 = r5Item("com.v.app.FooBar", program: nil, file: "Baz")
    let y2 = r5Item("com.v.app.Foo_Bar", program: nil, file: "y-file")
    let z2 = r5Item("com.v.app.Baz", program: nil)
    let o2 = LaunchItemOwnerResolver.resolveAll([x2, y2, z2], resolve: same)
    let texts = [x2, y2, z2].map { o2[$0.id]!.fullName }
    #expect(Set(texts).count == 3)
    #expect(o2[z2.id]!.component == "com.v.app.Baz")
}
