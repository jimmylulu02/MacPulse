// 生成 Resources/AppIcon.icns：蓝绿渐变圆角方块 + 白色仪表符号。
// 用法：swift scripts/make_icon.swift
import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".").resolvingSymlinksInPath()
let build = root.appendingPathComponent("build")
let iconset = build.appendingPathComponent("AppIcon.iconset")
// 只删仓库 build/ 里真实存在的 AppIcon.iconset：build 或 iconset 是符号链接就拒绝，免得删到别处。
func isSymlink(_ url: URL) -> Bool {
    (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
}
guard !isSymlink(build), !isSymlink(iconset) else {
    FileHandle.standardError.write("拒绝继续：build 或 AppIcon.iconset 是符号链接。\n".data(using: .utf8)!)
    exit(1)
}
try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
if FileManager.default.fileExists(atPath: iconset.path) { try FileManager.default.removeItem(at: iconset) }
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // macOS 图标栅格：1024 画布里主体约 824，四周留白
    let inset = s * 100 / 1024
    let body = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let path = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225)
    let gradient = NSGradient(colors: [NSColor(srgbRed: 0.10, green: 0.42, blue: 0.95, alpha: 1),
                                       NSColor(srgbRed: 0.07, green: 0.68, blue: 0.78, alpha: 1)])!
    gradient.draw(in: path, angle: -60)
    let config = NSImage.SymbolConfiguration(pointSize: body.width * 0.48, weight: .semibold)
        .applying(.init(paletteColors: [.white]))
    if let symbol = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: nil)?
        .withSymbolConfiguration(config) {
        let size = symbol.size
        let rect = NSRect(x: body.midX - size.width / 2, y: body.midY - size.height / 2, width: size.width, height: size.height)
        symbol.draw(in: rect)
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try render(base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try render(base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
print(iconset.path)
