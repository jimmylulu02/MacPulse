import Foundation
import Testing
@testable import MacPulse
@testable import PulseCore

private func item(_ label: String, program: String?) -> LaunchItem {
    LaunchItem(label: label, plistURL: URL(fileURLWithPath: "/Users/u/Library/LaunchAgents/\(label).plist"), scope: .userAgent,
               programPath: program, programExists: program != nil, runAtLoad: true, keepAlive: false,
               signature: .unknown, risks: [])
}

private func fakeApp(_ dir: URL, _ name: String, id: String, display: String? = nil) throws -> URL {
    let app = dir.appendingPathComponent("\(name).app")
    try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
    var info: [String: Any] = ["CFBundleIdentifier": id, "CFBundleName": name]
    if let display { info["CFBundleDisplayName"] = display }
    try (info as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"))
    return app
}

@Test func helperInsideAnAppShowsTheOuterAppAndTheHelper() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-owner-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let outer = try fakeApp(dir, "Grammarly Desktop", id: "com.grammarly.ProjectLlama")
    let helper = outer.appendingPathComponent("Contents/Library/LaunchAgents/Grammarly Desktop Helper.app/Contents/MacOS/Grammarly Desktop Helper")
    let owner = LaunchItemOwnerResolver.resolve(item("com.grammarly.ProjectLlama.Shepherd", program: helper.path), appForBundleID: { _ in nil })
    #expect(owner.name == "Grammarly Desktop")
    #expect(owner.component == "Grammarly Desktop Helper")
    #expect(owner.appURL?.standardizedFileURL == outer.standardizedFileURL)
    #expect(owner.kind == .app)
    // 程序就是应用本身的可执行文件：用 Label 里应用 id 之后的部分区分
    let main = outer.appendingPathComponent("Contents/MacOS/Grammarly Desktop")
    let o2 = LaunchItemOwnerResolver.resolve(item("com.grammarly.ProjectLlama.UpdateService", program: main.path), appForBundleID: { _ in nil })
    #expect(o2.name == "Grammarly Desktop" && o2.component == "Update Service")
}

@Test func labelMatchingAnInstalledAppUsesThatAppOnlyWhenProven() {
    let chrome = URL(fileURLWithPath: "/Applications/Google Chrome.app")
    let chromeApp: (String) -> URL? = { $0 == "com.google.Chrome" ? chrome : nil }
    let chromeSigned: (URL) -> CodeIdentity = {
        $0 == chrome ? CodeIdentity(signature: .developerID(team: "EQHXZ8M8AV"), identifier: "com.google.Chrome") : .none
    }
    // 程序不见了、也没有签名可以核对：只凭 Label 不借用 Chrome 的图标和名字
    let guess = LaunchItemOwnerResolver.resolve(item("com.google.Chrome.UpdaterAgent", program: "/missing/updater"),
                                                appForBundleID: chromeApp, fileExists: { _ in false }, codeIdentity: chromeSigned)
    #expect(guess.appURL == nil && guess.kind == .vendor && !guess.verified)
    #expect(guess.name == "Google" && guess.component == "Chrome Updater Agent")
    // 程序和 Chrome 是同一个开发者签名的：认作 Chrome
    var signed = item("com.google.Chrome.UpdaterAgent", program: "/Library/Google/updater")
    signed.signature = .developerID(team: "EQHXZ8M8AV")
    let owner = LaunchItemOwnerResolver.resolve(signed, appForBundleID: chromeApp, fileExists: { _ in false }, codeIdentity: chromeSigned)
    #expect(owner.appURL == chrome && owner.kind == .app && owner.verified)
    #expect(owner.component == "Updater Agent")
}

@Test func leftoversToolsAndUnknownItemsGetReadableNames() {
    let none: (String) -> URL? = { _ in nil }
    // 没有 Label 的卸载残留（列表用文件名）：常见更新器
    let keystone = LaunchItemOwnerResolver.resolve(item("com.google.keystone.agent.plist", program: nil), appForBundleID: none)
    #expect(keystone.kind == .vendor)
    #expect(keystone.name == L("Google 软件更新", "Google Software Update"))
    // Homebrew 服务
    let pg = LaunchItemOwnerResolver.resolve(item("homebrew.mxcl.postgresql@14", program: "/opt/homebrew/opt/postgresql@14/bin/postgres"), appForBundleID: none)
    #expect(pg.name == "postgresql@14" && pg.kind == .tool)
    // 自己写的脚本
    let web = LaunchItemOwnerResolver.resolve(item("local.ccusage-web", program: "/opt/homebrew/bin/node"), appForBundleID: none)
    #expect(web.name == "ccusage-web" && web.kind == .tool)
    #expect(web.component == L("通过 node 运行", "Runs via node"))
    // 只认得出厂商
    let vendor = LaunchItemOwnerResolver.resolve(item("com.example.sync.helper", program: "/Library/Example/helper"), appForBundleID: none,
                                                 fileExists: { _ in false })
    #expect(vendor.name == "Example" && vendor.component == "sync helper" && vendor.kind == .vendor)
}

@Test func appBundlesAreFoundInPaths() {
    let r = LaunchItemOwnerResolver.appBundles(in: "/Applications/EA app.app/Contents/Applications/EABackgroundAgent.app/Contents/MacOS/EABackgroundAgent")
    #expect(r?.outer.path == "/Applications/EA app.app")
    #expect(r?.inner?.path == "/Applications/EA app.app/Contents/Applications/EABackgroundAgent.app")
    #expect(LaunchItemOwnerResolver.appBundles(in: "/opt/homebrew/bin/node") == nil)
    #expect(LaunchItemOwnerResolver.humanize("ProjectLlama.UpdateService") == "Project Llama Update Service")
}

@Test func speedAndResetTextsAreReadable() {
    #expect(Fmt.bitrate(645_865_856) == "646 Mbps")
    #expect(Fmt.bitrate(42_300_000) == "42.3 Mbps")
    #expect(Fmt.bitrate(1_250_000_000) == "1.25 Gbps")
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(Fmt.resetText(nil, now: now) == nil)
    #expect(Fmt.resetText(now.addingTimeInterval(30), now: now) == L("即将重置", "Resets soon"))
    #expect(Fmt.resetText(now.addingTimeInterval(80 * 60), now: now) == L("1 小时 20 分后重置", "Resets in 1 h 20 min"))
    #expect(Fmt.resetText(now.addingTimeInterval(25 * 60), now: now) == L("25 分钟后重置", "Resets in 25 min"))
}

@Test func tenthSectionHasNoShortcutInsteadOfCrashing() {
    #expect(AppSection.allCases.count >= 10)
    #expect(AppSection.allCases.prefix(9).allSatisfy { $0.shortcut != nil })
    #expect(AppSection.allCases.dropFirst(9).allSatisfy { $0.shortcut == nil })
}
