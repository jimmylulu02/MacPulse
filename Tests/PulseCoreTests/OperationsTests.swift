import Foundation
import Security
import Testing
@testable import PulseCore

private func writeLaunchPlist(_ value: [String: Any], to url: URL) throws {
    let data = try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
    try data.write(to: url)
}

@Test func launchItemsParseAndSortByRisk() async throws {
    let manager = FileManager.default
    let home = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let agents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    try manager.createDirectory(at: agents, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: home) }

    let hidden = home.appendingPathComponent(".tools", isDirectory: true)
    try manager.createDirectory(at: hidden, withIntermediateDirectories: true)
    let script = hidden.appendingPathComponent("helper")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: script)
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let missingPath = "/private/tmp/\(UUID().uuidString)/missing"

    try writeLaunchPlist(["Label": "00.safe", "Program": "/usr/bin/true",
                          "ProgramArguments": [missingPath], "KeepAlive": false],
                         to: agents.appendingPathComponent("safe.plist"))
    try writeLaunchPlist(["Label": "a.missing", "ProgramArguments": [missingPath], "RunAtLoad": true,
                          "KeepAlive": ["SuccessfulExit": false]],
                         to: agents.appendingPathComponent("missing.plist"))
    try writeLaunchPlist(["ProgramArguments": [script.path], "KeepAlive": true],
                         to: agents.appendingPathComponent("b.hidden.plist"))
    try Data("invalid plist".utf8).write(to: agents.appendingPathComponent("broken.plist"))

    let items = await LaunchItemScanner.scan(home: home, includeGlobal: false)
    #expect(items.map(\.label) == ["a.missing", "b.hidden.plist", "00.safe"])
    #expect(items.allSatisfy { $0.scope == .userAgent })

    let missing = try #require(items.first { $0.label == "a.missing" })
    #expect(missing.programPath == missingPath)
    #expect(!missing.programExists)
    #expect(missing.runAtLoad)
    #expect(missing.keepAlive)
    #expect(missing.signature == .unknown)
    #expect(missing.risks.contains(.missingExecutable))
    #expect(missing.risks.contains { if case .suspiciousLocation = $0 { true } else { false } })

    let unsigned = try #require(items.first { $0.label == "b.hidden.plist" })
    #expect(unsigned.programExists)
    #expect(!unsigned.runAtLoad)
    #expect(unsigned.keepAlive)
    #expect(unsigned.signature == .unsigned)
    #expect(unsigned.risks.contains(.unsigned))
    #expect(unsigned.risks.contains { if case .suspiciousLocation = $0 { true } else { false } })

    let safe = try #require(items.first { $0.label == "00.safe" })
    #expect(safe.programPath == "/usr/bin/true")
    #expect(safe.programExists)
    #expect(!safe.keepAlive)
    // Exercise the expected result for the platform trust verdict, including a denied trust lookup.
    var code: SecStaticCode?
    let appleBinary = URL(fileURLWithPath: "/usr/bin/true")
    try #require(SecStaticCodeCreateWithPath(appleBinary as CFURL, [], &code) == errSecSuccess)
    let staticCode = try #require(code)
    var requirement: SecRequirement?
    try #require(SecRequirementCreateWithString("anchor apple" as CFString, [], &requirement) == errSecSuccess)
    let anchor = try #require(requirement)
    let validity = SecStaticCodeCheckValidity(staticCode, SecCSFlags(rawValue: kSecCSDoNotValidateResources), anchor)
    let untrusted: OSStatus = -2147409622 // CSSMERR_TP_NOT_TRUSTED
    try #require(validity == errSecSuccess || validity == untrusted || validity == errSecNotTrusted,
                 "Security 验证返回 \(validity)")
    #expect(safe.signature == (validity == errSecSuccess ? .apple : .unknown))
    #expect(safe.risks.isEmpty)
}

@Test func securityQueriesParseKnownStatuses() {
    #expect(SecurityChecks.Query.sip.parse("System Integrity Protection status: enabled.") == true)
    #expect(SecurityChecks.Query.sip.parse("System Integrity Protection status: disabled.") == false)
    #expect(SecurityChecks.Query.gatekeeper.parse("assessments enabled") == true)
    #expect(SecurityChecks.Query.gatekeeper.parse("assessments disabled") == false)
    #expect(SecurityChecks.Query.fileVault.parse("FileVault is On.") == true)
    #expect(SecurityChecks.Query.fileVault.parse("FileVault is Off.") == false)
    #expect(SecurityChecks.Query.firewall.parse("Firewall is enabled. (State = 1)") == true)
    #expect(SecurityChecks.Query.firewall.parse("Firewall is disabled. (State = 0)") == false)
    #expect(SecurityChecks.Query.fileVault.parse("Error: Unknown volume or device specifier: '/'.") == nil)
}

@Test func fullDiskAccessProbeFallsBackWhenDatabaseIsMissing() throws {
    let manager = FileManager.default
    let home = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let safari = home.appendingPathComponent("Library/Safari", isDirectory: true)
    try manager.createDirectory(at: safari, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: home) }
    #expect(SecurityChecks.hasFullDiskAccess(home: home))

    let tcc = home.appendingPathComponent("Library/Application Support/com.apple.TCC", isDirectory: true)
    try manager.createDirectory(at: tcc, withIntermediateDirectories: true)
    try manager.removeItem(at: safari)
    let database = tcc.appendingPathComponent("TCC.db")
    #expect(!SecurityChecks.hasFullDiskAccess(home: home))
    try Data([1]).write(to: database)
    #expect(SecurityChecks.hasFullDiskAccess(home: home))
}

