import Darwin
import Foundation
import Testing
@testable import PulseCore

@Test func cleanerProtectsSystemAndHomeDirectories() throws {
    let fixture = try CleaningFixture()
    defer { fixture.cleanUp() }
    let home = fixture.home
    let protected = "这是受保护的系统或用户目录"
    let systemPaths = [
        "/", "/System", "/Library", "/Applications", "/Users", "/usr", "/bin", "/sbin",
        "/private", "/etc", "/var", "/opt", "/Volumes",
    ]
    for path in systemPaths {
        var entry = stat()
        let expected = lstat(path, &entry) == 0 ? protected : "文件不存在"
        #expect(Cleaner.refusalReason(for: URL(fileURLWithPath: path), home: home) == expected)
    }
    let homePaths = [
        "Library", "Library/Caches", "Library/Logs", "Library/Application Support", "Library/Preferences",
        "Library/Containers", "Library/Group Containers", "Library/LaunchAgents", "Library/Keychains",
        "Library/Developer", "Library/Developer/Xcode", "Library/Mobile Documents", "Desktop",
        "Documents", "Downloads", "Pictures", "Music", "Movies", "Public", "Applications",
        ".Trash", ".ssh", ".gnupg",
    ]
    #expect(Cleaner.refusalReason(for: home, home: home) == protected)
    for path in homePaths {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #expect(Cleaner.refusalReason(for: url, home: home) == protected)
    }

    for path in ["/System/Library", "/usr/lib", "/bin/ls", "/sbin/mount", "/etc/hosts", "/dev/null"] {
        #expect(Cleaner.refusalReason(for: URL(fileURLWithPath: path), home: home) == protected, "路径：\(path)")
    }
    for path in ["Library/Keychains/fixture", ".ssh/fixture", ".gnupg/fixture"] {
        let url = try fixture.file(path)
        #expect(Cleaner.refusalReason(for: url, home: home) == protected)
    }
    #expect(Cleaner.refusalReason(for: home.appendingPathComponent("不存在"), home: home) == "文件不存在")

    let lowercase = home.appendingPathComponent("library/caches")
    if FileManager.default.fileExists(atPath: lowercase.path) {
        #expect(Cleaner.refusalReason(for: lowercase, home: home) == protected)
    }
}

@Test func cleanerUsesPathComponentsAndDoesNotFollowTheFinalSymlink() throws {
    let fixture = try CleaningFixture()
    defer { fixture.cleanUp() }
    let home = fixture.home
    let outside = fixture.root.appendingPathComponent("HomeBackup")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    let outsideFile = outside.appendingPathComponent("fixture")
    try Data([1]).write(to: outsideFile)
    #expect(Cleaner.refusalReason(for: outsideFile, home: home) == "不在允许清理的范围内")
    let similar = try fixture.file("Library/Keychains2/fixture")
    #expect(Cleaner.refusalReason(for: similar, home: home) == nil)
    let librarySibling = try fixture.file("Library2")
    #expect(Cleaner.refusalReason(for: librarySibling, home: home) == nil)

    let link = home.appendingPathComponent("outside-link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
    #expect(Cleaner.refusalReason(for: link, home: home) == nil)
    #expect(Cleaner.refusalReason(for: link.appendingPathComponent("fixture"), home: home) == "不在允许清理的范围内")
    let dangling = home.appendingPathComponent("dangling")
    try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: outside.appendingPathComponent("missing"))
    #expect(Cleaner.refusalReason(for: dangling, home: home) == nil)
}

@Test func cleanerLimitsTheApplicationsExceptionAndProtectsAppleBundles() throws {
    let fixture = try CleaningFixture()
    defer { fixture.cleanUp() }
    let applications = fixture.root.appendingPathComponent("Applications")
    let direct = try cleaningBundle("ThirdParty.app", under: applications, id: "test.third-party")
    let nested = try cleaningBundle("Utilities/ThirdParty.app", under: applications, id: "test.nested")
    let tooDeep = try cleaningBundle("One/Two/ThirdParty.app", under: applications, id: "test.deep")
    let apple = try cleaningBundle("System.app", under: applications, id: "com.apple.fixture")
    let homeApple = try cleaningBundle("Applications/System.app", under: fixture.home, id: "com.apple.fixture.home")
    let plain = applications.appendingPathComponent("NotAnApplication.app")
    try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)

    for allowed in [direct, nested] {
        #expect(CleanerImplementation.refusalReason(for: allowed, home: fixture.home, applications: applications) == nil)
    }
    for denied in [tooDeep, plain, direct.appendingPathComponent("Contents/Info.plist")] {
        #expect(CleanerImplementation.refusalReason(for: denied, home: fixture.home, applications: applications)
                == "不在允许清理的范围内")
    }
    #expect(CleanerImplementation.refusalReason(for: apple, home: fixture.home, applications: applications)
            == "系统自带应用不能删除")
    #expect(Cleaner.refusalReason(for: homeApple, home: fixture.home) == "系统自带应用不能删除")
}

