import Foundation
import AppKit
import PulseCore

/// 启动项属于哪个应用。「启动项」页用它显示图标和名字，而不是 com.xxx.yyy 这种原始名字。
struct LaunchItemOwner: Sendable, Hashable {
    enum Kind: Sendable, Hashable {
        case app        // 找到了所属的应用（可以取图标）
        case vendor     // 知道是哪家公司的，但没有对应的应用
        case tool       // 命令行工具、Homebrew 服务
        case unknown
    }

    /// 大字：应用名、厂商名或整理过的名字。
    let name: String
    /// 小字：具体是哪个后台程序；和 name 一样或说不清时为 nil。
    let component: String?
    /// 所属应用的位置，取图标用。
    let appURL: URL?
    let kind: Kind
}

enum LaunchItemOwnerResolver {
    /// 常见的、没有对应应用包的后台程序（更新器居多）。按前缀匹配 Label。
    static let known: [(prefix: String, zh: String, en: String)] = [
        ("com.google.keystone", "Google 软件更新", "Google Software Update"),
        ("com.google.GoogleUpdater", "Google 更新程序", "Google Updater"),
        ("com.microsoft.update", "Microsoft 自动更新", "Microsoft AutoUpdate"),
        ("com.microsoft.autoupdate", "Microsoft 自动更新", "Microsoft AutoUpdate"),
        ("com.adobe.ARMDC", "Adobe Acrobat 更新", "Adobe Acrobat Updater"),
        ("com.adobe.acc", "Adobe Creative Cloud", "Adobe Creative Cloud"),
        ("com.adobe.ccxprocess", "Adobe Creative Cloud", "Adobe Creative Cloud"),
        ("com.adobe.AdobeCreativeCloud", "Adobe Creative Cloud", "Adobe Creative Cloud"),
    ]

    /// 反向域名常见的开头，用来从 Label 里认出厂商名。
    private static let reverseDNSRoots: Set<String> = ["com", "org", "net", "io", "co", "us", "de", "cn", "app", "dev", "me", "ai"]

