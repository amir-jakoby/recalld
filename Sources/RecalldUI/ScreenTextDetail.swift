import CoreGraphics
import Foundation
import RecalldCore
import RecalldMedia

/// Extra reads belong to the one paused image being inspected, never to the index.
struct ScreenTextDetail {
    var viewport: CGRect?
    var completed: Set<CGRect> = []
    var inFlight: [CGRect] = []
    var pending: FrameContext?

    /// Keep on-demand crops bilingual when the script is present. With no usable
    /// index yet, fall back to the regular bilingual reader across the whole image.
    static func hebrewRegions(in context: FrameContext) -> [CGRect] {
        if let he = context.text(.paddleOCRHe) {
            let located = rows(he).filter { OCRHints(axText: $0.text).hebrewScript }
            if !located.isEmpty { return located.map(\.box) }
        }
        let hasBoxes = context.texts.contains { $0.source != .axLite && !$0.lines.isEmpty }
        let script =
            OCRHints(title: context.title, axText: context.text(.axLite)?.body ?? "").hebrewScript
            || context.texts.contains { $0.source != .axLite && OCRHints(axText: $0.body).hebrewScript }
        return script || !hasBoxes ? [CGRect(x: 0, y: 0, width: 1, height: 1)] : []
    }

    /// Recognition of a whole ultrawide display downsamples small type beyond recognition.
    /// Split the original pixels into at most six overlapping crops. Zoom alone reads only
    /// the two nearest visible crops. The text drawer requests the whole document.
    static func crops(size: CGSize, viewport: CGRect?) -> [CGRect] {
        guard size.width > 2560 || size.height > 2160 else { return [] }
        let bounds = CGRect(origin: .zero, size: size)
        let columns = min(3, Int(ceil(size.width / 2560)))
        let rows = min(2, Int(ceil(size.height / 1800)))
        let width = size.width / CGFloat(columns)
        let height = size.height / CGFloat(rows)
        var result: [CGRect] = []
        for row in 0..<rows {
            for col in 0..<columns {
                let cell = CGRect(x: CGFloat(col) * width, y: CGFloat(row) * height, width: width, height: height)
                if let viewport, !cell.intersects(viewport) { continue }
                // Leave several characters and a full baseline on either side of a seam.
                result.append(cell.insetBy(dx: -64, dy: -32).integral.intersection(bounds))
            }
        }
        guard let viewport else { return result }
        func distance(_ box: CGRect) -> CGFloat { hypot(box.midX - viewport.midX, box.midY - viewport.midY) }
        return Array(result.sorted { distance($0) < distance($1) }.prefix(2))
    }

    /// Map both readers back to the full image. Keep the indexed lines, including those
    /// outside the inspected area. Prefer the wider reading of a word across a crop seam.
    @concurrent static func adding(
        _ observations: [Observation], to context: FrameContext
    ) async -> FrameContext {
        var texts = context.texts
        for source in [TextSource.visionOCR, .paddleOCRHe] {
            var extra: [Row] = []
            for read in observations where read.source == source {
                extra += rows(FrameText(source: source, body: read.text, lines: read.lines))
            }
            guard !extra.isEmpty else { continue }
            let index = texts.firstIndex { $0.source == source && !$0.lines.isEmpty }
            // Take the detailed spelling at a matching box even if the coarse reading
            // was garbled. A shorter seam fragment must not replace a longer line.
            let previous = index.map { rows(texts[$0]) } ?? []
            var lines: [Row] = []
            for row in extra.sorted(by: { $0.box.width > $1.box.width }) {
                if lines.contains(where: { $0.covers(row) }) { continue }
                if previous.contains(where: { $0.covers(row) && !row.covers($0) }) { continue }
                lines.append(row)
            }
            guard !lines.isEmpty else { continue }
            lines += previous.filter { old in !lines.contains { $0.covers(old) } }
            lines.sort { $0.box.midY < $1.box.midY }
            var start = 0
            while start < lines.count {
                let first = lines[start].box
                var end = start + 1
                while end < lines.count, lines[end].box.midY - first.midY < first.height * 0.5 { end += 1 }
                lines[start..<end].sort { $0.box.minX < $1.box.minX }
                start = end
            }
            var body = ""
            var boxes: [LineBox] = []
            for row in lines {
                if !body.isEmpty { body.append("\n") }
                boxes.append(
                    LineBox(
                        start: UInt32(body.utf8.count), length: UInt32(row.text.utf8.count),
                        minX: row.box.minX, minY: row.box.minY, maxX: row.box.maxX, maxY: row.box.maxY))
                body.append(row.text)
            }
            let updated = FrameText(source: source, body: body, lines: boxes)
            if let index { texts[index] = updated } else { texts.append(updated) }
        }
        return FrameContext(
            frameID: context.frameID, timeMS: context.timeMS, appName: context.appName,
            bundleID: context.bundleID, title: context.title, url: context.url, filePath: context.filePath,
            pixelWidth: context.pixelWidth, pixelHeight: context.pixelHeight, texts: texts)
    }

    private struct Row {
        let text: String
        let box: CGRect

        func covers(_ other: Row) -> Bool {
            let common = box.intersection(other.box)
            return !common.isEmpty && common.height >= min(box.height, other.box.height) * 0.5
                && common.width >= other.box.width * 0.6
        }
    }

    private static func rows(_ text: FrameText) -> [Row] {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        return text.lines.compactMap {
            let box = FrameGeometry.rect(for: $0, in: unit, flipped: true)
            guard !box.isEmpty, let line = text.text(of: $0), !line.isEmpty else { return nil }
            return Row(text: line, box: box)
        }
    }
}
