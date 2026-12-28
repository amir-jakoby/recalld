import CryptoKit
import Darwin
import Foundation
import GRDB

public enum MeetingEventKind: String, CaseIterable, Sendable, Codable {
    case meetingStarted = "meeting_started"
    case meetingEnded = "meeting_ended"
    case transcriptReady = "transcript_ready"
}

public enum MeetingTranscriptState: String, CaseIterable, Sendable, Codable {
    case legacy
    case processing
    case ready
    case partial
    case empty
    case failed
    case expired
}

public enum MeetingEndReason: String, Sendable, Codable {
    case closed
    case interrupted
}

public struct MeetingPerson: Sendable, Equatable, Codable {
    public let name: String
    public let email: String?
    public let invited: Bool
    public let inCall: Bool

    public init(name: String, email: String? = nil, invited: Bool = false, inCall: Bool = false) {
        self.name = name
        self.email = email
        self.invited = invited
        self.inCall = inCall
    }
}

/// Canonical local deep links for opening Recalld HUD moments without network access.
public enum MeetingDeepLink: Sendable {
    public enum Destination: Sendable, Equatable {
        case meeting(id: Int64, offsetMS: Int64?, chunkID: Int64?, isoTimeMS: Int64?)
        case frame(id: Int64)
    }

    public static func scheme(for bundleID: String? = Bundle.main.bundleIdentifier) -> String {
        if let bundleID, bundleID.hasPrefix(RecalldPaths.development) { return "recalld-dev" }
        return "recalld"
    }

    public static func meetingURL(
        id: Int64, offsetMS: Int64? = nil, chunkID: Int64? = nil, scheme: String = "recalld"
    ) -> String {
        var base = "\(scheme)://meeting/\(id)"
        if let chunkID, chunkID > 0 {
            base += "?chunk=\(chunkID)"
        } else if let offsetMS, offsetMS >= 0 {
            base += "?t=\(offsetMS)"
        }
        return base
    }

    public static func frameURL(id: Int64, scheme: String = "recalld") -> String {
        "\(scheme)://frame/\(id)"
    }

    /// Parses `recalld://` or `recalld-dev://` links strictly:
    /// - `recalld://meeting/<id>`
    /// - `recalld://meeting/<id>?t=<offset_ms>` (relative ms from meeting start)
    /// - `recalld://meeting/<id>?t=<ISO8601>` (wall-clock ISO fallback)
    /// - `recalld://meeting/<id>?chunk=<chunk_id>`
    /// - `recalld://frame/<id>`
    public static func parse(_ url: URL) -> Destination? {
        guard let scheme = url.scheme?.lowercased(), scheme == "recalld" || scheme == "recalld-dev" else {
            return nil
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let host = components.host?.lowercased()
        else { return nil }
        let pathParts = components.path.split(separator: "/").map(String.init)
        guard pathParts.count == 1, let rawID = Int64(pathParts[0]), rawID > 0 else { return nil }

        switch host {
        case "frame":
            guard components.queryItems?.isEmpty ?? true else { return nil }
            return .frame(id: rawID)
        case "meeting":
            var offsetMS: Int64?
            var chunkID: Int64?
            var isoTimeMS: Int64?
            for item in components.queryItems ?? [] {
                guard let value = item.value, !value.isEmpty else { return nil }
                switch item.name {
                case "t":
                    guard offsetMS == nil && isoTimeMS == nil else { return nil }
                    if let n = Int64(value) {
                        guard n >= 0 else { return nil }
                        offsetMS = n
                    } else if let parsed = try? Timestamp.parse(value) {
                        isoTimeMS = parsed
                    } else {
                        return nil
                    }
                case "chunk":
                    guard chunkID == nil, let n = Int64(value), n > 0 else { return nil }
                    chunkID = n
                default:
                    return nil
                }
            }
            return .meeting(id: rawID, offsetMS: offsetMS, chunkID: chunkID, isoTimeMS: isoTimeMS)
        default:
            return nil
        }
    }
}

/// Writes the latest committed `meeting_events.seq` in place to `$RECALLD_HOME/meetings.signal`
/// (preserving the inode so `DispatchSource` and `launchd WatchPaths` keep firing cleanly).
public enum MeetingEventSignal: Sendable {
    public static func write(_ seq: Int64, to url: URL) {
        let payload = Array("\(max(0, seq))\n".utf8)
        // SAFETY: `open` borrows the path synchronously with explicit 0o600 creation mode.
        let fd = unsafe open(url.path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = fchmod(fd, 0o600)
        guard lseek(fd, 0, SEEK_SET) == 0 else { return }
        // SAFETY: `withUnsafeBytes` yields a valid buffer pointer scoped to the synchronous `write`.
        let written = payload.withUnsafeBytes { raw -> ssize_t in
            guard let base = raw.baseAddress else { return 0 }
            return unsafe Darwin.write(fd, base, raw.count)
        }
        if written == payload.count {
            _ = ftruncate(fd, off_t(payload.count))
        }
    }

    public static func notifyOnCommit(_ db: Database, paths: RecalldPaths, seq: Int64) {
        let url = paths.meetingSignal
        db.afterNextTransaction { _ in
            Self.write(seq, to: url)
        }
    }

    public static func announceLatest(_ store: DatabaseStore) {
        guard
            let seq = try? store.pool.read({ db -> Int64 in
                guard try db.tableExists("meeting_events") else { return 0 }
                return try Int64.fetchOne(db, sql: "SELECT coalesce(max(seq), 0) FROM meeting_events") ?? 0
            })
        else { return }
        write(seq, to: store.paths.meetingSignal)
    }
}

/// Durable checkpoint for `list_meeting_events` / `recalld events` / `recalld watch`.
public struct MeetingEventCheckpoint: Codable, Sendable, Equatable {
    public static let prefix = "me1."
    public let epoch: String
    public let seq: Int64
    public let scopeFingerprint: String
    public let events: [String]?
    public let minSpeechMS: Int64?

