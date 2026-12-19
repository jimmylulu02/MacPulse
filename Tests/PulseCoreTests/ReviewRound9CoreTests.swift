import Darwin
import Foundation
import Testing
@testable import PulseCore

/// 第九轮（Codex 第三轮审查）：删除前最后一刻再核对身份。

private func home() throws -> (root: URL, home: URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("PulseR9-" + UUID().uuidString)
    let home = root.appendingPathComponent("Home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    return (root, home)
}

/// 算大小（大目录要好一阵）期间同一个路径上换成了另一个目录：不删换上来的那个。
@Test func directorySwappedWhileSizingIsNotRemoved() async throws {
    let (root, home) = try home()
    defer { try? FileManager.default.removeItem(at: root) }
    let target = home.appendingPathComponent("Library/Caches/com.r9.swap")
    let parked = home.appendingPathComponent("Library/Caches/parked")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try Data(repeating: 1, count: 4096).write(to: target.appendingPathComponent("old"))
    let resolvedTarget = target.resolvingSymlinksInPath().path
    CleanerImplementation.afterSizingForTesting = { entry in
        guard entry.resolvingSymlinksInPath().path == resolvedTarget else { return }
        try? FileManager.default.moveItem(at: target, to: parked)
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try? Data("unrelated".utf8).write(to: target.appendingPathComponent("keep"))
    }
    defer { CleanerImplementation.afterSizingForTesting = nil }
    let result = await Cleaner.remove([target], mode: .deletePermanently, home: home)
    #expect(result.removed.isEmpty && result.failures.count == 1)
    #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("keep").path), "换上来的目录留着")
}

/// 调用方的核对（stillValid）在删除前最后一刻调用：返回 false 的不删，true 的照删。
@Test func stillValidIsCheckedRightBeforeRemoval() async throws {
    let (root, home) = try home()
    defer { try? FileManager.default.removeItem(at: root) }
    let a = home.appendingPathComponent("Library/Caches/com.r9.a")
    let b = home.appendingPathComponent("Library/Caches/com.r9.b")
    try FileManager.default.createDirectory(at: a.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("a".utf8).write(to: a)
    try Data("b".utf8).write(to: b)
    let result = await Cleaner.remove([a, b], mode: .deletePermanently, home: home, stillValid: { $0.lastPathComponent == "com.r9.b" })
    #expect(result.removed == [b])
    #expect(result.failures.map(\.url) == [a])
    #expect(FileManager.default.fileExists(atPath: a.path) && !FileManager.default.fileExists(atPath: b.path))
}
