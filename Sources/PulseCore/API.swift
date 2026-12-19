// PulseCore 对外接口（冻结）。
//
// 这个文件里的 public 类型、属性、方法签名是界面层依赖的契约：
// - 不改名、不删、不改参数和返回类型；
// - 可以新增 public 成员（只增不改），可以新增任意 internal/private 代码和文件；
//
// 单位约定：字节一律 UInt64；比例一律 0...1 的 Double；温度为摄氏度；时间为秒。

import Foundation

// MARK: - 机器信息

public struct SystemInfo: Sendable, Equatable {
    public var modelIdentifier: String      // 例如 "Mac16,8"
    public var modelName: String            // 例如 "MacBook Pro"（尽力而为，拿不到时用 modelIdentifier）
    public var chip: String                 // 例如 "Apple M4 Pro"
    public var performanceCores: Int
    public var efficiencyCores: Int
    public var totalCores: Int
    public var physicalMemory: UInt64
    public var osVersion: String            // 例如 "macOS 27.2.1 (26B131)"
    public var hostName: String
    public var bootDate: Date

    public init(modelIdentifier: String, modelName: String, chip: String, performanceCores: Int,
                efficiencyCores: Int, totalCores: Int, physicalMemory: UInt64, osVersion: String,
                hostName: String, bootDate: Date) {
        self.modelIdentifier = modelIdentifier; self.modelName = modelName; self.chip = chip
        self.performanceCores = performanceCores; self.efficiencyCores = efficiencyCores
        self.totalCores = totalCores; self.physicalMemory = physicalMemory
        self.osVersion = osVersion; self.hostName = hostName; self.bootDate = bootDate
    }
}

// MARK: - 实时状态

public struct CPUUsage: Sendable, Equatable {
    public var user: Double                 // 0...1，全部核心平均
    public var system: Double               // 0...1
    public var idle: Double                 // 0...1
    public var perCore: [Double]            // 每个核心 0...1，顺序与系统核心编号一致
    public var loadAverage: [Double]        // 1/5/15 分钟，3 个元素
    public var total: Double { min(1, max(0, user + system)) }

    public init(user: Double, system: Double, idle: Double, perCore: [Double], loadAverage: [Double]) {
        self.user = user; self.system = system; self.idle = idle
        self.perCore = perCore; self.loadAverage = loadAverage
    }
}

public enum MemoryPressure: String, Sendable, Equatable {
    case normal, warning, critical
}

public struct MemoryUsage: Sendable, Equatable {
    public var total: UInt64
    public var used: UInt64                 // = app + wired + compressed（与「活动监视器」口径一致）
    public var app: UInt64
    public var wired: UInt64
    public var compressed: UInt64
    public var cached: UInt64               // 文件缓存 + 可清除
    public var free: UInt64
    public var swapUsed: UInt64
    public var swapTotal: UInt64
    public var pressure: MemoryPressure

    public init(total: UInt64, used: UInt64, app: UInt64, wired: UInt64, compressed: UInt64,
                cached: UInt64, free: UInt64, swapUsed: UInt64, swapTotal: UInt64, pressure: MemoryPressure) {
        self.total = total; self.used = used; self.app = app; self.wired = wired
        self.compressed = compressed; self.cached = cached; self.free = free
        self.swapUsed = swapUsed; self.swapTotal = swapTotal; self.pressure = pressure
    }
}

public struct DiskVolume: Sendable, Equatable, Identifiable {
    public var id: String { mountPoint }
    public var name: String
    public var mountPoint: String
    public var total: UInt64
    public var available: UInt64            // volumeAvailableCapacityForImportantUsage（含可清除空间）
    public var isInternal: Bool
    public var isRemovable: Bool
    public var fileSystem: String           // 例如 "apfs"
    public var used: UInt64 { total > available ? total - available : 0 }

    public init(name: String, mountPoint: String, total: UInt64, available: UInt64,
                isInternal: Bool, isRemovable: Bool, fileSystem: String) {
        self.name = name; self.mountPoint = mountPoint; self.total = total; self.available = available
        self.isInternal = isInternal; self.isRemovable = isRemovable; self.fileSystem = fileSystem
    }
}

public struct BatteryStatus: Sendable, Equatable {
    public var level: Double                // 0...1
    public var isCharging: Bool
    public var isPluggedIn: Bool
    public var isFullyCharged: Bool
    public var cycleCount: Int?
    public var designCapacity: Int?         // mAh
    public var fullChargeCapacity: Int?     // mAh（AppleRawMaxCapacity / FullChargeCapacity）
    public var health: Double?              // fullChargeCapacity / designCapacity，0...1（可略大于 1）
    public var condition: String?           // "正常"/"Normal" 或 "建议维修"/"Service Recommended"
    public var temperature: Double?         // 摄氏度
    public var timeRemainingMinutes: Int?   // 放电时到空、充电时到满；计算中或未知为 nil
    public var adapterWatts: Int?

