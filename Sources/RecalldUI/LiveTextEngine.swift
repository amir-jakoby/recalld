import AppKit
import CoreGraphics
import CoreText
import Foundation
import RecalldCore

/// Preview-style Live Text selection engine backed by CoreText (`CTLine`) so English (LTR),
/// Hebrew (RTL), and mixed Hebrish text lines all support exact character-level hit-testing,
/// word/line expansion (double/triple click), and contiguous multi-line highlight geometry
/// with zero latency during scrubbing.
public struct LiveTextPosition: Equatable, Comparable, Sendable {
    public let lineIndex: Int
    /// UTF-16 offset within `line.text` (`0...utf16Count`).
    public let utf16Offset: Int

    public init(lineIndex: Int, utf16Offset: Int) {
        self.lineIndex = lineIndex
        self.utf16Offset = utf16Offset
    }

    public static func < (lhs: LiveTextPosition, rhs: LiveTextPosition) -> Bool {
        if lhs.lineIndex != rhs.lineIndex { return lhs.lineIndex < rhs.lineIndex }
        return lhs.utf16Offset < rhs.utf16Offset
    }
}

public struct LiveTextSelection: Equatable, Sendable {
    public var anchor: LiveTextPosition
    public var extent: LiveTextPosition

    public init(anchor: LiveTextPosition, extent: LiveTextPosition) {
        self.anchor = anchor
        self.extent = extent
    }

    public var start: LiveTextPosition { min(anchor, extent) }
    public var end: LiveTextPosition { max(anchor, extent) }
    public var isEmpty: Bool { anchor == extent }
}

/// Immutable per-frame Live Text layout built once from `FrameText` (`RCL1` boxes + strings).
/// Maps points in fitted-image coordinates (bottom-left NSView origin) to UTF-16 character
/// positions using `CTLine`, accurately handling Hebrew RTL and mixed BiDi glyph runs.
public struct LiveTextEngine {
    public struct Line {
        public let index: Int
        public let text: String
        public let utf16Count: Int
        /// Normalized top-left `[0, 1]` bounding box from `RCL1`.
        public let normalized: CGRect
        public let direction: TextDirection
        fileprivate let ctLine: CTLine
        fileprivate let typographicWidth: CGFloat
        /// Each point pairs a captured word boundary (x) with its position in
        /// Core Text (y). Both axes run from 0 to 1 within the line.
        fileprivate let wordAnchors: [CGPoint]

        fileprivate func mapFraction(_ fraction: CGFloat, toScreen: Bool) -> CGFloat {
            guard !wordAnchors.isEmpty else { return fraction }
            var previous = CGPoint.zero
            for boundary in wordAnchors {
                let next = toScreen ? CGPoint(x: boundary.y, y: boundary.x) : boundary
                guard next.x > previous.x, next.y >= previous.y else { continue }
                if fraction <= next.x {
                    let t = (fraction - previous.x) / (next.x - previous.x)
                    return previous.y + t * (next.y - previous.y)
                }
                previous = next
            }
            return 1
        }
    }

    public let lines: [Line]

