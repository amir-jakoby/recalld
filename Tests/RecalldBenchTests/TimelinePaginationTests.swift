import GRDB
import Testing

@testable import RecalldCore

private func visits(_ db: Database, _ request: Request, baseline: Bool) throws -> [Row] {
    let limit = Int(request.args["limit"]?.int ?? 40)
    let rows: RowCursor
    if baseline {
        var f = request.filter(time: "r.captured_at_ms", app: "a.bundle_id")
        f.clauses.append("r.id<=\(f.bind(request.frozen.max_capture_id))")
        rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT s.id AS segment_id,a.name AS app_name,a.bundle_id,s.window_title,s.url,
                  min(r.captured_at_ms) AS start,max(r.captured_at_ms) AS end,
                  count(*) AS frame_count,max(r.id) AS frame_id
                FROM frames r JOIN segments s ON s.id=r.segment_id JOIN apps a ON a.id=s.app_id
                WHERE \(f.sql) GROUP BY s.id ORDER BY start,segment_id LIMIT -1 OFFSET \(request.frozen.position)
                """, arguments: f.arguments)
    } else {
        rows = try SearchService.timelineRows(db, request, limit: limit)
    }
    var result = [Row]()
    while result.count <= limit, let row = try rows.next() { result.append(row.copy()) }
    return result
}

extension PerformanceTests {
    @Test func timelinePages() throws {
        for size in (Bench.stress ? [90, 6, 450] : [90, 6]) {
            let archive = try PerfArchive.database { try PerfArchive.frames($0, pending: 0, perSegment: size) }
            try archive.read { db in
                for (name, first, last, ceiling, offset) in [
                    ("all", 0, 135000, 135000, 0), ("second", 0, 135000, 135000, 40),
                    ("late", 0, 135000, 135000, 1000),
                    ("middle", 45550, 99500, 90912, 0), ("recent", 120000, 135000, 135000, 0),
                    ("narrow", 134850, 135000, 135000, 0),
                ] {
                    let request = try PerfArchive.request(
                        db, .timeline,
                        args: [
                            "start_iso": .string(Timestamp.iso(PerfArchive.epoch + Int64(first) * 2000)),
                            "end_iso": .string(Timestamp.iso(PerfArchive.epoch + Int64(last) * 2000)),
                        ],
                        ceiling: Int64(ceiling), position: offset)
                    try Bench.compare(
                        "timeline-\(size)-\(name)", before: { try visits(db, request, baseline: true) },
                        after: { try visits(db, request, baseline: false) })
                }
            }
        }
    }
}

struct TimelinePaginationParityTests {
    @Test func aBoundaryIncludesAllTiedVisitsEvenInReverseCaptureOrder() throws {
        for count in [17, 600] {
            let archive = try PerfArchive.database { db in
                try PerfArchive.frames(db, count: count, pending: 0, perSegment: 1)
                try db.execute(
                    sql: """
                        UPDATE frames SET segment_id=\(count + 1)-id,captured_at_ms=\(PerfArchive.epoch);
                        UPDATE frames SET captured_at_ms=captured_at_ms+1 WHERE id=\(count);
                        """)
            }
            try archive.read { db in
                for position in [0, 4, 12, 16, 199, 200, 596] {
                    for ceiling in [Int64(count - 1), Int64(count)] {
                        let request = try PerfArchive.request(
                            db, .timeline,
                            args: [
                                "start_iso": .string(Timestamp.iso(PerfArchive.epoch)),
                                "end_iso": .string(Timestamp.iso(PerfArchive.epoch + 7_200_000)), "limit": .int(4),
                            ], ceiling: ceiling, position: position)
                        let expected = try visits(db, request, baseline: true)
                        #expect(try visits(db, request, baseline: false) == expected)
                    }
                }
            }
        }
    }

    @Test func everyPagePreservesClippingTiesScopeAndFrozenCounts() throws {
        let archive = try PerfArchive.database { db in
            try PerfArchive.frames(db, count: 301, pending: 0, perSegment: 6)
            try db.execute(
                sql: """
                    UPDATE frames SET captured_at_ms=\(PerfArchive.epoch+6_000) WHERE id IN (7,13);
                    UPDATE frames SET captured_at_ms=\(PerfArchive.epoch+5_400_000) WHERE id=10;
                    DELETE FROM frames WHERE id=19 OR segment_id=5;
                    UPDATE frames SET capture_kind='call_window' WHERE id%3=0;
                    """)
        }
        try archive.read { db in
            for scope in [
                Scope(), Scope(since: PerfArchive.epoch + 6000, apps: ["app.2", "app.3"]),
                Scope(apps: []), Scope(apps: ["app.1", "app.2"]), Scope(apps: ["missing"]),
            ] {
                for upper in [20_000, 7_200_000] {
                    for ceiling: Int64 in [10, 206, 301] {
                        var offset = 0
                        while true {
                            var args: Object = [
                                "start_iso": .string(Timestamp.iso(PerfArchive.epoch + 3_000)),
                                "end_iso": .string(Timestamp.iso(PerfArchive.epoch + Int64(upper))),
                                "limit": .int(4),
                            ]
                            if scope.apps?.first == "app.1" { args["bundle_id"] = .string("app.2") }
                            let request = try PerfArchive.request(
                                db, .timeline, args: args, scope: scope, ceiling: ceiling, position: offset)
                            let expected = try visits(db, request, baseline: true)
                            let actual = try visits(db, request, baseline: false)
                            #expect(actual == expected)
                            if expected.count <= 4 { break }
                            offset += 4
                        }
                    }
                }
            }
        }
    }
}

extension PerformanceTests {
    @Test func scopedTimeline() throws {
        let archive = try PerfArchive.database { try PerfArchive.frames($0, pending: 0, perSegment: 6) }
        try archive.read { db in
            let scenarios: [(String, [String], String?, Int)] = [
                ("empty", [], nil, 0), ("none", ["missing"], nil, 0), ("one", ["app.1"], nil, 0),
                ("both", ["app.1", "app.2"], "app.2", 0), ("one-deep", ["app.1"], nil, 1000),
            ]
            for (name, bundles, filter, offset) in scenarios {
                var args: Object = [
                    "start_iso": .string(Timestamp.iso(PerfArchive.epoch)),
                    "end_iso": .string(Timestamp.iso(PerfArchive.epoch + 604_800_000)),
                ]
                if let filter { args["bundle_id"] = .string(filter) }
                let request = try PerfArchive.request(
                    db, .timeline, args: args, scope: Scope(apps: bundles), position: offset)
                try Bench.compare(
                    "timeline-scope-\(name)", before: { try visits(db, request, baseline: true) },
                    after: { try visits(db, request, baseline: false) })
            }
        }
    }
}