    public init(level: Double, isCharging: Bool, isPluggedIn: Bool, isFullyCharged: Bool,
                cycleCount: Int?, designCapacity: Int?, fullChargeCapacity: Int?, health: Double?,
                condition: String?, temperature: Double?, timeRemainingMinutes: Int?, adapterWatts: Int?) {
        self.level = level; self.isCharging = isCharging; self.isPluggedIn = isPluggedIn
        self.isFullyCharged = isFullyCharged; self.cycleCount = cycleCount
        self.designCapacity = designCapacity; self.fullChargeCapacity = fullChargeCapacity
        self.health = health; self.condition = condition; self.temperature = temperature
        self.timeRemainingMinutes = timeRemainingMinutes; self.adapterWatts = adapterWatts
    }
}

public struct NetworkUsage: Sendable, Equatable {
    public var downloadBytesPerSecond: Double
    public var uploadBytesPerSecond: Double
    public var totalReceived: UInt64        // 现有物理网卡的累计值；拔掉的网卡不算在内
    public var totalSent: UInt64
    public var primaryInterface: String?    // 例如 "en0"
    public var localIPv4: String?
    public var connectionType: String?      // "Wi-Fi" / "以太网"("Ethernet") / nil

    public init(downloadBytesPerSecond: Double, uploadBytesPerSecond: Double, totalReceived: UInt64,
                totalSent: UInt64, primaryInterface: String?, localIPv4: String?, connectionType: String?) {
        self.downloadBytesPerSecond = downloadBytesPerSecond; self.uploadBytesPerSecond = uploadBytesPerSecond
        self.totalReceived = totalReceived; self.totalSent = totalSent
        self.primaryInterface = primaryInterface; self.localIPv4 = localIPv4; self.connectionType = connectionType
    }
}

public struct GPUUsage: Sendable, Equatable {
    public var utilization: Double?         // 0...1，IOAccelerator 的 "Device Utilization %"
    public var name: String?

    public init(utilization: Double?, name: String?) {
        self.utilization = utilization; self.name = name
    }
}

public struct DiskIOUsage: Sendable, Equatable {
    public var readBytesPerSecond: Double   // 所有物理盘合计（IOBlockStorageDriver 的 Statistics 差值）
    public var writeBytesPerSecond: Double

    public init(readBytesPerSecond: Double, writeBytesPerSecond: Double) {
        self.readBytesPerSecond = readBytesPerSecond; self.writeBytesPerSecond = writeBytesPerSecond
    }
}

public enum ThermalLevel: String, Sendable, Equatable {
    case nominal, fair, serious, critical   // 对应 ProcessInfo.ThermalState
}

public struct SystemSnapshot: Sendable, Equatable {
    public var timestamp: Date
    public var cpu: CPUUsage
    public var memory: MemoryUsage
    public var disks: [DiskVolume]          // 只含用户可见的卷（启动卷在第一个）
    public var diskIO: DiskIOUsage
    public var battery: BatteryStatus?      // 台式机为 nil
    public var network: NetworkUsage
    public var gpu: GPUUsage
    public var thermal: ThermalLevel
    public var uptime: TimeInterval

    public init(timestamp: Date, cpu: CPUUsage, memory: MemoryUsage, disks: [DiskVolume],
                diskIO: DiskIOUsage, battery: BatteryStatus?, network: NetworkUsage, gpu: GPUUsage,
                thermal: ThermalLevel, uptime: TimeInterval) {
        self.timestamp = timestamp; self.cpu = cpu; self.memory = memory; self.disks = disks
        self.diskIO = diskIO
        self.battery = battery; self.network = network; self.gpu = gpu
        self.thermal = thermal; self.uptime = uptime
    }
}

public enum ProcessSort: Sendable {
    case cpu, memory
}

public struct ProcessSample: Sendable, Equatable, Identifiable {
    public var id: Int32 { pid }
    public var pid: Int32
    public var name: String
    public var cpuPercent: Double           // 与「活动监视器」一致，单核满载 = 100，可超过 100
    public var memoryBytes: UInt64          // 物理内存占用 phys_footprint（与「活动监视器」的「内存」列同口径）
    public var user: String?
    public var executablePath: String?
    /// 进程启动时刻（mach 时间）。和 pid 一起确定「还是不是同一个进程」：pid 会被复用，启动时刻不会。
    public var startTime: UInt64?

    public init(pid: Int32, name: String, cpuPercent: Double, memoryBytes: UInt64,
                user: String?, executablePath: String?, startTime: UInt64? = nil) {
        self.pid = pid; self.name = name; self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes; self.user = user; self.executablePath = executablePath
        self.startTime = startTime
    }
}

