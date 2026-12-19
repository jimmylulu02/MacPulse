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
    let compress = try #require(position(of: "ditto --noclone --hfsCompression \"$STAGE\" \"$NEW\"", in: script))
    let verify = try #require(position(of: "if ! codesign --verify --strict \"$NEW\"; then", in: script))
    // 签名会重写程序文件（写出来不压缩），所以先签名、再压缩、最后核对签名
    #expect(sign < compress && compress < verify)
    #expect(script.contains("compressed"))
}

/// 新的应用包压缩、核对签名都通过了，才删掉上一次打好的：中途失败时旧的原样留着。
@Test func buildScriptKeepsTheOldBundleUntilTheNewOneVerifies() throws {
    let script = try buildScript()
    let verify = try #require(position(of: "if ! codesign --verify --strict \"$NEW\"; then", in: script))
    let compressedCheck = try #require(position(of: "if [[ \"$FLAGS_LINE\" != *compressed* ]]; then", in: script))
    // 旧的先挪到一边（不删），新的放进来；都成功了才删挪开的旧包，出错就放回去（见 ReviewRound7Tests）
    let moveOld = try #require(position(of: "mv \"./$APP\" \"./$OLD\"", in: script))
    let placeNew = try #require(position(of: "mv \"./$NEW\" \"./$APP\"", in: script))
    #expect(compressedCheck < moveOld && verify < moveOld && moveOld < placeNew)
    // 删 ./$APP 只在换上的新包出了问题时（放回旧的之前）
    #expect(script.components(separatedBy: "rm -rf \"./$APP\"").count == 2)
    #expect(script.contains("if [ \"$PLACED_APP\" = 1 ]; then rm -rf \"./$APP\"; fi"))
    // 新的暂存目录也不能是符号链接
    #expect(script.contains("build/MacPulse.app.new") && script.contains("MacPulse.app.stage MacPulse.app.new"))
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

/// build/ 里的每一次删、建、写都发生在「只解析一次 build、进去核对过」之后，并且之后只用相对路径：
/// 编译期间有人把 build 换成指向别处的链接，也删不到、写不到仓库外。
@Test func buildScriptResolvesBuildOnceBeforeTouchingIt() throws {
    let script = try buildScript()
    let resolve = try #require(position(of: "\ncd -P build\n", in: script))
    let check = try #require(position(of: "if [ \"$(pwd -P)\" != \"$ROOT/build\" ]; then", in: script))
    #expect(resolve < check)
    // 只有这一处 cd -P build（不再在中途重新解析）
    #expect(script.components(separatedBy: "cd -P build").count == 2)
    let lines = script.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let resolveLine = try #require(lines.firstIndex(of: "cd -P build"))
    for (index, raw) in lines.enumerated() {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard !line.hasPrefix("#") else { continue }
        let writes = line.hasPrefix("rm ") || line.hasPrefix("mkdir ") || line.hasPrefix("cp ") || line.hasPrefix("mv ")
            || line.hasPrefix("ditto ") || line.hasPrefix("strip ") || line.hasPrefix("dsymutil ") || line.hasPrefix(": >")
            || line.hasPrefix("cat >") || (line.contains(" -o ") && !line.contains("grep -o")) || line.contains("-emit-module-path")
        guard writes else { continue }
        // 唯一的例外：解析前建出 build 本身；--clean-build 删的是仓库里的 .build（不在 build/ 里）
        if line == "mkdir -p build" || line == "rm -rf ./.build" { continue }
        #expect(index > resolveLine, "第 \(index + 1) 行在解析 build 之前就写了：\(line)")
        // 之后不再用 build/ 开头的路径（会重新按名字解析）
        #expect(!line.contains(" build/"), "第 \(index + 1) 行：\(line)")
    }
    #expect(script.contains("rm -rf ./AppIcon.iconset"))
    #expect(!script.contains("rm -rf build/AppIcon.iconset"))
    // 源文件、脚本在 cd 之后用绝对路径
    #expect(script.contains("CORE_SOURCES+=(\"$ROOT/$f\")") && script.contains("\"$ROOT/Agent/MacPulseAgent.m\""))
    #expect(script.contains("bash \"$ROOT/scripts/check_no_drill.sh\" \"$BIN\""))
}

/// agent 不能 execv 自己（换了程序映像后系统不再显示它的菜单栏图标）：省空间的分配方式由 Info.plist 的 LSEnvironment 给，
/// 界面把 agent 拉回来时也带上；拉起界面时去掉，界面用默认方式。
@Test func agentGetsSpaceEfficientMallocWithoutReexec() throws {
    let script = try buildScript()
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let agent = try String(contentsOf: root.appendingPathComponent("Agent/MacPulseAgent.m"), encoding: .utf8)
    let link = try String(contentsOf: root.appendingPathComponent("Sources/MacPulse/Support/AgentLink.swift"), encoding: .utf8)
    #expect(!agent.contains("execv(") && !agent.contains("execve(") && !agent.contains("posix_spawn"))
    #expect(script.contains("<key>LSEnvironment</key>"))
    #expect(script.contains("<key>MallocSpaceEfficient</key><string>1</string>"))
    #expect(script.contains("<key>MACPULSE_AGENT_SPACE</key><string>1</string>"))
    #expect(agent.contains("if (env[@\"MACPULSE_AGENT_SPACE\"]) [env removeObjectForKey:@\"MallocSpaceEfficient\"];"))
    #expect(agent.contains("[env removeObjectForKey:@\"MACPULSE_AGENT_SPACE\"];"))
    #expect(link.contains("env[\"MallocSpaceEfficient\"] = \"1\""))
    // 没有这个标记，拉回来的 agent 再拉起界面时就去不掉 MallocSpaceEfficient
    #expect(link.contains("env[\"MACPULSE_AGENT_SPACE\"] = \"1\""))
}
