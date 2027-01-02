// Local synthetic word renders. Privileged glyph positions are used only to generate training targets.
import CoreText
import CoreGraphics
import Foundation

struct Sample: Codable {
    var word: String
    var font: String
    var size: CGFloat
    var phase: CGFloat
    var bg: CGFloat
    var fg: CGFloat
    var margin: Int
}
struct Label: Codable {
    var width: Int
    var height: Int
    var offset: Int
    var glyphs: [[Int]]
}

func render(_ s: Sample, bytes: inout Data) -> Label {
    let font = CTFontCreateWithName(s.font as CFString, s.size, nil)
    precondition(CTFontCopyPostScriptName(font) as String == s.font)
    let text = NSAttributedString(
        string: s.word,
        attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
    let line = CTLineCreateWithAttributedString(text)
    var ascent: CGFloat = 0, descent: CGFloat = 0
    let width = Int(ceil(CTLineGetTypographicBounds(line, &ascent, &descent, nil) + s.phase)) + s.margin * 2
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
    let off = bytes.count
    let data = ctx.data!.assumingMemoryBound(to: UInt8.self)
    let stride = ctx.bytesPerRow
    for y in 0..<height {
        for x in 0..<width { bytes.append(data[stride * y + x * 4]) }
    }
    var boxes = [[Int]]()
    for g in CTLineGetGlyphRuns(line) as! [CTRun] {
        let n = CTRunGetGlyphCount(g)
        if n == 0 { continue }
        let r = CFRange(location: 0, length: n)
        var p = [CGPoint](repeating: .zero, count: n), a = [CGSize](repeating: .zero, count: n)
        var ids = [CFIndex](repeating: 0, count: n)
        CTRunGetStringIndices(g, r, &ids)
        CTRunGetAdvances(g, r, &a)
        CTRunGetPositions(g, r, &p)
        for i in 0..<n {
            let left = Int(((p[i].x + start) * 64).rounded())
            let right = Int(((p[i].x + start + a[i].width) * 64).rounded())
            boxes.append([left, right, ids[i]])
        }
    }
    return Label(width: width, height: height, offset: off, glyphs: boxes.sorted { $0[0] < $1[0] })
}

let prefix = "train"
precondition(ProcessInfo.processInfo.environment["RECALLD_HOME"] != nil)
let cases = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: URL(fileURLWithPath: prefix + ".json")))
var bytes = Data(), labels = [Label]()
for s in cases { labels.append(autoreleasepool { render(s, bytes: &bytes) }) }
try JSONEncoder().encode(labels).write(to: URL(fileURLWithPath: prefix + ".labels"), options: .withoutOverwriting)
try bytes.write(to: URL(fileURLWithPath: prefix + ".bin"), options: .withoutOverwriting)
print("synthetic", cases.count, bytes.count)
