import Foundation
import Testing
@testable import MacPulse

/// 用户说过：切换到英文后左上角菜单栏还是中文。系统菜单只在启动时读语言，所以换语言后要给「重新打开」。
@Test func settingsOffersRelaunchWhenMenusAreInTheOldLanguage() throws {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/MacPulse/Views/MenuBarAndSettings.swift")
    let source = try String(contentsOf: file, encoding: .utf8)
    #expect(source.contains("if prefs.menusNeedRelaunch"))
    #expect(source.contains("Relaunch.now()"))
}

/// 重新打开：应用路径单独作为参数传，不拼进命令（路径里有空格、引号也不会出错）；等旧进程退出，最多等 20 秒。
@Test func relaunchWaitsForTheOldProcessAndQuotesNothing() {
    let path = "/Applications/Mac \"Pulse\"; rm -rf ~.app"
    let args = Relaunch.shellArguments(pid: 4242, appPath: path)
    #expect(args.count == 4)
    #expect(args[0] == "-c")
    #expect(!args[1].contains(path))
    #expect(args[1].contains("kill -0 4242"))
    #expect(args[1].contains("[ $i -gt 100 ] && exit 0"))
    #expect(args[1].hasSuffix("/usr/bin/open \"$1\""))
    #expect(args[3] == path)
}

/// 审查退回过：重新打开的脚本要等确定退出时才启动（连点、退出被拦下都不会多开）。
@Test func relaunchHelperStartsOnlyWhenQuitting() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let app = try String(contentsOf: root.appendingPathComponent("Sources/MacPulse/MacPulseApp.swift"), encoding: .utf8)
    let relaunch = try String(contentsOf: root.appendingPathComponent("Sources/MacPulse/Support/Relaunch.swift"), encoding: .utf8)
    let willTerminate = try #require(app.range(of: "func applicationWillTerminate"))
    #expect(app[willTerminate.upperBound...].contains("Relaunch.launchHelperIfRequested()"))
    let now = try #require(relaunch.range(of: "static func now()"))
    let nowBody = relaunch[now.upperBound...].prefix(200)
    #expect(!nowBody.contains("Process()"))
    #expect(nowBody.contains("!requested"))
}
