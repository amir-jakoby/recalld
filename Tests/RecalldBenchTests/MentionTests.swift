import Foundation
import GRDB
import Testing

@testable import RecalldCore

private func mentions(_ db: Database, _ request: Request, baseline: Bool) throws -> [Row] {
    let person = request.args["person"]?.string
    let cursor: RowCursor?
    if baseline {
        var f = request.filter(time: "o.captured_at_ms", app: "a.bundle_id")
        f.clauses.append("o.frame_id <= \(f.bind(request.frozen.max_capture_id))")
        f.clauses.append("o.published_seq <= \(f.bind(request.frozen.max_published_seq))")
        let needles = person.map { [$0] } ?? SearchService.errorPatterns.map(\.needle)
        let like = needles.map { "o.body LIKE \(f.bind("%" + $0 + "%"))" }.joined(separator: " OR ")
        f.clauses.append("(\(like))")
        let order = person == nil ? "o.captured_at_ms DESC, o.id DESC" : "o.captured_at_ms DESC LIMIT 60"
        cursor = try Row.fetchCursor(
            db,
            sql: """
                SELECT o.id AS observation_id, o.frame_id, o.captured_at_ms, o.source_code, o.body,
                       a.name AS app_name, a.bundle_id, s.window_title, s.url
                FROM text_observations o
                JOIN frames r ON r.id = o.frame_id
                JOIN segments s ON s.id = r.segment_id
                JOIN apps a ON a.id = o.app_id
                WHERE \(f.sql) ORDER BY \(order)
                """, arguments: f.arguments)
    } else {
        cursor = try SearchService.mentionRows(db, request, person: person)
    }
    var rows: [Row] = []
    while let row = try cursor?.next() { rows.append(row.copy()) }
    return rows
}

extension PerformanceTests {
    @Test func memoryPack() throws {
        for size in (Bench.stress ? [30_000, 300_000] : [30_000]) {
            let archive = try PerfArchive.database { try PerfArchive.text($0, count: size) }
            let suffix = size == 30_000 ? "" : "-t300"
            try archive.read { db in
                for (name, person) in [("errors", nil), ("rare", "Maya"), ("absent", "יונתן"), ("common", "team")] {
                    let request = try PerfArchive.request(
                        db, person == nil ? .errorsSeen : .personTimeline,
                        args: person.map { ["person": .string($0)] } ?? [:])
                    try Bench.compare(
                        "memory-\(name)\(suffix)",
                        before: { try mentions(db, request, baseline: true) },
                        after: { try mentions(db, request, baseline: false) })
                }
            }
            try archive.write { db in
                try db.execute(sql: "DELETE FROM text_observations WHERE frame_id%997=0")
                let request = try PerfArchive.request(db, .errorsSeen)
                try #require(try mentions(db, request, baseline: true).isEmpty)
                try Bench.compare(
                    "memory-no-errors\(suffix)",
                    before: { try mentions(db, request, baseline: true) },
                    after: { try mentions(db, request, baseline: false) })
            }
        }
    }
}

struct MentionParityTests {
    @Test func emptyScreenCandidatesKeepSpokenNamesAndParticipantEvents() throws {
        let store = try DatabaseStore(RecalldPaths(home: RecalldPaths.testScratch()), readOnly: false)
        let name: Object = ["person": .string("יונתן"), "limit": .int(1)]
        let scope = Scope(apps: ["app.1"])
        try store.pool.write { db in
            try PerfArchive.text(db, count: 12)
            try db.execute(
                sql: """
                    INSERT INTO meetings(id,started_at_ms,ended_at_ms,title,source_bundle_id)
                    VALUES(1,123,180,'Meeting','app.1');
                    INSERT INTO meeting_participants(meeting_id,display_name) VALUES(1,'יונתן');
                    INSERT INTO transcript_chunks(meeting_id,started_at_ms,ended_at_ms,published_seq,channel,
                        speaker_label,language,engine,text) VALUES(1,124,125,1,'system','יונתן','he','fixture','תקציר');
                    """)
            for (tool, input) in [(ToolName.personTimeline, name), (.errorsSeen, [:])] {
                let request = try PerfArchive.request(db, tool, args: input, scope: scope)
                let before = try mentions(db, request, baseline: true)
                #expect(before.isEmpty)
                #expect(try SearchService.mentionRows(db, request, person: input["person"]?.string) == nil)
                #expect(try mentions(db, request, baseline: false) == before)
            }
        }
        let service = SearchService(store: store, scope: scope)
        let first = try service.call(.personTimeline, name)
        #expect(first["items"]?.array?.first?.object?["kind"] == .string("speech"))
        let cursor = try #require(first["next_cursor"]?.string)
        var next = name
        next["cursor"] = .string(cursor)
        let second = try service.call(.personTimeline, next)
        #expect(second["items"]?.array?.first?.object?["kind"] == .string("meeting"))
        #expect(second["next_cursor"] == .null)
        #expect(try service.call(.errorsSeen)["items"] == .array([]))
    }