@Test func commandRunnerDrainsCombinedOutputAndReturnsOnTimeout() async {
    let combined = SystemCommand(executable: "/bin/sh", arguments: [
        "-c", "printf 'out\\n'; printf 'err\\n' >&2; /usr/bin/head -c 100000 /dev/zero",
    ])
    let output = await combined.run(timeout: 5)
    #expect(output.succeeded)
    #expect(output.output.hasPrefix("out\nerr\n"))
    #expect(output.output.utf8.count == 64 * 1024)

    let slow = SystemCommand(executable: "/bin/sleep", arguments: ["3"])
    let clock = ContinuousClock()
    let start = clock.now
    let timeout = await slow.run(timeout: 0.1)
    #expect(!timeout.succeeded)
    #expect(timeout.output == "命令执行超时")
    #expect(clock.now - start < .seconds(2))
}

@Test func maintenanceCommandArgumentsAndEscaping() {
    let expectedAdmin: [(MaintenanceTask, String)] = [
        (.flushDNS, "/usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder"),
        (.freeMemory, "/usr/sbin/purge"),
        (.reindexSpotlight, "/usr/bin/mdutil -E /"),
    ]
    for (task, shell) in expectedAdmin {
        let command = MaintenanceCommands.command(for: task)
        #expect(command.executable == "/usr/bin/osascript")
        #expect(command.arguments == ["-e", "do shell script \"\(shell)\" with administrator privileges"])
    }

    let escaped = MaintenanceCommands.administratorCommand(#"printf "a\b""#)
    #expect(escaped.arguments == ["-e", #"do shell script "printf \"a\\b\"" with administrator privileges"#])

    let rebuild = MaintenanceCommands.command(for: .rebuildLaunchServices)
    let coreServices = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks"
    #expect(rebuild.executable == coreServices + "/LaunchServices.framework/Versions/A/Support/lsregister")
    #expect(rebuild.arguments == ["-kill", "-r", "-domain", "local", "-domain", "system", "-domain", "user"])

    let verify = MaintenanceCommands.command(for: .verifyStartupDisk)
    #expect(verify.executable == "/usr/sbin/diskutil")
    #expect(verify.arguments == ["verifyVolume", "/"])
}

@Test func launchctlPrintPathIsParsedFromFirstPathLine() {
    let output = "gui/501/com.example.agent = {\n\tactive count = 1\n\tpath = /Users/me/Library/LaunchAgents/com.example.agent.plist\n\tstate = running\n\tendpoints = {\n\t\tpath = /tmp/other\n\t}\n}"
    #expect(LaunchItems.loadedPlistPath(fromLaunchctlPrint: output) == "/Users/me/Library/LaunchAgents/com.example.agent.plist")
    #expect(LaunchItems.loadedPlistPath(fromLaunchctlPrint: "Could not find service") == nil)
}

@Test func launchAgentLabelsAreValidatedBeforeBootout() {
    #expect(LaunchItems.isValidLabel("com.adobe.ccxprocess"))
    #expect(LaunchItems.isValidLabel("local.ccusage-web"))
    #expect(!LaunchItems.isValidLabel(""))
    #expect(!LaunchItems.isValidLabel("com.apple.Finder/../x"))
    #expect(LaunchItems.isValidLabel("homebrew.mxcl.postgresql@14"))
    #expect(LaunchItems.isValidLabel("a b"))
    #expect(!LaunchItems.isValidLabel("bad\nlabel"))
}

@Test func sessionCriticalProcessesCannotBeTerminated() {
    #expect(ProcessControl.isCritical(executablePath: "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"))
    #expect(!ProcessControl.isCritical(executablePath: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"))
    #expect(!ProcessControl.isCritical(executablePath: nil))
}

@Test func launchAgentLabelIsReadFromPlist() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-label-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let plist = dir.appendingPathComponent("com.example.agent.plist")
    try (["Label": "com.example.agent"] as NSDictionary).write(to: plist)
    #expect(LaunchItems.plistLabel(at: plist) == "com.example.agent")
    // 同一路径被写成了别的启动项
    try (["Label": "com.other.agent"] as NSDictionary).write(to: plist)
    #expect(LaunchItems.plistLabel(at: plist) != "com.example.agent")
    #expect(LaunchItems.plistLabel(at: dir.appendingPathComponent("missing.plist")) == nil)
}

@Test func labellessLaunchAgentStillMatchesItsListing() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-nolabel-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let plist = dir.appendingPathComponent("leftover.plist")
    try (["ProgramArguments": ["/nonexistent/tool"]] as NSDictionary).write(to: plist)
    // 列表按文件名显示；移除时按同一规则核对，能对上
    let label = LaunchItems.listedLabel(of: plist, settings: ["ProgramArguments": ["/nonexistent/tool"]])
    #expect(label == "leftover.plist")
    let item = LaunchItem(label: label, plistURL: plist, scope: .userAgent, programPath: "/nonexistent/tool",
                          programExists: false, runAtLoad: false, keepAlive: false, signature: .unknown, risks: [.missingExecutable])
    #expect(LaunchItems.labelStillMatches(item))
    #expect(LaunchItems.plistLabel(at: plist) == nil)
    // 同一路径被写成了带 Label 的别的启动项：对不上
    try (["Label": "com.other.agent"] as NSDictionary).write(to: plist)
    #expect(!LaunchItems.labelStillMatches(item))
}
