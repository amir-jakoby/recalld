import Foundation
import GRDB

/// An optional plain UTF-8 sidecar. Its time zero is the exported movie's first
/// millisecond. Never include other calls, OCR text, roster data or speaker guesses.
enum ClipTranscript {
    static func hasExcerpt(_ db: Database, meeting: Int64, range: Range<Int64>) throws -> Bool {
        try !lines(db, meeting: meeting, range: range, firstOnly: true).isEmpty
    }

    static func make(_ db: Database, meeting: Int64, range: Range<Int64>) throws -> Data? {
        let excerpts = try lines(db, meeting: meeting, range: range, firstOnly: false)
        guard !excerpts.isEmpty else { return nil }
        return Data(excerpts.sorted { $0.0 < $1.0 }.map(\.1).joined().utf8)
    }

    /// A timing blob alone does not mean a complete word is inside the cut.
    /// The picker stops at the first excerpt and keeps only a Boolean.
    private static func lines(_ db: Database, meeting: Int64, range: Range<Int64>, firstOnly: Bool) throws
        -> [(Int64, String)]
    {
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT started_at_ms,ended_at_ms,channel,speaker_label,text,word_timings_blob
                FROM transcript_chunks
                WHERE meeting_id=? AND is_final=1 AND started_at_ms<? AND ended_at_ms>?
                  AND ended_at_ms>started_at_ms
                ORDER BY started_at_ms,id
                """, arguments: [meeting, range.upperBound, range.lowerBound])
        var lines: [(Int64, String)] = []
        while let row = try rows.next() {
            try Task.checkCancellation()
            let start: Int64 = row["started_at_ms"], end: Int64 = row["ended_at_ms"]
            let original: String = row["text"]
            guard start >= 0, !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let excerpt: String, time: Int64
            if start >= range.lowerBound && end <= range.upperBound {
                excerpt = original
                time = start
            } else {
                // A cut through an untimed turn cannot be reconstructed safely. For
                // timed turns copy only complete words, never the text between them.
                let words = MeetingPlaybackController.decodeWordTimings(
                    row["word_timings_blob"] ?? Data(), text: original)
                var pieces: [String] = []
                var first: Int64?
                for word in words where word.startMS >= 0 && word.endMS > word.startMS && word.endMS <= end - start {
                    let at = start + word.startMS
                    guard at >= range.lowerBound, start + word.endMS <= range.upperBound,
                        let wordText = original.utf8Slice(word.utf8Range)?.trimmingCharacters(
                            in: .whitespacesAndNewlines),
                        !wordText.isEmpty
                    else { continue }
                    if first == nil { first = at }
                    pieces.append(wordText)
                }
                guard let first else { continue }
                time = first
                excerpt = pieces.joined(separator: " ")
            }
            let channel: String = row["channel"]
            let label: String = row["speaker_label"]
            let speaker = label.isEmpty ? (channel == "mic" ? "Me" : "System") : label
            let stamp = timestamp(time - range.lowerBound)
            lines.append((time, "[\(stamp)] \(speaker)  \(excerpt)\n"))
            if firstOnly { break }
        }
        return lines
    }

    static func timestamp(_ ms: Int64) -> String {
        String(format: "%02lld:%02lld:%02lld.%03lld", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }
}