    public func encodeToken() throws -> String {
        Self.prefix + (try encoded(self).base64EncodedString())
    }

    public static func decodeToken(_ raw: String) throws -> Self {
        guard raw.hasPrefix(prefix),
            let data = Data(base64Encoded: String(raw.dropFirst(prefix.count))),
            let decoded = try? JSONDecoder().decode(Self.self, from: data),
            decoded.seq >= 0, !decoded.epoch.isEmpty
        else { throw ArchiveError.expired }
        return decoded
    }
}

public enum MeetingEvents: Sendable {
    public static let eventRetentionDays: Int64 = 90

    /// Exact union duration of speech intervals in milliseconds (never double-counts overlapping
    /// microphone and system audio tracks).
    public static func computeSpeechMS(_ intervals: [(startMS: Int64, endMS: Int64)]) -> Int64 {
        let valid = intervals.filter { $0.endMS > $0.startMS }.sorted {
            $0.startMS != $1.startMS ? $0.startMS < $1.startMS : $0.endMS < $1.endMS
        }
        guard var curStart = valid.first?.startMS, var curEnd = valid.first?.endMS else { return 0 }
        var total: Int64 = 0
        for item in valid.dropFirst() {
            if item.startMS <= curEnd {
                if item.endMS > curEnd { curEnd = item.endMS }
            } else {
                total += curEnd - curStart
                curStart = item.startMS
                curEnd = item.endMS
            }
        }
        total += curEnd - curStart
        return total
    }

