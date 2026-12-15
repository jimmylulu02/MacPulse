import Foundation
import Testing

/// 界面文字要短：每条最多一小句，不写成段的解释。
/// 这里扫源码里所有 L("中文", "English") 和 tr("中文", "English")，太长的直接报出文件和行号。
@Suite struct CopyLengthTests {
    static let maxChinese = 28
    static let maxEnglish = 70

    struct Copy { let file: String; let line: Int; let zh: String; let en: String }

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
            if let why = Self.problem(zh: c.zh, en: c.en) {
                Issue.record("\(c.file):\(c.line) \(why)：\(c.zh) / \(c.en)")
            }
        }
    }

    @Test func theOldExplanationsWouldBeCaught() {
        #expect(Self.problem(zh: "网站打不开时用", en: "Use when websites won’t load") == nil)
        #expect(Self.problem(zh: "这些是开机或登录时自动在后台运行的程序。被标了风险的不一定是坏东西，但值得看一眼。", en: "Short") != nil)
        // 字数不多，但已经是两句话
        #expect(Self.problem(zh: "加密整个磁盘。别人读不到。", en: "Short") != nil)
        #expect(Self.problem(zh: "短", en: String(repeating: "word ", count: 20)) != nil)
        // 插进去的数值不算字数，多行写法、嵌套的 L(…) 也都要认得
        let code = #"""
        Text(L("共 \(Fmt.bytes(items.reduce(0) { $0 + $1.size }))",
               "\(Fmt.bytes(total)) total"))
        Text(L("外\(x.map { L("里", "in") } ?? "")面", "out"))
        """#
        let found = Self.copies(in: code, file: "x")
        #expect(found.map(\.zh) == ["共 ", "外面", "里"])
        #expect(found.map(\.en) == [" total", "out", "in"])
        #expect(found.map(\.line) == [1, 3, 3])
    }

    /// 太长或者不止一句时说明原因；合格返回 nil。
    static func problem(zh: String, en: String) -> String? {
        // 换行后面是文件路径一类的内容，只看第一行
        let zhLine = zh.components(separatedBy: "\\n")[0], enLine = en.components(separatedBy: "\\n")[0]
        if zhLine.count > maxChinese { return "中文 \(zhLine.count) 字，最多 \(maxChinese)" }
        if enLine.count > maxEnglish { return "英文 \(enLine.count) 个字符，最多 \(maxEnglish)" }
        if zhLine.dropLast().contains(where: { "。；".contains($0) }) { return "中文不止一句" }
        return nil
    }

    static func copies(in text: String, file: String) -> [Copy] {
        let s = Array(text)
        var out: [Copy] = []
        var line = 1
        var i = 0
        while i < s.count {
            if s[i].isNewline { line += 1 }
            if let start = callStart(s, i), let zh = literal(s, start) {
                var j = zh.end
                while j < s.count, s[j].isWhitespace || s[j] == "," { j += 1 }
                if let en = literal(s, j) { out.append(Copy(file: file, line: line, zh: zh.text, en: en.text)) }
            }
            i += 1
        }
        return out
    }

    /// i 处是 L( 或 tr( 的调用时，返回第一个引号的位置。
    private static func callStart(_ s: [Character], _ i: Int) -> Int? {
        if i > 0, s[i - 1].isLetter || s[i - 1].isNumber || s[i - 1] == "_" { return nil }
        var j: Int
        if s[i...].starts(with: "L(") { j = i + 2 } else if s[i...].starts(with: "tr(") { j = i + 3 } else { return nil }
        while j < s.count, s[j].isWhitespace { j += 1 }
        return j < s.count && s[j] == "\"" ? j : nil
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