/// 有状态的采样器。界面每 1~2 秒调用一次 `sample()`；CPU 占用、网速等速率由相邻两次调用的差值算出，
/// 第一次调用时速率为 0。可以从任意线程调用（内部加锁）。
public final class SystemMonitor: @unchecked Sendable {
    private let sampler = SystemSampler()
    private let processes = ProcessSampler()

    public init() {}

    /// 机器静态信息。可缓存。
    public func systemInfo() -> SystemInfo {
        SystemSampler.systemInfo
    }

    /// 采一次全量状态。要求单次调用 < 50ms（不能在这里跑外部命令）。
    public func sample() -> SystemSnapshot {
        sampler.sample()
    }

    /// 占用最高的进程。cpuPercent 由与上一次 topProcesses 调用的差值算出（第一次为 0 或用累计值估算均可）。
    /// 要求单次调用 < 300ms。
    public func topProcesses(limit: Int, sortBy: ProcessSort) -> [ProcessSample] {
        processes.topProcesses(limit: limit, sortBy: sortBy)
    }
}

public enum ProcessControl {
    /// 结束进程：force=false 发 SIGTERM，true 发 SIGKILL。
    /// 拒绝 pid <= 1、本进程、不属于当前用户的进程，以及会话关键进程（见 isCritical）；
    /// 给了 expectedStart 时，进程启动时刻对不上（pid 已被别的进程复用）也拒绝。成功发送信号返回 true。
    public static func terminate(pid: Int32, force: Bool, expectedStart: UInt64? = nil) -> Bool {
        ProcessSampler.terminate(pid: pid, force: force, expectedStart: expectedStart)
    }

    /// 结束后会让整个登录会话退出的进程（例如 loginwindow），界面不提供退出操作，terminate 也拒绝。
    /// 可执行文件路径读不到时（程序文件在运行中被更新替换）才按进程名判断；读得到就只看路径，
    /// 用户自己的同名小工具不受影响。
    public static func isCritical(executablePath: String?, name: String? = nil) -> Bool {
        guard let path = executablePath else { return name.map { ProcessSampler.criticalNames.contains($0) } ?? false }
        return ProcessSampler.criticalExecutables.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// 进程现在的启动时刻；进程不存在时为 nil。
    public static func startTime(pid: Int32) -> UInt64? { ProcessSampler.startTime(pid) }

    /// 进程现在的可执行文件路径；读不到时为 nil。
    public static func executablePath(pid: Int32) -> String? { ProcessSampler.currentExecutablePath(pid) }
}

// MARK: - 扫描进度

public struct ScanProgress: Sendable, Equatable {
    public var phase: String                // 给人看的中文阶段名，例如「正在扫描用户缓存」
    public var currentPath: String?
    public var fractionCompleted: Double?   // 0...1，无法估计时为 nil
    public var bytesFound: UInt64

    public init(phase: String, currentPath: String?, fractionCompleted: Double?, bytesFound: UInt64) {
        self.phase = phase; self.currentPath = currentPath
        self.fractionCompleted = fractionCompleted; self.bytesFound = bytesFound
    }
}

public typealias ProgressHandler = @Sendable (ScanProgress) -> Void

// MARK: - 系统垃圾

public enum JunkCategory: String, CaseIterable, Sendable, Identifiable, Hashable {
    case userCaches          // ~/Library/Caches 下各子目录
    case userLogs            // ~/Library/Logs 下的日志、崩溃报告
    case xcodeJunk           // DerivedData、iOS DeviceSupport、模拟器缓存等
    case developerCaches     // npm / yarn / pnpm / pip / Homebrew / Go / Gradle 等下载缓存
    case browserCaches       // Chrome / Edge / Firefox / Arc 等浏览器的缓存目录（不含历史记录、Cookie、密码）
    case installerFiles      // 下载文件夹里的 .dmg / .pkg / .mpkg / .xip 安装包
    case trash               // 废纸篓

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .userCaches: return tr("用户缓存", "User Caches")
        case .userLogs: return tr("日志与崩溃报告", "Logs & Crash Reports")
        case .xcodeJunk: return tr("Xcode 垃圾", "Xcode Junk")
        case .developerCaches: return tr("开发工具缓存", "Developer Caches")
        case .browserCaches: return tr("浏览器缓存", "Browser Caches")
        case .installerFiles: return tr("安装包", "Installer Files")
        case .trash: return tr("废纸篓", "Trash")
        }
    }

    public var detail: String {
        switch self {
        case .userCaches: return tr("临时文件，需要时会重新生成", "Temporary files, recreated when needed")
        case .userLogs: return tr("应用和系统的运行记录", "App and system log files")
        case .xcodeJunk: return tr("编译产物、缓存和设备符号，需要时会重建", "Build products, caches and device symbols, recreated when needed")
        case .developerCaches: return tr("包管理器和编译缓存，需要时会重建", "Package manager and build caches, recreated when needed")
        case .browserCaches: return tr("不含浏览记录、Cookie 和密码", "Excludes history, cookies and passwords")
        case .installerFiles: return tr("已下载的 .dmg、.pkg 等文件", "Downloaded .dmg, .pkg and similar files")
        case .trash: return tr("清空后无法恢复", "Cannot be recovered after emptying")
        }
    }
}

