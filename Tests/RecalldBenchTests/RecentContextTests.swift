import GRDB
import Testing

@testable import RecalldCore

private func recent(_ db: Database, _ request: Request, baseline: Bool) throws -> [Row] {
    let cutoff = max(request.scope.since ?? .min, request.frozen.now - (request.args["minutes"]?.int ?? 10) * 60_000)
    if !baseline { return try SearchService.recentScreenRows(db, request, cutoff: cutoff) }
    var f = Filter()
    f.allow("a.bundle_id", request.scope.apps)
    f.clauses.append("o.captured_at_ms >= \(f.bind(cutoff))")
    f.clauses.append("o.frame_id <= \(f.bind(request.frozen.max_capture_id))")
    f.clauses.append("o.published_seq <= \(f.bind(request.frozen.max_published_seq))")
    return try Row.fetchAll(
        db,
        sql: """
            SELECT o.frame_id, o.captured_at_ms, o.source_code, o.body,
                   a.name AS app_name, a.bundle_id, s.window_title, s.url,
                   r.capture_kind, bc.kind AS bg_kind
            FROM text_observations o
            JOIN frames r ON r.id = o.frame_id
            JOIN segments s ON s.id = r.segment_id
            JOIN apps a ON a.id = o.app_id
            LEFT JOIN background_captures bc ON bc.frame_id = r.id
            WHERE \(f.sql)
            ORDER BY o.captured_at_ms DESC, o.source_code ASC, o.id DESC
            LIMIT 120
            """, arguments: f.arguments)
}

extension PerformanceTests {
    @Test func recentContext() throws {
        let archive = try PerfArchive.database { try PerfArchive.text($0) }
        for statistics in [false, true] {
            if statistics { try archive.write { try $0.execute(sql: "ANALYZE") } }
            try archive.read { db in
                for minutes: Int64 in [10, 60, 1440] {
                    let request = try PerfArchive.request(db, .recentContext, args: ["minutes": .int(minutes)])
                    try Bench.compare(
                        "recent-\(minutes)-stats-\(statistics)",
                        before: { try recent(db, request, baseline: true) },
                        after: { try recent(db, request, baseline: false) })
                }
            }
        }
    }
}

struct RecentContextParityTests {
    @Test func tiedBackgroundAndDelayedSources() throws {
        let archive = try PerfArchive.database { db in
            try PerfArchive.text(db, count: 450)
            try db.execute(
                sql: """
                    UPDATE frames SET capture_kind='call_window' WHERE id=390;
                    INSERT INTO background_captures(frame_id,kind) VALUES(390,'watched_window');
                    """)
            try ArchiveIngest.publish(db, frameID: 390, observation: Observation(.axLite, "מילים"))
            try ArchiveIngest.publish(db, frameID: 390, observation: Observation(.paddleOCRHe, "בדיקה"))
            try db.execute(sql: "ANALYZE")
        }
        try archive.read { db in
            for scope in [Scope(), Scope(apps: ["app.5"]), Scope(since: PerfArchive.epoch + 805_000)] {
                for ceiling: Int64 in [400, 450] {
                    for seq: Int64 in [451, 452] {
                        let request = try PerfArchive.request(
                            db, .recentContext, scope: scope, ceiling: ceiling,
                            published: seq, now: PerfArchive.epoch + 900_000)
                        let expected = try recent(db, request, baseline: true)
                        let actual = try recent(db, request, baseline: false)
                        #expect(actual == expected)
                    }
                }
            }
        }
    }
}
