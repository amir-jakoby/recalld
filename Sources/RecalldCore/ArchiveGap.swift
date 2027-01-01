import GRDB

/// A display stream may have resumed before an older, unsealed movie was
/// reconciled. Bound only that recovery marker, never other causes of loss.
package struct ArchiveGap {
    package let startMS: Int64
    package let endMS: Int64?
    package let pipeline: String
    package let reason: String

    package static func recoveryEnd(_ db: Database, after start: Int64, until end: Int64) throws -> Int64 {
        guard end > start, try db.tableExists("background_captures") else { return end }
        return try Int64.fetchOne(
            db,
            sql: """
                SELECT f.captured_at_ms FROM frames f JOIN media_chunks m ON m.id=f.media_chunk_id
                WHERE f.captured_at_ms>? AND f.captured_at_ms<? AND f.capture_kind='display'
                  AND m.status IN ('finalized','recovered') AND m.byte_size>0
                  AND f.frame_index>=0 AND f.frame_index<m.frame_count
                ORDER BY f.captured_at_ms,f.id LIMIT 1
                """, arguments: [start, end]) ?? end
    }

    package enum View {
        case timeline
        case coverage(Scope)
    }

    package static func fetch(_ db: Database, from start: Int64, to end: Int64, for view: View) throws -> [Self] {
        let filter: String
        let limit: Int
        let boundRecovery: Bool
        switch view {
        case .timeline:
            filter = """
                pipeline IN ('all','visual') AND started_at_ms<=?
                AND (ended_at_ms IS NULL OR ended_at_ms>=?) ORDER BY started_at_ms
                """
            limit = 2000
            boundRecovery = true
        case .coverage(let scope):
            filter = "started_at_ms<? AND (ended_at_ms IS NULL OR ended_at_ms>?) ORDER BY started_at_ms DESC"
            limit = 50
            // A restricted reader must not learn when a hidden display frame arrived.
            boundRecovery = scope.apps == nil && scope.since == nil
        }
        // Walk the time index until we have enough visible gaps. Applying a
        // SQL LIMIT before discarding stale overlaps could hide genuine gaps.
        let rows = try Row.fetchCursor(
            db, sql: "SELECT started_at_ms,ended_at_ms,pipeline,reason FROM capture_gaps WHERE \(filter)",
            arguments: [end, start])
        var gaps: [Self] = []
        while gaps.count < limit, let row = try rows.next() {
            let time: Int64 = row["started_at_ms"]
            let pipeline: String = row["pipeline"], reason: String = row["reason"]
            var stop: Int64? = row["ended_at_ms"]
            if boundRecovery, pipeline == "visual", reason == "crash_recovered", let recorded = stop {
                let recovered = try recoveryEnd(db, after: time, until: recorded)
                if recovered < start { continue }
                if case .coverage = view, recovered == start { continue }
                stop = recovered
            }
            gaps.append(Self(startMS: time, endMS: stop, pipeline: pipeline, reason: reason))
        }
        return gaps
    }
}