public struct JunkItem: Sendable, Identifiable, Hashable {
    public var id: String { url.path }
    public var url: URL
    public var category: JunkCategory
    public var name: String                 // 给人看的名字，例如「Google Chrome」或目录名
    public var size: UInt64                 // 占用空间（totalFileAllocatedSize 合计）
    public var isDirectory: Bool
    public var modified: Date?
    public var selectedByDefault: Bool      // 界面里默认勾选（安装包和废纸篓默认不勾）

    public init(url: URL, category: JunkCategory, name: String, size: UInt64, isDirectory: Bool,
                modified: Date?, selectedByDefault: Bool) {
        self.url = url; self.category = category; self.name = name; self.size = size
        self.isDirectory = isDirectory; self.modified = modified; self.selectedByDefault = selectedByDefault
    }
}

public struct ScanIssue: Sendable, Hashable {
    public var path: String
    public var reason: String               // 中文，例如「没有权限读取（需要完全磁盘访问权限）」

    public init(path: String, reason: String) {
        self.path = path; self.reason = reason
    }
}

public struct JunkScanResult: Sendable {
    public var items: [JunkItem]            // 每类内部按 size 从大到小
    public var issues: [ScanIssue]
    public var totalSize: UInt64 { items.reduce(0) { $0 + $1.size } }

    public init(items: [JunkItem], issues: [ScanIssue]) {
        self.items = items; self.issues = issues
    }

    public func items(in category: JunkCategory) -> [JunkItem] {
        items.filter { $0.category == category }
    }

    public func size(of category: JunkCategory) -> UInt64 {
        items(in: category).reduce(0) { $0 + $1.size }
    }
}

public final class JunkScanner: Sendable {
    public let home: URL

    /// `home` 可注入，测试时指向临时目录。
    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    /// 扫描指定类别。读不到的路径记进 issues，不抛错。支持 Task 取消（取消时返回已扫到的部分）。
    public func scan(categories: Set<JunkCategory> = Set(JunkCategory.allCases),
                     progress: ProgressHandler? = nil) async -> JunkScanResult {
        var scanner = JunkScan(home: home, progress: progress)
        return scanner.scan(categories: categories)
    }
}

// MARK: - 删除（所有删除都必须走这里）

public enum RemovalMode: Sendable {
    case moveToTrash        // 默认：移到废纸篓，可恢复
    case deletePermanently  // 只用于清空废纸篓这类场景
}

public struct RemovalFailure: Sendable, Hashable {
    public var url: URL
    public var reason: String               // 中文

    public init(url: URL, reason: String) {
        self.url = url; self.reason = reason
    }
}

public struct RemovalResult: Sendable {
    public var removed: [URL]
    public var freedBytes: UInt64           // 删除前测得的占用空间合计
    public var failures: [RemovalFailure]

    public init(removed: [URL], freedBytes: UInt64, failures: [RemovalFailure]) {
        self.removed = removed; self.freedBytes = freedBytes; self.failures = failures
    }
}

public enum Cleaner {
    /// 判断一个路径能不能删。规则见 Codex 任务说明（保护名单 + 允许范围），被拒时返回中文原因。
    public static func refusalReason(for url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        CleanerImplementation.refusalReason(for: url, home: home)
    }

    /// 逐个删除；被 refusalReason 拒绝的进 failures，不删。
    /// 每次调用把结果追加写入 ~/Library/Logs/MacPulse/removals.log（时间、模式、路径、大小、成败）。
    /// 日志超过 1 MiB 时整份压缩存成同目录的 removals-<时间>.log.gz 再接着记，旧记录不删。
    /// stillValid：调用方的最后核对（例如扫描时记下的文件身份），在算完大小之后、紧挨着删除之前调用；返回 false 的不删。
    public static func remove(_ urls: [URL], mode: RemovalMode,
                              home: URL = FileManager.default.homeDirectoryForCurrentUser,
                              stillValid: (@Sendable (URL) -> Bool)? = nil) async -> RemovalResult {
        CleanerImplementation.remove(urls, mode: mode, home: home, stillValid: stillValid)
    }
}

// MARK: - 大文件与旧文件

public enum FileKind: String, Sendable, CaseIterable, Hashable {
    case video, audio, image, archive, diskImage, document, other

