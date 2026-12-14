import Foundation
import Testing
@testable import MacPulse
@testable import PulseCore

// 第一轮审查退回的问题，每条一个测试拦住。

private func app(_ id: String?, path: String = "/Applications/Editor.app") -> InstalledApp {
    InstalledApp(url: URL(fileURLWithPath: path), name: "Editor", bundleIdentifier: id, version: nil,
                 size: 1, lastUsed: nil, isAppStore: false)
}

private func leftover(_ path: String, byName: Bool = false) -> AppLeftover {
    AppLeftover(url: URL(fileURLWithPath: path), kind: "x", size: 1, matchedByName: byName)
}

@MainActor
@Test func leftoverOfAnotherInstalledAppIsExcluded() {
    let stable = app("com.vendor.editor")
    let others = ["com.vendor.editor.beta", "com.other.app"]
    let home = "/Users/u/Library"
    #expect(UninstallerModel.belongsToAnotherApp(leftover("\(home)/Application Support/com.vendor.editor.beta"), target: stable, otherIdentifiers: others))
    #expect(UninstallerModel.belongsToAnotherApp(leftover("\(home)/Preferences/com.vendor.editor.beta.plist"), target: stable, otherIdentifiers: others))
    #expect(UninstallerModel.belongsToAnotherApp(leftover("\(home)/Caches/com.vendor.editor.beta.ShipIt"), target: stable, otherIdentifiers: others))
    #expect(!UninstallerModel.belongsToAnotherApp(leftover("\(home)/Caches/com.vendor.editor"), target: stable, otherIdentifiers: others))
    #expect(!UninstallerModel.belongsToAnotherApp(leftover("\(home)/Caches/com.vendor.editor.helper"), target: stable, otherIdentifiers: others))
}

@MainActor
@Test func onlyExclusiveLeftoversAreSelectedByDefault() {
    let a = app("com.vendor.editor")
    let lib = "/Users/u/Library"
    #expect(UninstallerModel.isExclusive(leftover("\(lib)/Caches/com.vendor.editor"), to: a))
    #expect(UninstallerModel.isExclusive(leftover("\(lib)/Preferences/com.vendor.editor.plist"), to: a))
    #expect(UninstallerModel.isExclusive(leftover("\(lib)/Saved Application State/com.vendor.editor.savedState"), to: a))
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Group Containers/ABCDE12345.com.vendor.editor"), to: a))
    #expect(UninstallerModel.isExclusive(leftover("\(lib)/Preferences/ByHost/com.vendor.editor.5A13A542-57FC-6A0D-8303-ABCDEF012345.plist"), to: a))
    // 前缀变体、按名字匹配的都要用户自己勾
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Caches/com.vendor.editor.helper"), to: a))
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Preferences/com.vendor.editor.beta.plist"), to: a))
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Application Support/Editor", byName: true), to: a))
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Caches/com.vendor.editor"), to: app(nil)))
}

@Test func replacedFileIsNotRemoved() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-identity-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("old.dmg")
    let other = dir.appendingPathComponent("other.dmg")
    try Data("a".utf8).write(to: file)
    try Data("b".utf8).write(to: other)

    let expected = FileIdentity.snapshot([file])
    // 原样：保留
    #expect(FileIdentity.partition([file], expected: expected).keep == [file])
    // 换成另一个同名文件：拒绝
    try FileManager.default.removeItem(at: file)
    try FileManager.default.moveItem(at: other, to: file)
    let swapped = FileIdentity.partition([file], expected: expected)
    #expect(swapped.keep.isEmpty)
    #expect(swapped.changed.count == 1)
    // 扫描时没记到的路径：也拒绝
    #expect(FileIdentity.partition([file], expected: [:]).keep.isEmpty)
}

@MainActor
@Test func runningInstancesMatchBundlePathNotJustIdentifier() {
    // 同一 bundle id 的另一份拷贝不算这一份在运行
    let model = UninstallerModel()
    let copy = app("com.apple.finder", path: "/Users/u/Applications/Finder.app")
    #expect(model.runningInstances(of: copy).isEmpty)
}

// 第二轮审查退回的问题

@Test func inPlaceOverwriteIsDetected() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-overwrite-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("export.mov")
    try Data(repeating: 1, count: 1000).write(to: file)
    let expected = FileIdentity.snapshot([file])
    // 原地改写（O_TRUNC，inode 不变）：大小或修改时间变了也要拒绝
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: 0)
    try handle.write(contentsOf: Data(repeating: 2, count: 10))
    try handle.close()
    #expect(FileIdentity.of(file)?.inode == expected[file.path]?.inode)
    #expect(FileIdentity.partition([file], expected: expected).keep.isEmpty)
}

@MainActor
@Test func suffixesAreOnlyStrippedInTheirOwnDirectory() {
    let stable = app("com.vendor.editor")
    let lib = "/Users/u/Library"
    // 另一个已安装应用的 id 恰好以 .savedState 结尾：按原名也要认出来
    #expect(UninstallerModel.belongsToAnotherApp(leftover("\(lib)/Application Support/com.vendor.editor.savedState"),
                                                  target: stable, otherIdentifiers: ["com.vendor.editor.savedState"]))
    // Application Support 里的目录不去扩展名，不算精确匹配
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Application Support/com.vendor.editor.savedState"), to: stable))
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Caches/com.vendor.editor.plist"), to: stable))
    // 与 bundle id 同名的共享容器也不默认勾
    #expect(!UninstallerModel.isExclusive(leftover("\(lib)/Group Containers/com.vendor.editor"), to: stable))
}
