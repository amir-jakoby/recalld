import GRDB
import RecalldCore
import Testing

@testable import RecalldCapture

private func labelFixture(_ db: Database, count: Int) throws {
    try db.execute(
        sql: """
            INSERT INTO meetings(id,started_at_ms,ended_at_ms) VALUES(1,0,\(count * 5000));
            WITH RECURSIVE numbers(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM numbers WHERE i < \(count))
            INSERT INTO transcript_chunks(id,meeting_id,started_at_ms,ended_at_ms,published_seq,channel,
                speaker_label,language,engine,text)
            SELECT i,1,(i-1)*5000,i*5000,i,'system','Speaker '||(i%5),'he','fixture','שלום meeting '||i
                FROM numbers;
            UPDATE publication_counter SET last_seq=\(count);
            """)
}

private func republish(_ db: Database, _ labels: [Int64: String]) throws {
    for (chunkID, label) in labels {
        try db.execute(
            sql: "UPDATE transcript_chunks SET speaker_label=? WHERE id=?", arguments: [label, chunkID])
    }
}

extension PerformanceTests {
    @Test func speakerPublication() throws {
        let queue = try PerfArchive.database { try labelFixture($0, count: 1_440) }
        let existing = Dictionary(uniqueKeysWithValues: (1...1_440).map { (Int64($0), "Speaker \($0 % 5)") })
        let changed = existing.mapValues { "New " + $0 }
        try queue.writeWithoutTransaction { db in
            for (name, labels) in [("unchanged", existing), ("changed", changed)] {
                func publish(_ update: (Database, [Int64: String]) throws -> Void) throws -> [String] {
                    var result: [String] = []
                    try db.inTransaction {
                        try update(db, labels)
                        result = try String.fetchAll(db, sql: "SELECT speaker_label FROM transcript_chunks ORDER BY id")
                        return .rollback
                    }
                    return result
                }
                try Bench.compare(
                    "speaker-\(name)", before: { try publish(republish) },
                    after: { try publish(ArchiveIndexer.publishLabels) })
            }
        }
    }
}

struct SpeakerPublicationParityTests {
    @Test func pendingReattributionPreservesWordsAndLiteralIndexes() throws {
        let queue = try PerfArchive.database { try labelFixture($0, count: 3) }
        func checkIndexes(_ db: Database) throws {
            for table in ["transcript_words_fts", "transcript_literal_fts"] {
                try db.execute(sql: "INSERT INTO \(table)(\(table),rank) VALUES('integrity-check',1)")
            }
        }
        try queue.write { db in
            try ArchiveIndexer.publishLabels(db, [1: "Speaker 1", 2: "Maya", 3: "מאיה"])
            try checkIndexes(db)
            try db.execute(sql: "UPDATE transcript_chunks SET text='Updated מילים' WHERE id=1")
        }
        // Commit the correction first. FTS5 can flush its pending index pages
        // at the next statement boundary, even if that statement changes no rows.
        try queue.write { db in
            let changes = db.totalChangesCount
            try ArchiveIndexer.publishLabels(db, [1: "Speaker 1", 2: "Maya", 3: "מאיה"])
            #expect(db.totalChangesCount == changes)
            try checkIndexes(db)
            #expect(try String.fetchOne(db, sql: "SELECT diarization_status FROM meetings") == "pending")
            // The model can still replace the hint-derived labels later.
            try ArchiveIndexer.publishLabels(db, [1: "new", 2: "רון", 3: "Maya"])
            try checkIndexes(db)
            let labels = try String.fetchAll(db, sql: "SELECT speaker_label FROM transcript_chunks ORDER BY id")
            #expect(labels == ["new", "רון", "Maya"])
            #expect(try String.fetchOne(db, sql: "SELECT text FROM transcript_chunks WHERE id=1") == "Updated מילים")
        }
    }
}
