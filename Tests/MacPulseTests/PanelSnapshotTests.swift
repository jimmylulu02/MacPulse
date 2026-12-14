import Foundation
import SwiftUI
import Testing
@testable import MacPulse
@testable import PulseCore

/// 手动检查：MP_SNAPSHOT=<输出目录> swift test --filter panelSnapshots
/// 用这台 Mac 上真实的 Codex、Gemini 额度把菜单栏面板的「AI 额度」页画成图片（Claude 用示例数据，避免弹钥匙串）。
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["MP_SNAPSHOT"] != nil))
func panelSnapshots() async throws {
    let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MP_SNAPSHOT"]!)
    let reader = AIQuotaReader()
    let now = Date()
    let claude = AIQuota(provider: .claude, windows: [
        QuotaWindow(kind: .fiveHour, remainingFraction: 0.18, resetsAt: now.addingTimeInterval(95 * 60)),
        QuotaWindow(kind: .weekly, remainingFraction: 0.62, resetsAt: now.addingTimeInterval(4 * 86400)),
    ], asOf: now, plan: "max")
    let model = AppModel.shared
    model.ai.setResults([.claude: .success(claude), .codex: await reader.codex(), .gemini: await reader.gemini()], at: now)
    for chinese in [true, false] {
        PulseLanguage.isChinese = chinese
        let view = AIQuotaList().environment(model).padding(14).frame(width: 320).background(Color(nsColor: .windowBackgroundColor))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        try png.write(to: out.appendingPathComponent(chinese ? "ai_zh.png" : "ai_en.png"))
    }
    // 主窗口「实时监控」页，假装是没有电池的台式机：开机时长、温度只应出现一次。
    // 放在画菜单栏面板之前：面板一出现就会在后台采样，采样结果（带电池）可能把这里的假数据盖掉。
    await model.sampleNow()
    var desktop = try #require(model.snapshot)
    desktop.battery = nil
    model.snapshot = desktop
    PulseLanguage.isChinese = true
    do {
        let host = NSHostingView(rootView: MonitorView().environment(model).environment(Prefs.shared)
            .frame(width: 1000, height: 1100).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 1100), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: 1000, height: 1100)
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(model.snapshot?.battery == nil, "截图前假数据被真实读数盖掉了")
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: out.appendingPathComponent("monitor_desktop_zh.png"))
    }

    // 菜单栏面板首页：用 AppKit 离屏窗口画，进度条和按钮也能画出来
    // 和真实 App 一样当成面板已打开：这样才会取进程列表，CPU 占用要两次读数才比得出来
    model.panelVisible = true
    defer { model.panelVisible = false }
    await model.sampleNow()
    try? await Task.sleep(for: .seconds(1.2))
    await model.sampleNow()
    // 面板要真的有「CPU 占用最高」的数据，不然截图里这一段是空的也看不出来
    #expect(!model.panelProcesses.isEmpty)
    for (chinese, dark) in [(true, true), (false, true), (true, false), (false, false)] {
        PulseLanguage.isChinese = chinese
        model.panelPage = .status
        let host = NSHostingView(rootView: MenuBarPanel().environment(model).environment(Prefs.shared)
            .background(Color(nsColor: .windowBackgroundColor)))
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let name = (chinese ? "panel_zh" : "panel_en") + (dark ? "" : "_light") + ".png"
        try png.write(to: out.appendingPathComponent(name))
    }

}
