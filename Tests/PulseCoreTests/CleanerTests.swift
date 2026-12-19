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

@Test func removalLogIsArchivedAsGzipWithoutLosingLines() throws {
    let fixture = try CleaningFixture()
    defer { fixture.cleanUp() }
    let folder = fixture.home.appendingPathComponent("Library/Logs/MacPulse")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let logURL = folder.appendingPathComponent("removals.log")
    let original = (0..<200).map { "{\"path\":\"/Users/me/Library/Caches/item\($0)\",\"result\":\"succeeded\"}\n" }.joined()
    try Data(original.utf8).write(to: logURL)

    let directory = open(folder.path, O_RDONLY | O_DIRECTORY)
    #expect(directory >= 0)
    defer { close(directory) }
    let log = openat(directory, "removals.log", O_WRONLY | O_APPEND)
    #expect(log >= 0)
    defer { close(log) }

    // 没到上限：什么都不动
    CleanerImplementation.rotateLogIfNeeded(directory: directory, log: log, limit: original.utf8.count + 1)
    #expect(try String(contentsOf: logURL, encoding: .utf8) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["removals.log"])

    // 到了上限：整份压缩另存，日志清空后接着写
    CleanerImplementation.rotateLogIfNeeded(directory: directory, log: log, limit: original.utf8.count)
    #expect(try Data(contentsOf: logURL).isEmpty)
    let archives = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".log.gz") }
    #expect(archives.count == 1)
    let archive = try #require(archives.first)
    #expect(archive.hasPrefix("removals-"))
    let compressed = try Data(contentsOf: folder.appendingPathComponent(archive))
    #expect(compressed.count * 5 < original.utf8.count)
    #expect(gunzip(compressed) == original)
    var mode = stat()
    #expect(stat(folder.appendingPathComponent(archive).path, &mode) == 0)
    #expect(mode.st_mode & 0o777 == 0o600)

    // 再到上限：另起一份存档，不覆盖上一份
    let more = "{\"path\":\"/tmp/x\"}\n"
    #expect(write(log, more, more.utf8.count) == more.utf8.count)
    CleanerImplementation.rotateLogIfNeeded(directory: directory, log: log, limit: 1)
    let second = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".log.gz") }
    #expect(second.count == 2)
    let texts = try second.map { try Data(contentsOf: folder.appendingPathComponent($0)) }.compactMap(gunzip)
    #expect(Set(texts) == Set([original, more]))
}

@Test func cleanerArchivesAFullRemovalLogBeforeAppending() async throws {
    let fixture = try CleaningFixture()
    defer { fixture.cleanUp() }
    let folder = fixture.home.appendingPathComponent("Library/Logs/MacPulse")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let logURL = folder.appendingPathComponent("removals.log")
    let line = "{\"path\":\"/old/entry\",\"result\":\"succeeded\"}\n"
    let old = String(repeating: line, count: CleanerImplementation.logRotationBytes / line.utf8.count + 1)
    try Data(old.utf8).write(to: logURL)
    let file = try fixture.file("Library/Caches/fixture")

    let result = await Cleaner.remove([file], mode: .deletePermanently, home: fixture.home)
    #expect(result.removed == [file])
    let rows = try String(contentsOf: logURL, encoding: .utf8).split(separator: "\n")
    #expect(rows.count == 1)
    #expect(rows.first?.contains("fixture") == true)
    let archives = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".log.gz") }
    #expect(archives.count == 1)
    let archived = try archives.first.map { try Data(contentsOf: folder.appendingPathComponent($0)) }
    #expect(archived.flatMap(gunzip) == old)
}

private func gunzip(_ data: Data) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
    process.arguments = ["-c"]
    let input = Pipe(), output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    guard (try? process.run()) != nil else { return nil }
    input.fileHandleForWriting.write(data)
    try? input.fileHandleForWriting.close()
    let result = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    return String(data: result, encoding: .utf8)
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

