import Foundation
import GRDB

public struct RetentionWorker: Sendable {
    public enum Guard: Sendable { case normal, stopGrowing, pauseVisual }
    public static let gib: Int64 = 1 << 30
    /// Under `.stopGrowing` (`5–20 GiB` free), protect recent recordings up to this floor so disk
    /// pressure caused by other apps never wipes a small Recalld archive down to zero.
    public static let minProtectedMediaBytes: Int64 = 2 * gib
    public static func policy(freeBytes: Int64) -> Guard {
        if freeBytes < 5 * gib { return .pauseVisual }
        if freeBytes < 20 * gib { return .stopGrowing }
        return .normal
    }

    public static func targetMediaBytes(used: Int64, budget: Int64, freeBytes: Int64) -> Int64 {
        let clampedFree = max(0, freeBytes)
        switch policy(freeBytes: clampedFree) {
        case .normal:
            return budget
        case .stopGrowing:
            let deficit = max(0, 20 * gib - clampedFree)
            let floor = min(budget, minProtectedMediaBytes)
            return min(budget, max(floor, used - deficit))
        case .pauseVisual:
            let deficit = max(0, 5 * gib - clampedFree)
            return min(budget, max(0, used - deficit))
        }
    }

    private let store: DatabaseStore
    public init(store: DatabaseStore) { self.store = store }