    /// Deterministic digest over material transcript content + completeness.
    /// Excludes chunk IDs, published_seq, confidence, engine, and brief wording so no-op reindexes
    /// never bump `transcript_revision`.
    public static func computeDigest(
        utterances: [(
            startMS: Int64, endMS: Int64, channel: String, language: String, speaker: String, text: String
        )],
        quality: String
    ) -> Data {
        var hasher = SHA256()
        func feedString(_ value: String) {
            let bytes = Array(value.utf8)
            let n = UInt32(bytes.count)
            let header: [UInt8] = [
                UInt8(truncatingIfNeeded: n),
                UInt8(truncatingIfNeeded: n >> 8),
                UInt8(truncatingIfNeeded: n >> 16),
                UInt8(truncatingIfNeeded: n >> 24),
            ]
            hasher.update(data: header)
            hasher.update(data: bytes)
        }
        func feedInt64(_ value: Int64) {
            let u = UInt64(bitPattern: value)
            let bytes: [UInt8] = [
                UInt8(truncatingIfNeeded: u),
                UInt8(truncatingIfNeeded: u >> 8),
                UInt8(truncatingIfNeeded: u >> 16),
                UInt8(truncatingIfNeeded: u >> 24),
                UInt8(truncatingIfNeeded: u >> 32),
                UInt8(truncatingIfNeeded: u >> 40),
                UInt8(truncatingIfNeeded: u >> 48),
                UInt8(truncatingIfNeeded: u >> 56),
            ]
            hasher.update(data: bytes)
        }
        feedString("v1")
        feedString(quality)
        feedInt64(Int64(utterances.count))
        for u in utterances {
            feedInt64(u.startMS)
            feedInt64(u.endMS)
            feedString(u.channel)
            feedString(u.language)
            feedString(u.speaker)
            feedString(u.text)
        }
        return Data(hasher.finalize())
    }

    /// Emits `meeting_started` (rev 0) atomically inside the meeting-insert transaction.
    public static func recordStarted(
        _ db: Database, paths: RecalldPaths, meetingID: Int64, atMS: Int64
    ) throws {
        guard try db.tableExists("meeting_events") else { return }
        if try Int.fetchOne(
            db,
            sql: "SELECT 1 FROM meeting_events WHERE meeting_id = ? AND event = ? AND revision = 0",
            arguments: [meetingID, MeetingEventKind.meetingStarted.rawValue]) != nil
        {
            return
        }
        try db.execute(
            sql: """
                INSERT INTO meeting_events(meeting_id, event, revision, at_ms, speech_ms, quality)
                VALUES (?, ?, 0, ?, NULL, NULL)
                """,
            arguments: [meetingID, MeetingEventKind.meetingStarted.rawValue, atMS])
        MeetingEventSignal.notifyOnCommit(db, paths: paths, seq: db.lastInsertedRowID)
    }

    /// Updates `end_reason` and, for normal closures (`interrupted == false`), emits `meeting_ended`
    /// (rev 0) atomically inside the meeting-close transaction. Interrupted closures hold off on
    /// `meeting_ended` until either the reopen window expires or a new call supersedes it.
    public static func recordEnded(
        _ db: Database, paths: RecalldPaths, meetingID: Int64, atMS: Int64, interrupted: Bool
    ) throws {
        guard try db.tableExists("meeting_events") else { return }
        let reason = interrupted ? MeetingEndReason.interrupted.rawValue : MeetingEndReason.closed.rawValue
        try db.execute(
            sql: "UPDATE meetings SET end_reason = ? WHERE id = ?",
            arguments: [reason, meetingID])
        guard !interrupted else { return }
        try emitEndedIfNeeded(db, paths: paths, meetingID: meetingID, atMS: atMS)
    }

    /// Emits `meeting_ended` once per meeting if not already emitted.
    public static func emitEndedIfNeeded(
        _ db: Database, paths: RecalldPaths, meetingID: Int64, atMS: Int64
    ) throws {
        guard try db.tableExists("meeting_events") else { return }
        if try Int.fetchOne(
            db,
            sql: "SELECT 1 FROM meeting_events WHERE meeting_id = ? AND event = ? AND revision = 0",
            arguments: [meetingID, MeetingEventKind.meetingEnded.rawValue]) != nil
        {
            return
        }
        try db.execute(
            sql: """
                INSERT INTO meeting_events(meeting_id, event, revision, at_ms, speech_ms, quality)
                VALUES (?, ?, 0, ?, NULL, NULL)
                """,
            arguments: [meetingID, MeetingEventKind.meetingEnded.rawValue, atMS])
        MeetingEventSignal.notifyOnCommit(db, paths: paths, seq: db.lastInsertedRowID)
    }

    /// Bumps `meetings.input_version` whenever source transcript evidence changes so stale async
    /// brief/finalization tasks detect concurrent edits or retention.
    public static func bumpInputVersion(_ db: Database, meetingID: Int64) throws {
        guard try db.tableExists("meeting_events") else { return }
        try db.execute(
            sql: "UPDATE meetings SET input_version = input_version + 1 WHERE id = ?",
            arguments: [meetingID])
    }

