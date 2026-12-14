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
}
