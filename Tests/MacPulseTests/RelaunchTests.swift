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
    #expect(args.count == 3)
    #expect(args[0] == "-c")
    #expect(!args[1].contains(path))
    #expect(args[1].contains("kill -0 4242"))
    #expect(args[1].contains("[ $i -gt 100 ] && exit 0"))
    #expect(args[1].hasSuffix("/usr/bin/open \"$0\""))
    #expect(args[2] == path)
}
