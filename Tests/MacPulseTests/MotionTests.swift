import Foundation
import Testing
@testable import MacPulse

/// 用户说过主窗口的读数「直接跳，生硬」：每个进度条、每个会变的读数都要跟着平滑变过去，
/// 主窗口和面板一样（valueMotion / rollingNumber / PanelMotion.value）。
@Test func everyLevelBarAnimatesToNewReadings() throws {
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/MacPulse")
    let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
    var checked = 0
    for case let file as URL in files where file.pathExtension == "swift" {
        let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
        for (index, line) in lines.enumerated() where line.contains("LevelBar(") && !line.contains("struct LevelBar") {
            let following = lines[index..<min(lines.count, index + 10)].joined(separator: "\n")
            #expect(following.contains("valueMotion(") || following.contains("PanelMotion.value("),
                    "\(file.lastPathComponent):\(index + 1) 的进度条没有动效")
            checked += 1
        }
    }
    #expect(checked >= 3)
}

/// 主窗口里会变的读数：概览的系统状态，实时监控的大数字、各核心柱子、进程列表和详细数据。
@Test func mainWindowReadingsRoll() throws {
    let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/MacPulse/Views")
    let main = try String(contentsOf: views.appendingPathComponent("MainView.swift"), encoding: .utf8)
    let monitor = try String(contentsOf: views.appendingPathComponent("MonitorView.swift"), encoding: .utf8)
    #expect(main.contains(".contentTransition(.numericText(value: value))"))
    #expect(main.contains(".rollingNumber(note)"))
    #expect(monitor.contains(".rollingNumber(value)") && monitor.contains(".rollingNumber(subtitle)"))
    #expect(monitor.contains(".rollingNumber(v)"))
    #expect(monitor.contains(".valueMotion(s.cpu.perCore"))
    #expect(monitor.contains(".valueMotion(model.processes.prefix(15).map(\\.id))"))
}

/// 减弱动态效果时读数直接变，不做动画；平时 0.4 秒减速。
@Test func readingMotionFollowsReduceMotion() {
    #expect(PanelMotion.value(reduceMotion: true) == nil)
    #expect(PanelMotion.value(reduceMotion: false) != nil)
}
