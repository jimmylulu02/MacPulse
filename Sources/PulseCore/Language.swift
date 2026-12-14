import Foundation

/// 后端给人看的文字用哪种语言。界面层在启动和切换语言时设置；任何线程可读。
public enum PulseLanguage {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _isChinese = true

    public static var isChinese: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _isChinese }
        set { lock.lock(); _isChinese = newValue; lock.unlock() }
    }
}

/// 双语文字：tr("中文", "English")。
@inline(__always)
func tr(_ zh: String, _ en: String) -> String {
    PulseLanguage.isChinese ? zh : en
}
