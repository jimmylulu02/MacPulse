import Darwin
import Foundation
import Testing
@testable import PulseCore

private struct ScanFixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PulseCoreScanner-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func url(_ path: String) -> URL {
        root.appendingPathComponent(path)
    }

    @discardableResult
    func directory(_ path: String) throws -> URL {
        let location = url(path)
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        return location
    }

    @discardableResult
    func file(_ path: String, kilobytes: Int) throws -> URL {
        let location = url(path)
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(repeating: 0x53, count: kilobytes * 1024).write(to: location)
        return location
    }

    func app(_ path: String) throws {
        let contents = try directory(path + "/Contents")
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "org.example.ScanTest", "CFBundlePackageType": "APPL"],
            format: .xml, options: 0
        )
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
    }

    func link(_ path: String, to destination: URL) throws {
        let location = url(path)
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: location, withDestinationURL: destination)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }
}

private func allocation(_ url: URL) throws -> UInt64 {
    let values = try url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
    return UInt64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
}

private final class ScanUpdates: @unchecked Sendable {
    private let lock = NSLock()
    private var updates: [ScanProgress] = []

    func record(_ update: ScanProgress) {
        lock.withLock { updates.append(update) }
    }

    var snapshot: [ScanProgress] {
        lock.withLock { updates }
    }
}

@Test func junkClassesAndExclusions() async throws {
    let fixture = try ScanFixture()
    defer { fixture.cleanUp() }
    let entries: [(String, Int)] = [
        ("Library/Caches/Google/Chrome/code.cache", 64),
        ("Library/Caches/Google/Other/keep.cache", 16),
        ("Library/Caches/Microsoft Edge/edge.cache", 32),
        ("Library/Caches/Homebrew/bottles.cache", 64),
        (".npm/_cacache/content/cache", 32),
        ("Library/Developer/Xcode/DerivedData/build.o", 96),
        ("Library/Developer/Xcode/iOS DeviceSupport/18.0/device.cache", 64),
        ("Library/Developer/Xcode/watchOS DeviceSupport/11.0/device.cache", 32),
        ("Library/Developer/CoreSimulator/Caches/sim.cache", 32),
        ("Library/Caches/com.apple.dt.Xcode/build.cache", 32),
        ("Library/Developer/Xcode/Archives/save.cache", 64),
        ("Library/Caches/org.example.ZCache/cache", 80),
        ("Library/Caches/org.example.ACache/cache", 32),
        ("Library/Caches/com.apple.something/keep.cache", 32),
        ("Library/Caches/CloudKit/keep.cache", 32),
        ("Library/Caches/com.macpulse.app/keep.cache", 32),
        ("Library/Logs/crash.log", 64),
        ("Library/Logs/org.example.app/activity.log", 32),
        ("Library/Logs/MacPulse/removals.log", 32),
        ("Downloads/setup.DMG", 64),
        ("Downloads/tools/setup.xip", 32),
        ("Downloads/tools/deeper/setup.pkg", 64),
        ("Downloads/notes.txt", 64),
        (".Trash/old.log", 32),
        ("Library/Caches/zero.bytes", 0),
    ]
    for (name, kilobytes) in entries { try fixture.file(name, kilobytes: kilobytes) }
    let chrome = fixture.url("Library/Caches/Google/Chrome")
    try fixture.link("Library/Caches/shadow", to: chrome)
    try fixture.link("Downloads/shadow.pkg", to: fixture.url("Downloads/setup.DMG"))

    let progress = ScanUpdates()
    let result = await JunkScanner(home: fixture.root).scan { progress.record($0) }
    #expect(result.issues.isEmpty)
    #expect(result.items(in: .browserCaches).map(\.name) == ["Google Chrome", "Microsoft Edge"])
    #expect(result.items(in: .developerCaches).map(\.name) == ["Homebrew", "_cacache"])
    #expect(Set(result.items(in: .xcodeJunk).map(\.name)) == Set(["DerivedData", "18.0", "11.0", "Caches", "com.apple.dt.Xcode"]))
    #expect(result.items(in: .userCaches).map(\.name) == ["org.example.ZCache", "org.example.ACache"])
    #expect(result.items(in: .userLogs).map(\.name) == ["crash.log", "org.example.app"])
    #expect(result.items(in: .installerFiles).map(\.name) == ["setup.DMG", "setup.xip"])
    #expect(result.items(in: .trash).map(\.name) == ["old.log"])
    let chromeSize = try allocation(chrome.appendingPathComponent("code.cache"))
    #expect(result.items(in: .browserCaches).first?.size == chromeSize)
    #expect(result.items.allSatisfy { $0.selectedByDefault == ($0.category != .installerFiles && $0.category != .trash) })
    for category in JunkCategory.allCases {
        let sizes = result.items(in: category).map(\.size)
        #expect(sizes == sizes.sorted(by: >))
    }
    #expect(progress.snapshot.count == JunkCategory.allCases.count)
    #expect(progress.snapshot.first?.phase.contains(JunkCategory.browserCaches.title) == true)
    #expect(progress.snapshot.last?.currentPath?.hasSuffix("/.Trash") == true)

    let userCaches = await JunkScanner(home: fixture.root).scan(categories: [.userCaches])
    #expect(userCaches.items.map(\.name) == result.items(in: .userCaches).map(\.name))
}

