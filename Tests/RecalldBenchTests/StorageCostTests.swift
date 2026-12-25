import Foundation
import GRDB
import SQLite3
import Testing

@testable import RecalldCapture
@testable import RecalldCore

/// Collect SQLite counters outside the timed pairs on dedicated synthetic connections.
private struct QueryCost {
    var fullScans: Int32 = 0
    var sorts: Int32 = 0
    var steps: Int32 = 0

    static func measure(_ db: Database, _ body: () throws -> Void) throws -> QueryCost {
        var cost = QueryCost()
        let connection = try #require(db.sqliteConnection)
        // SAFETY: The queue is synchronous. SQLite borrows this local only for
        // the duration of body, with tracing detached even when a query throws.
        try withUnsafeMutablePointer(to: &cost) { stats in
            let status = sqlite3_trace_v2(
                connection, UInt32(SQLITE_TRACE_PROFILE),
                { _, pointer, stmt, _ in
                    guard let pointer, let stmt else { return 0 }
                    let value = pointer.assumingMemoryBound(to: QueryCost.self)
                    let statement = OpaquePointer(stmt)
                    value.pointee.fullScans += sqlite3_stmt_status(
                        statement, SQLITE_STMTSTATUS_FULLSCAN_STEP, 1)
                    value.pointee.sorts += sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_SORT, 1)
                    value.pointee.steps += sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 1)
                    return 0
                }, stats)
            defer { sqlite3_trace_v2(connection, 0, nil, nil) }
            try #require(status == SQLITE_OK)
            try body()
        }
        return cost
    }
}

/// File-backed writer with the production cache and synchronous settings. Disable
/// automatic checkpoints so file bytes describe exactly the measured transactions.
private struct DiskWorkload {
    let queue: DatabaseQueue
    let wal: URL
    let bytes: Int

    init(v7: Bool) throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        try paths.prepare()
        let queue = try DatabaseQueue(path: paths.database.path)
        try queue.writeWithoutTransaction { db in
            let mode = try String.fetchOne(db, sql: "PRAGMA journal_mode=WAL")
            try #require(mode == "wal")
            try db.execute(
                sql: "PRAGMA temp_store=MEMORY; PRAGMA cache_size=-16000; PRAGMA synchronous=NORMAL")
            try db.execute(sql: "PRAGMA wal_autocheckpoint=0")
        }
        try DatabaseStore.migrator.migrate(queue, upTo: "v7")
        try queue.write { db in
            try PerfArchive.frames(db)
            try PerfArchive.audio(db)
        }
        if !v7 { try DatabaseStore.migrator.migrate(queue) }
        self.queue = queue
        wal = URL(filePath: paths.database.path + "-wal")
        bytes = try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            let size = try #require(try Int.fetchOne(db, sql: "PRAGMA page_size"))
            let pages = try #require(try Int.fetchOne(db, sql: "PRAGMA page_count"))
            return pages * size
        }
    }

    func commit() throws -> Int64 {
        try queue.write { db in
            // One accepted still with the normal gap closure, followed by completion.
            try db.execute(
                sql: """
                    INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,pixel_width,pixel_height,scale_factor)
                    SELECT captured_at_ms+2000,monotonic_ns+2000000000,segment_id,display_id,pixel_width,pixel_height,scale_factor
                    FROM frames ORDER BY id DESC LIMIT 1
                    """)
            let id = db.lastInsertedRowID
            try db.execute(
                sql: """
                    UPDATE capture_gaps SET ended_at_ms=max(started_at_ms,?)
                    WHERE pipeline='visual' AND reason='frame_write_failed' AND ended_at_ms IS NULL
                    """, arguments: [id])
            try db.execute(sql: "UPDATE frames SET ocr_status='done' WHERE id=?", arguments: [id])
            return id
        }
    }

    func walSize() throws -> Int {
        try #require(try wal.resourceValues(forKeys: [.fileSizeKey]).fileSize)
    }

    func profile(version: Int) throws {
        try queue.read { db in
            let jobs = try QueryCost.measure(db) {
                _ = try ArchiveIndexer.imageRows(
                    db, hebrewReady: true, oldest: .max, limit: 180, chronologicalGOPs: true)
            }
            let health = try QueryCost.measure(db) {
                _ = try version == 7 ? DatabaseStore.scanBacklog(db) : DatabaseStore.readBacklog(db)
            }
            for (name, cost) in [("ocr-180", jobs), ("backlog", health)] {
                try #require(cost.steps > 0)
                print(
                    "SQLITE v=\(version) op=\(name) scans=\(cost.fullScans) sorts=\(cost.sorts) vm=\(cost.steps)"
                )
            }
        }
    }
}

extension PerformanceTests {
    @Test func archiveWriteCost() throws {
        let old = try DiskWorkload(v7: true)
        let new = try DiskWorkload(v7: false)
        try old.profile(version: 7)
        try new.profile(version: 8)
        try Bench.compare("disk-insert-finish", before: old.commit, after: new.commit)
        let expected = try old.queue.read(DatabaseStore.scanBacklog)
        try #require(try new.queue.read(DatabaseStore.readBacklog) == expected)
        try #require(try new.queue.read(DatabaseStore.scanBacklog) == expected)
        let oldWAL = try old.walSize()
        let newWAL = try new.walSize()
        print(
            "STORAGE db_before=\(old.bytes) db_after=\(new.bytes) commits=24 wal_before=\(oldWAL) wal_after=\(newWAL)"
        )
    }
}