    @Test func personLimitUsesEligibleBodiesAndKeepsTiesAtTheBoundary() throws {
        let archive = try PerfArchive.database { db in
            try PerfArchive.text(db, count: 480)
            // All 480 rows contain both trigrams, but the newest 120 fail the LIKE predicate.
            try db.execute(
                sql: """
                    UPDATE text_observations SET body=CASE WHEN frame_id<=360 THEN 'Maya' ELSE 'May and aya' END;
                    """)
        }
        try archive.write { db in
            let args: Object = ["person": .string("Maya")]
            let visible = try PerfArchive.request(db, .personTimeline, args: args)
            let scoped = try PerfArchive.request(
                db, .personTimeline, args: args, scope: Scope(apps: ["app.1", "app.3"]))
            let original = try mentions(db, visible, baseline: true)
            let scopedOriginal = try mentions(db, scoped, baseline: true)
            #expect(try SearchService.sparseScreenIDs(db, needles: ["Maya"])?.count == 480)
            #expect(original.map { $0["frame_id"] as Int } == Array((301...360).reversed()))
            #expect(scopedOriginal.map { $0["frame_id"] as Int } == Array((211...270).reversed()))
            #expect(try mentions(db, visible, baseline: false) == original)
            #expect(try mentions(db, scoped, baseline: false) == scopedOriginal)
            // Rows 60 and 61 share a time. Then a clock jump ties an old ID with the newest.
            for sql in [
                "UPDATE text_observations SET captured_at_ms=captured_at_ms+2000 WHERE frame_id IN (210,300)",
                """
                UPDATE text_observations SET captured_at_ms=(
                    SELECT captured_at_ms FROM text_observations WHERE frame_id=360
                ) WHERE frame_id=1
                """,
            ] {
                try db.execute(sql: sql)
                for request in [visible, scoped] {
                    let rows = try mentions(db, request, baseline: true)
                    #expect(try mentions(db, request, baseline: false) == rows)
                }
            }
        }
    }

    @Test func candidateIDsFollowScopeAndSnapshotBindingsAtTheDensityCutoff() throws {
        let archive = try PerfArchive.database { db in
            try PerfArchive.text(db, count: 540)
            try db.execute(sql: "UPDATE text_observations SET body='Rina' WHERE frame_id<=512")
        }
        try archive.write { db in
            let request = try PerfArchive.request(
                db, .personTimeline,
                args: ["person": .string("Rina"), "end_iso": .string(Timestamp.iso(PerfArchive.epoch + 540_000))],
                scope: Scope(since: PerfArchive.epoch + 400_000, apps: ["app.1", "app.3"]),
                ceiling: 264, published: 330)
            let expected = try mentions(db, request, baseline: true)
            let frames: [Int] = expected.map { $0["frame_id"] }
            #expect(frames == Array((211...264).reversed()))
            #expect(try SearchService.sparseScreenIDs(db, needles: ["Rina"])?.count == 512)
            #expect(try mentions(db, request, baseline: false) == expected)
            try db.execute(sql: "UPDATE text_observations SET body='Rina' WHERE frame_id=513")
            #expect(try SearchService.sparseScreenIDs(db, needles: ["Rina"]) == nil)
            #expect(try mentions(db, request, baseline: false) == expected)
        }
    }

