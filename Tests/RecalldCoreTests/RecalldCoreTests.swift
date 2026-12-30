import Foundation
import GRDB
import RecalldMedia
import RecalldReplay
import RecalldTestKit
import Testing

@testable import RecalldCore

struct CoreTests {
    let paths: RecalldPaths
    let store: DatabaseStore
    init() throws {
        paths = RecalldPaths(home: RecalldPaths.testScratch())
        store = try DatabaseStore(paths, readOnly: false)
    }

    @Test func millisecondTimestamps() throws {
        for time: Int64 in [-1, 0, 1, 1_700_000_002_000, 1_700_000_002_001, 1_700_000_002_999] {
            #expect(try Timestamp.parse(Timestamp.iso(time)) == time)
        }
        #expect(try Timestamp.parse("2023-11-15T00:13:22.001+02:00") == 1_700_000_002_001)
        for bad in ["2023-11-15T00:13:22", "2023-02-30T00:00:00Z", "2023-02-12T25:00:00Z"] {
            #expect(throws: ArchiveError.invalid) { try Timestamp.parse(bad) }
        }
    }

    @Test func archiveIsolation() throws {
        let override = try RecalldPaths.resolve(
            environment: ["RECALLD_HOME": paths.home.path], bundleID: RecalldPaths.production)
        #expect(override.home.path == paths.home.path)
        let dev = try RecalldPaths.resolve(environment: [:], bundleID: RecalldPaths.development)
        #expect(dev.home.lastPathComponent == "recalld-dev.noindex")
        let reader = try DatabaseStore(paths)
        #expect(try reader.pool.read { try Int.fetchOne($0, sql: "PRAGMA cache_size") } == -4000)
        #expect(try reader.pool.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") } == "wal")
        #expect(throws: DatabaseError.self) { try reader.pool.write { try $0.execute(sql: "DELETE FROM apps") } }
        _ = try AuditStore(paths)
        for url in [
            paths.home, paths.media, paths.database, paths.audit, paths.thumbnails,
            paths.home.appending(path: ".metadata_never_index"),
        ] {
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            #expect(mode == ([paths.home, paths.media].contains(url) ? 0o700 : 0o600))
        }
        #expect(throws: ArchiveError.damaged) { try paths.mediaFile("../recalld.db") }
    }

