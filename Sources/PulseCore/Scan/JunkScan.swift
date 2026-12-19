import Darwin
import Foundation

struct JunkScan {
    private static let browsers: [(path: String, name: String)] = [
        ("Library/Caches/Google/Chrome", "Google Chrome"),
        ("Library/Caches/Microsoft Edge", "Microsoft Edge"),
        ("Library/Caches/BraveSoftware", "Brave"),
        ("Library/Caches/Firefox", "Firefox"),
        ("Library/Caches/company.thebrowser.Browser", "Arc"),
        ("Library/Caches/com.operasoftware.Opera", "Opera"),
        ("Library/Caches/Vivaldi", "Vivaldi"),
    ]
    private static let developerCaches = [
        "Library/Caches/Homebrew", ".npm/_cacache", "Library/Caches/Yarn",
        "Library/Caches/pip", ".cache/pip", "Library/Caches/go-build", ".gradle/caches",
        "Library/Caches/org.swift.swiftpm", "Library/Caches/CocoaPods", ".cargo/registry/cache",
    ]
    private static let xcodeDirectories = [
        "Library/Developer/Xcode/DerivedData", "Library/Developer/CoreSimulator/Caches",
        "Library/Caches/com.apple.dt.Xcode",
    ]
    private static let reservedCacheNames = Set(
        (browsers.map(\.path) + developerCaches + xcodeDirectories).compactMap { path -> String? in
            let components = path.split(separator: "/")
            guard components.count >= 3, components[0] == "Library", components[1] == "Caches" else {
                return nil
            }
            return components[2].lowercased()
        }
    )
    private static let installerExtensions: Set<String> = ["dmg", "pkg", "mpkg", "xip"]
    private static let typeKeys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey]
    private static let itemKeys = typeKeys.union([
        .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey,
    ])
    private static let categoryOrder: [JunkCategory] = [
        .browserCaches, .developerCaches, .xcodeJunk, .userCaches, .userLogs, .installerFiles, .trash,
    ]

    let home: URL
    let progress: ProgressHandler?
    private var issues: Set<ScanIssue> = []
    private var filesVisited = 0
    private var bytesFound: UInt64 = 0

    init(home: URL, progress: ProgressHandler?) {
        self.home = home
        self.progress = progress
    }

    mutating func scan(categories: Set<JunkCategory>) -> JunkScanResult {
        var items: [JunkItem] = []
        for category in Self.categoryOrder where categories.contains(category) {
            guard !Task.isCancelled else { break }
            report(category, path: home.appendingPathComponent(startPath(for: category)).path)
            let candidates = candidates(for: category)
            var categoryItems: [JunkItem] = []
            for (url, name) in candidates {
                guard !Task.isCancelled else { break }
                if let item = measure(url, name: name, category: category) {
                    categoryItems.append(item)
                }
            }
            categoryItems.sort {
                $0.size == $1.size ? $0.url.path < $1.url.path : $0.size > $1.size
            }
            items.append(contentsOf: categoryItems)
        }
        return JunkScanResult(items: items, issues: issues.sorted { $0.path < $1.path })
    }

    private func startPath(for category: JunkCategory) -> String {
        switch category {
        case .browserCaches, .userCaches: return "Library/Caches"
        case .developerCaches: return ""
        case .xcodeJunk: return "Library/Developer"
        case .userLogs: return "Library/Logs"
        case .installerFiles: return "Downloads"
        case .trash: return ".Trash"
        }
    }

    private mutating func candidates(for category: JunkCategory) -> [(URL, String?)] {
        switch category {
        case .browserCaches:
            return Self.browsers.compactMap { browser in
                directory(browser.path, category: category).map { ($0, browser.name) }
            }
        case .developerCaches:
            return Self.developerCaches.compactMap { directory($0, category: category).map { ($0, nil) } }
        case .xcodeJunk:
            var folders: [URL] = Self.xcodeDirectories.compactMap { directory($0, category: category) }
            for path in ["Library/Developer/Xcode/iOS DeviceSupport", "Library/Developer/Xcode/watchOS DeviceSupport"] {
                folders += children(path, category: category).filter { url in
                    let values = metadata(url, category: category)
                    return values?.isDirectory == true && values?.isSymbolicLink != true
                }
            }
            return folders.map { ($0, nil) }
        case .userCaches:
            return children("Library/Caches", category: category).filter { url in
                let name = url.lastPathComponent.lowercased()
                return !name.hasPrefix("com.apple.") && name != "cloudkit" && name != "com.macpulse.app"
                    && !Self.reservedCacheNames.contains(name)
            }.map { ($0, nil) }
        case .userLogs:
            return children("Library/Logs", category: category)
                .filter { $0.lastPathComponent.caseInsensitiveCompare("MacPulse") != .orderedSame }
                .map { ($0, nil) }
        case .installerFiles:
            return installers().map { ($0, nil) }
        case .trash:
            return children(".Trash", category: category).map { ($0, nil) }
        }
    }

    private mutating func installers() -> [URL] {
        var files: [URL] = []
        for entry in children("Downloads", category: .installerFiles) {
            guard !Task.isCancelled else { break }
            guard let values = metadata(entry, category: .installerFiles), values.isSymbolicLink != true else {
                continue
            }
            // .app、.mpkg 这类包当成一个整体，不进去翻里面的安装文件；目录形式的 .pkg/.mpkg 本身算一个安装包
            if values.isDirectory == true, values.isPackage == true {
                if Self.installerExtensions.contains(entry.pathExtension.lowercased()) { files.append(entry) }
            } else if values.isDirectory == true {
                for child in children(of: entry, category: .installerFiles) {
                    guard !Task.isCancelled else { break }
                    guard Self.installerExtensions.contains(child.pathExtension.lowercased()),
                          let childValues = metadata(child, category: .installerFiles),
                          childValues.isRegularFile == true, childValues.isSymbolicLink != true else { continue }
                    files.append(child)
                }
            } else if values.isRegularFile == true, Self.installerExtensions.contains(entry.pathExtension.lowercased()) {
                files.append(entry)
            }
        }
        return files
    }

    // Each component must be a directory in its own right. A fixed path such as
    // Caches/Google/Chrome must never enumerate through a symlink at Caches or Google.
    private mutating func directory(_ relativePath: String, category: JunkCategory) -> URL? {
        var url = home
        for component in relativePath.split(separator: "/") {
            guard !Task.isCancelled else { return nil }
            url.appendPathComponent(String(component))
            guard let values = metadata(url, category: category),
                  values.isDirectory == true, values.isSymbolicLink != true else { return nil }
        }
        return url
    }

    private mutating func children(_ relativePath: String, category: JunkCategory) -> [URL] {
        guard let url = directory(relativePath, category: category) else { return [] }
        return children(of: url, category: category)
    }

    private mutating func children(of directory: URL, category: JunkCategory) -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(Self.itemKeys), options: []
            )
        } catch {
            record(error, at: directory, category: category)
            return []
        }
    }

    private mutating func metadata(_ url: URL, category: JunkCategory,
                                   keys: Set<URLResourceKey> = JunkScan.typeKeys) -> URLResourceValues? {
        do {
            return try url.resourceValues(forKeys: keys)
        } catch {
            record(error, at: url, category: category)
            return nil
        }
    }

    private mutating func measure(_ url: URL, name: String?, category: JunkCategory) -> JunkItem? {
        guard let values = metadata(url, category: category, keys: Self.itemKeys),
              values.isSymbolicLink != true else { return nil }

        var total: UInt64 = 0
        if values.isDirectory == true {
            var unreadable: [(URL, Error)] = []
            let iterator = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: Array(Self.itemKeys), options: [],
                errorHandler: { unreadable.append(($0, $1)); return true }
            )
            // 逐项清掉枚举器留下的自动释放对象，大缓存目录里几十万个文件时内存不会一路涨上去
            while !Task.isCancelled {
                let more = autoreleasepool { () -> Bool in
                    guard let entry = iterator?.nextObject() as? URL else { return false }
                    guard let entryValues = metadata(entry, category: category, keys: Self.itemKeys),
                          entryValues.isDirectory != true, entryValues.isSymbolicLink != true else { return true }
                    total += countFile(entry, values: entryValues, category: category)
                    return true
                }
                if !more { break }
            }
            for (path, error) in unreadable {
                record(error, at: path, category: category)
            }
        } else {
            total = countFile(url, values: values, category: category)
        }
        guard total > 0 else { return nil }
        return JunkItem(url: url, category: category, name: name ?? url.lastPathComponent,
                        size: total, isDirectory: values.isDirectory == true,
                        modified: values.contentModificationDate,
                        selectedByDefault: category != .installerFiles && category != .trash)
    }

    private mutating func countFile(_ url: URL, values: URLResourceValues, category: JunkCategory) -> UInt64 {
        let size = FileTree.allocatedBytes(values)
        bytesFound += size
        filesVisited += 1
        if filesVisited.isMultiple(of: 500) {
            report(category, path: url.path)
        }
        return size
    }

    private func report(_ category: JunkCategory, path: String) {
        progress?(ScanProgress(phase: tr("正在扫描", "Scanning ") + category.title, currentPath: path,
                               fractionCompleted: nil, bytesFound: bytesFound))
    }

    private mutating func record(_ error: Error, at url: URL, category: JunkCategory) {
        let error = error as NSError
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        let posix = error.domain == NSPOSIXErrorDomain ? error : underlying
        if error.domain == NSCocoaErrorDomain &&
            (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) {
            return
        }
        if posix?.domain == NSPOSIXErrorDomain && posix?.code == Int(ENOENT) {
            return
        }
        let reason: String
        if category == .trash {
            reason = tr("无法读取废纸篓，可能需要完全磁盘访问权限", "Could not read the Trash (Full Disk Access may be required)")
        } else if (error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoPermissionError) ||
            (posix?.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(posix?.code ?? 0)) {
            reason = tr("没有读取权限，可能需要完全磁盘访问权限", "No permission to read (Full Disk Access may be required)")
        } else {
            reason = tr("无法读取此位置", "Could not read this location")
        }
        issues.insert(ScanIssue(path: url.path, reason: reason))
    }
}