@Test func cleanerDeletesTemporaryFilesAndAppendsAnAuditLog() async throws {
    let fixture = try CleaningFixture()
    defer { fixture.cleanUp() }
    let file = try fixture.file("Library/Caches/fixture")
    let log = fixture.home.appendingPathComponent("Library/Logs/MacPulse/removals.log")
    let protected = fixture.home.appendingPathComponent("Library/Caches")
    let allocated = try file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
    let expectedBytes = try #require(allocated.totalFileAllocatedSize ?? allocated.fileAllocatedSize)
    #expect(expectedBytes > 0)

    let result = await Cleaner.remove([file, protected], mode: .deletePermanently, home: fixture.home)
    #expect(result.freedBytes == UInt64(expectedBytes))
    #expect(result.removed == [file])
    #expect(result.failures == [RemovalFailure(url: protected, reason: "这是受保护的系统或用户目录")])
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(FileManager.default.fileExists(atPath: protected.path))

    let rejected = await Cleaner.remove([protected], mode: .deletePermanently, home: fixture.home)
    #expect(rejected.removed.isEmpty)
    #expect(rejected.failures.count == 1)
    let rows = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map { row in
        try #require(JSONSerialization.jsonObject(with: Data(row.utf8)) as? [String: Any])
    }
    #expect(rows.count == 3)
    let success = try #require(rows.first)
    #expect(success["path"] as? String == file.path)
    #expect(success["mode"] as? String == "deletePermanently")
    #expect(success["bytes"] as? Int == expectedBytes)
    #expect(success["result"] as? String == "成功")
    let timestamp = try #require(success["time"] as? String)
    #expect(ISO8601DateFormatter().date(from: timestamp) != nil)
    #expect(rows.last?["mode"] as? String == "deletePermanently")
    #expect(rows.last?["reason"] as? String == "这是受保护的系统或用户目录")
}

@Test func cleanerDoesNotFollowAnAuditLogDirectorySymlink() async throws {
    let fixture = try CleaningFixture()
    defer { fixture.cleanUp() }
    let outside = fixture.root.appendingPathComponent("OtherLogs")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: fixture.home.appendingPathComponent("Library"), withIntermediateDirectories: true)
    let link = fixture.home.appendingPathComponent("Library/Logs")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

    let missing = fixture.home.appendingPathComponent("missing")
    let result = await Cleaner.remove([missing], mode: .deletePermanently, home: fixture.home)
    #expect(result.failures == [RemovalFailure(url: missing, reason: "文件不存在")])
    #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
}

private struct CleaningFixture {
    let root: URL
    let home: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("PulseCleaner-" + UUID().uuidString)
        home = root.appendingPathComponent("Home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func file(_ path: String) throws -> URL {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 42, count: 8_192).write(to: url)
        return url
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }
}

private func cleaningBundle(_ path: String, under root: URL, id: String) throws -> URL {
    let app = root.appendingPathComponent(path)
    let contents = app.appendingPathComponent("Contents")
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    let plist = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL"]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: contents.appendingPathComponent("Info.plist"))
    return app
}

@Test func irregularPathsAreRefusedBeforeAnyCheck() async throws {
    let fixture = try CleaningFixture()
    defer { fixture.cleanUp() }
    let home = fixture.home
    let important = try fixture.file("important.txt")
    try FileManager.default.createDirectory(at: home.appendingPathComponent("Library/Keychains/sub"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("link"),
                                               withDestinationURL: home.appendingPathComponent("Library/Keychains/sub"))
    let dotdot = URL(fileURLWithPath: home.path + "/link/../important.txt")
    let nul = URL(fileURLWithPath: home.path + "/.ssh\u{0}x")
    let dot = URL(fileURLWithPath: home.path + "/./important.txt")
    #expect(Cleaner.refusalReason(for: dotdot, home: home) != nil)
    #expect(Cleaner.refusalReason(for: nul, home: home) != nil)
    #expect(Cleaner.refusalReason(for: dot, home: home) != nil)
    let result = await Cleaner.remove([dotdot, nul, dot], mode: .deletePermanently, home: home)
    #expect(result.removed.isEmpty)
    #expect(result.failures.count == 3)
    #expect(FileManager.default.fileExists(atPath: important.path))
}
