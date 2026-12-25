import GRDB
import Testing

@testable import RecalldCore

private func prune(_ db: Database) throws -> Int {
    try db.execute(
        sql: """
            DELETE FROM text_contents WHERE id IN (SELECT id FROM text_contents WHERE id NOT IN
            (SELECT text_content_id FROM text_observations) LIMIT 2000)
            """)
    return db.changesCount
}

extension PerformanceTests {
    @Test func retentionContent() throws {
        func seed(_ db: Database) throws {
            try PerfArchive.text(db)
            try db.execute(sql: "DELETE FROM text_observations WHERE frame_id<=2000")
        }
        let old = try PerfArchive.database(v7: true, seed: seed)
        let new = try PerfArchive.database(seed: seed)
        func removeOrphans(_ queue: DatabaseQueue) throws -> Int {
            try queue.writeWithoutTransaction { db in
                var count = 0
                try db.inTransaction {
                    count = try prune(db)
                    return .rollback
                }
                return count
            }
        }
        try Bench.compare("retention-2000", before: { try removeOrphans(old) }, after: { try removeOrphans(new) })
    }
}

struct RetentionContentParityTests {
    @Test func preservedSharedReferencesAndSearchIndexes() throws {
        let queue = try PerfArchive.database { db in
            try PerfArchive.text(db, count: 10)
            try db.execute(
                sql: """
                    UPDATE text_observations SET text_content_id=1,body=(SELECT body FROM text_contents WHERE id=1)
                    WHERE frame_id=2;
                    DELETE FROM text_observations WHERE frame_id IN (1,3);
                    """)
        }
        try queue.write { db in
            #expect(try prune(db) == 2)
            #expect(try Int.fetchAll(db, sql: "SELECT id FROM text_contents ORDER BY id") == [1, 4, 5, 6, 7, 8, 9, 10])
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM text_observations") == 8)
            #expect(try Row.fetchOne(db, sql: "PRAGMA foreign_key_check") == nil)
            for table in ["text_words_fts", "text_literal_fts"] {
                try db.execute(sql: "INSERT INTO \(table)(\(table),rank) VALUES('integrity-check',1)")
            }
        }
    }
}
