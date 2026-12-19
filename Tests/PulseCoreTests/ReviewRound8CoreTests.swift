import Foundation
import Testing
@testable import PulseCore

/// 第八轮（第七轮复核的建议）：PulseCore 这一层。

private func tempDir(_ tag: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-r8-\(tag)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private final class Box<T>: @unchecked Sendable { var value: T? }

/// 在另一个线程上跑 body，最多等 seconds 秒；卡住时打开 FIFO 的写端把它放出来（不留下卡住的线程），返回 nil。
private func withTimeout<T: Sendable>(_ seconds: Double, unblocking fifo: URL, _ body: @escaping @Sendable () -> T) -> T? {
    let box = Box<T>()
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread { box.value = body(); done.signal() }
    if done.wait(timeout: .now() + seconds) == .success { return box.value }
    let w = open(fifo.path, O_WRONLY | O_NONBLOCK)
    if w >= 0 { close(w) }
    _ = done.wait(timeout: .now() + 2)
    return nil
}

/// 启动项的配置文件在扫描之后被换成了 FIFO：核对内容、读 Label、按列表规则读 Label、重新扫描都不会卡住，一律当作读不到。
/// 换成符号链接的不跟随；超过 1 MB 的不读。
@Test func launchItemReadsDoNotBlockOnFifosOrFollowLinks() throws {
    let home = try tempDir("launch-fifo")
    defer { try? FileManager.default.removeItem(at: home) }
    let agents = home.appendingPathComponent("Library/LaunchAgents")
    try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
    let plist = agents.appendingPathComponent("com.vendor.fifo.plist")
    let content = try PropertyListSerialization.data(fromPropertyList: ["Label": "com.vendor.fifo", "ProgramArguments": ["/usr/bin/true"]],
                                                     format: .xml, options: 0)
    try content.write(to: plist)
    let item = try #require(LaunchItems.scan(home: home, includeGlobal: false).first)
    #expect(LaunchItems.contentStillMatches(item) && LaunchItems.plistLabel(at: plist) == "com.vendor.fifo")
    #expect(LaunchItems.readRegularFile(plist) == content)

    // 换成 FIFO（没有写端：阻塞的 open 会一直等）
    try FileManager.default.removeItem(at: plist)
    #expect(mkfifo(plist.path, 0o600) == 0)
    let results = withTimeout(3, unblocking: plist) {
        [LaunchItems.contentStillMatches(item), LaunchItems.plistLabel(at: plist) != nil, LaunchItems.labelStillMatches(item),
         !LaunchItems.scan(home: home, includeGlobal: false).isEmpty]
    }
    #expect(results == [false, false, false, false], "卡住了，或者把 FIFO 当成了配置文件")

    // 换成指向原内容的符号链接：不跟随
    try FileManager.default.removeItem(at: plist)
    let elsewhere = home.appendingPathComponent("elsewhere.plist")
    try content.write(to: elsewhere)
    try FileManager.default.createSymbolicLink(at: plist, withDestinationURL: elsewhere)
    #expect(!LaunchItems.contentStillMatches(item) && LaunchItems.plistLabel(at: plist) == nil)
    // 但扫描列表时跟随（和以前一样）：launchd 会加载链接过来的 plist，例如 Homebrew 旧说明里的 ln -s，风险检查也要看得到它
    let listed = LaunchItems.scan(home: home, includeGlobal: false)
    #expect(listed.count == 1 && listed.first?.label == "com.vendor.fifo")
    // 列出来了，移除时的核对仍不跟随链接：不会通过
    if let linked = listed.first { #expect(!LaunchItems.contentStillMatches(linked) && !LaunchItems.labelStillMatches(linked)) }

    // 太大：不读
    try FileManager.default.removeItem(at: plist)
    try Data(count: LaunchItems.readLimit + 1).write(to: plist)
    #expect(LaunchItems.readRegularFile(plist) == nil)
    #expect(LaunchItems.readRegularFile(plist, limit: LaunchItems.readLimit + 1)?.count == LaunchItems.readLimit + 1)

    // 原样放回：照样对得上
    try FileManager.default.removeItem(at: plist)
    try content.write(to: plist)
    #expect(LaunchItems.contentStillMatches(item) && LaunchItems.labelStillMatches(item))

    // 源码里不再直接 Data(contentsOf:) 读启动项
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(contentsOf: root.appendingPathComponent("Sources/PulseCore/Operations/LaunchItems.swift"), encoding: .utf8)
    #expect(!source.contains("Data(contentsOf:"))
    #expect(source.contains("open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followSymlinks ? 0 : O_NOFOLLOW))"))
}