    public var title: String {
        switch self {
        case .video: return tr("视频", "Video")
        case .audio: return tr("音频", "Audio")
        case .image: return tr("图片", "Images")
        case .archive: return tr("压缩包", "Archives")
        case .diskImage: return tr("磁盘映像", "Disk Images")
        case .document: return tr("文档", "Documents")
        case .other: return tr("其他", "Other")
        }
    }
}

public struct LargeFile: Sendable, Identifiable, Hashable {
    public var id: String { url.path }
    public var url: URL
    public var size: UInt64
    public var modified: Date?
    public var lastOpened: Date?            // contentAccessDate
    public var kind: FileKind

    public init(url: URL, size: UInt64, modified: Date?, lastOpened: Date?, kind: FileKind) {
        self.url = url; self.size = size; self.modified = modified
        self.lastOpened = lastOpened; self.kind = kind
    }
}

public final class LargeFileScanner: Sendable {
    public let roots: [URL]
    public let minimumSize: UInt64
    public let excluded: [URL]

    /// 默认扫描家目录，排除 ~/Library 和 ~/.Trash；不进入 .app 等包内部；
    /// 跳过 iCloud 未下载的占位文件（SF_DATALESS），绝不读取文件内容（避免触发下载）。
    public init(roots: [URL] = [FileManager.default.homeDirectoryForCurrentUser],
                minimumSize: UInt64 = 50 * 1024 * 1024,
                excluded: [URL] = [
                    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library"),
                    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash"),
                ]) {
        self.roots = roots; self.minimumSize = minimumSize; self.excluded = excluded
    }

    /// 结果按 size 从大到小。支持 Task 取消。
    public func scan(progress: ProgressHandler? = nil) async -> [LargeFile] {
        LargeFileScan.scan(roots: roots, minimumSize: minimumSize, excluded: excluded, progress: progress)
    }
}

// MARK: - 空间透镜

public struct FolderNode: Sendable, Identifiable, Hashable {
    public var id: String { url.path }
    public var url: URL
    public var name: String
    public var size: UInt64                 // 递归合计的占用空间
    public var isDirectory: Bool
    public var isPackage: Bool              // .app、.photoslibrary 等包，界面当文件处理
    public var children: [FolderNode]       // 只展开一层，按 size 从大到小；文件和包没有子节点

    public init(url: URL, name: String, size: UInt64, isDirectory: Bool, isPackage: Bool, children: [FolderNode]) {
        self.url = url; self.name = name; self.size = size
        self.isDirectory = isDirectory; self.isPackage = isPackage; self.children = children
    }
}

/// 保留一份「目录 -> 大小」缓存：对一个已扫描过的目录的子目录再调用 analyze，应在 1 秒内返回。
public final class SpaceAnalyzer: @unchecked Sendable {
    private let analysis = SpaceAnalysis()

    public init() {}

    /// 计算 url 下每个直接子项的递归大小，返回展开一层的节点。支持 Task 取消。
    public func analyze(_ url: URL, progress: ProgressHandler? = nil) async -> FolderNode {
        analysis.analyze(url, progress: progress)
    }

    /// 删除文件后让缓存失效（url 及其所有上级目录）。
    public func invalidate(_ url: URL) {
        analysis.invalidate(url)
    }
}

// MARK: - 应用卸载

public struct InstalledApp: Sendable, Identifiable, Hashable {
    public var id: String { url.path }
    public var url: URL
    public var name: String
    public var bundleIdentifier: String?
    public var version: String?
    public var size: UInt64
    public var lastUsed: Date?              // Spotlight 的 kMDItemLastUsedDate，拿不到为 nil
    public var isAppStore: Bool             // 包内有 Contents/_MASReceipt

    public init(url: URL, name: String, bundleIdentifier: String?, version: String?, size: UInt64,
                lastUsed: Date?, isAppStore: Bool) {
        self.url = url; self.name = name; self.bundleIdentifier = bundleIdentifier; self.version = version
        self.size = size; self.lastUsed = lastUsed; self.isAppStore = isAppStore
    }
}

public struct AppLeftover: Sendable, Identifiable, Hashable {
    public var id: String { url.path }
    public var url: URL
    public var kind: String                 // 中文，例如「应用支持文件」「缓存」「偏好设置」「容器」
    public var size: UInt64
    public var matchedByName: Bool          // true = 按应用名匹配（可能误判，界面默认不勾）；false = 按 bundle id 匹配

    public init(url: URL, kind: String, size: UInt64, matchedByName: Bool = false) {
        self.url = url; self.kind = kind; self.size = size; self.matchedByName = matchedByName
    }
}