    @Test func migrationKeepsExistingTranscriptsAndQueuesOnlyUnpublishedAudio() throws {
        let old = RecalldPaths(home: paths.home.appending(path: "previous.noindex"))
        try old.prepare()
        do {
            let db = try DatabaseQueue(path: old.database.path)
            var migrator = DatabaseMigrator()
            migrator.registerMigration("v1") { try $0.execute(sql: Schema.v1) }
            try migrator.migrate(db)
            try db.write { connection in
                try connection.execute(
                    sql: """
                        INSERT INTO audio_segments(channel,file_rel_path,status,sample_rate_hz,
                            started_at_ms,ended_at_ms,monotonic_start_ns) VALUES
                            ('mic','one.m4a','finalized',48000,10,20,0),
                            ('system','two.m4a','recovered',48000,10,20,0);
                        INSERT INTO transcript_chunks(audio_segment_id,started_at_ms,ended_at_ms,published_seq,
                            channel,language,engine,text) VALUES(1,10,20,1,'mic','en','whisperkit_en_turbo','fixture');
                        UPDATE publication_counter SET last_seq=1;
                        """)
            }
        }
        let reader = try DatabaseStore(old)
        #expect(try reader.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM grdb_migrations") } == 1)
        let app = try DatabaseStore(old, readOnly: false)
        try app.pool.read { db throws -> Void in
            #expect(
                try String.fetchAll(db, sql: "SELECT asr_status FROM audio_segments ORDER BY id") == [
                    "done", "pending",
                ])
            #expect(
                try Int.fetchOne(
                    db, sql: "SELECT count(*) FROM transcript_words_fts('fixture')")
                    == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM pragma_foreign_key_check") == 0)
        }
    }

    @Test func schemaAndTriggers() throws {
        let replay = ReplayDriver(store: store)
        try replay.ingest(Fixtures.load("bilingual-meeting"))
        try replay.ingest(Fixtures.sample("deploy"))
        try store.pool.write { db throws -> Void in
            #expect(
                try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid") == [
                    "v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v8_semantic_retention", "v9", "v10", "v11",
                ])
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='trigger'") == 28)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM pragma_foreign_key_check") == 0)
            for (table, column, prefix) in [
                ("text_observations", "body", "text"), ("transcript_chunks", "text", "transcript"),
            ] {
                for op in ["insert", "update", "delete"] {
                    if op == "update" { try db.execute(sql: "UPDATE \(table) SET \(column)='changed'") }
                    if op == "delete" { try db.execute(sql: "DELETE FROM \(table)") }
                    for index in ["words", "literal"] {
                        let fts = "\(prefix)_\(index)_fts"
                        let token = index == "words" ? "deploy" : "dep"
                        let count = try Int.fetchOne(
                            db, sql: "SELECT count(*) FROM \(fts)(?)", arguments: [token])
                        #expect(count == (op == "insert" ? (prefix == "text" ? 1 : 2) : 0))
                        try db.execute(sql: "INSERT INTO \(fts)(\(fts),rank) VALUES('integrity-check',1)")
                    }
                }
            }
        }
    }

    @Test func rcl1Bytes() throws {
        let line = LineBox(start: 0x0102, length: 3, minX: -1, minY: 0.5, maxX: 1.2, maxY: 1)
        let data = try RCL1Codec.encode([line])
        #expect(Array(data) == [82, 67, 76, 49, 1, 0, 0, 0, 2, 1, 0, 0, 3, 0, 0, 0, 0, 0, 0, 128, 255, 255, 255, 255])
        #expect(try RCL1Codec.decode(data) == [line])
        #expect(throws: ArchiveError.damaged) { try RCL1Codec.decode(data.dropLast()) }
        #expect(throws: ArchiveError.damaged) {
            try RCL1Codec.decode(Data("RCL1".utf8) + Data(repeating: 255, count: 4))
        }
    }

    @Test(arguments: ["abc", "שלום", "e\u{301}", "👩‍💻"])
    func highlights(_ text: String) throws {
        let first = LineBox(start: 0, length: UInt32(text.utf8.count), minX: 0, minY: 0, maxX: 0.5, maxY: 0.2)
        let n = text.utf8.count + 1
        let second = LineBox(start: UInt32(n), length: 4, minX: 0.2, minY: 0.3, maxX: 1, maxY: 0.4)
        let lines = try RCL1Codec.decode(RCL1Codec.encode([first, second]))
        #expect(RCL1Codec.highlights(lines, matching: n..<(n + 4)) == [second])
        #expect(RCL1Codec.highlights(lines, matching: 0..<text.utf8.count) == [first])
        #expect(RCL1Codec.highlights(lines, matching: (n - 1)..<n).isEmpty)
        #expect(first.rect(width: 1280, height: 720)[2] == first.rect(width: 640, height: 360)[2] * 2)
    }

    @Test func auditOptIn() throws {
        let audit = try AuditStore(paths, logQueries: true, retentionDays: 1)
        try audit.queue.write { db in
            try db.execute(sql: "INSERT INTO mcp_audit VALUES(NULL,1,'old','old','{}','expired','[]',0,0,'ok')")
        }
        try audit.record(
            client: "sample", tool: "search_memory", scope: "{}", query: "hello", ids: [1], count: 1, bytes: 10,
            outcome: "ok")
        #expect(try audit.queue.read { try String.fetchAll($0, sql: "SELECT query_text FROM mcp_audit") } == ["hello"])
    }

    @Test func retentionBatchesAndOpenChunks() throws {
        let replay = ReplayDriver(store: store)
        try replay.ingest(Fixtures.load("terminal-compiler-error"))
        try replay.ingest(Fixtures.load("bilingual-meeting"))
        try store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE media_chunks SET status='open';
                    UPDATE retention_policies SET max_bytes=1 WHERE tier='media';
                    UPDATE retention_policies SET max_age_days=1 WHERE tier IN ('text','transcripts');
                    WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM seq WHERE n<2001)
                    INSERT INTO transcript_chunks(meeting_id,started_at_ms,ended_at_ms,published_seq,channel,language,engine,text)
                    SELECT 1,n,n,1,'mic','he','test','שלום' FROM seq
                    """)
        }
        try RetentionWorker(store: store).run(freeBytes: 30 * RetentionWorker.gib, now: 1_700_200_000_000)
        try store.pool.read { db throws -> Void in
            for table in ["transcript_chunks", "text_observations", "text_contents"] {
                #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)") == 0)
            }
            #expect(try String.fetchOne(db, sql: "SELECT status FROM media_chunks") == "open")
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM frames") == 1)
        }
    }

    @Test func retention() throws {
        let replay = ReplayDriver(store: store)
        try replay.ingest(Fixtures.load("terminal-compiler-error"))
        let audio = try paths.mediaFile("sample-0.m4a", audio: true)
        try Data([1, 2, 3]).write(to: audio)
        try replay.ingest(Fixtures.load("bilingual-meeting"))
        let service = SearchService(store: store, media: StillStore())
        let request: Object = ["query": .string("token_claim")]
        func available() throws -> JSON? {
            try service.call(.search, request)["items"]?.array?.first?.object?["has_screenshot"]
        }
        #expect(try available() == .bool(true))
        let screenshot = try service.call(.screenshot, ["timestamp_iso": .string(Timestamp.iso(1_700_000_002_000))])
        #expect(screenshot["mime_type"] == .string("image/jpeg"))
        try store.thumbs?.save(frame: 1, chunk: 1, width: 1, height: 1, jpeg: Data([254]))
        try store.thumbs?.save(frame: 1, chunk: 1, width: 1, height: 1, jpeg: Data([254, 255]))
        #expect(try store.pool.read { try Int.fetchOne($0, sql: "SELECT thumb_byte_size FROM media_chunks") } == 2)
        try store.pool.write { db in
            try db.execute(sql: "UPDATE retention_policies SET max_bytes=3 WHERE tier='media'")
        }
        let worker = RetentionWorker(store: store)
        try worker.run(freeBytes: 30 * RetentionWorker.gib)
        #expect(try available() == .bool(false))
        #expect(throws: ArchiveError.pruned) {
            try store.thumbs?.save(frame: 1, chunk: 1, width: 1, height: 1, jpeg: Data([1]))
        }
        #expect(throws: ArchiveError.pruned) { try service.call(.screenshot, ["frame_id": .int(1)]) }
        #expect(try store.thumbs?.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM thumbnails") } == 0)
        #expect(!FileManager.default.fileExists(atPath: paths.media.appending(path: "terminal.heic").path))
        #expect(FileManager.default.fileExists(atPath: audio.path))
        // Under .stopGrowing (5–20 GiB free), small archives under the 2 GiB protected floor stay intact.
        #expect(try worker.run(freeBytes: 19 * RetentionWorker.gib) == .stopGrowing)
        #expect(FileManager.default.fileExists(atPath: audio.path))
        // Under .pauseVisual (< 5 GiB free), emergency eviction reclaims disk down to 0 and logs a low_disk gap.
        #expect(try worker.run(freeBytes: 4 * RetentionWorker.gib) == .pauseVisual)
        #expect(!FileManager.default.fileExists(atPath: audio.path))
        #expect(try store.pool.read { try String.fetchOne($0, sql: "SELECT reason FROM capture_gaps") } == "low_disk")
    }

    @Test func stopGrowingProtectsSmallArchiveAndTrimsLargeArchiveAboveFloor() {
        let gib = RetentionWorker.gib
        // 18 GiB free with only 437 MiB used on a 40 GiB budget must never clamp target to 0.
        let smallUsed: Int64 = 437 * (1 << 20)
        #expect(
            RetentionWorker.targetMediaBytes(used: smallUsed, budget: 40 * gib, freeBytes: 18 * gib)
                == RetentionWorker.minProtectedMediaBytes)
        // 18 GiB free with 15 GiB used trims the oldest 2 GiB while keeping 13 GiB intact.
        #expect(
            RetentionWorker.targetMediaBytes(used: 15 * gib, budget: 40 * gib, freeBytes: 18 * gib)
                == 13 * gib)
        // Emergency < 5 GiB free reclaims aggressively down to 0 for small archives.
        #expect(RetentionWorker.targetMediaBytes(used: smallUsed, budget: 40 * gib, freeBytes: 4 * gib) == 0)
        // >= 20 GiB free enforces only the configured budget.
        #expect(RetentionWorker.targetMediaBytes(used: 50 * gib, budget: 40 * gib, freeBytes: 25 * gib) == 40 * gib)
    }

    @Test func privateBrowsingDetectorCoversDiaChromeSafariAndCommonBrowsersWithoutFalsePositives() {
        // Positive window-title matches across common macOS browsers + Dia
        let positives: [(String, String)] = [
            ("company.thebrowser.dia", "Incognito"),
            ("company.thebrowser.dia", "Banking — Incognito"),
            ("company.thebrowser.dia", "New Incognito Window"),
            ("company.thebrowser.Browser", "Docs (Incognito)"),
            ("com.google.Chrome", "New Incognito Tab"),
            ("com.google.Chrome", "Portal - Google Chrome - Incognito"),
            ("com.google.Chrome.canary", "Search (Incognito)"),
            ("com.apple.Safari", "Private Browsing — Start Page"),
            ("com.apple.Safari", "Bank — Private Browsing"),
            ("com.apple.Safari", "דף פתיחה — גלישה פרטית"),
            ("com.brave.Browser", "Account - Brave - Private"),
            ("com.microsoft.edgemac", "Portal - [InPrivate]"),
            ("org.mozilla.firefox", "Docs — Mozilla Firefox (Private Browsing)"),
            ("app.zen-browser.zen", "Inbox — Private Browsing"),
            ("ai.perplexity.comet", "Research (Incognito)"),
            ("com.vivaldi.Vivaldi", "News - Private"),
            ("com.operasoftware.Opera", "Page (Private)"),
            ("com.kagi.kagimacOS", "Search — Private Browsing"),
        ]
        for (bundle, title) in positives {
            #expect(
                PrivateBrowsingDetector.isPrivateWindowTitle(bundleID: bundle, title: title),
                "Expected \(bundle) title '\(title)' to be detected as private")
            #expect(CaptureExclusions(excludePrivateBrowsing: true).excludes(bundle: bundle, title: title))
            #expect(!CaptureExclusions(excludePrivateBrowsing: false).excludes(bundle: bundle, title: title))
        }

        // Negative false-positive guards: normal browser tabs mentioning "incognito"/"private" & non-browser apps
        let negatives: [(String, String)] = [
            ("company.thebrowser.dia", "GitHub · Add incognito detection to Recalld"),
            ("com.google.Chrome", "Private repositories - GitHub - Google Chrome"),
            ("com.apple.Safari", "How incognito mode works"),
            ("com.apple.Terminal", "vim PrivateBrowsingDetector.swift — Incognito"),
            ("com.apple.dt.Xcode", "Incognito (Private Browsing)"),
            ("com.tinyspeck.slackmacgap", "#private-channel - Incognito"),
        ]
        for (bundle, title) in negatives {
            #expect(
                !PrivateBrowsingDetector.isPrivateWindowTitle(bundleID: bundle, title: title),
                "Did not expect \(bundle) title '\(title)' to be treated as private")
        }

        // AX chrome badge & identifier checks (Dia, Chrome, Safari, Edge)
        #expect(PrivateBrowsingDetector.isPrivateChromeElement(role: "AXButton", title: "Incognito"))
        #expect(
            PrivateBrowsingDetector.isPrivateChromeElement(
                role: "AXButton", identifier: "IncognitoProfileIndicator", title: ""))
        #expect(PrivateBrowsingDetector.isPrivateChromeElement(role: "AXButton", description: "Incognito (2)"))
        #expect(PrivateBrowsingDetector.isPrivateChromeElement(role: "AXStaticText", value: "Private"))
        #expect(PrivateBrowsingDetector.isPrivateChromeElement(role: "AXButton", help: "You're browsing in Incognito"))
        #expect(PrivateBrowsingDetector.isPrivateChromeElement(role: "AXButton", title: "InPrivate"))
        // Must ignore "New Incognito Window" / "New Private Window" menu/toolbar actions on normal windows!
        #expect(!PrivateBrowsingDetector.isPrivateChromeElement(role: "AXButton", title: "New Incognito Window"))
        #expect(
            !PrivateBrowsingDetector.isPrivateChromeElement(
                role: "AXButton", identifier: "newIncognitoWindow", help: "Create a new incognito window"))
        #expect(!PrivateBrowsingDetector.isPrivateChromeElement(role: "AXButton", title: "Switch to Private"))
    }
}
