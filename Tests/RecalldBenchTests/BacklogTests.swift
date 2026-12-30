import GRDB
import Testing

@testable import RecalldCore

extension PerfArchive {
    static func audio(_ db: Database, count: Int = 36_000) throws {
        try db.execute(
            sql: """
                INSERT INTO meetings(id,started_at_ms,ended_at_ms,title) VALUES(1,\(epoch),\(epoch+7200000),'Review');
                WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<\(count))
                INSERT INTO audio_segments(id,meeting_id,channel,file_rel_path,status,sample_rate_hz,
                    started_at_ms,ended_at_ms,monotonic_start_ns,asr_status)
                SELECT i,CASE WHEN i%3!=0 THEN 1 END,'system',i||'.m4a',
                    CASE WHEN i%4=0 THEN 'recovered' ELSE 'finalized' END,
                    48000,\(epoch)+i*25000,\(epoch)+(i+1)*25000,i*25000000000,
                    CASE i%3 WHEN 0 THEN 'pending' WHEN 1 THEN 'skipped' ELSE 'done' END FROM n;
                """)
    }
}

extension PerformanceTests {
    @Test func backlog() throws {
        func seed(_ db: Database) throws {
            try PerfArchive.frames(db)
            try PerfArchive.audio(db)
        }
        let old = try PerfArchive.database(v7: true, seed: seed)
        let new = try PerfArchive.database(seed: seed)
        try Bench.compare(
            "backlog", before: { try old.read(DatabaseStore.scanBacklog) },
            after: { try new.read(DatabaseStore.readBacklog) })
        try Bench.compare(
            "heartbeat-pending",
            before: {
                try old.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM frames WHERE ocr_status='pending'") }
            },
            after: {
                try new.read { try Int.fetchOne($0, sql: "SELECT pictures FROM backlog_counts WHERE state='pending'") }
            })
        func update(_ queue: DatabaseQueue) throws -> Int {
            try queue.write { db in
                try db.execute(
                    sql: """
                        UPDATE frames SET ocr_status=CASE WHEN ocr_status='pending' THEN 'done' ELSE 'pending' END
                        WHERE id>134820;
                        UPDATE audio_segments SET asr_status=CASE WHEN asr_status='pending' THEN 'done' ELSE 'pending' END
                        WHERE id IN (35997,36000);
                        """)
                return db.changesCount
            }
        }
        try Bench.compare("backlog-write-180+2", before: { try update(old) }, after: { try update(new) })
    }
}

struct BacklogParityTests {
    @Test func countersFollowEligibilityAndRollback() throws {
        let queue = try PerfArchive.database {
            try PerfArchive.frames($0, count: 12, pending: 6)
            try PerfArchive.audio($0, count: 12)
        }
        try queue.write { db in
            func check() throws {
                let scanned = try DatabaseStore.scanBacklog(db)
                let counted = try DatabaseStore.readBacklog(db)
                #expect(scanned == counted)
                #expect(try DatabaseStore.backlogIsConsistent(db))
            }
            try check()
            for status in ["open", "recovered", "finalized", "evicting", "pruned"] {
                for state in ["pending", "failed", "done", "skipped"] {
                    try db.execute(
                        sql: "UPDATE audio_segments SET status=?,asr_status=? WHERE id<=4",
                        arguments: [status, state])
                    try db.execute(sql: "UPDATE frames SET ocr_status=? WHERE id<=4", arguments: [state])
                    try check()
                }
            }
            let initial = try DatabaseStore.readBacklog(db)
            try db.inSavepoint {
                try db.execute(
                    sql: """
                        DELETE FROM frames;
                        DELETE FROM audio_segments;
                        INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,pixel_width,pixel_height,
                            scale_factor) VALUES(1,2,1,1,10,10,1);
                        INSERT INTO audio_segments(channel,file_rel_path,status,sample_rate_hz,started_at_ms,
                            monotonic_start_ns) VALUES('mic','one','open',48000,0,0),('system','two','recovered',48000,0,0);
                        """)
                try check()
                return .rollback
            }
            try check()
            #expect(try DatabaseStore.readBacklog(db) == initial)
            try db.execute(sql: "UPDATE backlog_counts SET audio=audio+1 WHERE state='failed'")
            #expect(try !DatabaseStore.backlogIsConsistent(db))
        }
    }

    @Test func populatedV7UpgradesOnlyOnWriterOpen() async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        try paths.prepare()
        do {
            let queue = try DatabaseQueue(path: paths.database.path)
            try DatabaseStore.migrator.migrate(queue, upTo: "v7")
            try await queue.write { db in
                try PerfArchive.frames(db, count: 91, pending: 10)
                try PerfArchive.audio(db, count: 12)
                try db.execute(
                    sql: """
                        UPDATE frames SET ocr_status='failed' WHERE id=1;
                        UPDATE frames SET ocr_status='skipped' WHERE id=2;
                        UPDATE audio_segments SET status='open' WHERE id=1;
                        UPDATE audio_segments SET asr_status='failed' WHERE id=2;
                        """)
            }
        }
        let reader = try DatabaseStore(paths)
        let before = try await reader.backlog()
        #expect(
            before
                == DatabaseStore.Backlog(
                    pictures: 10, audio: 4, picturesDone: 79, picturesSkipped: 1,
                    picturesTotal: 91, audioDone: 6, audioTotal: 11))
        #expect(try await reader.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM grdb_migrations") } == 7)
        for _ in 0..<2 {
            let writer = try DatabaseStore(paths, readOnly: false)
            #expect(try await writer.backlog() == before)
            #expect(try await reader.backlog() == before)
            let applied = try await reader.pool.read {
                try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
            }
            #expect(applied == DatabaseStore.migrator.migrations)
            #expect(try reader.verifyIntegrity().isOK)
        }
    }
}

extension PerformanceTests {
    @Test(.enabled(if: Bench.stress)) func healthRefreshes() throws {
        for scale in [1, 5, 10] {
            let archive = try PerfArchive.database {
                try PerfArchive.frames($0, count: scale * 135_000, pending: scale * 90_000)
                try PerfArchive.audio($0, count: scale * 36_000)
            }
            // 720 refreshes represent one hour at a five-second polling interval.
            // Mutations share a snapshot across variants and stay outside timing.
            try archive.writeWithoutTransaction { db in
                func advance(_ index: Int) throws {
                    try db.inTransaction {
                        try db.execute(
                            sql: """
                                INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,pixel_width,
                                    pixel_height,scale_factor) VALUES(\(index),\(index),1,1,10,10,1);
                                UPDATE frames SET ocr_status='done' WHERE id=\(scale * 135_000 - index);
                                UPDATE audio_segments SET asr_status='done' WHERE id=\(3 * index);
                                UPDATE audio_segments SET status='recovered',asr_status='pending' WHERE id=\(3 * index + 1);
                                UPDATE audio_segments SET status='pruned' WHERE id=\(3 * index + 2);
                                DELETE FROM frames WHERE id=\(index);
                                """)
                        return index.isMultiple(of: 7) ? .rollback : .commit
                    }
                }
                try Bench.compare(
                    "health-\(scale)x", samples: 720, prepare: advance,
                    before: { try DatabaseStore.scanBacklog(db) }, after: { try DatabaseStore.readBacklog(db) })
                try #require(try DatabaseStore.backlogIsConsistent(db))
            }
        }
    }
}
