import CoreGraphics
// Local synthetic word renders. Privileged glyph positions are used only to generate training targets.
import CoreText
import Foundation

struct Sample: Codable {
    var word: String
    var font: String
    var size: CGFloat
    var phase: CGFloat
    var bg: CGFloat
    var fg: CGFloat
    var margin: Int
    var scale: Double
}
struct Label: Codable {
    var width: Int
    var height: Int
    var offset: Int
    var glyphs: [[Int]]
}

func render(_ s: Sample, bytes: inout Data) -> Label {
    let font: CTFont
    if s.font == "system" {
        font = CTFontCreateUIFontForLanguage(.system, s.size, "he" as CFString)!
    } else {
        font = CTFontCreateWithName(s.font as CFString, s.size, nil)
        precondition(CTFontCopyPostScriptName(font) as String == s.font)
    }
    let text = NSAttributedString(
        string: s.word,
        attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
    let line = CTLineCreateWithAttributedString(text)
    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    let width =
        Int(ceil(CTLineGetTypographicBounds(line, &ascent, &descent, nil) + s.phase)) + s.margin * 2
    let height = Int(ceil(ascent + descent)) + s.margin * 2
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(gray: s.bg, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.setFillColor(gray: s.fg, alpha: 1)
    let start = CGFloat(s.margin) + s.phase
    ctx.textPosition = CGPoint(x: start, y: ceil(descent) + CGFloat(s.margin))
    CTLineDraw(line, ctx)
    // Match the live resize, including integer rounding of the height.
    let w = max(1, Int(Double(width) * s.scale))
    let h = max(1, w * height / width)
    let pixels: CGContext
    if w == width {
        pixels = ctx
    } else {
        pixels = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        pixels.interpolationQuality = .medium
        pixels.draw(ctx.makeImage()!, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    let off = bytes.count
    let data = pixels.data!.assumingMemoryBound(to: UInt8.self)
    let stride = pixels.bytesPerRow
    for y in 0..<h {
        for x in 0..<w { bytes.append(data[stride * y + x * 4]) }
    }
    let scale = CGFloat(w) / CGFloat(width)
    var boxes = [[Int]]()
    for g in CTLineGetGlyphRuns(line) as! [CTRun] {
        let n = CTRunGetGlyphCount(g)
        if n == 0 { continue }
        let r = CFRange(location: 0, length: n)
        var p = [CGPoint](repeating: .zero, count: n)
        var a = [CGSize](repeating: .zero, count: n)
        var ids = [CFIndex](repeating: 0, count: n)
        CTRunGetStringIndices(g, r, &ids)
        CTRunGetAdvances(g, r, &a)
        CTRunGetPositions(g, r, &p)
        for i in 0..<n {
            let left = Int(((p[i].x + start) * scale * 64).rounded())
            let right = Int(((p[i].x + start + a[i].width) * scale * 64).rounded())
            boxes.append([left, right, ids[i]])
        }
    }
    return Label(width: w, height: h, offset: off, glyphs: boxes.sorted { $0[0] < $1[0] })
}

let prefix = "train"
precondition(ProcessInfo.processInfo.environment["RECALLD_HOME"] != nil)
let cases = try JSONDecoder().decode(
    [Sample].self, from: Data(contentsOf: URL(fileURLWithPath: prefix + ".json")))
var bytes = Data()
var labels = [Label]()
for s in cases { labels.append(autoreleasepool { render(s, bytes: &bytes) }) }
try JSONEncoder().encode(labels).write(
    to: URL(fileURLWithPath: prefix + ".labels"), options: .withoutOverwriting)
try bytes.write(to: URL(fileURLWithPath: prefix + ".bin"), options: .withoutOverwriting)
print("synthetic", cases.count, bytes.count)
