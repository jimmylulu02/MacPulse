import Foundation
import Testing
@testable import PulseCore

/// 第六轮审查（Codex）退回的问题：PulseCore 这一层。

private func tempDir(_ tag: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-r6-\(tag)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// MARK: 空间透镜：名字以组合附加符号开头的目录

/// 「/」后面紧跟组合附加符号（U+0301）时，按 Swift 的 Character 切路径会把「/」和它合成一个字符，切不开：
/// 「normal/\u{0301}child」被当成一个名字，删掉里面的文件后「normal」的大小不失效，回到上一层还显示删除前的大小。
@Test func pathsAreSplitOnSlashBytesLikeTheFileSystem() {
    #expect(DirectorySizeTable.components(of: "/R/normal/\u{0301}child/large") == ["R", "normal", "\u{0301}child", "large"])
    #expect(DirectorySizeTable.components(of: "/") == [])
    #expect(DirectorySizeTable.components(of: "/a//b") == ["a", "", "b"])
    #expect(DirectorySizeTable.components(of: "relative/x") == ["relative", "x"])

    var table = DirectorySizeTable()
    table.setSize(100, of: table.id(forPath: "/R"))
    table.setSize(90, of: table.id(forPath: "/R/normal"))
    table.setSize(80, of: table.id(forPath: "/R/normal/\u{0301}child"))
    #expect(table.size(atPath: "/R/normal") == 90)
    #expect(table.size(atPath: "/R/normal/\u{0301}child") == 80)
    // 子目录挂在「normal」下面（不是单独一个叫「normal/́child」的名字）
    let normal = table.existingID(forPath: "/R/normal")
    #expect(normal != nil && table.size(parent: normal!, name: "\u{0301}child") == 80)
    // 进到子目录删了文件：子目录和它所有的上级都失效
    table.invalidate(path: "/R/normal/\u{0301}child")
    #expect(table.size(atPath: "/R/normal/\u{0301}child") == nil)
    #expect(table.size(atPath: "/R/normal") == nil)
    #expect(table.size(atPath: "/R") == nil)
}

// MARK: 启动项：同一路径、同一 Label，内容换了

private func writePlist(_ value: [String: Any], to url: URL) throws {
    try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0).write(to: url)
}

/// 扫描时记下 plist 内容的 SHA-256；之后更新器把同一路径换成同一 Label、不同程序的配置，移除前的核对就对不上。
@Test func launchItemRemembersItsContentAndRejectsAReplacedPlist() throws {
    let home = try tempDir("launch")
    defer { try? FileManager.default.removeItem(at: home) }
    let agents = home.appendingPathComponent("Library/LaunchAgents")
    try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
    let plist = agents.appendingPathComponent("com.vendor.updater.plist")
    try writePlist(["Label": "com.vendor.updater", "ProgramArguments": ["/tmp/old-tool"]], to: plist)

    let item = try #require(LaunchItems.scan(home: home, includeGlobal: false).first)
    #expect(item.contentDigest != nil)
    #expect(LaunchItems.labelStillMatches(item) && LaunchItems.contentStillMatches(item))

    // 原样重写（内容一样）：照样对得上
    try writePlist(["Label": "com.vendor.updater", "ProgramArguments": ["/tmp/old-tool"]], to: plist)
    #expect(LaunchItems.contentStillMatches(item))
    // 同一个 Label，换了程序：Label 还对得上，内容对不上，不能删
    try writePlist(["Label": "com.vendor.updater", "ProgramArguments": ["/Applications/New.app/Contents/MacOS/new"]], to: plist)
    #expect(LaunchItems.labelStillMatches(item))
    #expect(!LaunchItems.contentStillMatches(item))
    // 没有记下内容的（例如旧版本存下的状态）一律不删
    var unknown = item
    unknown.contentDigest = nil
    #expect(!LaunchItems.contentStillMatches(unknown))
    // 文件没了
    try FileManager.default.removeItem(at: plist)
    #expect(!LaunchItems.contentStillMatches(item))
}

@Test func removalChecksTheContentDigestTwice() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(contentsOf: root.appendingPathComponent("Sources/PulseCore/Operations/LaunchItems.swift"), encoding: .utf8)
    let start = try #require(source.range(of: "static func removeUserAgent(_ item: LaunchItem) async throws {"))
    let body = source[start.upperBound...].prefix(4000)
    // 一开始核对一次，移到废纸篓之前（等 launchctl 期间可能被换掉）再核对一次，Cleaner 里紧挨着删之前再核对一次
    #expect(body.components(separatedBy: "contentStillMatches(item)").count - 1 == 3)
    let last = try #require(body.range(of: "identity(of: item.plistURL) == before, contentStillMatches(item)"))
    let remove = try #require(body.range(of: "Cleaner.remove([item.plistURL]"))
    #expect(last.lowerBound < remove.lowerBound)
}

// MARK: 应用卸载：现查同 id 的其他拷贝

private func makeApp(_ dir: URL, _ name: String, id: String) throws -> URL {
    let bundle = dir.appendingPathComponent("\(name).app")
    try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
    try writePlist(["CFBundleIdentifier": id, "CFBundleName": name], to: bundle.appendingPathComponent("Contents/Info.plist"))
    return bundle
}

@Test func otherCopiesAreFoundWithoutMeasuringSizes() async throws {
    let dir = try tempDir("copies")
    defer { try? FileManager.default.removeItem(at: dir) }
    let apps = dir.appendingPathComponent("Applications")
    try FileManager.default.createDirectory(at: apps.appendingPathComponent("Utilities"), withIntermediateDirectories: true)
    let first = try makeApp(apps, "Editor", id: "com.vendor.editor-r6")
    let second = try makeApp(apps.appendingPathComponent("Utilities"), "Editor Beta", id: "com.vendor.editor-r6")
    _ = try makeApp(apps, "Other", id: "com.vendor.other-r6")
    let inventory = AppInventory(applicationDirectories: [apps], libraryRoot: dir.appendingPathComponent("Library"))
    let app = InstalledApp(url: first, name: "Editor", bundleIdentifier: "com.vendor.editor-r6", version: nil, size: 0,
                           lastUsed: nil, isAppStore: false)
    let copies = await inventory.otherCopies(of: app)
    #expect(copies.map { $0.resolvingSymlinksInPath().path } == [second.resolvingSymlinksInPath().path])
    // 只剩它自己：没有其他拷贝
    try FileManager.default.removeItem(at: second)
    #expect(await inventory.otherCopies(of: app).isEmpty)
    // 没有 bundle id 的应用不算
    var anonymous = app
    anonymous.bundleIdentifier = nil
    #expect(await inventory.otherCopies(of: anonymous).isEmpty)
}
