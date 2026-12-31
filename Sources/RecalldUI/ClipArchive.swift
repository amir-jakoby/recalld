import Foundation
import GRDB
import RecalldCapture
import RecalldCore
import RecalldMedia

/// Only created on an explicit Export action. A meeting choice is bounded by one
/// call even if the selection also covers work time or another meeting.
struct ClipChoice: Equatable, Sendable {
    struct Meeting: Equatable, Sendable {
        let id: Int64
        let bundle, title: String
        let start, end, revision: Int64
        let ongoing: Bool

        func matches(_ reviewed: Meeting, transcript: Bool) -> Bool {
            id == reviewed.id && bundle == reviewed.bundle && start == reviewed.start
                && end == reviewed.end && ongoing == reviewed.ongoing
                && (!transcript || revision == reviewed.revision)
        }
    }

    let range: Range<Int64>
    let meeting: Meeting?
    let window: Bool
    let frameCount: Int
    let blackoutMS: Int64
    let channels: [String]
    let hasTranscript: Bool
}

/// References only. No read transaction is held over decoding or user interaction.
struct ClipArchive: Sendable {
    let store: DatabaseStore

    struct Frame: Equatable, Sendable {
        let id, time: Int64
        let path: String
        let index: Int
        let pts: Int64?
    }

    struct Audio: Equatable, Sendable {
        let id: Int64
        let path, channel: String
        let start, end: Int64
    }

    struct Input: Equatable, Sendable {
        let frames: [Frame]
        let audio: [Audio]
        let transcript: Data?
    }

    enum Failure: LocalizedError {
        case unavailable, changed, noTranscript, unsafeDestination, nameInUse, unsupportedVolume

        var errorDescription: String? {
            switch self {
            case .changed: "The recording changed. Review the selection again."
            case .noTranscript: "No complete words here. Widen the range or skip the transcript."
            case .nameInUse: "A file with this name exists. Choose a new name."
            case .unsafeDestination: "Choose an MP4 outside the Recalld archive."
            case .unavailable: "No saved video here. Adjust the range or wait for recording to finish."
            case .unsupportedVolume: "This drive can’t save clips safely. Choose a folder on your Mac."
            }
        }
    }

    static func interval(_ selection: ClosedRange<Int64>, now: Int64) throws -> Range<Int64> {
        guard selection.lowerBound >= 0, selection.upperBound < Int64.max, selection.upperBound <= now else {
            throw Failure.unavailable
        }
        // Same inclusive end as timeline search and screen deletion.
        return selection.lowerBound..<(selection.upperBound + 1)
    }

    func choices(in range: Range<Int64>, preferredMeeting: Int64?) async throws -> [ClipChoice] {
        guard !range.isEmpty, range.lowerBound >= 0 else { throw Failure.unavailable }
        return try await store.pool.read { db in
            var choices: [ClipChoice] = []
            let calls = try Self.meetings(db, range: range, preferred: preferredMeeting)
            for call in calls {
                try Task.checkCancellation()
                let part = range.clamped(to: call.start..<call.end)
                let tracks = try Self.audio(db, meeting: call.id, range: part)
                let channels = Set(tracks.map(\.channel)).sorted()
                let hasTranscript = try ClipTranscript.hasExcerpt(db, meeting: call.id, range: part)
                // An unavailable private view remains the initial selection. Never silently
                // expose the desktop just because a call window was hidden or expired.
                for window in [true, false] {
                    let frames = try Self.coverage(db, range: part, window: window ? call : nil)
                    choices.append(
                        ClipChoice(
                            range: part, meeting: call, window: window,
                            frameCount: frames.count, blackoutMS: frames.blackoutMS, channels: channels,
                            hasTranscript: hasTranscript))
                }
            }
            if !calls.contains(where: { $0.start <= range.lowerBound && $0.end >= range.upperBound }) {
                let frames = try Self.coverage(db, range: range, window: nil)
                if frames.count > 0 {
                    choices.append(
                        ClipChoice(
                            range: range, meeting: nil, window: false, frameCount: frames.count,
                            blackoutMS: frames.blackoutMS, channels: [], hasTranscript: false))
                }
            }
            guard choices.contains(where: { $0.frameCount > 0 }) else { throw Failure.unavailable }
            return choices
        }
    }

    private static func meetings(_ db: Database, range: Range<Int64>, preferred: Int64?) throws -> [ClipChoice.Meeting]
    {
        try Row.fetchAll(
            db,
            sql: """
                SELECT id, title, source_bundle_id, started_at_ms, ended_at_ms, transcript_revision
                FROM meetings WHERE started_at_ms<?
                  AND (ended_at_ms IS NULL OR (ended_at_ms>? AND ended_at_ms>started_at_ms))
                ORDER BY (id=?) DESC, started_at_ms, id
                """, arguments: [range.upperBound, range.lowerBound, preferred]
        ).map { row in
            // A call in progress still needs the private default. Bound it to
            // the selection and offer only media that has already been sealed.
            let end: Int64? = row["ended_at_ms"]
            return ClipChoice.Meeting(
                id: row["id"], bundle: row["source_bundle_id"] ?? "", title: row["title"],
                start: row["started_at_ms"], end: end ?? range.upperBound, revision: row["transcript_revision"],
                ongoing: end == nil)
        }
    }

