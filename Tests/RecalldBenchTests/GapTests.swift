import GRDB
import Testing

@testable import RecalldCapture
@testable import RecalldCore

extension PerformanceTests {
    @Test func gapClosure() throws {
        func seed(_ db: Database) throws {
            try db.execute(
                sql: """
                    WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<10000)
                    INSERT INTO capture_gaps(started_at_ms,ended_at_ms,pipeline,reason)
                    SELECT i,i+1,'visual','frame_write_failed' FROM n;
                    """)
        }
        let old = try PerfArchive.database(v7: true, seed: seed)
        let new = try PerfArchive.database(seed: seed)
        func close(_ queue: DatabaseQueue) throws -> Int {
            try queue.write { db in
                try db.execute(
                    sql: """
                        UPDATE capture_gaps SET ended_at_ms=max(started_at_ms,?)
                        WHERE pipeline=? AND reason=? AND ended_at_ms IS NULL
                        """, arguments: [10_001, "visual", "frame_write_failed"])
                return db.changesCount
            }
        }
        try Bench.compare("gap-close", before: { try close(old) }, after: { try close(new) })
    }
}

struct GapClosureParityTests {
    @Test func restartClockRollbackAndUnrelatedPipelines() throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        let gaps = CaptureGaps(store: try DatabaseStore(paths, readOnly: false))
        try gaps.start("visual", "frame_write_failed", at: 123)
        try gaps.start("visual", "frame_write_failed", at: 250)
        try gaps.start("visual", "other", at: 320)
        try gaps.start("audio", "frame_write_failed", at: 340)
        let reopened = CaptureGaps(store: try DatabaseStore(paths, readOnly: false))
        try reopened.end("visual", "frame_write_failed", at: 100)
        try reopened.end("visual", "frame_write_failed", at: 400)
        let ends = try reopened.store.pool.read { db in
            try Int?.fetchAll(db, sql: "SELECT ended_at_ms FROM capture_gaps ORDER BY id")
        }
        #expect(ends == [123, nil, nil])
    }
}
