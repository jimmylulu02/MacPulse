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
    private var task: Task<JunkScanResult, Never>?

    func scan() async {
        guard phase != .scanning, phase != .cleaning else { return }
        phase = .scanning
        progress = nil
        lastRemoval = nil
        let handler = mainThreadProgress { [weak self] in self?.progress = $0 }
        let t = Task.detached(priority: .userInitiated) { await JunkScanner().scan(progress: handler) }
        task = t
        let r = await t.value
        task = nil
        result = r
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

    /// 清理选中项。废纸篓里的项目永久删除；其他按设置（默认移到废纸篓）。
    func clean(choice: RemovalChoice) async {
        guard phase == .results else { return }
        let items = selectedItems
        guard !items.isEmpty else { return }
        phase = .cleaning
        let inTrash = items.filter { $0.category == .trash }.map(\.url)
        let others = items.filter { $0.category != .trash }.map(\.url)
        let mode = choice.mode
        let r1 = await Task.detached(priority: .userInitiated) { await Cleaner.remove(others, mode: mode) }.value
        let r2: RemovalResult? = inTrash.isEmpty ? nil
            : await Task.detached(priority: .userInitiated) { await Cleaner.remove(inTrash, mode: .deletePermanently) }.value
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
    private var task: Task<[LargeFile], Never>?

    func scan(thresholdMB: Int) async {
        guard !scanning else { return }
        scanning = true
        progress = nil
        lastRemoval = nil
        let handler = mainThreadProgress { [weak self] in self?.progress = $0 }
        let minimum = UInt64(thresholdMB) * 1024 * 1024
        let t = Task.detached(priority: .userInitiated) {
            await LargeFileScanner(minimumSize: minimum).scan(progress: handler)
        }
        task = t
        files = await t.value
        task = nil
        selection = []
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

    var selectedFiles: [LargeFile] { files.filter { selection.contains($0.id) } }

    func remove(_ targets: [LargeFile], choice: RemovalChoice) async {
        let urls = targets.map(\.url)
        let mode = choice.mode
        let r = await Task.detached(priority: .userInitiated) { await Cleaner.remove(urls, mode: mode) }.value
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
    private var task: Task<FolderNode, Never>?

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
        scanning = true
        progress = nil
        let analyzer = self.analyzer
        let handler = mainThreadProgress { [weak self] in self?.progress = $0 }
        let t = Task.detached(priority: .userInitiated) { await analyzer.analyze(url, progress: handler) }
        task = t
        let result = await t.value
        // 期间用户可能已经换了目录
        if trail.last == url {
            node = result
            scanning = false
        }
    }

    func cancel() { task?.cancel() }

    func remove(_ child: FolderNode, choice: RemovalChoice) async {
        let mode = choice.mode
        let url = child.url
        let r = await Task.detached(priority: .userInitiated) { await Cleaner.remove([url], mode: mode) }.value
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
    let inventory = AppInventory()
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
        apps = await Task.detached(priority: .userInitiated) { await inventory.listApps(progress: handler) }.value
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

    func select(_ id: String?) async {
        selectedID = id
        leftovers = []
        leftoverSelection = []
        guard let app = selectedApp else { return }
        loadingLeftovers = true
        let inventory = self.inventory
        let found = await Task.detached(priority: .userInitiated) { await inventory.leftovers(for: app) }.value
        guard selectedID == app.id else { return }
        leftovers = found
        leftoverSelection = Set(found.filter { !$0.matchedByName }.map(\.id))
        loadingLeftovers = false
    }

    var removalSize: UInt64 {
        (selectedApp?.size ?? 0) + leftovers.filter { leftoverSelection.contains($0.id) }.reduce(0) { $0 + $1.size }
    }

    func runningInstances(of app: InstalledApp) -> [NSRunningApplication] {
        guard let id = app.bundleIdentifier else { return [] }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id)
    }

    /// 先请应用退出，最多等 5 秒。
    func quit(_ app: InstalledApp) async -> Bool {
        let running = runningInstances(of: app)
        running.forEach { $0.terminate() }
        for _ in 0..<25 {
            if runningInstances(of: app).isEmpty { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return runningInstances(of: app).isEmpty
    }

    /// 应用和勾选的残留文件一起移到废纸篓。
    func uninstall(_ app: InstalledApp) async {
        let urls = [app.url] + leftovers.filter { leftoverSelection.contains($0.id) }.map(\.url)
        let r = await Task.detached(priority: .userInitiated) { await Cleaner.remove(urls, mode: .moveToTrash) }.value
        lastRemoval = r
        lastRemovedAppName = app.name
        if r.removed.contains(where: { $0.path == app.url.path }) {
            apps.removeAll { $0.id == app.id }
            selectedID = nil
            leftovers = []
            leftoverSelection = []
        }
    }
}

// MARK: - 启动项

@MainActor
@Observable
final class LaunchItemsModel {
    var items: [LaunchItem] = []
    var loading = false
    var loaded = false
    var errorMessage: String?

    func scan() async {
        guard !loading else { return }
        loading = true
        items = await Task.detached(priority: .userInitiated) { await LaunchItemScanner.scan() }.value
        loading = false
        loaded = true
    }

    func remove(_ item: LaunchItem) async {
        errorMessage = nil
        do {
            try await Task.detached(priority: .userInitiated) { try await LaunchItemScanner.removeUserAgent(item) }.value
            items.removeAll { $0.id == item.id }
        } catch {
            errorMessage = error.localizedDescription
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
