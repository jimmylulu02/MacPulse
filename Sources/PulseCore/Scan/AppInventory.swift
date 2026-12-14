import CoreServices
import Foundation

enum AppInventoryScan {
    private static let directoryKeys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
    private static let system = URL(fileURLWithPath: "/System")

    static func listApps(in directories: [URL], progress: ProgressHandler?) -> [InstalledApp] {
        var apps: [InstalledApp] = []
        var seen: Set<String> = []
        var bytesFound: UInt64 = 0
        for directory in directories {
            if Task.isCancelled { break }
            let root = FileTree.entryURL(directory)
            guard isDirectory(root) else { continue }
            for entry in children(of: root) {
                if Task.isCancelled { break }
                guard let values = try? entry.resourceValues(forKeys: directoryKeys),
                      values.isDirectory == true, values.isSymbolicLink != true else { continue }
                if entry.pathExtension.lowercased() == "app" {
                    collect(entry)
                } else if values.isPackage != true {
                    for candidate in children(of: entry) where candidate.pathExtension.lowercased() == "app" {
                        if Task.isCancelled { break }
                        if isDirectory(candidate) { collect(candidate) }
                    }
                }
            }
        }
        return apps.sorted {
            let names = $0.name.localizedStandardCompare($1.name)
            return names == .orderedSame ? $0.url.path < $1.url.path : names == .orderedAscending
        }

        func collect(_ url: URL) {
            let path = FileTree.resolvedURL(url)
            guard !FileTree.contains(path, in: system, includingSelf: true),
                  let bundle = Bundle(url: url),
                  bundle.bundleIdentifier?.lowercased().hasPrefix("com.apple.") != true,
                  seen.insert(path.path).inserted else { return }
            let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
                ?? url.deletingPathExtension().lastPathComponent
            progress?(ScanProgress(phase: tr("正在扫描应用", "Scanning apps"), currentPath: url.path,
                                   fractionCompleted: nil, bytesFound: bytesFound))
            let size = FileTree.allocatedSize(at: url, isCancelled: { Task.isCancelled })
            guard !Task.isCancelled else { return }
            bytesFound += size
            apps.append(InstalledApp(
                url: url, name: name, bundleIdentifier: bundle.bundleIdentifier,
                version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                size: size, lastUsed: lastUsed(at: url),
                isAppStore: FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/_MASReceipt").path)
            ))
        }
    }

    private static func lastUsed(at url: URL) -> Date? {
        guard let item = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }

    private static func children(of directory: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(directoryKeys)
        )) ?? []
    }

    private static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: directoryKeys) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    private struct LeftoverLocation {
        let directory: String
        let zh: String
        let en: String
        var kind: String { tr(zh, en) }
        let matchesBareIdentifier: Bool
        let allowsName: Bool

        init(_ directory: String, _ zh: String, _ en: String, bare: Bool = true, name: Bool = false) {
            self.directory = directory
            self.zh = zh
            self.en = en
            self.matchesBareIdentifier = bare
            self.allowsName = name
        }
    }

    private static let locations = [
        LeftoverLocation("Application Support", "应用支持文件", "Application Support", name: true),
        LeftoverLocation("Caches", "缓存", "Caches", name: true),
        LeftoverLocation("Logs", "日志", "Logs", name: true),
        LeftoverLocation("Containers", "容器", "Container"),
        LeftoverLocation("WebKit", "网页数据", "Web Data"),
        LeftoverLocation("HTTPStorages", "网页数据", "Web Data"),
        LeftoverLocation("Application Scripts", "脚本", "Scripts"),
        LeftoverLocation("Saved Application State", "窗口状态", "Window State", bare: false),
        LeftoverLocation("Cookies", "Cookie", "Cookies", bare: false),
        LeftoverLocation("Preferences", "偏好设置", "Preferences", bare: false),
        LeftoverLocation("Preferences/ByHost", "偏好设置", "Preferences", bare: false),
        LeftoverLocation("LaunchAgents", "启动项", "Launch Agent", bare: false),
        LeftoverLocation("Group Containers", "共享容器", "Group Container"),
    ]

    static func leftovers(for app: InstalledApp, library: URL) -> [AppLeftover] {
        let root = FileTree.entryURL(library)
        guard isDirectory(root) else { return [] }
        var results: [AppLeftover] = []
        var seen: Set<String> = []
        for location in locations {
            if Task.isCancelled { break }
            if app.bundleIdentifier == nil && !location.allowsName { continue }
            let directory = location.directory.split(separator: "/").reduce(Optional(root)) { parent, part in
                guard let parent else { return nil }
                let child = parent.appendingPathComponent(String(part))
                return isDirectory(child) ? child : nil
            }
            guard let directory else { continue }
            for entry in children(of: directory) {
                if Task.isCancelled { break }
                let name = entry.lastPathComponent
                let byIdentifier = app.bundleIdentifier.map { matches(name, in: location, identifier: $0) } ?? false
                let byName = location.allowsName && app.name.count >= 3 && name == app.name
                guard byIdentifier || byName, seen.insert(entry.path).inserted else { continue }
                let size = FileTree.allocatedSize(at: entry, isCancelled: { Task.isCancelled })
                guard !Task.isCancelled else { break }
                let kind = location.directory == "HTTPStorages" && entry.pathExtension == "binarycookies"
                    ? tr("Cookie", "Cookies") : location.kind
                results.append(AppLeftover(url: entry, kind: kind, size: size, matchedByName: !byIdentifier))
            }
        }
        return results.sorted {
            $0.size == $1.size ? $0.url.path < $1.url.path : $0.size > $1.size
        }
    }

    private static func matches(_ name: String, in location: LeftoverLocation, identifier: String) -> Bool {
        guard !identifier.isEmpty else { return false }
        let variant = name.hasPrefix(identifier + ".") && name.count > identifier.count + 1
        switch location.directory {
        case "Preferences/ByHost":
            return variant && name.hasSuffix(".plist") && name.count > identifier.count + ".plist".count + 1
        case "LaunchAgents":
            return variant && name.hasSuffix(".plist")
        case "Group Containers":
            return name == identifier || name.hasSuffix("." + identifier)
        default:
            return (location.matchesBareIdentifier && name == identifier) || variant
        }
    }
}
