import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MacPulse

// 切换语言时主窗口整页按 .id 重建：旧页的收尾（onDisappear、探针离开窗口）晚于新页报「看得见」。
// 以前旧页收尾把整个窗口记成看不见，新探针又记着「已经报过看得见」不再报，
// 于是开着的主窗口停在后台节奏（5 秒一采、没有进程列表、数字不滚动）。菜单栏面板收起再打开同理。
// 这里全部用离屏窗口和假的「看不看得见」，不打开任何真窗口。

private typealias Probe = WindowVisibilityProbe.ProbeView

/// 记下每个探针最后报的票。
@MainActor
private final class Ballot {
    var votes = VisibilityVotes()
    var reports = 0
    func record(_ probe: UInt64, _ visible: Bool) {
        reports += 1
        votes.set(probe, visible: visible)
    }
}

/// 假的「窗口看不看得见」。
@MainActor
private final class Screen {
    var visible = true
}

@MainActor
private func offscreenWindow() -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless],
                          backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = NSView(frame: window.contentRect(forFrameRect: window.frame))
    return window
}

/// 让主线程上排着的事（下一轮的重看、SwiftUI 更新）跑完。用 await 让出主线程，不卡住别的测试。
@MainActor
private func settle() async {
    for _ in 0..<3 { try? await Task.sleep(for: .milliseconds(10)) }
}

/// 票按探针记：旧探针收尾只撤自己那一票。
@Test func votesAreKeptPerProbe() {
    var votes = VisibilityVotes()
    votes.set(1, visible: true)
    votes.set(2, visible: true)      // 新页出现
    votes.set(1, visible: false)     // 旧页晚到的收尾
    #expect(votes.anyVisible)
    votes.set(2, visible: false)
    #expect(!votes.anyVisible)
    votes.set(2, visible: false)     // 重复报不出错
    votes.set(3, visible: false)     // 没投过票的探针报看不见也没关系
    #expect(!votes.anyVisible && votes.visibleProbes.isEmpty)
}

/// 模型照同样的先后顺序收到报告：新探针报看得见之后旧探针才收尾，主窗口仍算看得见，面板同理。
@MainActor
@Test func aLateTeardownFromTheOldPageDoesNotHideALiveWindow() {
    let model = AppModel.shared
    let (main, panel) = (model.mainWindowVisible, model.panelVisible)
    let (old, new) = (UInt64.max - 10, UInt64.max - 11)
    defer {
        model.reportMainWindow(probe: old, visible: false); model.reportMainWindow(probe: new, visible: false)
        model.reportPanel(probe: old, visible: false); model.reportPanel(probe: new, visible: false)
        model.mainWindowVisible = main; model.panelVisible = panel
    }
    model.reportMainWindow(probe: old, visible: true)
    model.reportMainWindow(probe: new, visible: true)
    model.reportMainWindow(probe: old, visible: false)
    #expect(model.mainWindowVisible)
    model.reportMainWindow(probe: new, visible: false)
    #expect(!model.mainWindowVisible)

    model.reportPanel(probe: old, visible: true)
    model.reportPanel(probe: new, visible: true)
    model.reportPanel(probe: old, visible: false)
    #expect(model.panelVisible)
    // 面板收起：同一个探针报看不见；再打开：照实再报一次看得见（不会因为「报过了」而不报）
    model.reportPanel(probe: new, visible: false)
    #expect(!model.panelVisible)
    model.reportPanel(probe: new, visible: true)
    #expect(model.panelVisible)
}

