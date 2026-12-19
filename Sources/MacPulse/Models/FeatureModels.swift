import Foundation
import Observation
import AppKit
import PulseCore

/// 进度回调从后台线程来，转回主线程更新界面。
@MainActor
private func mainThreadProgress(_ set: @escaping @MainActor (ScanProgress) -> Void) -> ProgressHandler {
    return { p in Task { @MainActor in set(p) } }
}

/// 合并两次删除的结果。
private func merge(_ a: RemovalResult, _ b: RemovalResult?) -> RemovalResult {
    guard let b else { return a }
    return RemovalResult(removed: a.removed + b.removed, freedBytes: a.freedBytes + b.freedBytes, failures: a.failures + b.failures)
}

private extension RemovalChoice {
    var mode: RemovalMode { self == .trash ? .moveToTrash : .deletePermanently }
}

// MARK: - 系统垃圾

@MainActor
@Observable
final class JunkModel {
    enum Phase { case idle, scanning, results, cleaning }

    var phase: Phase = .idle
    var progress: ScanProgress?
    var result: JunkScanResult?
    var selected: Set<String> = []
    var lastRemoval: RemovalResult?
    var lastRemovalMovedToTrash = false
    /// 点「清理」那一刻固定下来的目标和删除方式；确认框和执行都只用它，不再读实时勾选和设置。
    struct PendingClean {
        let items: [JunkItem]
        let choice: RemovalChoice
    }
    var pendingClean: PendingClean?
    private var identities: [String: FileIdentity] = [:]
    private var task: Task<(JunkScanResult, [String: FileIdentity]), Never>?

    func scan() async {
        guard phase != .scanning, phase != .cleaning else { return }
        phase = .scanning
        progress = nil
        lastRemoval = nil
        pendingClean = nil
        let handler = mainThreadProgress { [weak self] in self?.progress = $0 }
        let t = Task.detached(priority: .userInitiated) { () -> (JunkScanResult, [String: FileIdentity]) in
            let r = await JunkScanner().scan(progress: handler)
            return (r, FileIdentity.snapshot(r.items.map { (url: $0.url, scannedModified: $0.modified) }))
        }
        task = t
        let (r, ids) = await t.value
        task = nil
        result = r
        identities = ids
        selected = Set(r.items.filter(\.selectedByDefault).map(\.id))
        phase = .results
    }

    func cancel() { task?.cancel() }

    var selectedItems: [JunkItem] { result?.items.filter { selected.contains($0.id) } ?? [] }
    var selectedSize: UInt64 { selectedItems.reduce(0) { $0 + $1.size } }
    var selectionIncludesPermanent: Bool { selectedItems.contains { $0.category == .trash } }

    func selectedSize(in category: JunkCategory) -> UInt64 {
        selectedItems.filter { $0.category == category }.reduce(0) { $0 + $1.size }
    }

    /// 某类全选 / 部分 / 全不选。
    func selectionState(of category: JunkCategory) -> Bool? {
        guard let items = result?.items(in: category), !items.isEmpty else { return false }
        let n = items.filter { selected.contains($0.id) }.count
        if n == 0 { return false }
        if n == items.count { return true }
        return nil
    }

    func setCategory(_ category: JunkCategory, selected on: Bool) {
        for item in result?.items(in: category) ?? [] {
            if on { selected.insert(item.id) } else { selected.remove(item.id) }
        }
    }

    /// 固定当前勾选和删除方式，交给确认框或直接执行。
    func prepareClean(choice: RemovalChoice) -> PendingClean {
        let p = PendingClean(items: selectedItems, choice: choice)
        pendingClean = p
        return p
    }

    /// 清理固定下来的目标。废纸篓里的项目永久删除；其他按固定下来的方式（默认移到废纸篓）。
    /// 只处理仍在当前结果里的项目：期间重新扫描过，旧目标一律作废。删除前在后台核对文件身份。
    func clean(_ job: PendingClean) async {
        pendingClean = nil
        guard phase == .results, let current = result else { return }
        let currentIDs = Set(current.items.map(\.id))
        let items = job.items.filter { currentIDs.contains($0.id) }
        guard !items.isEmpty else { return }
        phase = .cleaning
        let inTrash = items.filter { $0.category == .trash }.map(\.url)
        let others = items.filter { $0.category != .trash }.map(\.url)
        let mode = job.choice.mode
        let ids = identities
        let r1 = others.isEmpty ? RemovalResult(removed: [], freedBytes: 0, failures: [])
            : await FileIdentity.verifiedRemove(others, expected: ids, mode: mode)
        let r2: RemovalResult? = inTrash.isEmpty ? nil
            : await FileIdentity.verifiedRemove(inTrash, expected: ids, mode: .deletePermanently)
        let combined = merge(r1, r2)
        lastRemoval = combined
        lastRemovalMovedToTrash = mode == .moveToTrash && !others.isEmpty
        let removedPaths = Set(combined.removed.map(\.path))
        if let r = result {
            result = JunkScanResult(items: r.items.filter { !removedPaths.contains($0.url.path) }, issues: r.issues)
        }
        selected.subtract(removedPaths)
        phase = .results
    }
}

// MARK: - 大文件

@MainActor
@Observable
final class LargeFilesModel {
    var scanning = false
    var scanned = false
    var progress: ScanProgress?
    var files: [LargeFile] = []
    var selection: Set<String> = []
    var kindFilter: FileKind? = nil
    var onlyUnopenedForAYear = false
    var sortOrder: [KeyPathComparator<LargeFile>] = [KeyPathComparator(\.size, order: .reverse)]
    var lastRemoval: RemovalResult?
    var removing = false
    /// 确认框打开时固定的删除目标。
    var pendingDelete: [LargeFile] = []
    private(set) var thresholdMB: Int?
    private var identities: [String: FileIdentity] = [:]
    private var task: Task<([LargeFile], [String: FileIdentity]), Never>?

