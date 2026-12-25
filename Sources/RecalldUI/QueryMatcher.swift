import Foundation
import RecalldCore

/// Mirrors `SearchService` literal semantics for text already in memory, so highlights follow
/// the user through neighboring frames without another query: whitespace tokens, smart case
/// with ASCII folding, and NFC plus NFD variants compared by UTF-8 bytes.
public struct QueryMatcher: Sendable, Equatable {
    private let terms: [[[UInt8]]]
    public let folded: Bool

    public init(_ query: String, mode: SearchMode = .substring) {
        // The words index folds case. Substring mode is exact once the query has an uppercase scalar.
        let text = mode == .substring ? query : query.lowercased()
        folded = !text.unicodeScalars.contains { $0.properties.isUppercase }
        terms = text.split(whereSeparator: \.isWhitespace).map { token in
            let a = Array(String(token).precomposedStringWithCanonicalMapping.utf8)
            let b = Array(String(token).decomposedStringWithCanonicalMapping.utf8)
            return a == b ? [a] : [a, b]
        }
    }

    public var isEmpty: Bool { terms.isEmpty }

    /// Every occurrence of every term as UTF-8 byte ranges, ordered by position.
    public func ranges(in text: String) -> [Range<Int>] {
        guard !terms.isEmpty, !text.isEmpty else { return [] }
        var hay = Array(text.utf8)
        if folded {
            for i in hay.indices where hay[i] >= 65 && hay[i] <= 90 { hay[i] += 32 }
        }
        var found: [Range<Int>] = []
        hay.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            for needle in terms.joined() where !needle.isEmpty && needle.count <= bytes.count {
                var from = 0
                while from + needle.count <= bytes.count,
                    let hit = memmem(base + from, bytes.count - from, needle, needle.count)
                {
                    let at = base.distance(to: UnsafeRawPointer(hit))
                    found.append(at..<(at + needle.count))
                    from = at + needle.count
                }
            }
        }
        return found.sorted { ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound) }
    }
}

public enum TextDirection: Sendable, Equatable {
    case leftToRight, rightToLeft, mixed

    private static func isRTL(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF: true
        default: false
        }
    }

    /// Direction of the first strong character, as the Unicode paragraph rule does.
    public static func paragraph(_ text: String) -> TextDirection {
        for scalar in text.unicodeScalars {
            if isRTL(scalar) { return .rightToLeft }
            if scalar.properties.isAlphabetic { return .leftToRight }
        }
        return .leftToRight
    }

    /// `.mixed` when a line holds strong characters of both directions. Its visual order then
    /// differs from logical order, so byte offsets cannot be projected onto the box.
    public static func line(_ text: String) -> TextDirection {
        var rtl = false
        var ltr = false
        for scalar in text.unicodeScalars {
            if isRTL(scalar) { rtl = true } else if scalar.properties.isAlphabetic { ltr = true }
            if rtl && ltr { return .mixed }
        }
        return rtl ? .rightToLeft : .leftToRight
    }
}

extension String {
    /// Nil unless both ends fall on scalar boundaries inside the string.
    func utf8Slice(_ range: Range<Int>) -> String? {
        guard let bounds = utf8Bounds(range) else { return nil }
        return String(self[bounds])
    }

    func utf16Range(forUTF8 range: Range<Int>) -> NSRange? {
        utf8Bounds(range).map { NSRange($0, in: self) }
    }

    func utf8Offset(forUTF16 offset: Int) -> Int? {
        guard offset >= 0, offset <= utf16.count else { return nil }
        let index = String.Index(utf16Offset: offset, in: self)
        guard index.samePosition(in: unicodeScalars) != nil else { return nil }
        return utf8.distance(from: utf8.startIndex, to: index)
    }

    private func utf8Bounds(_ range: Range<Int>) -> Range<String.Index>? {
        let view = utf8
        guard range.lowerBound >= 0, range.upperBound <= view.count else { return nil }
        let lower = view.index(view.startIndex, offsetBy: range.lowerBound)
        let upper = view.index(lower, offsetBy: range.count)
        guard lower.samePosition(in: unicodeScalars) != nil, upper.samePosition(in: unicodeScalars) != nil
        else { return nil }
        return lower..<upper
    }

