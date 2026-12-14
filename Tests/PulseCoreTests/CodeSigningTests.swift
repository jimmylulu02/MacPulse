import Foundation
import Testing
@testable import PulseCore

// 审查发现：临时签名（ad-hoc）里可以随便填别人的 Team ID。这里确认它不会被当成那家开发者签名的程序。

/// 复制一个系统小程序，再用临时签名重签，并在签名里填上 team。不运行它。
func forgedAdHocCopy(team: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-forge-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let tool = dir.appendingPathComponent("helper")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: tool)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    process.arguments = ["--force", "--sign", "-", "--team-identifier", team, tool.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    return tool
}

@Test func adHocSignatureWithABorrowedTeamIsNotADeveloperID() throws {
    let tool = try forgedAdHocCopy(team: "EQHXZ8M8AV")
    defer { try? FileManager.default.removeItem(at: tool.deletingLastPathComponent()) }
    #expect(LaunchItems.checkSignature(tool) == .adHoc)

    // 扫描启动项时：这一项算「没有签名」的风险，不算 Google 签名
    let home = tool.deletingLastPathComponent().appendingPathComponent("home")
    let agents = home.appendingPathComponent("Library/LaunchAgents")
    try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
    let plist: [String: Any] = ["Label": "com.google.Chrome.helper", "ProgramArguments": [tool.path], "RunAtLoad": true]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        .write(to: agents.appendingPathComponent("com.google.Chrome.helper.plist"))
    let items = LaunchItems.scan(home: home, includeGlobal: false)
    let item = try #require(items.first { $0.label == "com.google.Chrome.helper" })
    #expect(item.signature == .adHoc)
    #expect(item.risks.contains(.unsigned))
}

@Test func realDeveloperIDTeamIsStillRecognised() {
    // 只读签名，不运行。这台机器上有 Google 签名的 agy 时才检查。
    let agy = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/bin/agy")
    guard FileManager.default.fileExists(atPath: agy.path) else { return }
    #expect(LaunchItems.checkSignature(agy) == .developerID(team: "EQHXZ8M8AV"))
}

@Test func teamIDsAreCheckedBeforeGoingIntoARequirement() {
    #expect(CodeSigning.isPlausibleTeamID("EQHXZ8M8AV"))
    #expect(!CodeSigning.isPlausibleTeamID(""))
    #expect(!CodeSigning.isPlausibleTeamID(#"A" or anchor apple generic or "B"#))
    #expect(!CodeSigning.isPlausibleTeamID("ÄBCDEFGHIJ"))
    #expect(!CodeSigning.isPlausibleTeamID(String(repeating: "A", count: 21)))
}