    func scan(thresholdMB: Int) async {
        guard !scanning, !removing else { return }
        scanning = true
        progress = nil
        lastRemoval = nil
        pendingDelete = []
        let handler = mainThreadProgress { [weak self] in self?.progress = $0 }
        let minimum = UInt64(thresholdMB) * 1024 * 1024
        let t = Task.detached(priority: .userInitiated) { () -> ([LargeFile], [String: FileIdentity]) in
            let found = await LargeFileScanner(minimumSize: minimum).scan(progress: handler)
            return (found, FileIdentity.snapshot(found.map { (url: $0.url, scannedModified: $0.modified) }))
        }
        task = t
        (files, identities) = await t.value
        task = nil
        selection = []
        self.thresholdMB = thresholdMB
        scanning = false
        scanned = true
    }

    func cancel() { task?.cancel() }

    var visibleFiles: [LargeFile] {
        let yearAgo = Calendar.current.date(byAdding: .year, value: -1, to: Date()) ?? Date()
        return files
            .filter { kindFilter == nil || $0.kind == kindFilter }
            .filter { !onlyUnopenedForAYear || (($0.lastOpened ?? $0.modified ?? Date()) < yearAgo) }
            .sorted(using: sortOrder)
    }

    /// 只算当前筛选下看得见的勾选项：被筛掉的行即使还在 selection 里也不会被删。
    var selectedFiles: [LargeFile] { visibleFiles.filter { selection.contains($0.id) } }

    func remove(_ targets: [LargeFile], choice: RemovalChoice) async {
        guard !removing, !scanning, !targets.isEmpty else { return }
        removing = true
        defer { removing = false }
        let r = await FileIdentity.verifiedRemove(targets.map(\.url), expected: identities, mode: choice.mode)
        lastRemoval = r
        let removed = Set(r.removed.map(\.path))
        files.removeAll { removed.contains($0.url.path) }
        selection.subtract(removed)
    }
}

// MARK: - 空间透镜

@MainActor
@Observable
final class SpaceLensModel {
    let analyzer = SpaceAnalyzer()
    var trail: [URL] = []          // 面包屑：根目录到当前目录
    var node: FolderNode?
    var scanning = false
    var progress: ScanProgress?
    var lastRemoval: RemovalResult?
    var removing = false
    private var identities: [String: FileIdentity] = [:]
    private var generation = 0
    private var task: Task<(FolderNode, [String: FileIdentity]), Never>?

    var current: URL? { trail.last }

    func start(at url: URL = FileManager.default.homeDirectoryForCurrentUser) async {
        trail = [url]
        await load(url)
    }

    func open(_ child: FolderNode) async {
        guard child.isDirectory, !child.isPackage else { return }
        trail.append(child.url)
        await load(child.url)
    }

    func go(toTrailIndex index: Int) async {
        guard trail.indices.contains(index), index != trail.count - 1 else { return }
        trail = Array(trail.prefix(index + 1))
        await load(trail[index])
    }

    func chooseFolder() async {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L("分析", "Analyze")
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        if panel.runModal() == .OK, let url = panel.url {
            await start(at: url)
        }
    }

    private func load(_ url: URL) async {
        task?.cancel()
        generation += 1
        let mine = generation
        scanning = true
        progress = nil
        let analyzer = self.analyzer
        let handler = mainThreadProgress { [weak self] in self?.progress = $0 }
        let t = Task.detached(priority: .userInitiated) { () -> (FolderNode, [String: FileIdentity]) in
            // 分析前后各记一次子项身份，分析途中被换掉或改写的不认
            let listed = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
            let before = FileIdentity.snapshot(listed)
            let node = await analyzer.analyze(url, progress: handler)
            let after = FileIdentity.snapshot(node.children.map(\.url))
            return (node, FileIdentity.stable(before: before, after: after))
        }
        task = t
        let result = await t.value
        // 期间用户可能已经换了目录（包括 A→B→A：只认最后一次）
        if mine == generation, trail.last == url {
            node = result.0
            identities = result.1
            scanning = false
        }
    }

    func cancel() { task?.cancel() }

    func remove(_ child: FolderNode, choice: RemovalChoice) async {
        guard !removing, !scanning else { return }
        removing = true
        defer { removing = false }
        let url = child.url
        let r = await FileIdentity.verifiedRemove([url], expected: identities, mode: choice.mode)
        lastRemoval = r
        if !r.removed.isEmpty {
            analyzer.invalidate(url)
            if let current { await load(current) }
        }
    }
}

// MARK: - 应用卸载

enum AppSort: String, CaseIterable, Identifiable {
    case name, size, lastUsed
    var id: String { rawValue }
    var label: String {
        switch self {
        case .name: return L("名称", "Name")
        case .size: return L("大小", "Size")
        case .lastUsed: return L("上次使用", "Last Used")
        }
    }
}

@MainActor
@Observable
final class UninstallerModel {
    let inventory: AppInventory

    init(inventory: AppInventory = AppInventory()) {
        self.inventory = inventory
    }

    var apps: [InstalledApp] = []
    var loading = false
    var loaded = false
    var progress: ScanProgress?
    var search = ""
    var sort: AppSort = .name
    var selectedID: String?
    var leftovers: [AppLeftover] = []
    var leftoverSelection: Set<String> = []
    var loadingLeftovers = false
    var lastRemoval: RemovalResult?
    var lastRemovedAppName: String?

    func load() async {
        guard !loading else { return }
        loading = true
        let inventory = self.inventory
        let handler = mainThreadProgress { [weak self] in self?.progress = $0 }
        let oldApps = apps
        (apps, appIdentities) = await Task.detached(priority: .userInitiated) { () -> ([InstalledApp], [String: FileIdentity]) in
            let list = await inventory.listApps(progress: handler)
            return (list, FileIdentity.snapshot(list.map(\.url)))
        }.value
        // 列表变了，当前选中应用的残留要按新列表重算（例如新装了同 id 的另一份拷贝）；
        // 用户已经勾选/取消勾选过的项目保持原样，只有新出现的项目用默认勾选
        if let id = selectedID {
            let snapshot = CarrySnapshot(
                appID: id, previousApp: oldApps.first { $0.id == id },
                ids: Set(leftovers.map(\.id)), selection: leftoverSelection, hadLeftovers: !loadingLeftovers,
                identities: leftoverIdentities)
            let generation = leftoverGeneration + 1   // select() 一开始就会把代数加一
            await select(id)
            applyCarry(snapshot, selectGeneration: generation)
        }
        loading = false
        loaded = true
    }