/// 一个装着的应用包和它的 bundle id（resolvedPath：解析过符号链接的路径，用来认同一份拷贝）。
public struct InstalledIdentifier: Sendable, Hashable {
    public var url: URL
    public var resolvedPath: String
    public var identifier: String
    public init(url: URL, resolvedPath: String, identifier: String) {
        self.url = url; self.resolvedPath = resolvedPath; self.identifier = identifier
    }
}

public final class AppInventory: Sendable {
    public let applicationDirectories: [URL]
    public let libraryRoot: URL

    public init(applicationDirectories: [URL] = [
                    URL(fileURLWithPath: "/Applications"),
                    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
                ],
                libraryRoot: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")) {
        self.applicationDirectories = applicationDirectories; self.libraryRoot = libraryRoot
    }

    /// 列出可卸载的应用（排除 com.apple.* 和 /System 下的应用），按名字排序。支持 Task 取消。
    public func listApps(progress: ProgressHandler? = nil) async -> [InstalledApp] {
        AppInventoryScan.listApps(in: applicationDirectories, progress: progress)
    }

    /// 现在还装着的、和 app 同一个 bundle id 的其他拷贝（只读 Info.plist，很快）。app 没有 bundle id 时为空。
    public func otherCopies(of app: InstalledApp) async -> [URL] {
        guard let id = app.bundleIdentifier else { return [] }
        return AppInventoryScan.otherCopies(in: applicationDirectories, identifier: id, excluding: app.url)
    }

    /// 现在装着的所有应用（和 listApps 找的是同一批，只读 Info.plist，很快）：应用包和它的 bundle id。
    /// 卸载前用它现查：残留是不是属于另一个现在装着的应用、还有没有同 id 的另一份拷贝（列表可能是很久以前读的或恢复的）。
    public func installedIdentifiers() async -> [InstalledIdentifier] {
        AppInventoryScan.installedIdentifiers(in: applicationDirectories)
    }

    /// 找这个应用在 libraryRoot 下留下的文件。主要按 bundle id 精确匹配（以及 bundle id + "." 开头的变体）；
    /// 另在 Application Support / Caches / Logs 里按应用名「完全相同」匹配，并标 matchedByName = true。
    /// 不做模糊匹配，宁可漏不可错。按 size 从大到小。
    public func leftovers(for app: InstalledApp) async -> [AppLeftover] {
        AppInventoryScan.leftovers(for: app, library: libraryRoot)
    }
}

// MARK: - 启动项

public enum LaunchItemScope: String, Sendable, Hashable {
    case userAgent      // ~/Library/LaunchAgents
    case globalAgent    // /Library/LaunchAgents
    case globalDaemon   // /Library/LaunchDaemons

    public var title: String {
        switch self {
        case .userAgent: return tr("当前用户", "This User")
        case .globalAgent: return tr("所有用户", "All Users")
        case .globalDaemon: return tr("系统后台服务", "System Daemon")
        }
    }
}

public enum CodeSignature: Sendable, Hashable {
    case apple
    case developerID(team: String)
    case adHoc
    case unsigned
    case unknown        // 可执行文件不存在或检查失败
}

public enum LaunchItemRisk: Sendable, Hashable {
    case missingExecutable              // 指向的程序已不存在（多半是卸载残留）
    case unsigned                       // 未签名或 ad-hoc 签名
    case suspiciousLocation(String)     // 程序位于 /tmp、/private/var/tmp、隐藏目录等

    public var title: String {
        switch self {
        case .missingExecutable: return tr("程序已不存在", "Program Missing")
        case .unsigned: return tr("未签名", "Unsigned")
        case .suspiciousLocation: return tr("位置可疑", "Unusual Location")
        }
    }
}

public struct LaunchItem: Sendable, Identifiable, Hashable {
    public var id: String { plistURL.path }
    public var label: String
    public var plistURL: URL
    public var scope: LaunchItemScope
    public var programPath: String?
    public var programExists: Bool
    public var runAtLoad: Bool
    public var keepAlive: Bool
    public var signature: CodeSignature
    public var risks: [LaunchItemRisk]
    /// 扫描时读到的 plist 内容的 SHA-256（十六进制）。移除前重新读文件核对：同一路径、同一 Label 但内容变了
    /// （例如更新器换成了另一个程序）也不删。没有记录（nil）的一律不删。
    public var contentDigest: String?

    public init(label: String, plistURL: URL, scope: LaunchItemScope, programPath: String?,
                programExists: Bool, runAtLoad: Bool, keepAlive: Bool,
                signature: CodeSignature, risks: [LaunchItemRisk], contentDigest: String? = nil) {
        self.label = label; self.plistURL = plistURL; self.scope = scope; self.programPath = programPath
        self.programExists = programExists; self.runAtLoad = runAtLoad; self.keepAlive = keepAlive
        self.signature = signature; self.risks = risks; self.contentDigest = contentDigest
    }
}