/// 真的探针、真的（离屏）窗口：新探针进窗口之后旧探针才离开，结果仍是看得见；之后遮挡通知照样起作用。
@MainActor
@Test func probesSurviveAReplacedPage() async {
    let ballot = Ballot()
    let screen = Screen()
    let window = offscreenWindow()
    defer { window.close() }
    let old = Probe(onChange: ballot.record, windowIsVisible: { _ in screen.visible })
    window.contentView!.addSubview(old)
    #expect(ballot.votes.anyVisible)

    let new = Probe(onChange: ballot.record, windowIsVisible: { _ in screen.visible })
    window.contentView!.addSubview(new)
    #expect(old.id != new.id)
    // 旧页晚到的收尾：离开窗口、被拆掉、onDisappear 让大家重看一眼
    old.removeFromSuperview()
    WindowVisibilityProbe.dismantleNSView(old, coordinator: ())
    Probe.recheckAll()
    await settle()
    #expect(ballot.votes.visibleProbes == [new.id])

    // 被挡住、再露出来
    screen.visible = false
    NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    await settle()
    #expect(!ballot.votes.anyVisible)
    screen.visible = true
    NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    await settle()
    #expect(ballot.votes.visibleProbes == [new.id])

    // 撤票之后再来通知也不理
    WindowVisibilityProbe.dismantleNSView(new, coordinator: ())
    NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    await settle()
    #expect(!ballot.votes.anyVisible)
    new.removeFromSuperview()
}

/// 菜单栏面板收起再打开：面板内容不销毁，探针一直在同一个窗口里。
/// 收起时的 onDisappear 只让探针重看一眼；重新打开后即使 onDisappear 晚到，也照窗口真实状态记成看得见。
@MainActor
@Test func panelCloseAndReopenIsTrackedByTheSameProbe() async {
    let ballot = Ballot()
    let screen = Screen()
    let window = offscreenWindow()
    defer { window.close() }
    let probe = Probe(onChange: ballot.record, windowIsVisible: { _ in screen.visible })
    window.contentView!.addSubview(probe)
    defer { WindowVisibilityProbe.dismantleNSView(probe, coordinator: ()); probe.removeFromSuperview() }
    #expect(ballot.votes.anyVisible)

    // 收起：窗口先收起再 onDisappear
    screen.visible = false
    Probe.recheckAll()
    await settle()
    #expect(!ballot.votes.anyVisible)
    // 打开：遮挡通知报看得见
    screen.visible = true
    NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    await settle()
    #expect(ballot.votes.anyVisible)
    // 上一次收起的 onDisappear 晚到：只是重看一眼，仍是看得见
    Probe.recheckAll()
    await settle()
    #expect(ballot.votes.anyVisible)
    // 再收起、再打开，同一个探针来回报好几次
    for _ in 0..<3 {
        screen.visible = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        await settle()
        #expect(!ballot.votes.anyVisible)
        screen.visible = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        await settle()
        #expect(ballot.votes.anyVisible)
    }
}

@MainActor
@Observable
private final class PageKey {
    var chinese = true
}

/// 用 SwiftUI 自己的重建顺序：和 App 里一样整页 .id(语言) 重建，前后各换几次，主窗口一直算看得见，
/// 而且只留下一个活着的探针。窗口关上（willClose）后算看不见。
@MainActor
@Test func swiftUIRebuildKeepsTheWindowVisible() async {
    let ballot = Ballot()
    let key = PageKey()
    Probe.testingOverride = { _ in true }
    defer { Probe.testingOverride = nil }
    let window = offscreenWindow()
    let host = NSHostingView(rootView: RebuiltPage(key: key, ballot: ballot))
    host.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    await settle()
    #expect(ballot.votes.visibleProbes.count == 1)
    var seen = ballot.votes.visibleProbes
    for _ in 0..<4 {
        key.chinese.toggle()
        host.layoutSubtreeIfNeeded()
        await settle()
        #expect(ballot.votes.anyVisible)
        #expect(ballot.votes.visibleProbes.count == 1)
        seen.formUnion(ballot.votes.visibleProbes)
    }
    // 每次重建都换了新的探针
    #expect(seen.count == 5)
    window.close()
    await settle()
    #expect(!ballot.votes.anyVisible)
    window.contentView = nil
    await settle()
}

private struct RebuiltPage: View {
    let key: PageKey
    let ballot: Ballot

    var body: some View {
        Text(key.chinese ? "中文" : "English")
            .onWindowVisibilityChange { ballot.record($0, $1) }
            .id(key.chinese)
    }
}