    /// Marks meetings whose transcripts were deleted by retention as `expired` without emitting a
    /// new `transcript_ready` event.
    public static func markExpired(_ db: Database, meetingIDs: [Int64]) throws {
        guard !meetingIDs.isEmpty, try db.tableExists("meeting_events") else { return }
        let placeholders = meetingIDs.map { _ in "?" }.joined(separator: ",")
        try db.execute(
            sql: """
                UPDATE meetings
                SET transcript_state = 'expired', input_version = input_version + 1
                WHERE id IN (\(placeholders))
                """,
            arguments: StatementArguments(meetingIDs))
    }

    /// Publishes `transcript_ready` (incrementing `transcript_revision`) when a closed meeting has
    /// settled audio and its material transcript digest changed. Safe to call repeatedly after
    /// ASR drain, EN/HE repair, diarization, or HUD speaker renames.
    ///
    /// Returns the newly published `transcript_revision`, or `nil` when unchanged / not yet settled.
    @discardableResult
    public static func publishReadyIfChanged(
        _ db: Database,
        paths: RecalldPaths,
        meetingID: Int64,
        expectedInputVersion: Int64? = nil,
        allowLegacyPromotion: Bool = false,
        nowMS: Int64 = Timestamp.now
    ) throws -> Int64? {
        guard try db.tableExists("meeting_events") else { return nil }
        guard
            let meeting = try Row.fetchOne(
                db,
                sql: """
                    SELECT id, ended_at_ms, end_reason, transcript_state, transcript_revision,
                           transcript_digest, input_version
                    FROM meetings WHERE id = ?
                    """, arguments: [meetingID])
        else { return nil }
        guard let endedAtMS: Int64 = meeting["ended_at_ms"] else { return nil }
        let currentState: String = meeting["transcript_state"] ?? "processing"
        guard currentState != MeetingTranscriptState.expired.rawValue else { return nil }
        if currentState == MeetingTranscriptState.legacy.rawValue && !allowLegacyPromotion { return nil }
        let inputVersion: Int64 = meeting["input_version"] ?? 0
        if let expectedInputVersion, inputVersion != expectedInputVersion { return nil }

        let unsettledAudio =
            try Int.fetchOne(
                db,
                sql: """
                    SELECT count(*) FROM audio_segments
                    WHERE meeting_id = ?
                      AND (status = 'open' OR (status IN ('finalized', 'recovered') AND asr_status = 'pending'))
                    """, arguments: [meetingID]) ?? 0
        guard unsettledAudio == 0 else { return nil }

        // Ensure `meeting_ended` is emitted before any `transcript_ready` (e.g., after an interrupted
        // meeting's reopen window expires).
        try emitEndedIfNeeded(db, paths: paths, meetingID: meetingID, atMS: endedAtMS)

        let failedAudio =
            try Int.fetchOne(
                db,
                sql: """
                    SELECT count(*) FROM audio_segments
                    WHERE meeting_id = ? AND asr_status = 'failed'
                    """, arguments: [meetingID]) ?? 0

        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT started_at_ms, ended_at_ms, channel, language, speaker_label, text
                FROM transcript_chunks
                WHERE meeting_id = ? AND is_final = 1
                ORDER BY started_at_ms ASC, id ASC
                """, arguments: [meetingID])

        var utterances:
            [(
                startMS: Int64, endMS: Int64, channel: String, language: String, speaker: String, text: String
            )] = []
        var intervals: [(startMS: Int64, endMS: Int64)] = []
        for row in rows {
            let text: String = (row["text"] as String? ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let s: Int64 = row["started_at_ms"]
            let e: Int64 = row["ended_at_ms"]
            utterances.append(
                (
                    startMS: s, endMS: e,
                    channel: row["channel"] ?? "",
                    language: row["language"] ?? "",
                    speaker: row["speaker_label"] ?? "",
                    text: text
                ))
            if e > s { intervals.append((s, e)) }
        }

        let speechMS = computeSpeechMS(intervals)
        if utterances.isEmpty {
            let terminal = failedAudio > 0 ? MeetingTranscriptState.failed : MeetingTranscriptState.empty
            try db.execute(
                sql: "UPDATE meetings SET transcript_state = ?, speech_ms = 0 WHERE id = ?",
                arguments: [terminal.rawValue, meetingID])
            return nil
        }

        let quality = failedAudio > 0 ? "partial" : "complete"
        let nextState = failedAudio > 0 ? MeetingTranscriptState.partial : MeetingTranscriptState.ready
        let digest = computeDigest(utterances: utterances, quality: quality)
        let existingRev: Int64 = meeting["transcript_revision"] ?? 0
        let existingDigest: Data? = meeting["transcript_digest"]

        if existingRev >= 1, existingDigest == digest {
            try db.execute(
                sql: "UPDATE meetings SET transcript_state = ?, speech_ms = ? WHERE id = ?",
                arguments: [nextState.rawValue, speechMS, meetingID])
            return nil
        }

        let nextRev = existingRev + 1
        try db.execute(
            sql: """
                UPDATE meetings
                SET transcript_state = ?, transcript_revision = ?, transcript_digest = ?, speech_ms = ?
                WHERE id = ?
                """,
            arguments: [nextState.rawValue, nextRev, digest, speechMS, meetingID])
        try db.execute(
            sql: """
                INSERT INTO meeting_events(meeting_id, event, revision, at_ms, speech_ms, quality)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
            arguments: [meetingID, MeetingEventKind.transcriptReady.rawValue, nextRev, nowMS, speechMS, quality])
        MeetingEventSignal.notifyOnCommit(db, paths: paths, seq: db.lastInsertedRowID)
        return nextRev
    }

