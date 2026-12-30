import CoreGraphics
import Foundation
import RecalldCore
import RecalldMedia

/// Detailed reads belong only to the exact paused frame. Word offsets stay in the HUD.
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
    /// Split the original pixels into at most six overlapping crops. Zoom reads the
    /// visible ones, closest first. The text drawer requests the whole document.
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
        return result.sorted { distance($0) < distance($1) }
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
            let prior = index.map { texts[$0].isBorrowed ? [] : rows(texts[$0]) } ?? []
            let previous = prior.filter { $0.words.isEmpty }
            for row in prior where !row.words.isEmpty {
                for (text, rect) in zip(row.text.split(separator: " "), row.words) {
                    extra.append(Row(text: String(text), box: rect))
                }
            }
            var lines: [Row] = []
            for row in assemble(extra, joinWords: source == .visionOCR) {
                if previous.contains(where: { $0.covers(row) && !row.covers($0) }) { continue }
                lines.append(row)
            }
            guard !lines.isEmpty else { continue }
            lines += previous.filter { old in !lines.contains { $0.covers(old) } }
            var body = ""
            var boxes: [LineBox] = []
            var words: [UInt32: [CGRect]] = [:]
            for row in assemble(lines, joinWords: false) {
                if !body.isEmpty { body.append("\n") }
                if !row.words.isEmpty { words[UInt32(body.utf8.count)] = row.words }
                boxes.append(
                    LineBox(
                        start: UInt32(body.utf8.count), length: UInt32(row.text.utf8.count),
                        minX: row.box.minX, minY: row.box.minY, maxX: row.box.maxX, maxY: row.box.maxY))
                body.append(row.text)
            }
            var updated = FrameText(source: source, body: body, lines: boxes)
            updated.wordRects = words
            if let index { texts[index] = updated } else { texts.append(updated) }
        }
        return FrameContext(
            frameID: context.frameID, timeMS: context.timeMS, appName: context.appName,
            bundleID: context.bundleID, title: context.title, url: context.url, filePath: context.filePath,
            pixelWidth: context.pixelWidth, pixelHeight: context.pixelHeight, texts: texts)
    }

    /// Keep separate columns separate. Join neighboring words on the same baseline
    /// only after dropping duplicate and clipped copies at overlapping crop edges.
    private static func assemble(_ input: [Row], joinWords: Bool) -> [Row] {
        let ordered = input.sorted { $0.box.midY < $1.box.midY }
        var result: [Row] = []
        var start = 0
        while start < ordered.count {
            let first = ordered[start].box
            var end = start + 1
            while end < ordered.count,
                ordered[end].box.midY - first.midY < max(first.height, ordered[end].box.height) * 0.55
            {
                end += 1
            }
            var band: [Row] = []
            for item in ordered[start..<end].sorted(by: { $0.box.width > $1.box.width }) {
                if !band.contains(where: { $0.covers(item) }) { band.append(item) }
            }
            var line: Row?
            for var item in band.sorted(by: { $0.box.minX < $1.box.minX }) {
                if joinWords && !item.text.contains(where: \.isWhitespace) {
                    item.words = [item.box]
                    if var current = line, !current.words.isEmpty {
                        let advance = current.box.width / CGFloat(current.text.count)
                        let gap = item.box.minX - current.box.maxX
                        if gap >= -advance * 0.5, gap < advance * 2.5 {
                            current.text += " " + item.text
                            current.words.append(item.box)
                            current.box = current.box.union(item.box)
                            line = current
                            continue
                        }
                    }
                }
                if let line { result.append(line) }
                line = item
            }
            if let line { result.append(line) }
            start = end
        }
        return result
    }

    private struct Row {
        var text: String
        var box: CGRect
        var words: [CGRect] = []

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
            return Row(text: line, box: box, words: text.wordRects[$0.start] ?? [])
        }
    }
}