public enum LaunchItemScanner {
    /// 读三个目录下的 plist。`home` 可注入（测试用）；`includeGlobal` 为 false 时只读用户目录。
    public static func scan(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            includeGlobal: Bool = true) async -> [LaunchItem] {
        LaunchItems.scan(home: home, includeGlobal: includeGlobal)
    }

    /// 只允许 userAgent：先 `launchctl bootout gui/<uid>/<label>`（失败可忽略），再把 plist 移到废纸篓。
    public static func removeUserAgent(_ item: LaunchItem) async throws {
        try await LaunchItems.removeUserAgent(item)
    }
}

// MARK: - 安全状态

public struct SecurityStatus: Sendable, Equatable {
    public var sipEnabled: Bool?            // csrutil status
    public var gatekeeperEnabled: Bool?     // spctl --status
    public var fileVaultOn: Bool?           // fdesetup status
    public var firewallEnabled: Bool?       // socketfilterfw --getglobalstate
    public var fullDiskAccess: Bool         // 本应用是否已获得「完全磁盘访问权限」

    public init(sipEnabled: Bool?, gatekeeperEnabled: Bool?, fileVaultOn: Bool?,
                firewallEnabled: Bool?, fullDiskAccess: Bool) {
        self.sipEnabled = sipEnabled; self.gatekeeperEnabled = gatekeeperEnabled
        self.fileVaultOn = fileVaultOn; self.firewallEnabled = firewallEnabled
        self.fullDiskAccess = fullDiskAccess
    }
}

public enum SecurityAuditor {
    /// 跑只读命令，不需要管理员权限；单个命令超时 5 秒按 nil 处理。
    public static func check() async -> SecurityStatus {
        await SecurityChecks.check(home: FileManager.default.homeDirectoryForCurrentUser)
    }
}

// MARK: - 维护任务

public enum MaintenanceTask: String, CaseIterable, Sendable, Identifiable {
    case flushDNS               // dscacheutil -flushcache; killall -HUP mDNSResponder（管理员）
    case freeMemory             // purge（管理员）
    case reindexSpotlight       // mdutil -E /（管理员）
    case rebuildLaunchServices  // lsregister -kill -r -domain local -domain system -domain user（无需管理员）
    case verifyStartupDisk      // diskutil verifyVolume /（无需管理员）

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .flushDNS: return tr("刷新 DNS 缓存", "Flush DNS Cache")
        case .freeMemory: return tr("释放内存", "Free Up Memory")
        case .reindexSpotlight: return tr("重建聚焦索引", "Reindex Spotlight")
        case .rebuildLaunchServices: return tr("重建「打开方式」数据库", "Rebuild “Open With” Database")
        case .verifyStartupDisk: return tr("检查启动磁盘", "Verify Startup Disk")
        }
    }

    public var detail: String {
        switch self {
        case .flushDNS: return tr("无法打开网站时使用", "Use when websites do not load")
        case .freeMemory: return tr("内存压力持续偏高时使用", "Use when memory pressure remains high")
        case .reindexSpotlight: return tr("聚焦无法找到文件时使用，需要较长时间", "Use when Spotlight cannot find files. This takes a long time.")
        case .rebuildLaunchServices: return tr("「打开方式」中有重复或已删除的应用时使用", "Use when “Open With” shows duplicate or deleted apps")
        case .verifyStartupDisk: return tr("仅检查磁盘错误，不进行修改", "Checks for disk errors without making changes")
        }
    }

    public var requiresAdmin: Bool {
        switch self {
        case .flushDNS, .freeMemory, .reindexSpotlight: return true
        case .rebuildLaunchServices, .verifyStartupDisk: return false
        }
    }
}

public struct MaintenanceOutcome: Sendable, Equatable {
    public var task: MaintenanceTask
    public var succeeded: Bool
    public var cancelledByUser: Bool        // 用户在系统密码框点了取消
    public var output: String               // 命令输出（截断到 4000 字符）

    public init(task: MaintenanceTask, succeeded: Bool, cancelledByUser: Bool, output: String) {
        self.task = task; self.succeeded = succeeded
        self.cancelledByUser = cancelledByUser; self.output = output
    }
}

public enum MaintenanceRunner {
    /// 需要管理员的任务用 `osascript -e 'do shell script "…" with administrator privileges'`，
    /// 由系统弹出密码框；本应用不接触密码。
    public static func run(_ task: MaintenanceTask) async -> MaintenanceOutcome {
        await MaintenanceCommands.run(task)
    }
}

// MARK: - AI 额度

/// 显示额度的 AI 工具。
public enum AIProvider: String, Sendable, CaseIterable, Identifiable, Codable {
    case claude, codex, gemini
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        }
    }
}

public enum QuotaWindowKind: String, Sendable, Codable {
    case fiveHour, weekly
}

