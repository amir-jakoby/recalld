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

private func recentFixture(_ db: Database, observations: Int) throws {
    try PerfArchive.text(db, count: observations)
    // One owner with a single old visit, one with a single recent visit.
    let last = (observations - 1) / 90 + 1
    try db.execute(
        sql: """
            INSERT INTO apps VALUES (21,'app.21','Old',0),(22,'app.22','Few',0);
            UPDATE segments SET app_id=21 WHERE id=1;
            UPDATE segments SET app_id=22 WHERE id=\(last);
            UPDATE text_observations SET app_id=21,app_name='Old' WHERE segment_id=1;
            UPDATE text_observations SET app_id=22,app_name='Few' WHERE segment_id=\(last);
            """)
}

extension PerformanceTests {
    private func compareRecent(
        observations: Int, scopes: [(String, [String]?)], seed: (Database, Int) throws -> Void
    ) throws {
        let archive = try PerfArchive.database { try seed($0, observations) }
        let now = PerfArchive.epoch + Int64(observations) * 2000
        for statistics in [false, true] {
            if statistics { try archive.write { try $0.execute(sql: "ANALYZE") } }
            try archive.read { db in
                for minutes: Int64 in [10, 60, 1440] {
                    for (suffix, apps) in scopes {
                        let request = try PerfArchive.request(
                            db, .recentContext, args: ["minutes": .int(minutes)], scope: Scope(apps: apps), now: now)
                        let name = "recent-\(minutes)-stats-\(statistics)\(suffix)"
                        try Bench.compare(
                            name, before: { try recent(db, request, baseline: true) },
                            after: { try recent(db, request, baseline: false) })
                        for baseline in [true, false] {
                            let cost = try QueryCost.measure(db) { _ = try recent(db, request, baseline: baseline) }
                            print(
                                "SQLITE op=\(name) baseline=\(baseline) scans=\(cost.fullScans)"
                                    + " sorts=\(cost.sorts) vm=\(cost.steps)")
                        }
                    }
                }
            }
        }
    }

    @Test func recentContext() throws {
        try compareRecent(observations: 30_000, scopes: [("", nil)], seed: PerfArchive.text)
        if Bench.stress {
            try compareRecent(
                observations: 300_000,
                scopes: [
                    ("-t300", nil), ("-t300-active", ["app.1"]), ("-t300-old", ["app.21"]),
                    ("-t300-few", ["app.21", "app.22"]), ("-t300-absent", ["missing.1", "missing.2"]),
                ], seed: recentFixture)
        }
    }
}

struct RecentContextParityTests {
    @Test func sparseScopesDoNotWalkUnrelatedHistory() throws {
        let archive = try PerfArchive.database { try recentFixture($0, observations: 2_700) }
        for analyzed in [false, true] {
            if analyzed { try archive.write { try $0.execute(sql: "ANALYZE") } }
            try archive.read { db in
                for apps in [["app.21"], ["app.21", "app.22"], ["missing.1", "missing.2"]] {
                    let request = try PerfArchive.request(
                        db, .recentContext, args: ["minutes": .int(1440)],
                        scope: Scope(since: PerfArchive.epoch + 600_000, apps: apps),
                        now: PerfArchive.epoch + 5_400_000)
                    var expected: [Row] = []
                    var actual: [Row] = []
                    let original = try QueryCost.measure(db) { expected = try recent(db, request, baseline: true) }
                    let current = try QueryCost.measure(db) { actual = try recent(db, request, baseline: false) }
                    #expect(expected.count == (apps.contains("app.22") ? 90 : 0))
                    #expect(actual == expected)
                    // Compare VM work on the same connection, independent of machine speed.
                    #expect(original.steps > 0 && current.steps <= 2 * original.steps)
                }
            }
        }
    }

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
