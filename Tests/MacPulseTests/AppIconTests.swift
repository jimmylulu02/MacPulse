import AppKit
import Foundation
import Testing

// 图标文件由 scripts/make_icon.swift 生成。用 iconutil 重新打包会把 PNG 压大（约 1 MB），这里拦住。

private let iconURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Resources/AppIcon.icns")

@Test func appIconStaysSmallAndHasEveryRepresentation() throws {
    let data = [UInt8](try Data(contentsOf: iconURL))
    #expect(data.count < 100_000)
    #expect(Array(data.prefix(4)) == Array("icns".utf8))
    var types: [String] = []
    var offset = 8
    while offset + 8 <= data.count {
        let length = data[offset + 4 ..< offset + 8].reduce(0) { $0 << 8 | Int($1) }
        guard length >= 8 else { break }
        types.append(String(decoding: data[offset ..< offset + 4], as: UTF8.self))
        offset += length
    }
    #expect(offset == data.count)
    // Finder、程序坞在 1x、2x 屏上会分别取这些尺寸，少一种就会换一种画法
    #expect(Set(types) == ["ic04", "ic05", "ic11", "ic12", "ic07", "ic13", "ic08", "ic14", "ic09", "ic10"])

    let image = try #require(NSImage(contentsOf: iconURL))
    let pixels = Set(image.representations.map(\.pixelsWide))
    #expect(pixels.isSuperset(of: [16, 32, 64, 128, 256, 512, 1024]))
}
