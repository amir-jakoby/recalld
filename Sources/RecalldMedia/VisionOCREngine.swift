import CoreGraphics
import Foundation
import RecalldCore
import Vision

/// The two engines share the same UTF-8 byte accounting. Rectangles arrive here
/// upright, in normalized top-left coordinates, and are quantized exactly once.
extension Observation {
    static func lines(_ lines: [(String, CGRect)], source: TextSource) -> Self {
        var body = ""
        var boxes: [LineBox] = []
        var offset: UInt32 = 0
        for (line, rect) in lines where !line.isEmpty {
            if !boxes.isEmpty {
                body.append("\n")
                offset += 1
            }
            let length = UInt32(line.utf8.count)
            boxes.append(
                LineBox(
                    start: offset, length: length, minX: rect.minX, minY: rect.minY,
                    maxX: rect.maxX, maxY: rect.maxY))
            body.append(line)
            offset += length
        }
        return Observation(source, body, lines: boxes)
    }

    /// Remaps an observation computed on a cropped normalized `roiRect` back into full-screen
    /// `[0, 1]` top-left coordinates and merges it with untouched lines from `parent`, producing
    /// a full-screen searchable and highlight-accurate `Observation`.
    public static func mergingROI(_ roiObservation: Observation, roiRect: CGRect, into parent: Observation?)
        -> Observation
    {
        var merged: [(String, CGRect)] = []
        if let parent, parent.source == roiObservation.source {
            let bytes = Array(parent.text.utf8)
            for box in parent.lines {
                let rect = CGRect(
                    x: Double(box.minX) / 65535.0,
                    y: Double(box.minY) / 65535.0,
                    width: Double(box.maxX - box.minX) / 65535.0,
                    height: Double(box.maxY - box.minY) / 65535.0)
                let center = CGPoint(x: rect.midX, y: rect.midY)
                if roiRect.contains(center) { continue }
                let start = Int(box.start)
                let end = min(bytes.count, start + Int(box.length))
                guard start >= 0, end > start,
                    let text = String(bytes: bytes[start..<end], encoding: .utf8)
                else { continue }
                merged.append((text, rect))
            }
        }
        let roiBytes = Array(roiObservation.text.utf8)
        for box in roiObservation.lines {
            let localMinX = Double(box.minX) / 65535.0
            let localMinY = Double(box.minY) / 65535.0
            let localMaxX = Double(box.maxX) / 65535.0
            let localMaxY = Double(box.maxY) / 65535.0
            let fullMinX = roiRect.minX + localMinX * roiRect.width
            let fullMinY = roiRect.minY + localMinY * roiRect.height
            let fullMaxX = roiRect.minX + localMaxX * roiRect.width
            let fullMaxY = roiRect.minY + localMaxY * roiRect.height
            let fullRect = CGRect(
                x: max(0, min(1, fullMinX)),
                y: max(0, min(1, fullMinY)),
                width: max(0, min(1, fullMaxX) - max(0, min(1, fullMinX))),
                height: max(0, min(1, fullMaxY) - max(0, min(1, fullMinY))))
            let start = Int(box.start)
            let end = min(roiBytes.count, start + Int(box.length))
            guard start >= 0, end > start,
                let text = String(bytes: roiBytes[start..<end], encoding: .utf8)
            else { continue }
            merged.append((text, fullRect))
        }
        merged.sort {
            if abs($0.1.minY - $1.1.minY) > 0.004 { return $0.1.minY < $1.1.minY }
            return $0.1.minX < $1.1.minX
        }
        return .lines(merged, source: roiObservation.source)
    }
}

public struct VisionOCREngine: Sendable {
    public init() {}

