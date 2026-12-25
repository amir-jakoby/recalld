import Foundation
import GRDB
import RecalldCore
import RecalldReplay
import RecalldTestKit
import Testing

struct ReplayTests {
    let db: DatabaseStore
    let driver: ReplayDriver
    let service: SearchService
    init() throws {
        let home = try RecalldPaths.resolve().home.appending(path: UUID().uuidString)
        db = try DatabaseStore(.init(home: home), readOnly: false)
        driver = ReplayDriver(store: db)
        service = SearchService(store: db)
    }

    @Test func replayRollback() throws {
        let events = try Fixtures.load("terminal-compiler-error")
        #expect(throws: ArchiveError.invalid) {
            try driver.ingest(events + [.observation(frame: 99, value: Observation(.axLite, "synthetic"))])
        }
        #expect(!FileManager.default.fileExists(atPath: db.paths.media.appending(path: "terminal.heic").path))
        #expect(try driver.ingest(events) == [1])
        #expect(try driver.ingest(events) == [2])
    }

    @Test func identitiesAndGeometry() throws {
        try driver.ingest(Fixtures.load("dual-display-retina"))
        try driver.publish(frameID: 1, Observation(.axLite, "mixed DPI"))
        try driver.publish(frameID: 1, Observation(.paddleOCRHe, "שלום"))
        try db.pool.read { db throws -> Void in
            #expect(
                try Int.fetchAll(db, sql: "SELECT id FROM text_observations ORDER BY published_seq") == [4, 8, 5, 6])
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM text_contents") == 3)
            #expect(try Int.fetchAll(db, sql: "SELECT scale_factor FROM frames ORDER BY id") == [1, 2])
            let blob = try #require(
                try Data.fetchOne(db, sql: "SELECT layout_blob FROM text_contents WHERE source_code=0"))
            let lines = try RCL1Codec.decode(blob)
            #expect(lines.count == 1)
            #expect(lines.first?.length == 9)
        }
        let grouped = try service.call(.search, ["query": .string("mixed")])
        #expect(grouped["items"]?.array?.count == 1)
        let all = try service.call(.search, ["query": .string("mixed"), "group_by": .string("none")])
        #expect(all["items"]?.array?.count == 3)
    }

    @Test func exclusions() throws {
        try db.pool.write { db in
            try db.execute(
                sql:
                    "INSERT INTO capture_exclusions(rule_type,pattern) VALUES('bundle_id','test.Ignore'),('window_title_regex','^Slack')"
            )
        }
        for bundle in [RecalldPaths.development, RecalldPaths.production, "test.Ignore"] {
            var events = Fixtures.sample("ignored")
            if case .frame(var f, _) = events[0] {
                f.bundle = bundle
                events[0] = .frame(frame: f)
            }
            #expect(try driver.ingest(events).isEmpty)
        }
        #expect(try driver.ingest(Fixtures.load("hebrish-slack-ocr")).isEmpty)
        let body = "synthetic: password=Example 🚀"
        try driver.ingest(Fixtures.sample(body, app: "PasswordManager"))
        let frame = try service.call(.frame, ["frame_id": .int(1)])
        #expect(frame["items"]?.array?.first?.object?["text"] == .string(body))
    }

    @Test func timelineAndDiff() throws {
        try driver.ingest(Fixtures.load("small-text-change"))
        let args: Object = [
            "start_iso": .string(Timestamp.iso(1_700_000_000_000)),
            "end_iso": .string(Timestamp.iso(1_700_000_002_001)),
        ]
        let visits = try service.call(.timeline, args)
        #expect(visits["items"]?.array?.first?.object?["frame_count"] == .int(2))
        let activity = try service.call(.activity, args)
        #expect(activity["items"]?.array?.first?.object?["duration_ms"] == .int(2000))
        let clipped = try service.call(
            .activity,
            [
                "start_iso": .string(Timestamp.iso(1_700_000_000_100)),
                "end_iso": .string(Timestamp.iso(1_700_000_001_800)),
            ])
        #expect(clipped["items"]?.array?.first?.object?["duration_ms"] == .int(1700))
        let frame = try service.call(.frame, ["frame_id": .int(1), "window_seconds": .int(2)])
        #expect(frame["items"]?.array?.last?.object?["text"] == .string("value = 42"))
        #expect(frame["items"]?.array?.last?.object?["is_diff"] == .bool(true))
        let scoped = SearchService(store: db, scope: Scope(since: 1_700_000_002_000))
        let filtered = try scoped.call(.timeline, args)
        #expect(filtered["items"]?.array?.first?.object?["frame_count"] == .int(1))
    }

    @Test func differentWindows() throws {
        try driver.ingest(Fixtures.load("same-text-different-window"))
        let response = try service.call(.search, ["query": .string("shared")])
        #expect(response["items"]?.array?.count == 2)
    }

    @Test func bilingualCall() throws {
        try driver.ingest(Fixtures.load("bilingual-meeting"))
        let transcript = try service.call(.transcript, ["meeting_id": .int(1)])
        let items = try #require(transcript["items"]?.array)
        #expect(items.compactMap { $0.object?["language"]?.string } == ["en", "he", "he-en"])
        #expect(
            items.compactMap { $0.object?["engine"]?.string } == [
                "whisperkit_en_turbo", "whisperkit_ivrit_turbo", "whisperkit_ivrit_turbo",
            ])
        for mode in ["words", "substring"] {
            let hits = try service.call(
                .search, ["query": .string("deploy"), "mode": .string(mode), "sources": .array([.string("audio")])])
            #expect(hits["items"]?.array?.count == 1)
            #expect(hits["items"]?.array?.first?.object?["language"] == .string("he-en"))
        }
        let result = try service.call(.search, ["query": .string("שלום")])
        #expect(result["items"]?.array?.first?.object?["text"] == .string("שלום לכולם"))
    }
}
