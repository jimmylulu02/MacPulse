import Testing
@testable import MacPulse

/// 主窗口被挡住时不再把读数交给它；要认得出哪个是主窗口（SwiftUI 给 Window(id: "main") 的窗口标识）。
@Test func recognisesOnlyTheMainWindowIdentifier() {
    #expect(AppModel.isMainWindowIdentifier("main"))
    #expect(AppModel.isMainWindowIdentifier("main-AppWindow-1"))
    #expect(!AppModel.isMainWindowIdentifier(nil))
    #expect(!AppModel.isMainWindowIdentifier("com_apple_SwiftUI_Settings_window"))
    #expect(!AppModel.isMainWindowIdentifier("mainly"))
}

/// 没有读数时「需要注意」里不会有由读数得出的提示（菜单栏图标在第一次采样前不报警）。
@Test func noSnapshotMeansNoSnapshotIssues() {
    #expect(AppModel.snapshotIssues(nil).isEmpty)
}