    /// 按顺序试：程序在哪个 .app 里 → Label 对应的已安装应用 → 常见更新器 → Homebrew/命令行工具 → 厂商名 → 整理过的 Label。
    /// 会读文件系统和 LaunchServices，在后台线程调用。
    static func resolve(_ item: LaunchItem,
                        appForBundleID: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
                        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> LaunchItemOwner {
        let label = cleanLabel(item.label)

        // 1. 程序在某个应用包里：取最外层的那个应用
        if let program = item.programPath, let (outer, inner) = appBundles(in: program), fileExists(outer.path) {
            let name = appName(outer)
            let innerName = inner.map(appName)
            let component = innerName.flatMap { $0 == name ? nil : $0 }
                ?? componentName(label: label, appBundleID: bundleIdentifier(of: outer), ownerName: name)
            return LaunchItemOwner(name: name, component: component, appURL: outer, kind: .app)
        }

        // 2. Label 是（或以）某个已安装应用的 bundle id（开头）
        let parts = label.split(separator: ".").map(String.init)
        if parts.count >= 3 {
            for n in stride(from: parts.count, through: 3, by: -1) {
                let id = parts.prefix(n).joined(separator: ".")
                if let url = appForBundleID(id) {
                    let name = appName(url)
                    let rest = parts.dropFirst(n).joined(separator: ".")
                    return LaunchItemOwner(name: name, component: rest.isEmpty ? nil : humanize(rest), appURL: url, kind: .app)
                }
            }
        }

        // 3. 常见更新器
        if let hit = known.first(where: { label.lowercased().hasPrefix($0.prefix.lowercased()) }) {
            let rest = String(label.dropFirst(hit.prefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return LaunchItemOwner(name: L(hit.zh, hit.en), component: rest.isEmpty ? nil : humanize(rest), appURL: nil, kind: .vendor)
        }

        // 4. Homebrew 服务、命令行工具
        if label.hasPrefix("homebrew.mxcl.") {
            return LaunchItemOwner(name: String(label.dropFirst("homebrew.mxcl.".count)),
                                   component: L("Homebrew 服务", "Homebrew service"), appURL: nil, kind: .tool)
        }
        if let program = item.programPath, isCommandLineTool(program) {
            let tool = URL(fileURLWithPath: program).lastPathComponent
            let name = readableName(label)
            return LaunchItemOwner(name: name, component: tool == name ? nil : L("通过 \(tool) 运行", "Runs via \(tool)"),
                                   appURL: nil, kind: .tool)
        }

        // 5. 从 Label 里认出厂商
        if parts.count >= 3, reverseDNSRoots.contains(parts[0].lowercased()) {
            let vendor = parts[1].first?.isUppercase == true ? parts[1] : parts[1].prefix(1).uppercased() + parts[1].dropFirst()
            return LaunchItemOwner(name: vendor, component: humanize(parts.dropFirst(2).joined(separator: ".")), appURL: nil, kind: .vendor)
        }

        // 6. 实在认不出：整理一下 Label
        return LaunchItemOwner(name: readableName(label), component: nil, appURL: nil, kind: .unknown)
    }

    /// 没有 Label 的 plist 在列表里用的是文件名，去掉 .plist。
    static func cleanLabel(_ label: String) -> String {
        label.hasSuffix(".plist") ? String(label.dropLast(".plist".count)) : label
    }

    /// 路径里最外层和最里层的 .app（只有一层时 inner 为 nil）。
    static func appBundles(in path: String) -> (outer: URL, inner: URL?)? {
        let comps = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        let indices = comps.indices.filter { comps[$0].lowercased().hasSuffix(".app") }
        guard let first = indices.first, let last = indices.last else { return nil }
        func url(upTo i: Int) -> URL { URL(fileURLWithPath: NSString.path(withComponents: Array(comps[...i]))) }
        return (url(upTo: first), last == first ? nil : url(upTo: last))
    }

    static func appName(_ url: URL) -> String {
        let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
        if let n = info?["CFBundleDisplayName"] as? String, !n.isEmpty { return n }
        if let n = info?["CFBundleName"] as? String, !n.isEmpty { return n }
        let file = url.lastPathComponent
        return file.lowercased().hasSuffix(".app") ? String(file.dropLast(4)) : file
    }

    private static func bundleIdentifier(of url: URL) -> String? {
        (NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any])?["CFBundleIdentifier"] as? String
    }

    /// 同一个应用的几个后台程序靠这个区分：Label 去掉应用的 bundle id 后剩下的部分。
    private static func componentName(label: String, appBundleID: String?, ownerName: String) -> String? {
        if let id = appBundleID, label.lowercased().hasPrefix(id.lowercased() + ".") {
            return humanize(String(label.dropFirst(id.count + 1)))
        }
        let last = label.split(separator: ".").last.map(String.init) ?? label
        let text = humanize(last)
        return text.caseInsensitiveCompare(ownerName) == .orderedSame ? nil : text
    }

    private static func isCommandLineTool(_ path: String) -> Bool {
        ["/opt/homebrew/", "/usr/local/", "/usr/bin/", "/bin/", "/usr/sbin/"].contains { path.hasPrefix($0) }
            || path.contains("/.local/bin/") || path.contains("/node_modules/")
    }

    /// 去掉 local. / com.xxx. 这类前缀，让名字好读一点。
    static func readableName(_ label: String) -> String {
        var parts = label.split(separator: ".").map(String.init)
        if parts.count >= 2, parts[0].lowercased() == "local" { parts.removeFirst() }
        if parts.count >= 3, reverseDNSRoots.contains(parts[0].lowercased()) { parts.removeFirst(2) }
        return humanize(parts.joined(separator: "."))
    }

    /// "ProjectLlama.UpdateService" → "ProjectLlama Update Service"；"keystone.agent" → "keystone agent"。
    static func humanize(_ text: String) -> String {
        var out = ""
        var previous: Character?
        for ch in text {
            if ch == "." || ch == "_" {
                out.append(" ")
            } else {
                if ch.isUppercase, let p = previous, p.isLowercase { out.append(" ") }
                out.append(ch)
            }
            previous = ch
        }
        return out.split(separator: " ").joined(separator: " ")
    }
}
