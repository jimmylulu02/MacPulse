import Foundation

/// 后端给人看的文字用哪种语言。界面层在启动和切换语言时设置；任何线程可读。
public enum PulseLanguage {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _isChinese = true
    nonisolated(unsafe) private static var _changeCount = 0

    public static var isChinese: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _isChinese }
        set {
            lock.lock()
            if _isChinese != newValue { _isChinese = newValue; _changeCount += 1 }
            lock.unlock()
        }
    }

    /// 语言真的换过几次（设成同一种语言不算）。在后台按语言生成文字的地方，算之前和算之后各读一次，
    /// 不一样就说明算的期间切换过（哪怕又切回来了），结果可能中英混杂。
    public static var changeCount: Int {
        lock.lock(); defer { lock.unlock() }; return _changeCount
    }
}

/// 双语文字：tr("中文", "English")。
@inline(__always)
func tr(_ zh: String, _ en: String) -> String {
    PulseLanguage.isChinese ? zh : en
}