@Test func junkRespectsSymlinkAncestorsAndReportsUnreadableTrash() async throws {
    let fixture = try ScanFixture()
    defer { fixture.cleanUp() }
    let trash = try fixture.directory("home/.Trash")
    let other = try fixture.directory("elsewhere/Google")
    try fixture.file("elsewhere/Google/Chrome/data", kilobytes: 32)
    try fixture.link("home/Library/Caches/Google", to: other)
    try fixture.file("home/Library/Caches/keep/me", kilobytes: 32)

    let scan = JunkScanner(home: fixture.url("home"))
    let caches = await scan.scan(categories: [.browserCaches, .userCaches])
    #expect(caches.items(in: .browserCaches).isEmpty)
    #expect(caches.items(in: .userCaches).map(\.name) == ["keep"])
    #expect(caches.issues.isEmpty)

    // Root can read mode-000 directories, so only exercise permissions under a normal uid.
    if geteuid() != 0 {
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: trash.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: trash.path) }
        let result = await scan.scan(categories: [.trash])
        #expect(result.issues == [
            ScanIssue(path: trash.path,
                      reason: "没有权限读取废纸篓（需要在「系统设置 › 隐私与安全性 › 完全磁盘访问权限」里允许 MacPulse）"),
        ])
    }
}

@Test func largeFileFilteringAndKinds() async throws {
    let fixture = try ScanFixture()
    defer { fixture.cleanUp() }
    let expected: [(String, FileKind, Int)] = [
        (".intro.mov", .video, 144), ("song.m4a", .audio, 128),
        ("Library2/photo.jpg", .image, 112), ("packing.7z", .archive, 96),
        ("installer.iso", .diskImage, 80), ("writing.docx", .document, 64),
        ("unknown.macpulsetestextension", .other, 48),
    ]
    for (name, _, kilobytes) in expected { try fixture.file(name, kilobytes: kilobytes) }
    let small = try fixture.file("small.txt", kilobytes: 1)
    try fixture.file("Library/excluded.mov", kilobytes: 192)
    try fixture.app("Example.app")
    try fixture.file("Example.app/Contents/ignored.mov", kilobytes: 192)
    try fixture.link("alias.mov", to: fixture.url(".intro.mov"))

    let threshold = try allocation(fixture.url("unknown.macpulsetestextension"))
    let smallSize = try allocation(small)
    #expect(smallSize < threshold)
    let files = await LargeFileScanner(roots: [fixture.root, fixture.url("Library"), fixture.url("Example.app")],
                                       minimumSize: threshold, excluded: [fixture.url("Library")]).scan()
    #expect(files.map { $0.url.lastPathComponent } == expected.map { URL(fileURLWithPath: $0.0).lastPathComponent })
    #expect(files.map(\.kind) == expected.map { $0.1 })
    #expect(files.last?.size == threshold)
    #expect(files.map(\.size) == files.map(\.size).sorted(by: >))
}

@Test func spaceAnalysisCachesNestedSizesAndInvalidatesAncestors() async throws {
    let fixture = try ScanFixture()
    defer { fixture.cleanUp() }
    let changing = try fixture.file("ordinary/nested/deep/file.txt", kilobytes: 96)
    let hidden = try fixture.file(".hidden", kilobytes: 16)
    try fixture.app("Example.app")
    let packageContents = try fixture.file("Example.app/Contents/binary", kilobytes: 48)
    try fixture.link("alias", to: fixture.url("ordinary"))

    let firstSize = try allocation(changing)
    let hiddenSize = try allocation(hidden)
    let packagePlist = try allocation(fixture.url("Example.app/Contents/Info.plist"))
    let packageData = try allocation(packageContents)
    let packageSize = packagePlist + packageData
    let analyzer = SpaceAnalyzer()
    let root = await analyzer.analyze(fixture.root)
    #expect(root.size == firstSize + hiddenSize + packageSize)
    #expect(root.children.map(\.name) == ["ordinary", "Example.app", ".hidden", "alias"])
    #expect(root.children.allSatisfy { $0.children.isEmpty })
    #expect(root.children.first { $0.name == "Example.app" }?.isPackage == true)
    #expect(root.children.first { $0.name == "alias" }?.isDirectory == false)
    #expect(root.children.first { $0.name == "alias" }?.size == 0)
    let package = await analyzer.analyze(fixture.url("Example.app"))
    #expect(package.size == packageSize)
    #expect(package.isPackage && package.children.isEmpty)

    try fixture.file("ordinary/nested/deep/file.txt", kilobytes: 256)
    let cached = await analyzer.analyze(fixture.url("ordinary"))
    #expect(cached.children.map(\.name) == ["nested"])
    #expect(cached.children.first?.size == firstSize)

    analyzer.invalidate(changing)
    let updatedSize = try allocation(URL(fileURLWithPath: changing.path))
    let refreshed = await analyzer.analyze(fixture.url("ordinary"))
    #expect(refreshed.size == updatedSize)
    let refreshedRoot = await analyzer.analyze(fixture.root)
    #expect(refreshedRoot.size == updatedSize + hiddenSize + packageSize)
}

@Test func cancelledScansReturnWithoutPublishingAnEmptyCache() async throws {
    let fixture = try ScanFixture()
    defer { fixture.cleanUp() }
    try fixture.file("Library/Logs/system.log", kilobytes: 32)
    let analyzer = SpaceAnalyzer()
    let home = fixture.root
    let (junk, large, space) = await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        let junk = await JunkScanner(home: home).scan()
        let large = await LargeFileScanner(roots: [home], minimumSize: 1, excluded: []).scan()
        let space = await analyzer.analyze(home)
        return (junk, large, space)
    }.value
    #expect(junk.items.isEmpty)
    #expect(large.isEmpty)
    #expect(space.children.isEmpty)
    let complete = await analyzer.analyze(home)
    #expect(complete.size > 0)
}
