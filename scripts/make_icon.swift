// 生成 Resources/AppIcon.icns：蓝绿渐变圆角方块 + 白色仪表符号。
// 用法：swift scripts/make_icon.swift <仓库目录>
//
// 为了让图标文件小（约 60 KB，原来 1 MB），和直接存系统 PNG 相比做了三件事，肉眼看不出区别：
// 1. 渐变不抖动：系统画 8 位渐变时会加 ±1 级的随机噪点，PNG 压不动。这里把那层噪点换成精确的渐变色，
//    其余（圆角边缘、符号的抗锯齿）一个像素都不动。每个像素和原图最多差 1/255。
// 2. 大尺寸用 256 色调色板：最常见的 96 种颜色（渐变、白色、透明）原样保留，
//    只有边缘上很少的过渡色就近取色（最多差 8/255，只在边缘的个别像素）。不如原样小时用原样。
// 3. 自己写 PNG（逐行挑最好的滤波 + zlib 9 级）和 icns，不经过 iconutil（它会把 PNG 重新压大）。
// 不需要中间文件，也不在 build/ 里留下 AppIcon.iconset。
import AppKit
import zlib

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".").resolvingSymlinksInPath()
let resources = root.appendingPathComponent("Resources")
let output = resources.appendingPathComponent("AppIcon.icns")
func isSymlink(_ url: URL) -> Bool {
    (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
}
// Resources 或图标是符号链接就拒绝，免得写到仓库外。
guard !isSymlink(resources), !isSymlink(output) else {
    FileHandle.standardError.write("拒绝继续：Resources 或 AppIcon.icns 是符号链接。\n".data(using: .utf8)!)
    exit(1)
}

// MARK: - 画图标

let gradientColors = [NSColor(srgbRed: 0.10, green: 0.42, blue: 0.95, alpha: 1),
                      NSColor(srgbRed: 0.07, green: 0.68, blue: 0.78, alpha: 1)]

/// 画到一张位图上（8 位或 32 位浮点，预乘透明度）。gradient / symbol 控制画哪一层。
func draw(_ px: Int, float: Bool, gradient: Bool, symbol: Bool) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: float ? 32 : 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bitmapFormat: float ? [.floatingPointSamples] : [], bytesPerRow: 0, bitsPerPixel: 0)!
    let s = CGFloat(px)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // macOS 图标栅格：1024 画布里主体约 824，四周留白
    let inset = s * 100 / 1024
    let body = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let path = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225)
    if gradient { NSGradient(colors: gradientColors)!.draw(in: path, angle: -60) }
    if symbol {
        let config = NSImage.SymbolConfiguration(pointSize: body.width * 0.48, weight: .semibold)
            .applying(.init(paletteColors: [.white]))
        if let image = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: nil)?
            .withSymbolConfiguration(config) {
            let size = image.size
            image.draw(in: NSRect(x: body.midX - size.width / 2, y: body.midY - size.height / 2,
                                  width: size.width, height: size.height))
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

/// 预乘后的一个通道，0...1。
func sample(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int, _ k: Int) -> Float {
    if rep.bitsPerSample == 32 {
        return UnsafeRawPointer(rep.bitmapData!).advanced(by: y * rep.bytesPerRow + x * 16)
            .assumingMemoryBound(to: Float.self)[k]
    }
    return Float(rep.bitmapData![y * rep.bytesPerRow + x * 4 + k]) / 255
}

/// 和以前完全一样地画（8 位），只把渐变里的抖动噪点换成精确值。返回不预乘的 RGBA，从上到下逐行。
func render(_ px: Int) -> [UInt8] {
    let full = draw(px, float: false, gradient: true, symbol: true)      // 以前的图（渐变带抖动）
    let dithered = draw(px, float: false, gradient: true, symbol: false) // 同一个带抖动的渐变
    let exact = draw(px, float: true, gradient: true, symbol: false)     // 不抖动的渐变
    let symbol = draw(px, float: false, gradient: false, symbol: true)   // 符号盖住多少
    var out = [UInt8](repeating: 0, count: px * px * 4)
    for y in 0..<px {
        for x in 0..<px {
            let o = (y * px + x) * 4
            let alpha = sample(full, x, y, 3)
            let a8 = UInt8((alpha * 255).rounded())
            out[o + 3] = a8
            guard a8 > 0 else { continue }
            let under = 1 - sample(symbol, x, y, 3)
            for k in 0..<3 {
                let value = sample(full, x, y, k) + (sample(exact, x, y, k) - sample(dithered, x, y, k)) * under
                out[o + k] = UInt8((max(0, min(1, value / alpha)) * 255).rounded())
            }
        }
    }
    return out
}

// MARK: - 调色板

func colorKey(_ px: [UInt8], _ i: Int) -> UInt32 {
    UInt32(px[i]) << 24 | UInt32(px[i + 1]) << 16 | UInt32(px[i + 2]) << 8 | UInt32(px[i + 3])
}
func premultiplied(_ c: UInt32) -> SIMD4<Float> {
    let a = Float(c & 255)
    return SIMD4(Float(c >> 24) * a / 255, Float(c >> 16 & 255) * a / 255, Float(c >> 8 & 255) * a / 255, a)
}
func distance2(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Float { let d = a - b; return (d * d).sum() }

/// 256 色调色板：最常见的 96 种颜色原样保留，其余颜色分到剩下的位置（按出现次数加权的 k-means）。
/// 结果固定不变（颜色排好序再算），每次生成的文件一样。
func quantize(_ px: [UInt8], width: Int) -> (plte: [UInt8], trns: [UInt8], rows: [[UInt8]], maxError: Float) {
    var counts: [UInt32: Int] = [:]
    for i in stride(from: 0, to: px.count, by: 4) { counts[colorKey(px, i), default: 0] += 1 }
    let colors = counts.keys.sorted()
    let points = colors.map(premultiplied)
    let weights = colors.map { Float(counts[$0]!) }
    let kept = 96
    var centers: [SIMD4<Float>]
    if colors.count <= 256 {
        centers = points
    } else {
        let byCount = points.indices.sorted { weights[$0] != weights[$1] ? weights[$0] > weights[$1] : colors[$0] < colors[$1] }
        centers = byCount.prefix(kept).map { points[$0] }
        var nearest = points.map { p in centers.map { distance2(p, $0) }.min()! }
        while centers.count < 256 {
            let far = nearest.indices.max { nearest[$0] < nearest[$1] }!
            centers.append(points[far])
            for j in points.indices { nearest[j] = min(nearest[j], distance2(points[j], points[far])) }
        }
        for _ in 0..<12 {
            var sums = [SIMD4<Float>](repeating: .zero, count: centers.count)
            var totals = [Float](repeating: 0, count: centers.count)
            for j in points.indices {
                let c = centers.indices.min { distance2(points[j], centers[$0]) < distance2(points[j], centers[$1]) }!
                sums[c] += points[j] * weights[j]
                totals[c] += weights[j]
            }
            for c in kept..<centers.count where totals[c] > 0 { centers[c] = sums[c] / totals[c] }
        }
    }
    // 存成不预乘的 8 位；按（透明度、绿、蓝、红）排序，渐变上相邻的颜色编号也相邻，压得更小
    var entries: [UInt32] = centers.map { c in
        let a = max(0, min(255, c.w.rounded()))
        guard a > 0 else { return 0 }
        func channel(_ v: Float) -> UInt32 { UInt32(max(0, min(255, (v * 255 / a).rounded()))) }
        return channel(c.x) << 24 | channel(c.y) << 16 | channel(c.z) << 8 | UInt32(a)
    }
    entries = Array(Set(entries)).sorted {
        ($0 & 255, $0 >> 16 & 255, $0 >> 8 & 255, $0 >> 24) < ($1 & 255, $1 >> 16 & 255, $1 >> 8 & 255, $1 >> 24)
    }
    let entryPoints = entries.map(premultiplied)
    var index: [UInt32: UInt8] = [:]
    var maxError: Float = 0
    for (j, color) in colors.enumerated() {
        let best = entryPoints.indices.min { distance2(points[j], entryPoints[$0]) < distance2(points[j], entryPoints[$1]) }!
        index[color] = UInt8(best)
        let d = points[j] - entryPoints[best]
        maxError = max(maxError, abs(d.x), abs(d.y), abs(d.z), abs(d.w))
    }
    let height = px.count / 4 / width
    let rows = (0..<height).map { y in (0..<width).map { x in index[colorKey(px, (y * width + x) * 4)]! } }
    return (entries.flatMap { [UInt8($0 >> 24), UInt8($0 >> 16 & 255), UInt8($0 >> 8 & 255)] },
            entries.map { UInt8($0 & 255) }, rows, maxError)
}

// MARK: - PNG

func bigEndian(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }

func zlibCompress(_ input: [UInt8]) -> [UInt8] {
    var stream = z_stream()
    deflateInit2_(&stream, 9, Z_DEFLATED, 15, 9, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    var output = [UInt8](repeating: 0, count: Int(deflateBound(&stream, uLong(input.count))))
    var input = input
    input.withUnsafeMutableBufferPointer { inBuffer in
        output.withUnsafeMutableBufferPointer { outBuffer in
            stream.next_in = inBuffer.baseAddress
            stream.avail_in = uInt(inBuffer.count)
            stream.next_out = outBuffer.baseAddress
            stream.avail_out = uInt(outBuffer.count)
            precondition(deflate(&stream, Z_FINISH) == Z_STREAM_END)
        }
    }
    let count = Int(stream.total_out)
    deflateEnd(&stream)
    return Array(output.prefix(count))
}

/// 一行按 PNG 滤波 0～4 处理（bpp：每像素字节数）。
func filtered(_ type: Int, _ row: [UInt8], _ previous: [UInt8], _ bpp: Int) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: row.count + 1)
    out[0] = UInt8(type)
    for i in 0..<row.count {
        let a = i >= bpp ? Int(row[i - bpp]) : 0, b = Int(previous[i]), c = i >= bpp ? Int(previous[i - bpp]) : 0
        let prediction: Int
        switch type {
        case 0: prediction = 0
        case 1: prediction = a
        case 2: prediction = b
        case 3: prediction = (a + b) / 2
        default:
            let p = a + b - c, pa = abs(p - a), pb = abs(p - b), pc = abs(p - c)
            prediction = pa <= pb && pa <= pc ? a : (pb <= pc ? b : c)
        }
        out[i + 1] = UInt8((Int(row[i]) - prediction) & 255)
    }
    return out
}

/// 试遍「每行同一种滤波」和「每行挑偏差最小的滤波」，取压出来最小的。
func encodePNG(width: Int, rows: [[UInt8]], colorType: UInt8, bpp: Int, plte: [UInt8]? = nil, trns: [UInt8]? = nil) -> [UInt8] {
    func chunk(_ type: String, _ data: [UInt8]) -> [UInt8] {
        let body = Array(type.utf8) + data
        let crc = body.withUnsafeBufferPointer { crc32(0, $0.baseAddress, uInt($0.count)) }
        return bigEndian(data.count) + body + bigEndian(Int(crc))
    }
    var best: [UInt8]?
    for strategy in 0...5 {
        var raw: [UInt8] = []
        var previous = [UInt8](repeating: 0, count: rows[0].count)
        for row in rows {
            if strategy < 5 {
                raw += filtered(strategy, row, previous, bpp)
            } else {
                raw += (0...4).map { filtered($0, row, previous, bpp) }.min { lhs, rhs in
                    lhs.dropFirst().reduce(0) { $0 + min(Int($1), 256 - Int($1)) }
                        < rhs.dropFirst().reduce(0) { $0 + min(Int($1), 256 - Int($1)) }
                }!
            }
            previous = row
        }
        let idat = zlibCompress(raw)
        if best == nil || idat.count < best!.count { best = idat }
    }
    var png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    png += chunk("IHDR", bigEndian(width) + bigEndian(rows.count) + [8, colorType, 0, 0, 0])
    if let plte { png += chunk("PLTE", plte) }
    if let trns { png += chunk("tRNS", trns) }
    png += chunk("IDAT", best!)
    png += chunk("IEND", [])
    return png
}

/// 原样（RGBA）和调色板两种都编，调色板误差不超过 8/255 且更小时用调色板。
func smallestPNG(_ px: Int) -> [UInt8] {
    let pixels = render(px)
    let rgba = encodePNG(width: px, rows: (0..<px).map { Array(pixels[$0 * px * 4 ..< ($0 + 1) * px * 4]) },
                         colorType: 6, bpp: 4)
    let palette = quantize(pixels, width: px)
    guard palette.maxError <= 8 else { return rgba }
    let indexed = encodePNG(width: px, rows: palette.rows, colorType: 3, bpp: 1, plte: palette.plte, trns: palette.trns)
    return indexed.count < rgba.count ? indexed : rgba
}

// MARK: - 16、32 像素的 ARGB（和 iconutil 一样用 ic04 / ic05）

/// icns 的 ARGB：4 个通道（A、R、G、B）依次用 PackBits 式压缩。
func argb(_ px: Int) -> [UInt8] {
    let pixels = render(px)
    var out = Array("ARGB".utf8)
    for channel in [3, 0, 1, 2] {
        let plane = (0..<px * px).map { pixels[$0 * 4 + channel] }
        var i = 0
        while i < plane.count {
            var run = 1
            while i + run < plane.count, run < 130, plane[i + run] == plane[i] { run += 1 }
            if run >= 3 {
                out += [UInt8(0x80 + run - 3), plane[i]]
                i += run
                continue
            }
            // 原样拷贝，直到遇到 3 个以上相同的字节（最多 128 个）
            var end = i
            while end < plane.count, end - i < 128 {
                if end + 2 < plane.count, plane[end] == plane[end + 1], plane[end] == plane[end + 2] { break }
                end += 1
            }
            out.append(UInt8(end - i - 1))
            out += plane[i..<end]
            i = end
        }
    }
    return out
}

// MARK: - 写 icns

// 和 iconutil 生成的种类一样（每种都要：Finder、程序坞在 1x、2x 屏上分别取不同的那份）。
// 128@2x 和 256、256@2x 和 512 是同一张图，各算一次。
let png = Dictionary(uniqueKeysWithValues: [32, 64, 128, 256, 512, 1024].map { ($0, smallestPNG($0)) })
let entries: [(String, [UInt8])] = [
    ("ic04", argb(16)), ("ic05", argb(32)),
    ("ic11", png[32]!), ("ic12", png[64]!),
    ("ic07", png[128]!), ("ic13", png[256]!), ("ic08", png[256]!),
    ("ic14", png[512]!), ("ic09", png[512]!), ("ic10", png[1024]!),
]
var body: [UInt8] = []
for (type, data) in entries { body += Array(type.utf8) + bigEndian(data.count + 8) + data }
try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
try Data(Array("icns".utf8) + bigEndian(body.count + 8) + body).write(to: output, options: .atomic)
print(output.path)