    public func warmUp() async {
        guard let context = try? StillStore.canvas(width: 320, height: 160) else { return }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 160))
        if let image = context.makeImage() { _ = try? await recognize(image) }
    }

    /// Vision allocates GPU/Espresso workspaces proportional to pixel area.
    /// 2048 px preserves crisp small Hebrew strokes; 1920 px crosses below Vision's Espresso tile
    /// boundary on 16:10 Retina screens (~1.6× higher parallel throughput on English screens).
    private static let defaultMaxWidth = 2048

    public func recognize(_ image: CGImage) async throws -> Observation {
        try await recognizeWithCoverage(image).observation
    }

    /// A paused screenshot needs the actual word boundaries. The fast recognizer
    /// localizes glyphs in dense terminal rows that the full-page pass may skip.
    /// This path is independent of live capture and video indexing.
    package func selectionWords(_ image: CGImage) async throws -> Observation {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .fast
        request.minimumTextHeightFraction = 0.002
        request.recognitionLanguages = [Locale.Language(identifier: "en-US")]
        request.usesLanguageCorrection = false
        // Slightly enlarge small compressed glyphs. Bound both dimensions for
        // unusually large or portrait displays, processing one region at a time.
        let width = max(1, min(image.width * 5 / 4, 3840, 2304 * image.width / max(1, image.height)))
        let input = width == image.width ? image : try StillStore.resized(image, width: width, interpolation: .high)
        let items = try await request.perform(on: input)
        try Task.checkCancellation()
        var words: [(String, CGRect)] = []
        for item in items {
            guard let line = item.topCandidates(1).first else { continue }
            let start = words.count
            for word in line.string.split(whereSeparator: \.isWhitespace) {
                guard let rect = line.boundingBox(for: word.startIndex..<word.endIndex)?.boundingBox else {
                    // Keep the whole line if Vision cannot locate every token.
                    words.removeSubrange(start...)
                    words.append((line.string, item.boundingBox.verticallyFlipped().cgRect))
                    break
                }
                words.append((String(word), rect.verticallyFlipped().cgRect))
            }
        }
        return .lines(words, source: .visionOCR)
    }

    func recognizeWithCoverage(
        _ image: CGImage, maxWidth: Int = defaultMaxWidth, reuse: LiveVisionReuse? = nil,
        includeLatinCoverage: Bool = true
    ) async throws -> VisionCoverage {
        let input: CGImage =
            if image.width > maxWidth {
                (try? StillStore.resized(image, width: maxWidth, interpolation: .medium)) ?? image
            } else {
                image
            }
        let size = CGSize(width: input.width, height: input.height)
        let previous = reuse?.previous(size: size, maxWidth: maxWidth)
        if let previous, reuse?.changedRows.isEmpty == true {
            try Task.checkCancellation()
            EnergyCounters.shared.increment(\.liveVisionExact)
            return previous
        }
        // A crop can change line grouping even far from an edit. Every changed
        // frame still receives a full, accurate pass, including all new text.
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = [Locale.Language(identifier: "en-US")]
        request.usesLanguageCorrection = false
        let items = try await request.perform(on: input)
        var lines: [(String, NormalizedRect)] = []
        var regions: [CGRect] = []
        var words: [CGRect] = []
        var strictASCII: [CGRect] = []
        let recordsRows = reuse?.recordsRows == true
        var rows: [CGRect: VisionCoverage.Row] = [:]
        var reused = 0
        for item in items {
            guard let line = item.topCandidates(1).first else { continue }
            lines.append((line.string, item.boundingBox))
            // The searchable text and selectable line boxes are complete above. Only
            // the bilingual pass needs the extra per-word rectangles for suppression.
            if includeLatinCoverage && Self.isConfidentLatin(line.string, confidence: line.confidence) {
                let rect = item.boundingBox.toImageCoordinates(size, origin: .upperLeft)
                regions.append(rect)
                if line.confidence >= 0.80 { strictASCII.append(rect) }
                let start = words.count
                defer {
                    if recordsRows && words.count > start {
                        rows[rect] = VisionCoverage.Row(candidate: line, words: start..<words.count)
                    }
                }
                // Matching strings, confidence and outer bounds can still have
                // different word placements. Require the Vision value itself too.
                if let previous, let row = previous.rows[rect],
                    reuse?.unchanged(rect, height: size.height) == true,
                    row.candidate.confidence == line.confidence,
                    row.candidate.string.utf8.elementsEqual(line.string.utf8), row.candidate == line
                {
                    words.append(contentsOf: previous.latinWords[row.words])
                    reused += 1
                    continue
                }
                // On mixed screens leave short ambiguous fragments to the second recognizer,
                // while marking confident ASCII words/identifiers (upper/lower/digits/code) as covered.
                let string = line.string
                for token in string.split(separator: " ") where token.utf8.count >= 3 {
                    let hasLetterOrDigit = token.utf8.contains {
                        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    }
                    guard hasLetterOrDigit,
                        token.utf8.allSatisfy({ (33...126).contains($0) }),
                        let tokenRect = line.boundingBox(for: token.startIndex..<token.endIndex)
                    else { continue }
                    words.append(tokenRect.boundingBox.toImageCoordinates(size, origin: .upperLeft))
                }
            }
        }
        if reused > 0 { EnergyCounters.shared.increment(\.liveVisionRows, by: Int64(reused)) }
        return VisionCoverage(
            observation: Self.observation(lines), latinRegions: regions, latinWords: words, strictASCII: strictASCII,
            size: size, maxWidth: maxWidth, rows: rows)
    }

    static func isConfidentLatin(_ text: String, confidence: Float) -> Bool {
        guard confidence >= 0.45 else { return false }
        // Allow ASCII text plus harmless UI punctuation/symbols (•, —, →, │, ✓),
        // while strictly rejecting any non-ASCII alphabetic script (Hebrew, Arabic, Cyrillic, CJK).
        guard text.unicodeScalars.allSatisfy({ $0.isASCII || !$0.properties.isAlphabetic }) else { return false }
        return text.utf8.contains { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) }
    }

    static func observation(_ items: [(String, NormalizedRect)]) -> Observation {
        let lines = items.map { ($0.0, $0.1.verticallyFlipped().cgRect) }
        return .lines(lines.sorted { $0.1.minY < $1.1.minY }, source: .visionOCR)
    }
}
