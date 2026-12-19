import Foundation
import Testing

/// 界面文字要短：每条最多一小句，不写成段的解释。
/// 这里扫源码里所有 L("中文", "English") 和 tr("中文", "English")，太长的直接报出文件和行号。
@Suite struct CopyLengthTests {
    static let maxChinese = 28
    static let maxEnglish = 70

    /// en 为 nil：这一处的写法扫描器认不出来（多行字符串、#"…"# 等），不能当没看见。
    struct Copy { let file: String; let line: Int; let zh: String; let en: String? }

    @Test func everyLineOfInterfaceTextIsShort() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        var all: [Copy] = []
        for file in files {
            all += Self.copies(in: try String(contentsOf: file, encoding: .utf8), file: file.lastPathComponent)
        }
        // 扫描本身坏掉（一条都没认出来）不能算通过
        #expect(all.count > 400, "只认出 \(all.count) 条文字")
        for c in all {
            guard let en = c.en else {
                Issue.record("\(c.file):\(c.line) 请写成 L(\"中文\", \"English\") 这种形式，否则查不了长度")
                continue
            }
            if let why = Self.problem(zh: c.zh, en: en) {
                Issue.record("\(c.file):\(c.line) \(why)：\(c.zh) / \(en)")
            }
            if let word = Self.colloquial(zh: c.zh, en: en) {
                Issue.record("\(c.file):\(c.line) 太口语化（\(word)）：\(c.zh) / \(en)")
            }
        }
    }

    @Test func theOldExplanationsWouldBeCaught() {
        #expect(Self.problem(zh: "网站打不开时用", en: "Use when websites do not load") == nil)
        #expect(Self.problem(zh: "这些是开机或登录时自动在后台运行的程序。被标了风险的不一定是坏东西，但值得看一眼。", en: "Short") != nil)
        // 字数不多，但已经是两句话
        #expect(Self.problem(zh: "加密整个磁盘。别人读不到。", en: "Short") != nil)
        #expect(Self.problem(zh: "短", en: String(repeating: "word ", count: 20)) != nil)
        // 换行后面接着写长段也算
        #expect(Self.problem(zh: "短\\n" + String(repeating: "长", count: 40), en: "Short") != nil)
        #expect(Self.problem(zh: "短", en: "One thing. Another thing. A third thing.") != nil)
        // 插进去的数值不算字数，多行写法、嵌套的 L(…) 也都要认得
        let code = #"""
        Text(L("共 \(Fmt.bytes(items.reduce(0) { $0 + $1.size }))",
               "\(Fmt.bytes(total)) total"))
        Text(L("外\(x.map { L("里", "in") } ?? "")面", "out"))
        Text(L(#"原样"#, #"raw"#)); Text(tr("一半", other)); Text(L("拼", "x" + y)); func L(_ zh: String) {}; L(zh, en)
        """#
        let found = Self.copies(in: code, file: "x")
        #expect(found.map(\.zh) == ["共 ", "外面", "里", "", "一半", "拼"])
        #expect(found.map(\.en) == [" total", "out", "in", nil, nil, nil])
        #expect(found.map(\.line) == [1, 3, 3, 4, 4, 4])
    }

    /// 界面用系统那样的正式说法：「无法读取」，不写「读不了」；英文不用缩写。
    static let casualChinese = ["不了", "没能", "没删", "不上", "不懂", "不到", "打不开", "看看", "用掉", "占地方", "一会儿", "这台", "机器", "只剩", "去开启"]
    static let casualEnglish = ["n’t", "’re ", "’ll ", "it’s", "that’s", "all good", "a while", "right now", "stuff"]

    static func colloquial(zh: String, en: String) -> String? {
        casualChinese.first { zh.contains($0) } ?? casualEnglish.first { en.lowercased().replacingOccurrences(of: "'", with: "’").contains($0) }
    }

    @Test func colloquialWordingIsCaught() {
        #expect(Self.colloquial(zh: " 个位置读不了", en: "ok") != nil)
        #expect(Self.colloquial(zh: "好", en: "3 locations couldn’t be read") != nil)
        #expect(Self.colloquial(zh: "好", en: "It's valid.") != nil)
        #expect(Self.colloquial(zh: "好", en: "It’s valid.") != nil)
        #expect(Self.colloquial(zh: " 个位置无法读取", en: " locations could not be read") == nil)
    }

    /// 太长或者不止一句时说明原因；合格返回 nil。
    static func problem(zh: String, en: String) -> String? {
        for line in zh.components(separatedBy: "\\n") {
            if line.count > maxChinese { return "中文 \(line.count) 字，最多 \(maxChinese)" }
            if line.dropLast().contains(where: { "。；".contains($0) }) { return "中文不止一句" }
        }
        for line in en.components(separatedBy: "\\n") {
            if line.count > maxEnglish { return "英文 \(line.count) 个字符，最多 \(maxEnglish)" }
            // 出错提示可以是「出了什么事。怎么办。」两句，再多就是解释了
            if line.components(separatedBy: ". ").count > 2 { return "英文超过两句" }
        }
        return nil
    }

    static func copies(in text: String, file: String) -> [Copy] {
        let s = Array(text)
        var out: [Copy] = []
        var line = 1
        var i = 0
        while i < s.count {
            if s[i].isNewline { line += 1 }
            if let start = callStart(s, i) {
                let zh = plainLiteral(s, start)
                var j = zh?.end ?? start
                while j < s.count, s[j].isWhitespace || s[j] == "," { j += 1 }
                var en = zh == nil ? nil : plainLiteral(s, j)
                // 英文后面必须直接收尾：再拼上别的内容就量不准了
                if var k = en?.end {
                    while k < s.count, s[k].isWhitespace { k += 1 }
                    if k >= s.count || s[k] != ")" { en = nil }
                }
                out.append(Copy(file: file, line: line, zh: zh?.text ?? "", en: en?.text))
            }
            i += 1
        }
        return out
    }

    /// i 处是 L( 或 tr( 的调用、第一个参数是字符串时，返回它开始的位置（传变量的不算，例如函数声明）。
    private static func callStart(_ s: [Character], _ i: Int) -> Int? {
        if i > 0, s[i - 1].isLetter || s[i - 1].isNumber || s[i - 1] == "_" { return nil }
        var j: Int
        if s[i...].starts(with: "L(") { j = i + 2 } else if s[i...].starts(with: "tr(") { j = i + 3 } else { return nil }
        while j < s.count, s[j].isWhitespace { j += 1 }
        return j < s.count && (s[j] == "\"" || s[j] == "#") ? j : nil
    }

    /// 普通的一行字符串；多行字符串和 #"…"# 返回 nil。
    private static func plainLiteral(_ s: [Character], _ start: Int) -> (text: String, end: Int)? {
        s[start...].starts(with: "\"\"\"") ? nil : literal(s, start)
    }

    /// 读一个字符串字面量，去掉 \(…) 插值（里面可以再有字符串）。
    private static func literal(_ s: [Character], _ start: Int) -> (text: String, end: Int)? {
        guard start < s.count, s[start] == "\"" else { return nil }
        var text = ""
        var i = start + 1
        while i < s.count {
            if s[i] == "\"" { return (text, i + 1) }
            if s[i] == "\\", i + 1 < s.count {
                if s[i + 1] == "(" {
                    var depth = 1
                    i += 2
                    while i < s.count, depth > 0 {
                        if s[i] == "\"" {
                            guard let inner = literal(s, i) else { return nil }
                            i = inner.end
                            continue
                        }
                        if s[i] == "(" { depth += 1 } else if s[i] == ")" { depth -= 1 }
                        i += 1
                    }
                } else {
                    text.append(s[i]); text.append(s[i + 1])
                    i += 2
                }
                continue
            }
            text.append(s[i])
            i += 1
        }
        return nil
    }
}

/// 菜单栏常驻进程（Objective-C）里的菜单文字也一样：L(@"中文", @"English")，每条一小句、两种语言都有。
@Test func agentMenuTextIsShortAndBilingual() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let agent = try String(contentsOf: root.appendingPathComponent("Agent/MacPulseAgent.m"), encoding: .utf8)
    let regex = try NSRegularExpression(pattern: #"L\(@"((?:[^"\\]|\\.)*)",\s*@"((?:[^"\\]|\\.)*)"\)"#)
    let matches = regex.matches(in: agent, range: NSRange(agent.startIndex..., in: agent))
    #expect(matches.count >= 8)
    for m in matches {
        let zh = String(agent[Range(m.range(at: 1), in: agent)!])
        let en = String(agent[Range(m.range(at: 2), in: agent)!])
        #expect(!zh.isEmpty && !en.isEmpty)
        if let why = CopyLengthTests.problem(zh: zh, en: en) { Issue.record("MacPulseAgent.m \(why)：\(zh) / \(en)") }
        if let word = CopyLengthTests.colloquial(zh: zh, en: en) { Issue.record("MacPulseAgent.m 太口语化（\(word)）：\(zh) / \(en)") }
    }
}
