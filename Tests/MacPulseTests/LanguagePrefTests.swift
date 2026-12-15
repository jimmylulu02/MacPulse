import Testing
@testable import MacPulse

/// 选过 English 再改回「跟随系统」：要看系统的设置，不能看本应用自己写下的语言。
@Test func matchSystemIgnoresTheLanguageTheAppSetForItself() {
    #expect(Prefs.systemIsChinese(global: ["zh-Hans-US", "en-US"], fallback: ["en", "zh-Hans"]))
    #expect(!Prefs.systemIsChinese(global: ["en-US", "zh-Hans"], fallback: ["zh-Hans", "en"]))
    // 读不到系统设置时才用备用的
    #expect(Prefs.systemIsChinese(global: nil, fallback: ["zh-Hant-TW"]))
    #expect(Prefs.systemIsChinese(global: [], fallback: ["zh-Hans"]))
    #expect(!Prefs.systemIsChinese(global: nil, fallback: []))
}