    /// Re-entering after interruption finishes evicting chunks before choosing new victims.
    @discardableResult
    public func run(freeBytes: Int64, now: Int64 = Timestamp.now, recordDiskGap: Bool = true) throws -> Guard {
        guard let thumbs = store.thumbs else { throw ArchiveError.denied }
        let policy = Self.policy(freeBytes: freeBytes)
        let budget = try store.pool.write { db in
            // When scheduled by the coordinator, the foreground transition
            // already owns the all-pipeline gap. A background job may start
            // after free space has recovered and must never reopen that gap.
            if recordDiskGap && policy == .pauseVisual {
                try db.execute(
                    sql: """
                        INSERT INTO capture_gaps(started_at_ms,pipeline,reason)
                        SELECT ?,'visual','low_disk' WHERE NOT EXISTS(
                          SELECT 1 FROM capture_gaps WHERE ended_at_ms IS NULL AND reason='low_disk')
                        """, arguments: [now])
            } else if recordDiskGap {
                try db.execute(
                    sql:
                        "UPDATE capture_gaps SET ended_at_ms=max(started_at_ms,?) WHERE pipeline='visual' AND reason='low_disk' AND ended_at_ms IS NULL",
                    arguments: [now])
            }
            return try Int64.fetchOne(
                db, sql: "SELECT max_bytes FROM retention_policies WHERE tier='media' AND enabled=1") ?? Int64.max
        }
        var used = try store.pool.read { db in
            try Int64.fetchOne(
                db,
                sql: """
                    SELECT coalesce((SELECT sum(byte_size+thumb_byte_size) FROM media_chunks WHERE status!='pruned'),0)
                         + coalesce((SELECT sum(byte_size) FROM audio_segments WHERE status!='pruned'),0)
                    """) ?? 0
        }
        let target = Self.targetMediaBytes(used: used, budget: budget, freeBytes: freeBytes)
        for table in ["media_chunks", "audio_segments"] {
            let audio = table == "audio_segments"
            while true {
                let row = try store.pool.write { db -> Row? in
                    if let row = try Row.fetchOne(db, sql: "SELECT * FROM \(table) WHERE status='evicting' LIMIT 1") {
                        return row
                    }
                    guard used > target,
                        let row = try Row.fetchOne(
                            db,
                            sql: """
                                SELECT * FROM \(table) WHERE status IN ('finalized','recovered') ORDER BY started_at_ms,id LIMIT 1
                                """)
                    else { return nil }
                    try db.execute(
                        sql: "UPDATE \(table) SET status='evicting' WHERE id=?", arguments: [row["id"] as Int64])
                    return row
                }
                guard let row else { break }
                let id: Int64 = row["id"]
                let file = try store.paths.mediaFile(row["file_rel_path"], audio: audio)
                // NORMAL can lose the WAL tail on power loss. Persist the
                // evicting marker before touching either independent store.
                // A pinned reader leaves the row for the next retention pass.
                let barrier = try store.pool.writeWithoutTransaction { try $0.checkpoint(.passive) }
                guard barrier.walFrameCount >= 0, barrier.walFrameCount == barrier.checkpointedFrameCount else {
                    throw ArchiveError.unavailable
                }
                if !audio { try thumbs.evict(id) }
                guard (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true else {
                    throw ArchiveError.damaged
                }
                do { try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile {}
                try store.pool.write { db in
                    try db.execute(
                        sql: "UPDATE \(table) SET status='pruned',pruned_at_ms=? WHERE id=?", arguments: [now, id])
                    if audio {
                        try db.execute(
                            sql: "UPDATE audio_segments SET asr_status='skipped' WHERE id=? AND asr_status='pending'",
                            arguments: [id])
                    } else {
                        try db.execute(
                            sql:
                                "UPDATE frames SET ocr_status='skipped' WHERE media_chunk_id=? AND ocr_status='pending'",
                            arguments: [id])
                    }
                }
                used -= (row["byte_size"] as Int64) + (audio ? 0 : row["thumb_byte_size"] as Int64)
            }
        }
        for (tier, table, time) in [
            ("text", "text_observations", "captured_at_ms"), ("transcripts", "transcript_chunks", "started_at_ms"),
        ] {
            guard
                let days = try store.pool.read({
                    try Int64.fetchOne(
                        $0, sql: "SELECT max_age_days FROM retention_policies WHERE tier=? AND enabled=1",
                        arguments: [tier])
                }),
                (1...3_650_000).contains(days)
            else { continue }
            let cutoff = now - days * 86_400_000
            if tier == "text" {
                while try store.pool.write({ db in
                    // Invalidate overlapping meeting briefs (including open meetings with NULL ended_at_ms)
                    // atomically inside the same batch transaction before deleting expired text observations.
                    let victimIDs = try Int64.fetchAll(
                        db,
                        sql: "SELECT id FROM text_observations WHERE captured_at_ms < ? LIMIT 2000",
                        arguments: [cutoff])
                    guard !victimIDs.isEmpty else { return 0 }
                    let placeholders = victimIDs.map { _ in "?" }.joined(separator: ",")
                    let affectedMeetings = try Int64.fetchAll(
                        db,
                        sql: """
                            SELECT DISTINCT m.id FROM meetings m
                            WHERE EXISTS (
                                SELECT 1 FROM text_observations o
                                JOIN frames r ON r.id = o.frame_id
                                WHERE o.id IN (\(placeholders))
                                  AND r.captured_at_ms BETWEEN m.started_at_ms AND coalesce(m.ended_at_ms, ?)
                            )
                            """, arguments: StatementArguments(victimIDs) + [now])
                    try Self.invalidateMeetingBriefs(db, meetingIDs: affectedMeetings)
                    try db.execute(
                        sql: "DELETE FROM text_observations WHERE id IN (\(placeholders))",
                        arguments: StatementArguments(victimIDs))
                    return victimIDs.count
                }) == 2000 {}
                try batch(
                    """
                    DELETE FROM text_contents WHERE id IN (SELECT id FROM text_contents WHERE id NOT IN
                    (SELECT text_content_id FROM text_observations) LIMIT 2000)
                    """, [])
            } else {
                while try store.pool.write({ db in
                    let victimIDs = try Int64.fetchAll(
                        db,
                        sql: "SELECT id FROM \(table) WHERE \(time) < ? LIMIT 2000",
                        arguments: [cutoff])
                    guard !victimIDs.isEmpty else { return 0 }
                    let placeholders = victimIDs.map { _ in "?" }.joined(separator: ",")
                    let affectedMeetings = try Int64.fetchAll(
                        db,
                        sql: """
                            SELECT DISTINCT meeting_id FROM transcript_chunks
                            WHERE id IN (\(placeholders)) AND meeting_id IS NOT NULL
                            """, arguments: StatementArguments(victimIDs))
                    try Self.invalidateMeetingBriefs(db, meetingIDs: affectedMeetings)
                    try MeetingEvents.markExpired(db, meetingIDs: affectedMeetings)
                    try db.execute(
                        sql: "DELETE FROM \(table) WHERE id IN (\(placeholders))",
                        arguments: StatementArguments(victimIDs))
                    return victimIDs.count
                }) == 2000 {}
            }
        }
        // Prune aged meeting lifecycle events in <= 2,000-row batches while advancing floor_seq.
        while try store.pool.write({ try MeetingEvents.pruneOldEvents($0, nowMS: now) }) == 2000 {}
        // Resumable defense-in-depth cleanup for any orphaned semantic_vectors or neural_windows rows.
        while try store.pool.write({ try Self.sweepOrphanSemanticVectorsBatch($0) }) == 2000 {}
        while try store.pool.write({ try Self.sweepOrphanNeuralWindowsBatch($0) }) == 2000 {}
        return policy
    }

    /// Deletes cached `meeting_briefs` rows (triggering `sv_brief_ad`) and resets completed
    /// meetings back to `'pending'` so neither `get_meeting_brief` nor `semantic_search`
    /// can serve stale summaries referencing expired screen or transcript text.
    static func invalidateMeetingBriefs(_ db: Database, meetingIDs: [Int64]) throws {
        guard !meetingIDs.isEmpty else { return }
        let placeholders = meetingIDs.map { _ in "?" }.joined(separator: ",")
        let args = StatementArguments(meetingIDs)
        try db.execute(sql: "DELETE FROM meeting_briefs WHERE meeting_id IN (\(placeholders))", arguments: args)
        try db.execute(
            sql: "UPDATE meetings SET brief_status='pending' WHERE id IN (\(placeholders)) AND brief_status='done'",
            arguments: args)
    }

    /// Deletes up to 2,000 orphaned `semantic_vectors` rows whose source evidence no longer exists.
    @discardableResult
    static func sweepOrphanSemanticVectorsBatch(_ db: Database) throws -> Int {
        try db.execute(
            sql: """
                DELETE FROM semantic_vectors WHERE id IN (
                    SELECT v.id FROM semantic_vectors v WHERE
                        (v.item_kind='frame' AND NOT EXISTS (
                            SELECT 1 FROM text_observations o JOIN frames f ON f.id=o.frame_id WHERE f.id=v.item_id
                        ))
                        OR (v.item_kind='transcript' AND NOT EXISTS (
                            SELECT 1 FROM transcript_chunks t WHERE t.id=v.item_id AND t.is_final=1
                        ))
                        OR (v.item_kind='brief' AND NOT EXISTS (
                            SELECT 1 FROM meeting_briefs b JOIN meetings m ON m.id=b.meeting_id
                            WHERE b.meeting_id=v.item_id AND m.brief_status='done'
                        ))
                    LIMIT 2000
                )
                """)
        return db.changesCount
    }

    /// Deletes up to 2,000 orphaned `neural_windows` rows whose source evidence no longer exists.
    @discardableResult
    static func sweepOrphanNeuralWindowsBatch(_ db: Database) throws -> Int {
        guard try db.tableExists("neural_windows") else { return 0 }
        let victims = try Row.fetchAll(
            db,
            sql: """
                SELECT w.generation, w.item_kind, w.item_id, w.ordinal FROM neural_windows w WHERE
                    (w.item_kind='frame' AND NOT EXISTS (
                        SELECT 1 FROM text_observations o JOIN frames f ON f.id=o.frame_id WHERE f.id=w.item_id
                    ))
                    OR (w.item_kind='transcript' AND NOT EXISTS (
                        SELECT 1 FROM transcript_chunks t WHERE t.id=w.item_id AND t.is_final=1
                    ))
                    OR (w.item_kind='brief' AND NOT EXISTS (
                        SELECT 1 FROM meeting_briefs b JOIN meetings m ON m.id=b.meeting_id
                        WHERE b.meeting_id=w.item_id AND m.brief_status='done'
                    ))
                LIMIT 2000
                """)
        guard !victims.isEmpty else { return 0 }
        for row in victims {
            try db.execute(
                sql: "DELETE FROM neural_windows WHERE generation=? AND item_kind=? AND item_id=? AND ordinal=?",
                arguments: [
                    row["generation"] as String, row["item_kind"] as String,
                    row["item_id"] as Int64, row["ordinal"] as Int,
                ])
        }
        return victims.count
    }

    private func batch(_ sql: String, _ args: StatementArguments) throws {
        while try store.pool.write({ db in
            try db.execute(sql: sql, arguments: args)
            return db.changesCount
        }) == 2000 {}
    }
}
