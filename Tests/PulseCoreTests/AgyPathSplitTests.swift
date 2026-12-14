import Darwin
import Foundation
import Testing
@testable import PulseCore

// 复核发现：Swift 的字符把 "/" 和紧跟着的组合符号（U+0301）算成一个字符，按字符找 "/" 会漏查一层目录。
// 现在按 UTF-8 字节切路径。

@Test func pathsAreSplitOnSlashBytesNotSwiftCharacters() {
    let tricky = "/Users/Shared/team/\u{301}sub"
    #expect(AIQuotaReader.parentDirectory(of: tricky) == "/Users/Shared/team")
    #expect(AIQuotaReader.lastComponent(of: tricky) == "\u{301}sub")
    #expect(AIQuotaReader.parentDirectory(of: tricky + "/agy") == tricky)
    #expect(AIQuotaReader.parentDirectory(of: "/a") == "/")
    #expect(AIQuotaReader.parentDirectory(of: "/a/b//") == "/a")
    #expect(AIQuotaReader.lastComponent(of: "/a/agy") == "agy")
}

@Test func aSharedFolderAboveACombiningMarkFolderIsStillChecked() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("mp-uni-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: base) }
    let team = base.appendingPathComponent("team", isDirectory: true)
    let sub = team.appendingPathComponent("\u{301}sub", isDirectory: true)
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
    let agy = sub.appendingPathComponent("agy")
    try Data("#!/bin/sh\necho '{}'\n".utf8).write(to: agy)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)
    try adHocSignForTesting(agy, identifier: "agy-test-stub")
    let gemini = base.appendingPathComponent("home/.gemini", isDirectory: true)
    try fm.createDirectory(at: gemini, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: gemini.appendingPathComponent("bin"), withDestinationURL: sub)
    let path = gemini.appendingPathComponent("bin/agy").path
    let requirement = #"identifier "agy-test-stub""#

    // team 同组的人能写、没有粘滞位：别的账户可以把 \u{301}sub 整个换掉
    try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: team.path)
    #expect(AIQuotaReader.checkAgy(at: path, requirement: requirement).check == .unsafePermissions)
    // 对照：team 只有自己能写就放行
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: team.path)
    #expect(AIQuotaReader.checkAgy(at: path, requirement: requirement).check == .trusted)
}

@Test func permissionChangesBetweenReadsAreNoticed() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("mp-meta-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
    var before = stat()
    try #require(lstat(dir.path, &before) == 0)
    #expect(AIQuotaReader.metadataUnchanged(dir.path, since: before))
    try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: dir.path)
    #expect(!AIQuotaReader.metadataUnchanged(dir.path, since: before))
}