/// 旧版本写日志不加锁：在压缩完、清空之前又追加了一行，就不清空（删掉这份存档，日志原样保留），一行都不丢。
@Test func removalLogRotationKeepsLinesAppendedBeforeTruncation() throws {
    let fixture = try CleaningFixture()
    defer { fixture.cleanUp() }
    let folder = fixture.home.appendingPathComponent("Library/Logs/MacPulse")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let logURL = folder.appendingPathComponent("removals.log")
    let original = (0..<100).map { "{\"path\":\"/x/\($0)\"}\n" }.joined()
    try Data(original.utf8).write(to: logURL)
    let directory = open(folder.path, O_RDONLY | O_DIRECTORY)
    defer { close(directory) }
    let log = openat(directory, "removals.log", O_WRONLY | O_APPEND)
    defer { close(log) }

    let late = "{\"path\":\"/late/writer\"}\n"
    CleanerImplementation.rotateLogIfNeeded(directory: directory, log: log, limit: 1) {
        // 另一个（不加锁的）写入方这时追加了一行
        let other = open(logURL.path, O_WRONLY | O_APPEND)
        _ = write(other, late, late.utf8.count)
        close(other)
    }
    #expect(try String(contentsOf: logURL, encoding: .utf8) == original + late)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["removals.log"])

    // 同样大小、原地改写（修改时间变了）：也不清空
    CleanerImplementation.rotateLogIfNeeded(directory: directory, log: log, limit: 1) {
        let other = open(logURL.path, O_WRONLY)
        _ = pwrite(other, "X", 1, 0)
        close(other)
    }
    #expect(try Data(contentsOf: logURL).count == (original + late).utf8.count)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["removals.log"])

    // 没人动：照常轮换
    CleanerImplementation.rotateLogIfNeeded(directory: directory, log: log, limit: 1)
    #expect(try Data(contentsOf: logURL).isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".log.gz") }.count == 1)
}

/// 大日志一段一段压缩（不整份读进内存），压缩包完整可解。
@Test func removalLogIsCompressedInChunks() throws {
    let fixture = try CleaningFixture()
    defer { fixture.cleanUp() }
    let folder = fixture.home.appendingPathComponent("Library/Logs/MacPulse")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let logURL = folder.appendingPathComponent("removals.log")
    // 约 3 MB、几十段，内容不全一样
    let text = (0..<60_000).map { "{\"bytes\":\($0 * 7919 % 100_003),\"path\":\"/Users/me/Library/Caches/item-\($0)\"}\n" }.joined()
    #expect(text.utf8.count > 40 * CleanerImplementation.rotationChunkBytes)
    try Data(text.utf8).write(to: logURL)
    let directory = open(folder.path, O_RDONLY | O_DIRECTORY)
    defer { close(directory) }
    let log = openat(directory, "removals.log", O_WRONLY | O_APPEND)
    defer { close(log) }
    CleanerImplementation.rotateLogIfNeeded(directory: directory, log: log, limit: 1)
    #expect(try Data(contentsOf: logURL).isEmpty)
    let archive = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path).first { $0.hasSuffix(".log.gz") })
    #expect(gunzipFile(folder.appendingPathComponent(archive), scratch: fixture.root) == text)
}

/// 大文件用：gunzip 直接读文件、写到另一个文件（不经过管道，不会两头都等着对方）。
private func gunzipFile(_ url: URL, scratch: URL) -> String? {
    let out = scratch.appendingPathComponent("gunzip-\(UUID().uuidString)")
    guard FileManager.default.createFile(atPath: out.path, contents: nil), let handle = try? FileHandle(forWritingTo: out) else { return nil }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
    process.arguments = ["-c", url.path]
    process.standardOutput = handle
    guard (try? process.run()) != nil else { return nil }
    process.waitUntilExit()
    try? handle.close()
    guard process.terminationStatus == 0, let data = try? Data(contentsOf: out) else { return nil }
    return String(data: data, encoding: .utf8)
}

/// 存档用 F_FULLFSYNC 落盘、目录也同步；仍然 O_EXCL|O_NOFOLLOW 新建、只轮换只有一个链接的日志。
@Test func removalLogRotationIsDurableAndKeepsItsSafetyChecks() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let cleaner = try String(contentsOf: root.appendingPathComponent("Sources/PulseCore/Files/Cleaner.swift"), encoding: .utf8)
    let start = try #require(cleaner.range(of: "static func rotateLogIfNeeded("))
    let body = cleaner[start.upperBound...].prefix(3500)
    #expect(body.contains("fcntl(output, F_FULLFSYNC)"))
    #expect(body.contains("fsync(directory)"))
    #expect(body.contains("O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600"))
    #expect(body.contains("before.st_nlink == 1"))
    #expect(body.contains("unchanged(log: log, reader: reader, since: before, tail: tail)"))
    #expect(!cleaner.contains("var contents = [UInt8](repeating: 0, count: Int(before.st_size))"))
    #expect(cleaner.contains("_ = flock(log, LOCK_EX)") && cleaner.contains("metadata.st_nlink == 1"))
}