    /// The `\n` delimited line holding a UTF-8 offset, without its terminator.
    func line(containingUTF8 offset: Int) -> (text: String, range: Range<Int>)? {
        let bytes = Array(utf8)
        guard offset >= 0, offset <= bytes.count else { return nil }
        var start = min(offset, bytes.count)
        while start > 0 && bytes[start - 1] != 10 { start -= 1 }
        var end = offset
        while end < bytes.count && bytes[end] != 10 { end += 1 }
        var text = String(decoding: bytes[start..<end], as: UTF8.self)
        if text.hasSuffix("\r") { text.removeLast() }
        return (text, start..<end)
    }
}

public struct CopyOutcome: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case line, match, frame, transcript }
    public let text: String
    public let source: TextSource?
    public let kind: Kind
    public init(text: String, source: TextSource?, kind: Kind) {
        self.text = text
        self.source = source
        self.kind = kind
    }

    public var label: String {
        let origin = source.map { [TextSource.axLite: "AX", .paddleOCRHe: "Hebrew OCR", .visionOCR: "OCR"][$0] ?? "" }
        let what = [Kind.line: "line", .match: "match", .frame: "frame text", .transcript: "transcript"][kind] ?? ""
        return "Copied \(what)" + (origin.map { " · \($0)" } ?? "")
    }
}

/// OCR recovers only about a third of terminal lines exactly, while read-only AX text is
/// verbatim. Every copy therefore prefers the AX observation of the same frame and falls back
/// to the Hebrew engine, then Vision.
public enum CopyResolver {
    static let order: [TextSource] = [.axLite, .paddleOCRHe, .visionOCR]

    public static func frameText(_ context: FrameContext) -> CopyOutcome? {
        if let ax = context.text(.axLite) {
            return CopyOutcome(text: ax.body, source: .axLite, kind: .frame)
        }
        if let merged = context.mergedOCRText {
            return CopyOutcome(text: merged.body, source: merged.source, kind: .frame)
        }
        return order.lazy.compactMap { context.text($0) }.first.map {
            CopyOutcome(text: $0.body, source: $0.source, kind: .frame)
        }
    }

    /// The line holding the earliest query hit, from the best source that contains one.
    public static func match(_ context: FrameContext, matcher: QueryMatcher) -> CopyOutcome? {
        guard !matcher.isEmpty else { return nil }
        for source in order {
            guard let text = context.text(source), let hit = matcher.ranges(in: text.body).first,
                let line = text.body.line(containingUTF8: hit.lowerBound), !line.text.isEmpty
            else { continue }
            return CopyOutcome(text: line.text, source: source, kind: .match)
        }
        return nil
    }

    /// A clicked box belongs to an OCR observation. Use the AX line with the same letters and
    /// digits when exactly one exists, because punctuation and case are where OCR drifts.
    public static func line(_ box: LineBox, of geometry: FrameText, in context: FrameContext) -> CopyOutcome? {
        guard let recognized = geometry.text(of: box), !recognized.isEmpty else { return nil }
        let key = signature(recognized)
        if !key.isEmpty, let ax = context.text(.axLite) {
            let candidates = ax.body.split(separator: "\n", omittingEmptySubsequences: true).filter {
                signature(String($0)) == key
            }
            if let first = candidates.first, candidates.allSatisfy({ $0.utf8.elementsEqual(first.utf8) }) {
                var verbatim = String(first)
                if verbatim.hasSuffix("\r") { verbatim.removeLast() }
                return CopyOutcome(text: verbatim, source: .axLite, kind: .line)
            }
        }
        return CopyOutcome(text: recognized, source: geometry.source, kind: .line)
    }

    static func signature(_ line: String) -> String {
        String(
            String.UnicodeScalarView(
                line.lowercased().unicodeScalars.filter {
                    $0.properties.isAlphabetic || $0.properties.numericType != nil
                }))
    }
}
