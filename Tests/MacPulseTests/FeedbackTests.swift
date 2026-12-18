import Foundation
import Testing
@testable import MacPulse

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// 用户要求：设置里能直接点链接去 GitHub 反馈问题和新功能。
@Test func feedbackLinksOpenTheRightIssueForms() throws {
    let bug = Feedback.bugReportURL(appVersion: "1.0 (1)", systemVersion: "26.2.1")
    let parts = try #require(URLComponents(url: bug, resolvingAgainstBaseURL: false))
    #expect(bug.absoluteString.hasPrefix("https://github.com/KingJamesGoat23/MacPulse/issues/new?"))
    let query = Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    #expect(query == ["template": "bug_report.yml", "app-version": "1.0 (1)", "macos-version": "26.2.1"])
    #expect(Feedback.featureRequestURL().absoluteString
            == "https://github.com/KingJamesGoat23/MacPulse/issues/new?template=feature_request.yml")
}

/// 链接里的模板名和预填字段必须真的存在，否则 GitHub 打开的是空白表单。
@Test func feedbackTemplatesExistWithThePrefilledFields() throws {
    let dir = root.appendingPathComponent(".github/ISSUE_TEMPLATE")
    let bug = try String(contentsOf: dir.appendingPathComponent("bug_report.yml"), encoding: .utf8)
    #expect(bug.contains("id: app-version") && bug.contains("id: macos-version"))
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("feature_request.yml").path))
    let settings = try String(contentsOf: root.appendingPathComponent("Sources/MacPulse/Views/MenuBarAndSettings.swift"), encoding: .utf8)
    #expect(settings.contains("Feedback.bugReportURL()") && settings.contains("Feedback.featureRequestURL()"))
}