    /// A watched window shares capture_kind with a meeting still. Require both
    /// provenance records, the calling app, and an unambiguous call time.
    private static func frameScope(range: Range<Int64>, window: ClipChoice.Meeting?) -> (String, StatementArguments) {
        let base = """
            FROM frames f
            JOIN media_chunks m ON m.id=f.media_chunk_id AND m.display_id=f.display_id
            WHERE f.captured_at_ms>=? AND f.captured_at_ms<?
              AND m.status IN ('finalized','recovered') AND f.frame_index>=0 AND f.frame_index<m.frame_count
            """
        guard let window else {
            return (
                base + """
                     AND f.capture_kind='display'
                     AND NOT EXISTS(SELECT 1 FROM background_captures b WHERE b.frame_id=f.id)
                    """, [range.lowerBound, range.upperBound]
            )
        }
        // Core Audio may identify a helper. ScreenCaptureKit records the
        // owning app. Accept only the recorded bundle or its known parent,
        // never a prefix wildcard or a guess for a source-less manual call.
        let owner = MacMeetingContextObserver.canonicalAppBundle(for: window.bundle)
        return (
            base + """
                 AND f.capture_kind='call_window' AND m.kind='heic_still' AND m.frame_count=1
                 AND EXISTS(SELECT 1 FROM background_captures b
                    WHERE b.frame_id=f.id AND b.kind='call_window' AND b.watched_window_id IS NULL)
                 AND EXISTS(SELECT 1 FROM segments s JOIN apps a ON s.app_id=a.id
                    WHERE s.id=f.segment_id AND a.bundle_id COLLATE NOCASE IN (?,?) AND a.bundle_id<>'')
                 AND NOT EXISTS(SELECT 1 FROM meetings other WHERE other.id<>?
                    AND other.started_at_ms<=f.captured_at_ms
                    AND (other.ended_at_ms IS NULL OR other.ended_at_ms>f.captured_at_ms))
                """, [range.lowerBound, range.upperBound, window.bundle, owner, window.id]
        )
    }

    /// Stream timestamps only. No media is opened while the user reviews
    /// the sources, and a long selection does not retain a second frame list.
    private static func coverage(_ db: Database, range: Range<Int64>, window: ClipChoice.Meeting?) throws
        -> (count: Int, blackoutMS: Int64)
    {
        let (scope, args) = frameScope(range: range, window: window)
        let times = try Int64.fetchCursor(
            db, sql: "SELECT f.captured_at_ms " + scope + " ORDER BY f.captured_at_ms", arguments: args)
        var count = 0
        var last = range.lowerBound
        var missing: Int64 = 0
        while let time = try times.next() {
            try Task.checkCancellation()
            missing += ClipMovie.blackoutMS(gap: time - last, afterFrame: count > 0, window: window != nil)
            last = time
            count += 1
        }
        missing += ClipMovie.blackoutMS(gap: range.upperBound - last, afterFrame: count > 0, window: window != nil)
        return (count, missing)
    }

    private static func frames(_ db: Database, _ choice: ClipChoice) throws -> [Frame] {
        let (scope, args) = frameScope(range: choice.range, window: choice.window ? choice.meeting : nil)
        let cursor = try Row.fetchCursor(
            db,
            sql: """
                SELECT f.id,f.captured_at_ms,f.frame_index,f.pts_ns,m.file_rel_path
                \(scope) ORDER BY f.captured_at_ms,f.id
                """, arguments: args)
        var result: [Frame] = []
        while let row = try cursor.next() {
            try Task.checkCancellation()
            result.append(
                Frame(
                    id: row["id"], time: row["captured_at_ms"], path: row["file_rel_path"],
                    index: row["frame_index"], pts: row["pts_ns"]))
        }
        return result
    }

    private static func audio(_ db: Database, meeting: Int64, range: Range<Int64>) throws -> [Audio] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT id,file_rel_path,channel,started_at_ms,ended_at_ms FROM audio_segments
                WHERE meeting_id=? AND status IN ('finalized','recovered') AND channel IN ('system','mic')
                  AND started_at_ms<? AND ended_at_ms>? AND ended_at_ms>started_at_ms
                ORDER BY started_at_ms,id
                """, arguments: [meeting, range.upperBound, range.lowerBound]
        ).map { row in
            Audio(
                id: row["id"], path: row["file_rel_path"], channel: row["channel"],
                start: row["started_at_ms"], end: row["ended_at_ms"])
        }
    }

    func input(for choice: ClipChoice, sound: Bool, transcript: Bool) async throws -> Input {
        let range = choice.range
        guard choice.frameCount > 0, !range.isEmpty, range.lowerBound >= 0,
            !choice.window || choice.meeting != nil, !sound || !choice.channels.isEmpty,
            !transcript || choice.hasTranscript
        else { throw Failure.unavailable }
        return try await store.pool.read { db in
            var tracks: [Audio] = []
            var text: Data?
            if let call = choice.meeting {
                guard call.start <= range.lowerBound, range.upperBound <= call.end,
                    let current = try Self.meetings(db, range: range, preferred: call.id).first,
                    current.matches(call, transcript: transcript)
                else { throw Failure.changed }
                if sound {
                    tracks = try Self.audio(db, meeting: call.id, range: range)
                    guard Set(tracks.map(\.channel)).sorted() == choice.channels else { throw Failure.changed }
                }
                if transcript {
                    text = try ClipTranscript.make(db, meeting: call.id, range: range)
                    guard text != nil else { throw Failure.noTranscript }
                }
            } else if sound || transcript {
                throw Failure.unavailable
            }
            let frames = try Self.frames(db, choice)
            guard frames.count == choice.frameCount else { throw Failure.changed }
            return Input(frames: frames, audio: tracks, transcript: text)
        }
    }
}
