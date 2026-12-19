import Foundation
import Testing

/// scripts/build_app.sh 的几条约定（真正打包要一分多钟，这里只核对脚本本身）。
private func buildScript() throws -> String {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return try String(contentsOf: root.appendingPathComponent("scripts/build_app.sh"), encoding: .utf8)
}

private func position(of needle: String, in text: String) -> String.Index? {
    text.range(of: needle)?.lowerBound
}

@Test func buildScriptCompressesAfterSigningAndVerifies() throws {
    let script = try buildScript()
    let sign = try #require(position(of: "codesign --force --sign -", in: script))
    // 在 APFS 上 ditto 默认克隆文件，什么也不压缩：必须 --noclone
    let compress = try #require(position(of: "ditto --noclone --hfsCompression \"$STAGE\" \"$APP\"", in: script))
    let verify = try #require(position(of: "codesign --verify --strict \"$APP\"", in: script))
    // 签名会重写程序文件（写出来不压缩），所以先签名、再压缩、最后核对签名
    #expect(sign < compress && compress < verify)
    #expect(script.contains("compressed"))
}

@Test func buildScriptDropsIntermediatesButKeepsSymbols() throws {
    let script = try buildScript()
    // build/obj 在 swift build 和 LTO 两条路上都先删，LTO 编完默认也删；MACPULSE_KEEP_OBJ=1 才留
    let clear = try #require(position(of: "rm -rf \"./$OBJ\"", in: script))
    let spm = try #require(position(of: "MACPULSE_LTO:-1}\" = \"0\"", in: script))
    #expect(clear < spm)
    #expect(script.contains("MACPULSE_KEEP_OBJ:-0}\" != \"1\""))
    // 去符号前把符号表存成 dSYM，对照崩溃报告
    let dsym = try #require(position(of: "dsymutil \"$BIN\"", in: script))
    let strip = try #require(position(of: "strip \"$STAGE/Contents/MacOS/MacPulseUI\"", in: script))
    #expect(dsym < strip)
    #expect(script.contains("--clean-build"))
    // 试运行的副本可以换 bundle id，不碰正式版的设置
    #expect(script.contains("<string>$BUNDLE_ID</string>"))
    #expect(script.contains("MACPULSE_BUNDLE_ID:-com.macpulse.app"))
}
