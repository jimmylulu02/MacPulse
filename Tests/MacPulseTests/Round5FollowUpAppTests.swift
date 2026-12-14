import Foundation
import Testing
@testable import MacPulse
@testable import PulseCore

// 第 5 轮审查后的补充：百分比不会因为异常数字崩溃；退出时不再发起新的额度查询；
// 切换语言后的重算被重新读取打断时，名字最后仍是当前语言；不同分组补上的后缀撞名时改用文件名。

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// 打开以后一直开着的闸门：之前和之后进来的都会放行。
private final class OpenOnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var entered = false
    private var opened = false
    var hasEntered: Bool { lock.withLock { entered } }
    func enterAndWait() {
        let pass = lock.withLock { () -> Bool in entered = true; return opened }
        if pass { return }
        semaphore.wait()
        semaphore.signal()   // 传给下一个等着的
    }
    func open() {
        lock.withLock { opened = true }
        semaphore.signal()
    }
}

private func item(_ label: String, scope: LaunchItemScope = .userAgent, file: String? = nil) -> LaunchItem {
    LaunchItem(label: label, plistURL: URL(fileURLWithPath: "/Users/u/Library/LaunchAgents/\(file ?? label).plist"), scope: scope,
               programPath: nil, programExists: false, runAtLoad: true, keepAlive: false, signature: .unknown, risks: [])
}

@Test func percentDoesNotCrashOnOddNumbers() {
    #expect(Fmt.percent(.nan) == "0%")
    #expect(Fmt.percent(.infinity) == "0%")
    #expect(Fmt.percent(-.infinity) == "0%")
    #expect(Fmt.percent(1e300).hasSuffix("%"))
    #expect(Fmt.percent(0.256) == "26%")
}

@MainActor
@Test func noNewQuotaQueriesStartAfterQuittingBegins() async {
    let calls = Box(0)
    let model = AIQuotaModel(fetch: { _ in
        calls.value += 1
        return .failure(.noData)
    })
    model.cancelAll()
    model.refresh(force: true)
    model.refreshIfNeeded()
    #expect(model.loading.isEmpty)
    await model.waitUntilIdle()
    #expect(calls.value == 0)
}

@MainActor
@Test func relabelInterruptedByAStaleReloadStillEndsInTheCurrentLanguage() async throws {
    let chinese = Box(true)
    let stamp = Box(0)
    let model = LaunchItemsModel()
    model.currentLanguageIsChinese = { chinese.value }
    model.languageStamp = { stamp.value }
    let old = item("com.vendor.old"), new = item("com.vendor.new")
    model.resolveOwner = { LaunchItemOwner(name: "\($0.label) \(chinese.value ? "zh" : "en")", component: nil, appURL: nil, kind: .vendor) }
    await model.show([old])

    // 切到英文；按语言重算（旧列表）卡住，期间重新读取（新列表）也卡住
    chinese.value = false; stamp.value += 1
    let oldGate = OpenOnceGate(), newGate = OpenOnceGate()
    model.resolveOwner = { item in
        // 名字按开始算的那一刻的语言定
        let name = "\(item.label) \(chinese.value ? "zh" : "en")"
        (item.label == new.label ? newGate : oldGate).enterAndWait()
        return LaunchItemOwner(name: name, component: nil, appURL: nil, kind: .vendor)
    }
    let relabel = Task { await model.relabelIfLanguageChanged() }
    for _ in 0..<500 where !oldGate.hasEntered { try await Task.sleep(for: .milliseconds(10)) }
    let reload = Task { await model.show([new]) }
    for _ in 0..<500 where !newGate.hasEntered { try await Task.sleep(for: .milliseconds(10)) }
    try #require(oldGate.hasEntered && newGate.hasEntered)

    // 重新读取算到一半时又切回中文：它的结果是英文的、已经过时
    chinese.value = true; stamp.value += 1
    newGate.open()
    await reload.value
    oldGate.open()
    await relabel.value

    #expect(model.items.map(\.label) == [new.label])
    #expect(model.owner(of: new).name == "com.vendor.new zh")
}

@Test func addedTailsThatMatchAnotherRowFallBackToFileNames() {
    // 两行同名同小字，补上的后缀是 alpha、beta；另有一行本来的小字就是「alpha」
    let a = item("com.v.app.alpha", file: "a-file"), b = item("com.v.app.beta", file: "b-file")
    let c = item("com.v.other", file: "c-file")
    let owners: [String: LaunchItemOwner] = [
        a.id: LaunchItemOwner(name: "Foo", component: nil, appURL: nil, kind: .vendor),
        b.id: LaunchItemOwner(name: "Foo", component: nil, appURL: nil, kind: .vendor),
        c.id: LaunchItemOwner(name: "Foo", component: "alpha", appURL: nil, kind: .vendor),
    ]
    let result = LaunchItemOwnerResolver.disambiguated(owners, items: [a, b, c])
    let shown = [a, b, c].map { result[$0.id]?.fullName ?? "" }
    #expect(Set(shown).count == 3)
    #expect(result[b.id]?.component == "beta")
    #expect(result[a.id]?.component == "a-file")
    #expect(result[c.id]?.component.map { $0.contains("c-file") } == true)
}