    var visibleApps: [InstalledApp] {
        let q = search.trimmingCharacters(in: .whitespaces)
        let filtered = q.isEmpty ? apps : apps.filter {
            $0.name.localizedCaseInsensitiveContains(q) || ($0.bundleIdentifier ?? "").localizedCaseInsensitiveContains(q)
        }
        switch sort {
        case .name: return filtered
        case .size: return filtered.sorted { $0.size > $1.size }
        case .lastUsed: return filtered.sorted { ($0.lastUsed ?? .distantPast) < ($1.lastUsed ?? .distantPast) }
        }
    }

    var selectedApp: InstalledApp? { apps.first { $0.id == selectedID } }

    /// 点「卸载」那一刻固定的应用和残留清单。等应用退出期间用户换了选中项也不影响它。
    struct PendingUninstall {
        let app: InstalledApp
        let leftoverURLs: [URL]
        /// 这些残留在扫描时记下的文件身份：删除前逐项核对，没有记录或变了的不删。
        var leftoverIdentities: [String: FileIdentity] = [:]
        /// 点「卸载」时已经显示了「另一副本可能也在用这些数据」的提醒：用户是看着提醒自己勾的，照勾的删（和以前一样）。
        var sharedWarningAcknowledged = false
    }
    var pending: PendingUninstall?
    var uninstalling = false
    /// 应用没能在限定时间内退出时显示。
    var quitFailedAppName: String?
    /// 还装着另一份同 bundle id 的拷贝：资源库里的数据是两份共用的，一项都不默认勾。
    var sharedIdentifierWarning = false
    private var appIdentities: [String: FileIdentity] = [:]
    /// 每项残留在扫描（选中应用）时的文件身份，按路径。删除前核对；跟着界面状态存、恢复。
    @ObservationIgnored var leftoverIdentities: [String: FileIdentity] = [:]
    private(set) var leftoverGeneration = 0

    /// 重新读取前，当前选中应用和它的勾选状态。
    struct CarrySnapshot {
        let appID: String
        let previousApp: InstalledApp?
        let ids: Set<String>
        let selection: Set<String>
        let hadLeftovers: Bool
        /// 那时每项残留的文件身份：同一路径上的东西换过了（或没有记录）的不照搬勾选。
        var identities: [String: FileIdentity] = [:]
    }

    /// 把重新读取前的勾选带到新结果上。只在这些都成立时才带：
    /// 还选着同一个应用；这次的残留结果就是本次重新读取算出来的（没被更新的一次选择取代）；
    /// 这个路径上还是同一个 bundle id 的应用（换成了别的应用就按新应用的默认勾选；读不到 bundle id 的不算同一个）。
    func applyCarry(_ s: CarrySnapshot, selectGeneration: Int) {
        guard s.hadLeftovers, selectedID == s.appID, leftoverGeneration == selectGeneration, !loadingLeftovers,
              let oldID = s.previousApp?.bundleIdentifier, let newID = selectedApp?.bundleIdentifier, oldID == newID
        else { return }
        // 按路径带勾选之前先核对身份：这个路径上现在已经不是当时那个文件 / 目录了（或当时没记下身份），
        // 只在「之前勾着」并且「按这次重新算的默认规则（isExclusive 等，用的是现在的身份）也该勾」时才勾：
        // 手动勾的不带过去，用户取消勾选的也绝不会被重新勾上。例如应用原子改写了自己的偏好设置文件，默认勾的照旧勾着
        let changed = Set(s.ids.filter { id in s.identities[id] == nil || s.identities[id] != leftoverIdentities[id] })
        let newDefaults = leftoverSelection
        let carried = Self.carriedSelection(
            previousIDs: s.ids, previousSelection: s.selection.subtracting(changed),
            newIDs: Set(leftovers.map(\.id)), newDefaults: newDefaults, sharedData: sharedIdentifierWarning)
        leftoverSelection = sharedIdentifierWarning
            ? carried : carried.union(changed.intersection(s.selection).intersection(newDefaults))
    }

    func select(_ id: String?) async {
        selectedID = id
        leftovers = []
        leftoverSelection = []
        leftoverIdentities = [:]
        quitFailedAppName = nil
        sharedIdentifierWarning = false
        leftoverGeneration += 1
        let mine = leftoverGeneration
        guard let app = selectedApp else { loadingLeftovers = false; return }
        loadingLeftovers = true
        let inventory = self.inventory
        // 同 id 的其他拷贝、别的应用的 id 都不只看列表，也现查一遍：列表可能是很久以前读的，或者是界面重新打开时恢复的。
        // 每项残留的文件身份在这时记下，删除前核对
        let (found, copies, installed, identities) = await Task.detached(priority: .userInitiated) {
            let found = await inventory.leftovers(for: app)
            return (found, await inventory.otherCopies(of: app), await inventory.installedIdentifiers(),
                    FileIdentity.snapshot(found.map(\.url)))
        }.value
        guard mine == leftoverGeneration, selectedID == app.id else { return }
        let others = Set(apps.compactMap(\.bundleIdentifier) + installed.map(\.identifier)).filter { $0 != app.bundleIdentifier }
        leftovers = found.filter { !Self.belongsToAnotherApp($0, target: app, otherIdentifiers: Array(others)) }
        leftoverIdentities = identities.filter { path in leftovers.contains { $0.url.path == path.key } }
        let duplicate = hasDuplicateIdentifier(app) || !copies.isEmpty
        sharedIdentifierWarning = duplicate
        leftoverSelection = duplicate ? [] : Set(leftovers.filter { Self.isExclusive($0, to: app) }.map(\.id))
        loadingLeftovers = false
    }