    @Test func sparseAndDenseMatchOnAllSignaturesAndContinuationBytes() throws {
        let store = try DatabaseStore(RecalldPaths(home: RecalldPaths.testScratch()), readOnly: false)
        let service = SearchService(store: store)
        let signatures = SearchService.errorPatterns.map(\.needle)
        #expect(signatures.count == 14)
        let names = [
            "Maya", "מאיה", "ac\"me", "ab", "מ", "M%ya", "M_ya", "%", "שלום Team", "xéz", "xe\u{301}z",
            "x\"\u{301}z", "never-seen", "OR NOT", "א👩‍💻ב",
        ]
        let body = names.dropLast(3).joined(separator: " ") + " א👩‍💻ב"
        try store.pool.write { db in
            try PerfArchive.frames(db, count: 600, pending: 0, perSegment: 6)
            for (offset, signature) in (signatures + ["SQLITEX", "No issue"]).enumerated() {
                try ArchiveIngest.publish(
                    db, frameID: Int64(offset + 1),
                    observation: Observation(
                        .visionOCR,
                        "\(signature) \(offset) \n\(body)\n" + String(repeating: "א", count: 515)))
            }
            try db.execute(
                sql: """
                    INSERT INTO meetings(id,started_at_ms,title,source_bundle_id) VALUES(1,123,'Meeting','app.1');
                    INSERT INTO meeting_participants(meeting_id,display_name) VALUES(1,'Maya');
                    INSERT INTO transcript_chunks(meeting_id,started_at_ms,ended_at_ms,published_seq,channel,speaker_label,
                        language,engine,text) VALUES(1,124,125,1,'system','Maya','he','fixture','מאיה');
                    """)
        }
        let requests = try store.pool.read { db in
            try ([nil] + names.map(Optional.some)).map { person -> Request in
                var args: Object = ["limit": .int(3), "max_chars": .int(500)]
                if let person { args["person"] = .string(person) }
                return try PerfArchive.request(db, person == nil ? .errorsSeen : .personTimeline, args: args)
            }
        }
        func pages(_ request: Request) throws -> [Data] {
            var result: [Data] = []
            var args = request.args
            for _ in 0..<100 {
                let page = try service.call(request.tool, args)
                result.append(try encoded(page))
                guard let cursor = page["next_cursor"]?.string else { return result }
                args["cursor"] = .string(cursor)
            }
            throw ArchiveError.invalid
        }
        let sparse = try requests.map(pages)
        try store.pool.read { db in
            let ids = try SearchService.sparseScreenIDs(db, needles: ["Maya"])
            #expect(ids?.count == signatures.count + 2)
        }
        #expect(sparse[0].count > 14)
        // Later publication must affect density, never eligibility on the frozen pages.
        try store.pool.write { db in
            for i in 30...560 {
                try ArchiveIngest.publish(db, frameID: Int64(i), observation: Observation(.visionOCR, "Panic: " + body))
            }
        }
        try store.pool.read { db in
            let ids = try SearchService.sparseScreenIDs(db, needles: ["Maya"])
            #expect(ids == nil)
        }
        for (i, request) in requests.enumerated() {
            let dense = try pages(request)
            #expect(dense == sparse[i])
        }
    }

    @Test func tiedTimesAndScopeKeepTheOriginalOrder() throws {
        let archive = try PerfArchive.database { db in
            try PerfArchive.text(db, count: 360)
            try db.execute(
                sql: """
                    UPDATE text_observations SET body='Maya',captured_at_ms=999 WHERE frame_id%9=0;
                    UPDATE text_observations SET body='Panic: שגיאה' WHERE frame_id%7=0;
                    """)
        }
        for analyzed in [false, true] {
            if analyzed { try archive.write { try $0.execute(sql: "ANALYZE") } }
            try archive.read { db in
                for scope in [Scope(), Scope(apps: ["app.2", "app.3"]), Scope(apps: []), Scope(since: 1000)] {
                    for (tool, args) in [
                        (ToolName.errorsSeen, Object()), (.personTimeline, ["person": .string("Maya")]),
                        (.personTimeline, ["person": .string("team")]),
                    ] {
                        let request = try PerfArchive.request(
                            db, tool, args: args, scope: scope, ceiling: 310, published: 280)
                        let reference = try mentions(db, request, baseline: true)
                        let result = try mentions(db, request, baseline: false)
                        #expect(result == reference)
                    }
                }
            }
        }
    }
}
