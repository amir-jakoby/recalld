import Foundation
import GRDB
import RecalldCore
import RecalldReplay
import RecalldTestKit
import Testing

extension CoreTests {
    @Test func verifiesReadOnlySnapshotAndEveryIndex() throws {
        try ReplayDriver(store: store).ingest(Fixtures.sample("שלום"))
        try store.pool.write { db in
            try db.execute(sql: #"CREATE VIRTUAL TABLE "extra""index" USING fts5(body)"#)
        }
        let reader = try DatabaseStore(paths)
        let report = try reader.verifyIntegrity()
        #expect(report.isOK && report.thumbnailsOK == true)
        #expect(
            report.fts5Tables == [
                "extra\"index", "text_literal_fts", "text_words_fts", "transcript_literal_fts", "transcript_words_fts",
            ])
        #expect(try store.verifyIntegrity() == report)
        #expect(throws: DatabaseError.self) { try reader.pool.write { try $0.execute(sql: "DELETE FROM apps") } }

        // A valid but empty index whose external content still exists passes SQLite's b-tree checks.
        try store.pool.write { db in
            try db.execute(sql: "INSERT INTO text_words_fts(text_words_fts) VALUES('delete-all')")
        }
        let drift = try reader.verifyIntegrity()
        #expect(!drift.isOK && drift.failedFTS5Tables == ["text_words_fts"])
    }

    @Test func detectsBrokenReferencesAndCache() throws {
        try store.pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA foreign_keys=OFF")
            defer { try? db.execute(sql: "PRAGMA foreign_keys=ON") }
            try db.execute(sql: "INSERT INTO segments(app_id, started_at_ms, ended_at_ms) VALUES(99,1,2)")
        }
        let report = try store.verifyIntegrity()
        #expect(report.databaseOK && !report.foreignKeysOK && !report.isOK)

        let cache = try #require(store.thumbs)
        try cache.queue.close()
        try FileManager.default.removeItem(at: paths.thumbnails)
        #expect(try store.verifyIntegrity().thumbnailsOK == nil)
        #expect(!FileManager.default.fileExists(atPath: paths.thumbnails.path))
        try Data(repeating: 255, count: 512).write(to: paths.thumbnails)
        #expect(try store.verifyIntegrity().thumbnailsOK == false)
    }
}