    /// 重新读取后的勾选：原来就列出的项目照用户之前的选择，新出现的项目用默认；
    /// 发现有同 id 的拷贝（数据可能共用）时一项都不勾。
    nonisolated static func carriedSelection(previousIDs: Set<String>, previousSelection: Set<String>,
                                             newIDs: Set<String>, newDefaults: Set<String>, sharedData: Bool) -> Set<String> {
        guard !sharedData else { return [] }
        return previousSelection.intersection(newIDs).union(newDefaults.subtracting(previousIDs))
    }

    func hasDuplicateIdentifier(_ app: InstalledApp) -> Bool {
        app.bundleIdentifier != nil && apps.contains { $0.id != app.id && $0.bundleIdentifier == app.bundleIdentifier }
    }

    /// 按所在目录去掉该目录特有的扩展名：Preferences 的 .plist、Saved Application State 的 .savedState、
    /// Cookies / HTTPStorages 的 .binarycookies、LaunchAgents 的 .plist。其他目录保持原名。
    nonisolated private static func baseName(_ url: URL) -> String {
        let name = url.lastPathComponent
        let parent = url.deletingLastPathComponent().lastPathComponent
        let ext: String?
        switch parent {
        case "Preferences", "ByHost", "LaunchAgents": ext = ".plist"
        case "Saved Application State": ext = ".savedState"
        case "Cookies", "HTTPStorages": ext = ".binarycookies"
        default: ext = nil
        }
        if let ext, name.hasSuffix(ext) { return String(name.dropLast(ext.count)) }
        return name
    }

    /// 名字其实属于另一个已安装应用（例如卸载 com.google.Chrome 时的 com.google.Chrome.canary）。
    nonisolated static func belongsToAnotherApp(_ item: AppLeftover, target: InstalledApp, otherIdentifiers: [String]) -> Bool {
        guard let id = target.bundleIdentifier else { return false }
        let base = baseName(item.url)
        let raw = item.url.lastPathComponent
        return otherIdentifiers.contains { other in
            other.count > id.count && other.hasPrefix(id + ".")
                && (base == other || base.hasPrefix(other + ".") || raw == other || raw.hasPrefix(other + "."))
        }
    }

    /// 只有确定专属于这个应用的条目才默认勾选；前缀变体（com.x.app.helper 等）和按名字匹配的要用户自己勾。
    static func isExclusive(_ item: AppLeftover, to app: InstalledApp) -> Bool {
        guard !item.matchedByName, let id = app.bundleIdentifier else { return false }
        let parent = item.url.deletingLastPathComponent().lastPathComponent
        // 共享容器可能被同一开发商的其他应用一起用，不默认勾（先于精确匹配判断）
        if parent == "Group Containers" { return false }
        let base = baseName(item.url)
        if base == id { return true }
        if parent == "ByHost", base.hasPrefix(id + ".") {
            // ByHost 偏好设置名字是「bundle id.硬件 UUID」
            let rest = base.dropFirst(id.count + 1)
            return !rest.isEmpty && rest.allSatisfy { $0.isHexDigit || $0 == "-" }
        }
        return false
    }

    var removalSize: UInt64 {
        (selectedApp?.size ?? 0) + leftovers.filter { leftoverSelection.contains($0.id) }.reduce(0) { $0 + $1.size }
    }

