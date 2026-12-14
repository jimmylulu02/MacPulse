import Foundation
import Testing
@testable import PulseCore

@Test func appInventoryListsTwoLevelsAndSkipsAppleBundles() async throws {
    let fixture = try InventoryFixture()
    defer { fixture.cleanUp() }
    let zebra = try fixture.bundle("Zebra.app", name: "Zebra", identifier: "test.inventory.zebra")
    let alpha = try fixture.bundle("Utilities/Alpha.app", name: "Alpha", identifier: "test.inventory.alpha", receipt: true)
    _ = try fixture.bundle("Utilities/More/Deeper.app", name: "Deeper", identifier: "test.inventory.deep")
    _ = try fixture.bundle("Apple.app", name: "Apple", identifier: "com.apple.test.inventory")
    _ = try fixture.bundle("Zebra.app/Nested.app", name: "Nested", identifier: "test.inventory.nested")
    let duplicate = fixture.applications.appendingPathComponent("Alias.app")
    try FileManager.default.createSymbolicLink(at: duplicate, withDestinationURL: zebra)
    let inventory = AppInventory(applicationDirectories: [fixture.applications, fixture.applications],
                                 libraryRoot: fixture.library)

    let apps = await inventory.listApps()
    #expect(apps.map(\.name) == ["Alpha", "Zebra"])
    #expect(apps.map(\.url.path) == [alpha.path, zebra.path])
    #expect(apps.map(\.bundleIdentifier) == ["test.inventory.alpha", "test.inventory.zebra"])
    #expect(apps.allSatisfy { $0.version == "1.4" && $0.size > 0 })
    #expect(apps.map(\.isAppStore) == [true, false])
}

@Test func appInventoryFindsExactIdentifierVariantsAndDistinctNameMatches() async throws {
    let fixture = try InventoryFixture()
    defer { fixture.cleanUp() }
    let identifier = "test.inventory.sample"
    let app = InstalledApp(url: fixture.applications.appendingPathComponent("Sample.app"), name: "Sample App",
                           bundleIdentifier: identifier, version: nil, size: 0, lastUsed: nil, isAppStore: false)
    let matches = [
        "Application Support/test.inventory.sample": "应用支持文件",
        "Caches/test.inventory.sample": "缓存",
        "Logs/test.inventory.sample": "日志",
        "Containers/test.inventory.sample": "容器",
        "WebKit/test.inventory.sample": "网页数据",
        "HTTPStorages/test.inventory.sample": "网页数据",
        "HTTPStorages/test.inventory.sample.binarycookies": "Cookie",
        "Application Scripts/test.inventory.sample": "脚本",
        "Saved Application State/test.inventory.sample.savedState": "窗口状态",
        "Cookies/test.inventory.sample.binarycookies": "Cookie",
        "Preferences/test.inventory.sample.plist": "偏好设置",
        "Preferences/test.inventory.sample.helper.plist": "偏好设置",
        "Preferences/ByHost/test.inventory.sample.machine.plist": "偏好设置",
        "LaunchAgents/test.inventory.sample.plist": "启动项",
        "LaunchAgents/test.inventory.sample.helper.plist": "启动项",
        "Group Containers/test.inventory.sample": "共享容器",
        "Group Containers/TEAM.test.inventory.sample": "共享容器",
        "Application Support/test.inventory.sample.helper": "应用支持文件",
        "Caches/Sample App": "缓存",
        "Logs/Sample App": "日志",
    ]
    let nameMatches: Set<String> = ["Caches/Sample App", "Logs/Sample App"]
    for (index, path) in matches.keys.sorted().enumerated() {
        try fixture.leftover(path, size: index == 0 ? 32_768 : 4_096)
    }
    for wrong in [
        "Caches/test.inventory.samples", "Caches/Prefix.test.inventory.sample", "Logs/Sample App Backup",
        "Application Support/sample app", "Preferences/ByHost/test.inventory.sample.plist",
        "Preferences/ByHost/test.inventory.sample.machine.txt", "LaunchAgents/test.inventory.sample.helper.txt",
        "Group Containers/TEAM.test.inventory.sample.helper",
    ] {
        try fixture.leftover(wrong)
    }
    let inventory = AppInventory(applicationDirectories: [], libraryRoot: fixture.library)
    let leftovers = await inventory.leftovers(for: app)
    let paths = leftovers.map { $0.url.pathComponents.dropFirst(fixture.library.pathComponents.count).joined(separator: "/") }
    #expect(Set(paths) == Set(matches.keys))
    #expect(leftovers.count == matches.count)
    #expect(leftovers.map(\.size) == leftovers.map(\.size).sorted(by: >))
    #expect(leftovers.first?.size ?? 0 > leftovers.last?.size ?? 0)
    for (path, entry) in zip(paths, leftovers) {
        #expect(entry.kind == matches[path])
        #expect(entry.matchedByName == nameMatches.contains(path))
    }

    var nameOnly = app
    nameOnly.bundleIdentifier = nil
    let nameOnlyResults = await inventory.leftovers(for: nameOnly)
    #expect(nameOnlyResults.count == nameMatches.count)
    #expect(nameOnlyResults.allSatisfy { $0.matchedByName })
    nameOnly.name = "AB"
    try fixture.leftover("Caches/AB")
    #expect(await inventory.leftovers(for: nameOnly).isEmpty)

    var bothMatches = app
    bothMatches.name = identifier
    let overlapping = await inventory.leftovers(for: bothMatches).filter { $0.url.lastPathComponent == identifier }
    #expect(overlapping.count == 8)
    #expect(overlapping.allSatisfy { !$0.matchedByName })
}

private struct InventoryFixture {
    let root: URL
    let applications: URL
    let library: URL

    init() throws {
        root = FileTree.resolvedURL(FileManager.default.temporaryDirectory)
            .appendingPathComponent("PulseInventory-" + UUID().uuidString)
        applications = root.appendingPathComponent("Applications")
        library = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func bundle(_ path: String, name: String, identifier: String, receipt: Bool = false) throws -> URL {
        let app = applications.appendingPathComponent(path)
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = [
            "CFBundleName": "Internal " + name, "CFBundleDisplayName": name,
            "CFBundleIdentifier": identifier, "CFBundleShortVersionString": "1.4", "CFBundlePackageType": "APPL",
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        if receipt {
            try FileManager.default.createDirectory(at: contents.appendingPathComponent("_MASReceipt"),
                                                    withIntermediateDirectories: true)
        }
        return app
    }

    func leftover(_ path: String, size: Int = 4_096) throws {
        let url = library.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 42, count: size).write(to: url)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }
}
