import GRDB
import Testing

@testable import RecalldCore
@testable import RecalldUI

private func previousSummary(_ db: Database, _ range: ClosedRange<Int64>) throws -> TimeRangeSummary {
    let frameRow = try Row.fetchOne(
        db,
        sql: """
            SELECT count(*) AS c, min(captured_at_ms) AS lo, max(captured_at_ms) AS hi
            FROM frames WHERE capture_kind='display' AND captured_at_ms BETWEEN ? AND ?
            """, arguments: [range.lowerBound, range.upperBound])
    let segCount =
        try Int.fetchOne(
            db,
            sql: """
                SELECT count(*) FROM segments s
                WHERE s.started_at_ms <= ? AND s.ended_at_ms >= ?
                  AND EXISTS (
                    SELECT 1 FROM frames f WHERE f.segment_id=s.id AND f.capture_kind='display'
                      AND f.captured_at_ms BETWEEN ? AND ?
                  )
                """,
            arguments: [range.upperBound, range.lowerBound, range.lowerBound, range.upperBound]) ?? 0
    let meetingCount =
        try Int.fetchOne(
            db,
            sql: """
                SELECT count(*) FROM meetings m
                WHERE m.started_at_ms <= ?
                  AND COALESCE(m.ended_at_ms,
                      (SELECT max(ended_at_ms) FROM audio_segments a WHERE a.meeting_id=m.id),
                      m.started_at_ms) >= ?
                """, arguments: [range.upperBound, range.lowerBound]) ?? 0
    return TimeRangeSummary(
        frameCount: frameRow?["c"] ?? 0, segmentCount: segCount, meetingCount: meetingCount,
        firstMS: frameRow?["lo"], lastMS: frameRow?["hi"])
}
extension PerformanceTests {
    @Test func timePicker() throws {
        func seed(_ db: Database) throws {
            try PerfArchive.frames(db, pending: 0, perSegment: 6)
        }
        let old = try PerfArchive.database(v7: true, seed: seed)
        let new = try PerfArchive.database(seed: seed)
        let first = PerfArchive.epoch
        let last = first + 135_000 * 2_000
        for (name, range) in [
            ("recent", (last - 600_000)...last), ("early", first...(first + 600_000)), ("all", first...last),
        ] {
            try Bench.compare(
                "range-\(name)", before: { try old.read { try previousSummary($0, range) } },
                after: { try new.read { try HUDArchive.rangeSummary($0, range) } })
        }
    }
}

struct TimePickerParityTests {
    @Test func inclusiveEndpointsAndOnlyDisplayVisits() throws {
        let archive = try PerfArchive.database { db in
            try PerfArchive.frames(db, count: 5_600, pending: 0, perSegment: 6)
            try PerfArchive.audio(db, count: 4)
            try db.execute(
                sql: """
                    UPDATE meetings SET ended_at_ms=NULL;
                    UPDATE frames SET capture_kind='call_window' WHERE segment_id=3 OR id%4=0;
                    UPDATE segments SET ended_at_ms=started_at_ms WHERE id=5;
                    """)
        }
        try archive.read { db in
            for left: Int64 in [-5000, 0, 12000, 24000, 50000, 1_598_000, 2_000_000] {
                for width: Int64 in [0, 1000, 4000, 16000, 600000, 8_000_000] {
                    let t = PerfArchive.epoch + left
                    let actual = try HUDArchive.rangeSummary(db, t...(t + width))
                    #expect(try previousSummary(db, t...(t + width)) == actual)
                }
            }
            let all = Int64.min...Int64.max
            let expected = try previousSummary(db, all)
            #expect(try HUDArchive.rangeSummary(db, all) == expected)
        }
    }
}