    /// 测试可替换：现在有没有这个 bundle id 的应用在运行（任何一份拷贝）。
    @ObservationIgnored var isBundleIDRunning: (String) -> Bool = { id in
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == id }
    }

    /// 删残留的那一刻，要卸载的应用（按 bundle id，任何一份拷贝）没在运行：它不会再改写自己的文件，
    /// 扫描后被它改写过的普通文件可以按现在的样子删（见 leftoverRemovalPlan）。
    /// 读不到 bundle id 的只认「刚才由 MacPulse 请它退出、这一份也确实不在跑了」。
    func targetNotRunning(_ app: InstalledApp, quitByUs: Bool) -> Bool {
        if let id = app.bundleIdentifier { return !isBundleIDRunning(id) }
        return quitByUs && runningInstances(of: app).isEmpty
    }

    /// 只认这一份应用包正在运行的实例（同一 bundle id 的另一份拷贝不算）。
    func runningInstances(of app: InstalledApp) -> [NSRunningApplication] {
        let target = app.url.resolvingSymlinksInPath().standardizedFileURL.path
        return NSWorkspace.shared.runningApplications.filter {
            guard let url = $0.bundleURL else { return false }
            return url.resolvingSymlinksInPath().standardizedFileURL.path == target
        }
    }

    /// 固定当前选中的应用和勾选的残留。
    func prepareUninstall() -> PendingUninstall? {
        guard let app = selectedApp, !uninstalling, !loadingLeftovers, !loading else { return nil }
        // 选中之后列表里多出了同 id 的拷贝：清空勾选并显示提醒，这次不执行
        if hasDuplicateIdentifier(app), !sharedIdentifierWarning {
            sharedIdentifierWarning = true
            leftoverSelection = []
            return nil
        }
        let urls = leftovers.filter { leftoverSelection.contains($0.id) }.map(\.url)
        let p = PendingUninstall(app: app, leftoverURLs: urls,
                                 leftoverIdentities: leftoverIdentities.filter { path in urls.contains { $0.path == path.key } },
                                 sharedWarningAcknowledged: sharedIdentifierWarning)
        pending = p
        return p
    }

    /// 先请应用正常退出（会弹保存提示），最多等 10 秒。
    func quit(_ app: InstalledApp) async -> Bool {
        runningInstances(of: app).forEach { $0.terminate() }
        for _ in 0..<50 {
            if runningInstances(of: app).isEmpty { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return runningInstances(of: app).isEmpty
    }

    /// 应用包还是列表里那一个吗：不是符号链接、卷和 inode 没变。在后台核对。
    private func stillSameBundle(_ app: InstalledApp) async -> Bool {
        let url = app.url
        let id = app.bundleIdentifier
        guard let expected = appIdentities[url.path] else { return false }
        return await Task.detached(priority: .userInitiated) {
            Self.bundleStillMatches(url, expected: expected, bundleIdentifier: id)
        }.value
    }

    /// 应用包没被换成符号链接、卷和 inode 没变，包里的 bundle id 也还是列表里那个（防止只换了 Contents）。
    nonisolated static func bundleStillMatches(_ url: URL, expected: FileIdentity, bundleIdentifier: String?) -> Bool {
        guard let now = FileIdentity.of(url), now.type != UInt16(S_IFLNK),
              now.device == expected.device, now.inode == expected.inode, now.type == expected.type
        else { return false }
        let info = url.appendingPathComponent("Contents/Info.plist")
        let current = (NSDictionary(contentsOf: info) as? [String: Any])?["CFBundleIdentifier"] as? String
        return current == bundleIdentifier
    }

    /// 需要时先退出，再卸载。只用固定下来的清单。
    func run(_ job: PendingUninstall) async {
        pending = nil
        guard !uninstalling else { return }
        uninstalling = true
        defer { uninstalling = false }
        guard await stillSameBundle(job.app) else {
            withReadingMotion { lastRemoval = RemovalResult(removed: [], freedBytes: 0, failures: [RemovalFailure(
                url: job.app.url, reason: L("应用已被移动或替换，请重新读取", "The app was moved or replaced. Reload and try again."))]) }
            lastRemovedAppName = job.app.name
            return
        }
        // 选中之后（或恢复了很久以前的列表后）又装上了同 id 的另一份拷贝：资源库里的数据是两份共用的。
        // 现查一遍，有的话清空勾选、显示提醒，这次不执行（和 prepareUninstall 一样）。
        // 点「卸载」时提醒已经显示着：用户是看着提醒自己勾的，照勾的删（和以前一样），删之前照样逐项核对
        if !job.leftoverURLs.isEmpty, !job.sharedWarningAcknowledged {
            let inventory = self.inventory
            let app = job.app
            let copies = await Task.detached(priority: .userInitiated) { await inventory.otherCopies(of: app) }.value
            if !copies.isEmpty {
                if selectedID == app.id {
                    sharedIdentifierWarning = true
                    leftoverSelection = []
                } else {
                    withReadingMotion { lastRemoval = RemovalResult(removed: [], freedBytes: 0, failures: [RemovalFailure(
                        url: app.url, reason: L("还装着同 ID 的另一份拷贝，请重新选择", "Another copy with the same ID is installed. Review and try again."))]) }
                    lastRemovedAppName = app.name
                }
                return
            }
        }
        var quitByUs = false
        if !runningInstances(of: job.app).isEmpty {
            guard await quit(job.app) else {
                quitFailedAppName = job.app.name
                return
            }
            quitByUs = true
        }
        await uninstall(job, appWasQuit: quitByUs)
    }

    /// 残留删除前的最后核对（在后台、紧挨着删除之前）。返回要删的、它们现在的身份（删除时每一项再核对一次），和不删的原因。
    /// - 现在装着的另一个应用的 id 对得上这项的名字（例如卸载 com.x.app 时的 com.x.app.helper 是另一个应用的）：不删。
    /// - 现在还装着同 id 的另一份拷贝、点「卸载」时又没显示过提醒：一项都不删。
    /// - 扫描时没记下身份、文件已经不在了、换成了别的东西：不删。只有一种例外：删的这一刻这个应用（按 bundle id）
    ///   没在运行（appNotRunning；不管是 MacPulse 请它退出的，还是用户选好之后自己退出的）。应用退出时会改写自己的
    ///   偏好设置之类的普通文件（大小、修改时间，原子写入时连 inode 都会变）；同一个卷上、同一个路径上还是普通文件、
    ///   而且是同一个 inode 或比扫描时新的（从别处挪来的旧文件不算），按现在的样子删（这里记下现在的身份，删的时候再核对一次）。目录换过了、成了符号链接、类型变了的照样不删。
    nonisolated static func leftoverRemovalPlan(_ urls: [URL], scanned: [String: FileIdentity], app: InstalledApp, appPath: String,
                                                installed: [InstalledIdentifier], sharedWarningAcknowledged: Bool, appNotRunning: Bool,
                                                identityOf: (URL) -> FileIdentity? = FileIdentity.of)
        -> (keep: [URL], expected: [String: FileIdentity], refused: [RemovalFailure]) {
        let others = installed.map(\.identifier).filter { $0 != app.bundleIdentifier }
        let copies = app.bundleIdentifier.map { id in installed.filter { $0.identifier == id && $0.resolvedPath != appPath } } ?? []
        var keep: [URL] = []
        var expected: [String: FileIdentity] = [:]
        var refused: [RemovalFailure] = []
        for url in urls {
            if belongsToAnotherApp(AppLeftover(url: url, kind: "", size: 0), target: app, otherIdentifiers: others) {
                refused.append(RemovalFailure(url: url, reason: L("属于另一个已安装的应用，未删除", "Belongs to another installed app. Not removed.")))
                continue
            }
            if !copies.isEmpty && !sharedWarningAcknowledged {
                refused.append(RemovalFailure(url: url, reason: L("还装着同 ID 的另一份拷贝，未删除", "Another copy with the same ID is installed. Not removed.")))
                continue
            }
            let now = identityOf(url)
            guard let now else {
                refused.append(RemovalFailure(url: url, reason: L("文件已不存在", "File not found")))
                continue
            }
            let regular = UInt16(S_IFREG)
            // 应用改写的一定比扫描时新：同一个 inode（原地写），或者修改时间比扫描时记下的晚（原子写入换了 inode）。
            // 从别处挪过来的旧文件（mv 保留原来的修改时间）不算
            let rewrittenByApp = appNotRunning && scanned[url.path].map { then in
                then.type == regular && now.type == regular && then.device == now.device
                    && (then.inode == now.inode || Self.isNewer(now, than: then))
            } == true
            guard let then = scanned[url.path], then == now || rewrittenByApp else {
                refused.append(RemovalFailure(url: url, reason: L("文件在扫描后已更改，请重新扫描", "The file changed after the scan. Scan again.")))
                continue
            }
            keep.append(url)
            expected[url.path] = now
        }
        return (keep, expected, refused)
    }

    nonisolated static func isNewer(_ now: FileIdentity, than then: FileIdentity) -> Bool {
        guard let ns = now.modifiedSeconds, let nn = now.modifiedNanoseconds,
              let ts = then.modifiedSeconds, let tn = then.modifiedNanoseconds else { return false }
        return (ns, nn) > (ts, tn)
    }

    /// 先把应用本体移到废纸篓；本体成功了才处理残留，免得应用还在、设置却没了。
    private func uninstall(_ job: PendingUninstall, appWasQuit: Bool) async {
        let app = job.app
        let appURL = app.url
        let appPath = AgentLink.realPath(appURL.path) ?? appURL.standardizedFileURL.path
        // 等待退出期间也可能被换掉，删除前再核对一次
        guard await stillSameBundle(app) else {
            withReadingMotion { lastRemoval = RemovalResult(removed: [], freedBytes: 0, failures: [RemovalFailure(
                url: appURL, reason: L("应用已被移动或替换，请重新读取", "The app was moved or replaced. Reload and try again."))]) }
            lastRemovedAppName = app.name
            return
        }
        // 紧挨着移到废纸篓之前再核对一次应用包没被换掉（Cleaner 可能要等别的清理做完才轮到这里）
        let bundleIdentity = appIdentities[appURL.path]
        let bundleID = app.bundleIdentifier
        let first = await Task.detached(priority: .userInitiated) {
            await Cleaner.remove([appURL], mode: .moveToTrash, stillValid: { url in
                bundleIdentity.map { Self.bundleStillMatches(url, expected: $0, bundleIdentifier: bundleID) } ?? false
            })
        }.value
        var result = first
        let appRemoved = first.removed.contains { $0.path == appURL.path }
        if appRemoved, !job.leftoverURLs.isEmpty {
            // 删残留之前现查装着的应用、逐项核对身份（见 leftoverRemovalPlan），删的时候每一项紧挨着再核对一次
            let urls = job.leftoverURLs
            let inventory = self.inventory
            let scanned = job.leftoverIdentities
            let acknowledged = job.sharedWarningAcknowledged
            // 紧挨着删之前看应用在不在跑（用户自己退出的也算），在跑的话被它改写过的文件不删
            let notRunning = targetNotRunning(app, quitByUs: appWasQuit)
            let plan = await Task.detached(priority: .userInitiated) {
                Self.leftoverRemovalPlan(urls, scanned: scanned, app: app, appPath: appPath, installed: await inventory.installedIdentifiers(),
                                         sharedWarningAcknowledged: acknowledged, appNotRunning: notRunning)
            }.value
            let second = await FileIdentity.verifiedRemove(plan.keep, expected: plan.expected, mode: .moveToTrash)
            result = merge(first, second.adding(failures: plan.refused))
        }
        // 卸载完成：应用从列表里滑走，完成提示淡入（只这一刻带动画）
        withReadingMotion {
            lastRemoval = result
            lastRemovedAppName = app.name
            if appRemoved {
                apps.removeAll { $0.id == app.id }
                if selectedID == app.id {
                    selectedID = nil
                    leftovers = []
                    leftoverSelection = []
                }
            }
        }
    }
}

// MARK: - 启动项

@MainActor
@Observable
final class LaunchItemsModel {
    var items: [LaunchItem] = []
    /// 每个启动项属于哪个应用（按 item.id）。
    var owners: [String: LaunchItemOwner] = [:]
    var loading = false
    var loaded = false
    var errorMessage: String?
    /// 在画界面时写入，不能触发界面刷新。
    @ObservationIgnored private var icons: [String: NSImage] = [:]
    /// owners 是按哪种界面语言算的（「Google 软件更新」「Homebrew 服务」这类字是按当时的语言生成的）。
    @ObservationIgnored private var ownersChinese: Bool?
    /// 算 owners 的期间切换过语言（哪怕又切回来了）：名字可能中英混杂，下次读名字时重算一遍。
    @ObservationIgnored private var ownersMixed = false
    @ObservationIgnored private var relabeling = false
    /// 每次重新读取加一；切换语言后的重算发现期间重新读取过，就以那次为准。
    @ObservationIgnored private var generation = 0
    /// 测试可替换：算一个启动项属于谁；当前界面是不是中文；语言换过几次。
    @ObservationIgnored var resolveOwner: @Sendable (LaunchItem) -> LaunchItemOwner = { LaunchItemOwnerResolver.resolve($0) }
    @ObservationIgnored var currentLanguageIsChinese: () -> Bool = { PulseLanguage.isChinese }
    @ObservationIgnored var languageStamp: () -> Int = { PulseLanguage.changeCount }

    func scan() async {
        guard !loading else { return }
        loading = true
        let found = await Task.detached(priority: .userInitiated) { await LaunchItemScanner.scan() }.value
        await show(found)
        loading = false
        loaded = true
    }

    /// 算出每项属于谁，排好序后显示。
    func show(_ found: [LaunchItem]) async {
        generation += 1
        let mine = generation
        // 先记下语言换过几次，再读当前语言
        let stamp = languageStamp()
        let chinese = currentLanguageIsChinese()
        let resolve = resolveOwner
        let resolved = await Task.detached(priority: .userInitiated) {
            LaunchItemOwnerResolver.resolveAll(found, resolve: resolve)
        }.value
        guard mine == generation else { return }
        // 再加一次：在这次读取期间开始的「切换语言后重算」用的是旧列表，让它作废
        generation += 1
        owners = resolved
        ownersChinese = chinese
        ownersMixed = languageStamp() != stamp
        items = Self.sorted(found, owners: resolved)
    }

    /// 有风险的排最前（和扫描结果一致），然后按应用名排，同一个应用的几项挨在一起，最后按 Label。
    nonisolated static func sorted(_ items: [LaunchItem], owners: [String: LaunchItemOwner]) -> [LaunchItem] {
        items.sorted { a, b in
            if a.risks.isEmpty != b.risks.isEmpty { return !a.risks.isEmpty }
            let na = owners[a.id]?.name ?? a.label, nb = owners[b.id]?.name ?? b.label
            let byName = na.localizedStandardCompare(nb)
            if byName != .orderedSame { return byName == .orderedAscending }
            if a.label != b.label { return a.label < b.label }
            return a.plistURL.path < b.plistURL.path
        }
    }

    func owner(of item: LaunchItem) -> LaunchItemOwner {
        if let built = ownersChinese, built != currentLanguageIsChinese() || ownersMixed, !relabeling {
            // 在画界面时被调用：不在这里改状态，放到下一轮去重算
            relabeling = true
            Task { [weak self] in
                await self?.relabelIfLanguageChanged()
            }
        }
        return owners[item.id] ?? LaunchItemOwner(name: LaunchItemOwnerResolver.readableName(LaunchItemOwnerResolver.cleanLabel(item.label)),
                                                  component: nil, appURL: nil, kind: .unknown)
    }

    /// 切换了界面语言（或上次算的期间切换过）：按现在的语言把名字重算一遍（在后台算，算完列表自动刷新）。
    func relabelIfLanguageChanged() async {
        defer { relabeling = false }
        guard let built = ownersChinese, built != currentLanguageIsChinese() || ownersMixed else { return }
        let list = items, mine = generation
        let stamp = languageStamp()
        let chinese = currentLanguageIsChinese()
        let resolve = resolveOwner
        let resolved = await Task.detached(priority: .userInitiated) {
            LaunchItemOwnerResolver.resolveAll(list, resolve: resolve)
        }.value
        guard mine == generation else {
            // 期间重新读取过：以那次的结果为准。那次的名字如果也落后于当前语言（或混了两种语言），接着再算一遍，
            // 否则列表不会刷新，旧名字会一直留着
            await relabelIfLanguageChanged()
            return
        }
        owners = resolved
        ownersChinese = chinese
        // 这次算的期间又切换过：先用着，下次读名字时再重算一遍
        ownersMixed = languageStamp() != stamp
        items = Self.sorted(items, owners: resolved)   // 期间移除的不会回来
    }

    /// 应用图标（系统有缓存，这里再按路径记一份，避免每次重画都去取）。
    func icon(for url: URL) -> NSImage {
        if let cached = icons[url.path] { return cached }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        icons[url.path] = image
        return image
    }

    private var removing: Set<String> = []
    /// 正在删除某个启动项（界面进程这时不能自己退出）。
    var isRemoving: Bool { !removing.isEmpty }

    func remove(_ item: LaunchItem) async {
        guard !removing.contains(item.id) else { return }
        removing.insert(item.id)
        defer { removing.remove(item.id) }
        withReadingMotion { errorMessage = nil }
        do {
            try await Task.detached(priority: .userInitiated) { try await LaunchItemScanner.removeUserAgent(item) }.value
            // 删掉的那一行淡出，下面的行平滑上移（像访达删除项目）
            withReadingMotion { items.removeAll { $0.id == item.id } }
        } catch {
            withReadingMotion { errorMessage = error.localizedDescription }
        }
    }
}

// MARK: - 维护

@MainActor
@Observable
final class MaintenanceModel {
    struct Record {
        let outcome: MaintenanceOutcome
        let date: Date
    }

    var running: Set<MaintenanceTask> = []
    var records: [MaintenanceTask: Record] = [:]

    func run(_ task: MaintenanceTask) async {
        guard !running.contains(task) else { return }
        running.insert(task)
        let outcome = await Task.detached(priority: .userInitiated) { await MaintenanceRunner.run(task) }.value
        records[task] = Record(outcome: outcome, date: Date())
        running.remove(task)
    }
}

// MARK: - 界面进程退出前保存、重新打开后恢复（见 SessionStore）
//
// 扫描结果和扫描时记下的文件身份一起存、一起恢复：恢复后删除、卸载前照旧逐项核对身份，
// 对不上或没有记录的一律拒绝（和一直开着时一样）。

extension JunkModel {
    func sessionState() -> SessionSnapshot.Junk? {
        guard let r = result else { return nil }
        return SessionSnapshot.Junk(items: r.items.map(SessionSnapshot.JunkEntry.init),
                                    issues: r.issues.map { SessionSnapshot.Issue(path: $0.path, reason: $0.reason) },
                                    selected: Array(selected), identities: SessionSnapshot.Identity.list(identities),
                                    lastRemoval: lastRemoval.map(SessionSnapshot.Removal.init), movedToTrash: lastRemovalMovedToTrash)
    }

    func restore(_ s: SessionSnapshot.Junk) {
        guard phase == .idle, result == nil else { return }
        let items = s.items.compactMap(\.item)
        result = JunkScanResult(items: items, issues: s.issues.map { ScanIssue(path: $0.path, reason: $0.reason) })
        identities = SessionSnapshot.Identity.map(s.identities)
        selected = Set(s.selected).intersection(items.map(\.id))
        lastRemoval = s.lastRemoval?.result
        lastRemovalMovedToTrash = s.movedToTrash
        phase = .results
    }
}

extension LargeFilesModel {
    func sessionState() -> SessionSnapshot.Large? {
        guard scanned else { return nil }
        let first = sortOrder.first
        return SessionSnapshot.Large(files: files.map(SessionSnapshot.LargeEntry.init), selection: Array(selection),
                                     kind: kindFilter?.rawValue, onlyOld: onlyUnopenedForAYear,
                                     sortBySize: first.map { $0.keyPath == \LargeFile.size } ?? true,
                                     ascending: first?.order == .forward, threshold: thresholdMB,
                                     identities: SessionSnapshot.Identity.list(identities),
                                     lastRemoval: lastRemoval.map(SessionSnapshot.Removal.init))
    }

    func restore(_ s: SessionSnapshot.Large) {
        guard !scanning, !scanned else { return }
        files = s.files.map(\.file)
        selection = Set(s.selection).intersection(files.map(\.id))
        kindFilter = s.kind.flatMap(FileKind.init(rawValue:))
        onlyUnopenedForAYear = s.onlyOld
        let order: SortOrder = s.ascending ? .forward : .reverse
        sortOrder = [s.sortBySize ? KeyPathComparator(\LargeFile.size, order: order)
                                  : KeyPathComparator(\LargeFile.url.lastPathComponent, order: order)]
        thresholdMB = s.threshold
        identities = SessionSnapshot.Identity.map(s.identities)
        lastRemoval = s.lastRemoval?.result
        scanned = true
    }
}

extension SpaceLensModel {
    func sessionState() -> SessionSnapshot.Space? {
        guard node != nil || lastRemoval != nil, !trail.isEmpty else { return nil }
        return SessionSnapshot.Space(trail: trail.map(SavedURL.init), node: node.map(SessionSnapshot.Node.init),
                                     identities: SessionSnapshot.Identity.list(identities),
                                     lastRemoval: lastRemoval.map(SessionSnapshot.Removal.init))
    }

    /// 只恢复当时显示的这一层；再往下走时重新分析（目录大小缓存不存，第一次会慢一点）。
    func restore(_ s: SessionSnapshot.Space) {
        guard !scanning, node == nil, trail.isEmpty else { return }
        trail = s.trail.map(\.url)
        node = s.node?.node
        identities = SessionSnapshot.Identity.map(s.identities)
        lastRemoval = s.lastRemoval?.result
    }
}

extension UninstallerModel {
    func sessionState() -> SessionSnapshot.Apps? {
        guard loaded || selectedID != nil || lastRemoval != nil else { return nil }
        return SessionSnapshot.Apps(apps: apps.map(SessionSnapshot.AppEntry.init),
                                    identities: SessionSnapshot.Identity.list(appIdentities), loaded: loaded,
                                    search: search, sort: sort.rawValue, selectedID: selectedID,
                                    leftovers: leftovers.map(SessionSnapshot.LeftoverEntry.init),
                                    leftoverSelection: Array(leftoverSelection), sharedWarning: sharedIdentifierWarning,
                                    leftoverIdentities: SessionSnapshot.Identity.list(leftoverIdentities),
                                    lastRemoval: lastRemoval.map(SessionSnapshot.Removal.init),
                                    lastRemovedAppName: lastRemovedAppName, quitFailedAppName: quitFailedAppName)
    }

    func restore(_ s: SessionSnapshot.Apps) {
        guard !loading, !loaded, apps.isEmpty else { return }
        apps = s.apps.map(\.app)
        appIdentities = SessionSnapshot.Identity.map(s.identities)
        loaded = s.loaded
        search = s.search
        sort = AppSort(rawValue: s.sort) ?? .name
        lastRemoval = s.lastRemoval?.result
        lastRemovedAppName = s.lastRemovedAppName
        // 选中应用的残留不照搬存下来的清单（清单可能已过时）：和「重新读取」一样重新找一遍、重新记身份，
        // 用户之前的勾选按同样的规则带过来，只带给身份和存下时一样的项目（同一路径上换了东西的按默认规则重新勾）
        if let id = s.selectedID, let app = apps.first(where: { $0.id == id }) {
            let carry = CarrySnapshot(appID: id, previousApp: app, ids: Set(s.leftovers.map(\.leftover.id)),
                                      selection: Set(s.leftoverSelection), hadLeftovers: true,
                                      identities: SessionSnapshot.Identity.map(s.leftoverIdentities))
            let failedName = s.quitFailedAppName
            selectedID = id
            loadingLeftovers = true
            Task {
                let generation = leftoverGeneration + 1
                await select(id)
                applyCarry(carry, selectGeneration: generation)
                if selectedID == id, quitFailedAppName == nil { quitFailedAppName = failedName }
            }
        }
    }
}

extension LaunchItemsModel {
    func sessionState() -> SessionSnapshot.Launch? {
        guard loaded else { return nil }
        return SessionSnapshot.Launch(items: items.map(SessionSnapshot.LaunchEntry.init), errorMessage: errorMessage)
    }

    /// 启动项属于哪个应用按现在的语言重新算（在后台，很快）；删除前照旧重新读一遍 plist 核对。
    func restore(_ s: SessionSnapshot.Launch) async {
        guard !loading, !loaded else { return }
        loading = true
        await show(s.items.compactMap(\.item))
        errorMessage = s.errorMessage
        loading = false
        loaded = true
    }
}

extension MaintenanceModel {
    func sessionState() -> [SessionSnapshot.Maintenance] {
        records.map { SessionSnapshot.Maintenance(task: $0.key.rawValue, succeeded: $0.value.outcome.succeeded,
                                                  cancelled: $0.value.outcome.cancelledByUser,
                                                  output: $0.value.outcome.output, date: $0.value.date) }
    }

    func restore(_ list: [SessionSnapshot.Maintenance]) {
        guard records.isEmpty, running.isEmpty else { return }
        for m in list {
            guard let task = MaintenanceTask(rawValue: m.task) else { continue }
            records[task] = Record(outcome: MaintenanceOutcome(task: task, succeeded: m.succeeded, cancelledByUser: m.cancelled,
                                                               output: m.output), date: m.date)
        }
    }
}