    public init(geometry: FrameText?) {
        guard let geometry, !geometry.lines.isEmpty else {
            self.lines = []
            return
        }
        let font = CTFontCreateWithName("HelveticaNeue" as CFString, 14, nil)
        var built: [Line] = []
        built.reserveCapacity(geometry.lines.count)
        for (idx, box) in geometry.lines.enumerated() {
            guard let text = geometry.text(of: box), !text.isEmpty else { continue }
            let dir = TextDirection.line(text)
            let style = NSMutableParagraphStyle()
            style.baseWritingDirection = dir == .rightToLeft ? .rightToLeft : .leftToRight
            let attr = NSAttributedString(
                string: text,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    .paragraphStyle: style,
                ])
            let ctLine = CTLineCreateWithAttributedString(attr)
            let width = max(1, CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil)))
            let norm = CGRect(
                x: Double(box.minX) / 65535.0,
                y: Double(box.minY) / 65535.0,
                width: max(0, Double(box.maxX) - Double(box.minX)) / 65535.0,
                height: max(0, Double(box.maxY) - Double(box.minY)) / 65535.0)
            var anchors: [CGPoint] = []
            if dir == .leftToRight, let rects = geometry.wordRects[box.start], rects.count > 1, norm.width > 0 {
                let tokens = text.split(separator: " ")
                if tokens.count == rects.count {
                    for (word, rect) in zip(tokens, rects) {
                        let lo = word.startIndex.utf16Offset(in: text)
                        let hi = word.endIndex.utf16Offset(in: text)
                        for (x, offset) in [(rect.minX, lo), (rect.maxX, hi)] {
                            anchors.append(
                                CGPoint(
                                    x: min(1, max(0, (x - norm.minX) / norm.width)),
                                    y: CTLineGetOffsetForStringIndex(ctLine, offset, nil) / width))
                        }
                    }
                }
            }
            built.append(
                Line(
                    index: idx, text: text, utf16Count: text.utf16.count,
                    normalized: norm, direction: dir, ctLine: ctLine, typographicWidth: width, wordAnchors: anchors))
        }
        self.lines = built
    }

    public var isEmpty: Bool { lines.isEmpty }

    /// Line rectangle in `HistoricalFrameView` coordinates (bottom-left origin) for the given fitted rect.
    public func viewRect(for line: Line, in fitted: CGRect) -> CGRect {
        FrameGeometry.rect(normalized: line.normalized, in: fitted, flipped: false)
    }

    /// Returns the line directly under `point` (for I-beam cursor & click hit-testing).
    public func hitTestLine(at point: CGPoint, in fitted: CGRect, slop: CGFloat = 6) -> Line? {
        var best: (line: Line, distance: CGFloat, area: CGFloat)?
        for line in lines {
            let r = viewRect(for: line, in: fitted)
            guard !r.isEmpty, r.insetBy(dx: -slop, dy: -slop).contains(point) else { continue }
            // On dense screens the hit padding spans several rows. A shorter line in
            // the padding must never win over the actual glyphs under the pointer.
            let dx = max(0, r.minX - point.x, point.x - r.maxX)
            let dy = max(0, r.minY - point.y, point.y - r.maxY)
            let distance = dx * dx + dy * dy
            let area = r.width * r.height
            if let best, (best.distance, best.area) <= (distance, area) { continue }
            best = (line, distance, area)
        }
        return best?.line
    }

    /// Maps `point` (in view coordinates) to the closest `LiveTextPosition`, snapping to the
    /// nearest line vertically during drag selection so dragging smoothly crosses line gaps.
    public func position(at point: CGPoint, in fitted: CGRect, allowNearest: Bool) -> LiveTextPosition? {
        guard !lines.isEmpty, fitted.width > 0, fitted.height > 0 else { return nil }
        let targetLine: Line?
        if let direct = hitTestLine(at: point, in: fitted, slop: 8) {
            targetLine = direct
        } else if allowNearest {
            // Find the closest line vertically (preferring lines on the same visual row whose
            // horizontal span is closest to `point.x`).
            targetLine = lines.min { a, b in
                let ra = viewRect(for: a, in: fitted)
                let rb = viewRect(for: b, in: fitted)
                let dya = max(0, max(ra.minY - point.y, point.y - ra.maxY))
                let dyb = max(0, max(rb.minY - point.y, point.y - rb.maxY))
                if abs(dya - dyb) > 2 { return dya < dyb }
                let dxa = max(0, max(ra.minX - point.x, point.x - ra.maxX))
                let dxb = max(0, max(rb.minX - point.x, point.x - rb.maxX))
                return dxa < dxb
            }
        } else {
            targetLine = nil
        }
        guard let line = targetLine else { return nil }
        let rect = viewRect(for: line, in: fitted)
        let offset = utf16Offset(in: line, atX: point.x, rect: rect)
        return LiveTextPosition(lineIndex: line.index, utf16Offset: offset)
    }

    /// Projects an X coordinate onto `line.ctLine` to find the UTF-16 caret index (BiDi-aware).
    private func utf16Offset(in line: Line, atX x: CGFloat, rect: CGRect) -> Int {
        guard rect.width > 0 else { return 0 }
        let frac = min(1, max(0, (x - rect.minX) / rect.width))
        let ctX = line.mapFraction(frac, toScreen: false) * line.typographicWidth
        let idx = CTLineGetStringIndexForPosition(line.ctLine, CGPoint(x: ctX, y: 0))
        if idx == kCFNotFound { return line.utf16Count }
        return min(line.utf16Count, max(0, idx))
    }

    /// Expands a position to the enclosing word (double-click behavior in Preview).
    public func wordSelection(at pos: LiveTextPosition) -> LiveTextSelection? {
        guard let line = lines.first(where: { $0.index == pos.lineIndex }), line.utf16Count > 0 else { return nil }
        let ns = line.text as NSString
        let clamped = min(max(0, pos.utf16Offset), line.utf16Count - 1)
        func isWordChar(_ ch: unichar) -> Bool {
            guard let scalar = UnicodeScalar(ch) else { return false }
            return CharacterSet.alphanumerics.contains(scalar) || ch == 95 || ch == 45  // `_`, `-`
                || (0x0590...0x05FF).contains(scalar.value)
        }
        var lo = clamped
        var hi = clamped + 1
        let targetIsWord = isWordChar(ns.character(at: clamped))
        while lo > 0 && isWordChar(ns.character(at: lo - 1)) == targetIsWord { lo -= 1 }
        while hi < line.utf16Count && isWordChar(ns.character(at: hi)) == targetIsWord { hi += 1 }
        return LiveTextSelection(
            anchor: LiveTextPosition(lineIndex: line.index, utf16Offset: lo),
            extent: LiveTextPosition(lineIndex: line.index, utf16Offset: hi))
    }

    /// Selects the entire line containing `pos` (triple-click behavior in Preview).
    public func lineSelection(at pos: LiveTextPosition) -> LiveTextSelection? {
        guard let line = lines.first(where: { $0.index == pos.lineIndex }), line.utf16Count > 0 else { return nil }
        return LiveTextSelection(
            anchor: LiveTextPosition(lineIndex: line.index, utf16Offset: 0),
            extent: LiveTextPosition(lineIndex: line.index, utf16Offset: line.utf16Count))
    }

    /// Selects every character across all lines on screen (`⌘A`).
    public func selectAll() -> LiveTextSelection? {
        guard let first = lines.first, let last = lines.last else { return nil }
        return LiveTextSelection(
            anchor: LiveTextPosition(lineIndex: first.index, utf16Offset: 0),
            extent: LiveTextPosition(lineIndex: last.index, utf16Offset: last.utf16Count))
    }

    /// Extracts the exact logical UTF-8 string covered by `selection` (English + Hebrew BiDi intact).
    public func text(for selection: LiveTextSelection) -> String {
        guard !selection.isEmpty else { return "" }
        let start = selection.start
        let end = selection.end
        var pieces: [String] = []
        for line in lines where line.index >= start.lineIndex && line.index <= end.lineIndex {
            let lo = line.index == start.lineIndex ? min(start.utf16Offset, line.utf16Count) : 0
            let hi = line.index == end.lineIndex ? min(end.utf16Offset, line.utf16Count) : line.utf16Count
            guard hi > lo else { continue }
            let sub = (line.text as NSString).substring(with: NSRange(location: lo, length: hi - lo))
            if !sub.isEmpty { pieces.append(sub) }
        }
        return pieces.joined(separator: "\n")
    }

    /// Computes visual highlight rectangles in `HistoricalFrameView` coordinates (bottom-left origin)
    /// for `selection`, handling RTL Hebrew and mixed BiDi glyph runs cleanly via `CTLineGetOffsetForStringIndex`.
    public func highlightRects(for selection: LiveTextSelection, in fitted: CGRect) -> [CGRect] {
        guard !selection.isEmpty, fitted.width > 0, fitted.height > 0 else { return [] }
        let start = selection.start
        let end = selection.end
        var rects: [CGRect] = []
        for line in lines where line.index >= start.lineIndex && line.index <= end.lineIndex {
            let lo = line.index == start.lineIndex ? min(start.utf16Offset, line.utf16Count) : 0
            let hi = line.index == end.lineIndex ? min(end.utf16Offset, line.utf16Count) : line.utf16Count
            guard hi > lo else { continue }
            let lineRect = viewRect(for: line, in: fitted)
            if lo == 0 && hi == line.utf16Count {
                rects.append(lineRect.insetBy(dx: -2, dy: -1))
                continue
            }
            // For mixed BiDi lines, walk each CoreText glyph run so non-contiguous visual pieces
            // each highlight their exact glyphs instead of over-spanning across opposite-direction text.
            if line.direction == .mixed {
                let runs = CTLineGetGlyphRuns(line.ctLine) as? [CTRun] ?? []
                let scale = lineRect.width / line.typographicWidth
                var runRects: [CGRect] = []
                for run in runs {
                    let cfRange = CTRunGetStringRange(run)
                    let rLo = max(lo, cfRange.location)
                    let rHi = min(hi, cfRange.location + cfRange.length)
                    guard rHi > rLo else { continue }
                    let x0 = CTLineGetOffsetForStringIndex(line.ctLine, rLo, nil)
                    let x1 = CTLineGetOffsetForStringIndex(line.ctLine, rHi, nil)
                    let left = lineRect.minX + min(x0, x1) * scale
                    let width = max(3, abs(x1 - x0) * scale)
                    runRects.append(
                        CGRect(x: left, y: lineRect.minY - 1, width: width, height: lineRect.height + 2))
                }
                if !runRects.isEmpty {
                    rects.append(contentsOf: runRects)
                    continue
                }
            }
            let x0 = line.mapFraction(
                CTLineGetOffsetForStringIndex(line.ctLine, lo, nil) / line.typographicWidth, toScreen: true)
            let x1 = line.mapFraction(
                CTLineGetOffsetForStringIndex(line.ctLine, hi, nil) / line.typographicWidth, toScreen: true)
            let scale = lineRect.width
            let left = lineRect.minX + min(x0, x1) * scale
            let width = max(3, abs(x1 - x0) * scale)
            rects.append(CGRect(x: left, y: lineRect.minY - 1, width: width, height: lineRect.height + 2))
        }
        return rects
    }
}
