import Foundation
import AppKit
import Security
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
    /// 所属应用是从程序本身核实过的：程序就在这个应用包里，或和应用是同一个开发者签名的。
    /// 只凭 Label 猜的不算（Label 谁都能随便写），那种情况不带 appURL，也不借用别的应用的图标和名字。
    let verified: Bool

    init(name: String, component: String?, appURL: URL?, kind: Kind, verified: Bool = false) {
        self.name = name; self.component = component; self.appURL = appURL; self.kind = kind; self.verified = verified
    }

    /// 名字加上小字，给读屏和需要一句话说清是哪一项的地方用。
    var fullName: String {
        guard let component else { return name }
        return L("\(name)（\(component)）", "\(name) (\(component))")
    }
}

/// 代码签名里能说明「这个程序是谁的」的两样：签名者和签名标识符。
struct CodeIdentity: Sendable, Hashable {
    var signature: CodeSignature
    var identifier: String?

    static let none = CodeIdentity(signature: .unknown, identifier: nil)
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

    /// 按顺序试：程序在哪个 .app 里 → Label 对应的已安装应用（要核实过）→ 常见更新器 → Homebrew/命令行工具 → 厂商名 → 整理过的 Label。
    /// 会读文件系统、LaunchServices 和代码签名，在后台线程调用。
    static func resolve(_ item: LaunchItem,
                        appForBundleID: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
                        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                        codeIdentity: (URL) -> CodeIdentity = { LaunchItemOwnerResolver.codeIdentity(at: $0) }) -> LaunchItemOwner {
        let label = cleanLabel(item.label)

        // 1. 程序在某个应用包里：取最外层的那个应用。按真实位置算：包里放一个指向 /bin/bash 的链接不算这个应用的
        if let program = item.programPath, let (outer, inner) = appBundles(in: realPath(program)), fileExists(outer.path) {
            let name = appName(outer)
            let innerName = inner.map(appName)
            let component = innerName.flatMap { $0 == name ? nil : $0 }
                ?? componentName(label: label, appBundleID: bundleIdentifier(of: outer), ownerName: name)
            return LaunchItemOwner(name: name, component: component, appURL: outer, kind: .app, verified: true)
        }

        // 2. Label 是（或以）某个已安装应用的 bundle id（开头），并且核实得了确实是这个应用的
        let parts = label.split(separator: ".").map(String.init)
        if parts.count >= 3 {
            for n in stride(from: parts.count, through: 3, by: -1) {
                let id = parts.prefix(n).joined(separator: ".")
                if let url = appForBundleID(id), belongs(item, to: url, appID: id, codeIdentity: codeIdentity) {
                    let name = appName(url)
                    let rest = parts.dropFirst(n).joined(separator: ".")
                    return LaunchItemOwner(name: name, component: rest.isEmpty ? nil : humanize(rest), appURL: url, kind: .app,
                                           verified: true)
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

    /// Label 只是一个名字，谁都能写成 com.apple.Safari.xxx。只有这些情况才算这个启动项真的属于那个应用：
    /// (a) 程序就在这个应用包里；
    /// (b) 程序和应用是同一个开发者（Team ID）签名的；
    /// (c) 两者都是 Apple 签名，并且程序的签名标识符也是这个应用的 bundle id（开头）——
    ///     否则 /bin/bash、python3 这类 Apple 自带的通用程序就能冒充 Apple 的应用。
    static func belongs(_ item: LaunchItem, to app: URL, appID: String, codeIdentity: (URL) -> CodeIdentity) -> Bool {
        if let program = item.programPath, isInside(program, bundle: app) { return true }
        switch item.signature {
        case .developerID(let team):
            // item.signature 和应用的签名都核实过 Team ID 是 Apple 证书担保的（见 CodeSigning.genuineTeam）
            return codeIdentity(app).signature == .developerID(team: team)
        case .apple:
            guard let program = item.programPath, codeIdentity(app).signature == .apple else { return false }
            let programIdentity = codeIdentity(URL(fileURLWithPath: program))
            // 程序本身此刻也得是 Apple 签名，它的签名标识符才可信
            guard programIdentity.signature == .apple, let identifier = programIdentity.identifier?.lowercased()
            else { return false }
            let id = appID.lowercased()
            return identifier == id || identifier.hasPrefix(id + ".")
        case .adHoc, .unsigned, .unknown:
            return false
        }
    }

    /// 两边都按真实位置比：包里的链接指向包外不算在包里；包内的链接（如 Versions/Current → A）照样算。
    private static func isInside(_ path: String, bundle: URL) -> Bool {
        let program = realPath(path)
        let root = realPath(bundle.path)
        return program.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// 顺着符号链接找到文件的真实位置；文件不存在时原样返回（整理过的）路径。
    static func realPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// 读一个程序或应用包的签名。签名校验不过就什么都不信（返回 .none）；不校验资源文件，大应用也很快。
    static func codeIdentity(at url: URL) -> CodeIdentity {
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(canonical as CFURL, [], &code) == errSecSuccess, let code else { return .none }
        var apple: SecRequirement?
        if SecRequirementCreateWithString("anchor apple" as CFString, [], &apple) != errSecSuccess { apple = nil }
        let validity = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), apple)
        guard validity == errSecSuccess || validity == errSecCSReqFailed else { return .none }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any]
        else { return .none }
        let identifier = dict[kSecCodeInfoIdentifier as String] as? String
        if validity == errSecSuccess, apple != nil { return CodeIdentity(signature: .apple, identifier: identifier) }
        // 临时签名可以随便填 Team ID；只有 Apple 签发的证书担保过的 Team ID 才算数
        if CodeSigning.isAdHoc(dict) { return CodeIdentity(signature: .adHoc, identifier: identifier) }
        if let team = CodeSigning.genuineTeam(of: code, info: dict) {
            return CodeIdentity(signature: .developerID(team: team), identifier: identifier)
        }
        return CodeIdentity(signature: .unknown, identifier: identifier)
    }

    /// 一组启动项各自属于谁。同一个分组（当前用户 / 所有用户 / 系统后台服务）里两行读起来一模一样时，
    /// 在小字后面补上 Label 里能区分它们的那一段。
    static func resolveAll(_ items: [LaunchItem], resolve: (LaunchItem) -> LaunchItemOwner) -> [String: LaunchItemOwner] {
        var owners: [String: LaunchItemOwner] = [:]
        for item in items { owners[item.id] = resolve(item) }
        return disambiguated(owners, items: items)
    }

    static func disambiguated(_ owners: [String: LaunchItemOwner], items: [LaunchItem]) -> [String: LaunchItemOwner] {
        struct Key: Hashable { let scope: LaunchItemScope; let name: String; let component: String? }
        var groups: [Key: [LaunchItem]] = [:]
        var seen: Set<String> = []
        for item in items where seen.insert(item.id).inserted {
            guard let o = owners[item.id] else { continue }
            groups[Key(scope: item.scope, name: o.name, component: o.component), default: []].append(item)
        }
        var result = owners
        for group in groups.values where group.count > 1 {
            let labels = group.map { cleanLabel($0.label).split(separator: ".").map(String.init) }
            let shortest = labels.map(\.count).min() ?? 0
            // 大家共有的结尾（例如都以 .agent 结尾）不用来区分
            var common = 0
            while common < shortest, Set(labels.map { $0[$0.count - 1 - common] }).count == 1 { common += 1 }
            // 从结尾往前多取几段，直到每一行都不一样
            let longest = labels.map(\.count).max() ?? 0
            var k = common + 1
            while k < longest, Set(labels.map { Array($0.suffix(k)) }).count < labels.count { k += 1 }
            var tails: [String] = labels.map { comps in
                let tail = humanize(comps.suffix(k).dropLast(common).joined(separator: "."))
                return tail.isEmpty ? humanize(comps.joined(separator: ".")) : tail
            }
            // 整理后仍读起来一样（Label 完全一样，或 FooBar 和 Foo_Bar 都读作 Foo Bar）：这几行改用文件名。
            // 同一分组的文件在同一个文件夹里，文件名不会重复；换上的文件名又和别的行撞上，就把那行也换掉。
            var byFileName = Array(repeating: false, count: group.count)
            while true {
                var counts: [String: Int] = [:]
                for tail in tails { counts[tail, default: 0] += 1 }
                let clashing = tails.indices.filter { !byFileName[$0] && counts[tails[$0], default: 0] > 1 }
                if clashing.isEmpty { break }
                for i in clashing {
                    tails[i] = group[i].plistURL.deletingPathExtension().lastPathComponent
                    byFileName[i] = true
                }
            }
            for (item, tail) in zip(group, tails) {
                guard let owner = owners[item.id] else { continue }
                let component = owner.component.map { L("\($0)（\(tail)）", "\($0) (\(tail))") } ?? tail
                result[item.id] = LaunchItemOwner(name: owner.name, component: component, appURL: owner.appURL,
                                                  kind: owner.kind, verified: owner.verified)
            }
        }
        // 补上的后缀可能正好和另一组的小字一样（例如「Foo」+「alpha」和本来就叫「Foo / alpha」的一行）。
        // 同一分组里整行读起来还一样的，都改成原来的小字加文件名。
        struct Shown: Hashable { let scope: LaunchItemScope; let text: String }
        var shown: [Shown: [LaunchItem]] = [:]
        seen = []
        for item in items where seen.insert(item.id).inserted {
            guard let o = result[item.id] else { continue }
            shown[Shown(scope: item.scope, text: o.fullName), default: []].append(item)
        }
        for clash in shown.values where clash.count > 1 {
            for item in clash {
                guard let original = owners[item.id] else { continue }
                let file = item.plistURL.deletingPathExtension().lastPathComponent
                let component = original.component.map { L("\($0)（\(file)）", "\($0) (\(file))") } ?? file
                result[item.id] = LaunchItemOwner(name: original.name, component: component, appURL: original.appURL,
                                                  kind: original.kind, verified: original.verified)
            }
        }
        // 最后再查一遍：还有读起来一样的行，小字直接写 plist 的完整路径（路径一定不同）
        var final: [Shown: [LaunchItem]] = [:]
        seen = []
        for item in items where seen.insert(item.id).inserted {
            guard let o = result[item.id] else { continue }
            final[Shown(scope: item.scope, text: o.fullName), default: []].append(item)
        }
        for clash in final.values where clash.count > 1 {
            for item in clash {
                guard let o = result[item.id] else { continue }
                result[item.id] = LaunchItemOwner(name: o.name, component: item.plistURL.path, appURL: o.appURL,
                                                  kind: o.kind, verified: o.verified)
            }
        }
        return result
    }

    /// 什么时候在行里写出程序路径：有风险的、或者没能核实属于哪个应用的，都要让人看到它实际运行的是什么。
    static func showsProgramPath(_ item: LaunchItem, owner: LaunchItemOwner) -> Bool {
        !item.risks.isEmpty || !owner.verified || owner.appURL == nil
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