    /// Upserts a meeting participant with clean provenance (`invited`, `in_call`, optional `email`)
    /// without clobbering existing email/invited flags when call-window observation sees the same person.
    public static func upsertParticipant(
        _ db: Database,
        meetingID: Int64,
        displayName: String,
        email: String? = nil,
        invited: Bool = false,
        inCall: Bool = false
    ) throws {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let cleanEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedEmail = (cleanEmail?.contains("@") == true) ? cleanEmail : nil
        try db.execute(
            sql: """
                INSERT INTO meeting_participants(meeting_id, display_name, email, invited, in_call)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(meeting_id, display_name) DO UPDATE SET
                    email = coalesce(meeting_participants.email, excluded.email),
                    invited = max(meeting_participants.invited, excluded.invited),
                    in_call = max(meeting_participants.in_call, excluded.in_call)
                """,
            arguments: [meetingID, name, normalizedEmail, invited ? 1 : 0, inCall ? 1 : 0])
    }

    /// Prunes retained `meeting_events` older than `maxAgeDays` in batches of <= 2,000 rows,
    /// advancing `meeting_feed.floor_seq` atomically so expired checkpoints fail closed.
    @discardableResult
    public static func pruneOldEvents(
        _ db: Database, nowMS: Int64, maxAgeDays: Int64 = eventRetentionDays
    ) throws -> Int {
        guard try db.tableExists("meeting_events") else { return 0 }
        let cutoff = nowMS - maxAgeDays * 86_400_000
        let victims = try Int64.fetchAll(
            db,
            sql: "SELECT seq FROM meeting_events WHERE at_ms < ? ORDER BY seq ASC LIMIT 2000",
            arguments: [cutoff])
        guard let maxVictim = victims.last else { return 0 }
        let placeholders = victims.map { _ in "?" }.joined(separator: ",")
        try db.execute(
            sql: "DELETE FROM meeting_events WHERE seq IN (\(placeholders))",
            arguments: StatementArguments(victims))
        try db.execute(
            sql: "UPDATE meeting_feed SET floor_seq = max(floor_seq, ?) WHERE id = 1",
            arguments: [maxVictim])
        return victims.count
    }

    public static func feedEpochHex(_ db: Database) throws -> String {
        guard
            let blob = try Data.fetchOne(db, sql: "SELECT epoch FROM meeting_feed WHERE id = 1"),
            !blob.isEmpty
        else { throw ArchiveError.unavailable }
        let hexDigits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(blob.count * 2)
        for byte in blob {
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    public static func scopeFingerprint(_ scope: Scope) throws -> String {
        let digest = SHA256.hash(data: try encoded(scope))
        return Data(digest).base64EncodedString()
    }
}
