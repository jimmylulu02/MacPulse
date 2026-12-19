import Foundation

/// 系统给每个进程的字形缓存（画文字时栅格化好的字形位图）。
///
/// SwiftUI 在 Mac 上用 CPU 画文字。数字按位滚动时，每一帧字形的大小、模糊都不一样，每一帧都是新的缓存项；
/// 系统默认的上限名义上是 16 MB，但它只按位图本身的字节记账，实际占用（含分配的整块和记录）约是它的 6 倍，
/// 主窗口开着几分钟就攒到 100 MB 以上。把名义上限压到 1 MB（实际约 6 MB，够放几千个常用字形，中文界面也够），
/// 画出来的文字完全一样，只是不常用的字形下次要用时重新栅格化一次。
///
/// 用到的 CGFontCacheGetLocalCache / CGFontCacheSetMaxSize 不是公开接口：运行时按名字查找，
/// 找不到（系统改了）就什么都不做，App 照常运行，只是内存回到系统默认的样子。
/// 只在实测过的系统大版本（macOS 26、27）上调用：新系统里同名函数的参数可能变了，不冒这个险。
/// 也可以关掉：defaults write <bundle id> MacPulseDisableGlyphCacheCap -bool YES。
enum GlyphCache {
    /// 名义上限（字节）。
    static let limitBytes = 1 << 20
    /// 实测过的系统大版本。
    static let verifiedMajorVersions: Set<Int> = [26, 27]
    static let disableKey = "MacPulseDisableGlyphCacheCap"

    /// 这个系统上要不要设上限：大版本实测过、没有被偏好设置关掉。
    static func shouldApply(osMajor: Int, disabled: Bool) -> Bool {
        !disabled && verifiedMajorVersions.contains(osMajor)
    }

    static var shouldApplyHere: Bool {
        shouldApply(osMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                    disabled: UserDefaults.standard.bool(forKey: disableKey))
    }

    private typealias GetLocalCache = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias SetMaxSize = @convention(c) (UnsafeMutableRawPointer, Int) -> Void
    private typealias GetMaxSize = @convention(c) (UnsafeMutableRawPointer) -> Int

    /// RTLD_DEFAULT：在进程已加载的所有库里找。
    private static let anyImage = UnsafeMutableRawPointer(bitPattern: -2)

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        dlsym(anyImage, name).map { unsafeBitCast($0, to: type) }
    }

    private static var localCache: UnsafeMutableRawPointer? {
        symbol("CGFontCacheGetLocalCache", as: GetLocalCache.self)?()
    }

    /// 启动时调用一次。返回是否设置成功（系统没实测过、被关掉、找不到接口时什么都不做，返回 false）。
    @discardableResult
    static func applyLimit(_ bytes: Int = limitBytes, allowed: Bool = shouldApplyHere) -> Bool {
        guard allowed, bytes > 0, let cache = localCache, let setMax = symbol("CGFontCacheSetMaxSize", as: SetMaxSize.self) else { return false }
        setMax(cache, bytes)
        return true
    }

    /// 当前的名义上限；读不到时为 nil（测试用）。
    static var currentLimit: Int? {
        guard let cache = localCache, let getMax = symbol("CGFontCacheGetMaxSize", as: GetMaxSize.self) else { return nil }
        return getMax(cache)
    }
}
