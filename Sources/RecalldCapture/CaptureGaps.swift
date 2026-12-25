import GRDB
import RecalldCore

/// Use the writer's transaction for state transitions. Repeated heartbeats
/// cannot duplicate an already open gap, even across a backwards wall-clock step.
struct CaptureGaps: Sendable {
    let store: DatabaseStore

    func start(_ pipeline: String, _ reason: String, at time: Int64) throws {
        try store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO capture_gaps(started_at_ms,pipeline,reason)
                    SELECT ?,?,? WHERE NOT EXISTS(SELECT 1 FROM capture_gaps
                      WHERE pipeline=? AND reason=? AND ended_at_ms IS NULL)
                    """, arguments: [time, pipeline, reason, pipeline, reason])
        }
    }

    func end(_ pipeline: String, _ reason: String, at time: Int64) throws {
        try store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE capture_gaps SET ended_at_ms=max(started_at_ms,?)
                    WHERE pipeline=? AND reason=? AND ended_at_ms IS NULL
                    """, arguments: [time, pipeline, reason])
        }
    }

    func mark(_ pipeline: String, _ reason: String, at time: Int64) throws {
        try store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO capture_gaps(started_at_ms,ended_at_ms,pipeline,reason) VALUES(?,?,?,?)
                    """, arguments: [time, time, pipeline, reason])
        }
    }
}
