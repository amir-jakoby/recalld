import GRDB
import Testing

@testable import RecalldCore
@testable import RecalldUI

private func oldBounds(_ db: Database) throws -> ClosedRange<Int64>? {
    let limits = try Row.fetchOne(
        db,
        sql: """
            SELECT min(lo) AS lo,max(hi) AS hi FROM (
              SELECT min(captured_at_ms) AS lo,max(captured_at_ms) AS hi FROM frames
              UNION ALL SELECT min(started_at_ms),max(coalesce(ended_at_ms,started_at_ms)) FROM meetings)
            """)
    guard let lo = limits?["lo"] as Int64?, let hi = limits?["hi"] as Int64?, lo <= hi else { return nil }
    return lo...hi
}

extension PerformanceTests {
    @Test func archiveBounds() throws {
        let archive = try PerfArchive.database { try PerfArchive.frames($0, pending: 0) }
        try archive.read { db in
            try Bench.compare(
                "archive-bounds", before: { try oldBounds(db) }, after: { try HUDArchive.archiveBounds(db) })
        }
    }
}

struct ArchiveBoundsParityTests {
    @Test func emptyMeetingOnlyMixedAndReversedClock() throws {
        let archive = try PerfArchive.database { _ in }
        try archive.write { db in
            func check() throws {
                let actual = try HUDArchive.archiveBounds(db)
                #expect(try oldBounds(db) == actual)
            }
            try check()
            try db.execute(
                sql: """
                    INSERT INTO meetings(started_at_ms,ended_at_ms) VALUES(15,NULL),(51,80),(90,NULL);
                    """)
            try check()
            try PerfArchive.frames(db, count: 7, pending: 0)
            try check()
            try db.execute(sql: "UPDATE frames SET captured_at_ms=-4 WHERE id=7")
            try check()
            try db.execute(sql: "DELETE FROM meetings")
            try check()
        }
    }
}
