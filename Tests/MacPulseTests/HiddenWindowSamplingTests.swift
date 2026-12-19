import Testing
@testable import MacPulse

/// 没有读数时「需要注意」里不会有由读数得出的提示（菜单栏图标在第一次采样前不报警）。
@Test func noSnapshotMeansNoSnapshotIssues() {
    #expect(AppModel.snapshotIssues(nil).isEmpty)
}

/// 主窗口、面板都看不见时（关上、最小化、被挡住）采样放慢到至少 5 秒；任一个看得见就按设置的频率。
@MainActor
@Test func hiddenWindowsSampleAtTheBackgroundCadence() {
    let model = AppModel.shared
    let (main, panel) = (model.mainWindowVisible, model.panelVisible)
    defer { model.mainWindowVisible = main; model.panelVisible = panel }
    model.mainWindowVisible = false
    model.panelVisible = false
    #expect(model.samplingInterval >= 5)
    #expect(model.samplingInterval >= model.prefs.refreshInterval)
    model.mainWindowVisible = true
    #expect(model.samplingInterval == model.prefs.refreshInterval)
    model.mainWindowVisible = false
    model.panelVisible = true
    #expect(model.samplingInterval == model.prefs.refreshInterval)
}
