import Foundation

/// 反馈走 GitHub Issues：报告问题和建议新功能各有一个表单（.github/ISSUE_TEMPLATE）。
enum Feedback {
    static let repository = "https://github.com/KingJamesGoat23/MacPulse"

    /// 报告问题：把应用版本和 macOS 版本先填好，用户不用自己去查。
    static func bugReportURL(appVersion: String = Feedback.appVersion,
                             systemVersion: String = Feedback.systemVersion) -> URL {
        issueURL(template: "bug_report.yml", fields: [("app-version", appVersion), ("macos-version", systemVersion)])
    }

    static func featureRequestURL() -> URL {
        issueURL(template: "feature_request.yml", fields: [])
    }

    static var allIssuesURL: URL { URL(string: repository + "/issues")! }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String
        let build = info?["CFBundleVersion"] as? String
        switch (short, build) {
        case let (s?, b?): return "\(s) (\(b))"
        case let (s?, nil): return s
        default: return "dev"
        }
    }

    static var systemVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    private static func issueURL(template: String, fields: [(String, String)]) -> URL {
        var parts = URLComponents(string: repository + "/issues/new")!
        parts.queryItems = [URLQueryItem(name: "template", value: template)]
            + fields.map { URLQueryItem(name: $0.0, value: $0.1) }
        return parts.url!
    }
}