/// 一个额度窗口（5 小时或每周）。
public struct QuotaWindow: Sendable, Equatable, Codable {
    public var kind: QuotaWindowKind
    /// 剩余比例 0...1。重置时间已过时按已重置处理（1）。
    public var remainingFraction: Double
    /// 下次完全重置的时间；未知、已过或无意义（例如 1970 年）时为 nil。
    public var resetsAt: Date?

    public init(kind: QuotaWindowKind, remainingFraction: Double, resetsAt: Date?) {
        self.kind = kind; self.remainingFraction = remainingFraction; self.resetsAt = resetsAt
    }
}

public struct AIQuota: Sendable, Equatable, Codable {
    public var provider: AIProvider
    /// 先 5 小时、后每周；拿不到的窗口不放。
    public var windows: [QuotaWindow]
    /// 这份数据对应的时间：Codex 是它最后一次记录额度的时间，其他是查询的时间。
    public var asOf: Date
    /// 套餐名，例如 "plus"；拿不到为 nil。
    public var plan: String?

    /// 给人看的套餐名："plus" → "Plus"。
    public static func planLabel(_ plan: String?) -> String? {
        guard let name = plan?.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces),
              !name.isEmpty else { return nil }
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    public init(provider: AIProvider, windows: [QuotaWindow], asOf: Date, plan: String?) {
        self.provider = provider; self.windows = windows; self.asOf = asOf; self.plan = plan
    }
}

public enum AIQuotaError: Error, Sendable, Equatable {
    /// 这台 Mac 上没装这个工具（找不到它的目录或命令）。
    case notInstalled
    /// 装了，但还没有可用的额度记录（例如还没用过）。
    case noData
    /// 读取失败：命令出错、超时、格式变了等，附给人看的原因。
    case failed(String)
}

// MARK: - 网速与 Wi-Fi

public enum ConnectionKind: String, Sendable {
    case wifi, wired, cellular, other
}

public struct SpeedTestResult: Sendable, Equatable {
    public var downloadBitsPerSecond: Double
    public var uploadBitsPerSecond: Double
    /// 网络响应能力，单位 RPM（每分钟往返次数，越高越好）；拿不到为 nil。
    public var responsivenessRPM: Double?
    /// 空闲时的往返延迟（毫秒）；拿不到为 nil。
    public var idleLatencyMilliseconds: Double?
    public var interfaceName: String?
    public var connection: ConnectionKind
    public var date: Date

    public init(downloadBitsPerSecond: Double, uploadBitsPerSecond: Double, responsivenessRPM: Double?,
                idleLatencyMilliseconds: Double?, interfaceName: String?, connection: ConnectionKind, date: Date) {
        self.downloadBitsPerSecond = downloadBitsPerSecond; self.uploadBitsPerSecond = uploadBitsPerSecond
        self.responsivenessRPM = responsivenessRPM; self.idleLatencyMilliseconds = idleLatencyMilliseconds
        self.interfaceName = interfaceName; self.connection = connection; self.date = date
    }
}

public enum SpeedTestError: Error, Sendable, Equatable {
    /// 系统里没有测速工具。
    case unavailable
    /// 被取消。
    case cancelled
    /// 测速失败（没联网、超时等），附给人看的原因。
    case failed(String)
}

public enum WiFiSignal: String, Sendable {
    case excellent, good, fair, poor
}

public struct WiFiStatus: Sendable, Equatable {
    public var interfaceName: String
    public var poweredOn: Bool
    /// 已连上某个网络。
    public var connected: Bool
    /// 网络名称。macOS 要求定位权限才给，拿不到为 nil。
    public var ssid: String?
    public var rssi: Int?                   // dBm，例如 -55
    public var noise: Int?                  // dBm，例如 -92
    public var transmitRateMbps: Double?    // 当前协商速率
    public var channel: Int?
    public var band: String?                // "2.4 GHz" / "5 GHz" / "6 GHz"
    public var channelWidthMHz: Int?
    public var standard: String?            // 例如 "Wi-Fi 6 (802.11ax)"
    public var signal: WiFiSignal?          // 按 RSSI 和信噪比算出的信号等级

    public init(interfaceName: String, poweredOn: Bool, connected: Bool, ssid: String?, rssi: Int?, noise: Int?,
                transmitRateMbps: Double?, channel: Int?, band: String?, channelWidthMHz: Int?,
                standard: String?, signal: WiFiSignal?) {
        self.interfaceName = interfaceName; self.poweredOn = poweredOn; self.connected = connected
        self.ssid = ssid; self.rssi = rssi; self.noise = noise; self.transmitRateMbps = transmitRateMbps
        self.channel = channel; self.band = band; self.channelWidthMHz = channelWidthMHz
        self.standard = standard; self.signal = signal
    }
}
