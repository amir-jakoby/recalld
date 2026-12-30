import Foundation
import GRDB
import RecalldCore
import RecalldEmbed
import RecalldTestKit
import Testing

struct FilteredSearchTests {
    private func makeStore() throws -> (RecalldPaths, DatabaseStore) {
        let dir = RecalldPaths.testScratch("filtered-search-\(UUID().uuidString)")
        let paths = RecalldPaths(home: dir)
        let store = try DatabaseStore(paths, readOnly: false)
        return (paths, store)
    }

    private static func basisVector(index: Int, dim: Int = 64) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        v[index % dim] = 1.0
        return v
    }

    private static func insertFrame(
        _ db: Database, appID: Int64, displayID: Int64, appName: String, title: String,
        body: String, source: TextSource, at ts: Int64
    ) throws -> Int64 {
        try db.execute(
            sql: """
                INSERT INTO segments(app_id, window_id, window_title, url, file_path, started_at_ms, ended_at_ms, frame_count)
                VALUES(?, 1, ?, '', '', ?, ?, 1)
                """, arguments: [appID, title, ts, ts])
        let seg = db.lastInsertedRowID
        try db.execute(
            sql: """
                INSERT INTO frames(captured_at_ms, monotonic_ns, segment_id, display_id, pixel_width, pixel_height, scale_factor, ocr_status)
                VALUES(?, 1, ?, ?, 1440, 900, 2.0, 'done')
                """, arguments: [ts, seg, displayID])
        let fid = db.lastInsertedRowID
        try addObservation(
            db, frameID: fid, segmentID: seg, appID: appID, appName: appName, title: title,
            body: body, source: source, at: ts)
        return fid
    }

    private static func addObservation(
        _ db: Database, frameID: Int64, segmentID: Int64, appID: Int64, appName: String, title: String,
        body: String, source: TextSource, at ts: Int64
    ) throws {
        try db.execute(
            sql: """
                INSERT INTO text_contents(segment_id, source_code, content_layout_hash, body, layout_blob, byte_count)
                VALUES(?, ?, ?, ?, X'52434C3100000000', ?)
                """,
            arguments: [segmentID, source.rawValue, frameID * 31 + Int64(source.rawValue), body, body.utf8.count])
        let tc = db.lastInsertedRowID
        let seq = try ArchiveIngest.nextSequence(db)
        try db.execute(
            sql: """
                INSERT INTO text_observations(id, frame_id, segment_id, app_id, source_code, captured_at_ms,
                    published_seq, text_content_id, body, window_title, url, app_name)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, '', ?)
                """,
            arguments: [
                4 * frameID + Int64(source.rawValue), frameID, segmentID, appID, source.rawValue, ts, seq, tc, body,
                title, appName,
            ])
    }

    private static func insertMeeting(
        _ db: Database, title: String, bundleID: String = "us.zoom.xos", at ts: Int64,
        participant: String? = nil, briefSummary: String? = nil
    ) throws -> Int64 {
        let briefStatus = briefSummary == nil ? "pending" : "done"
        try db.execute(
            sql: """
                INSERT INTO meetings(started_at_ms, ended_at_ms, title, source_bundle_id, brief_status)
                VALUES(?, ?, ?, ?, ?)
                """, arguments: [ts, ts + 60_000, title, bundleID, briefStatus])
        let mid = db.lastInsertedRowID
        if let participant {
            try db.execute(
                sql: "INSERT INTO meeting_participants(meeting_id, display_name, invited, in_call) VALUES(?, ?, 1, 1)",
                arguments: [mid, participant])
        }
        if let briefSummary {
            try db.execute(
                sql: """
                    INSERT INTO meeting_briefs(meeting_id, summary, decisions_json, action_items_json, open_questions_json,
                        links_and_refs_json, engine, generated_at_ms, source_chunk_count)
                    VALUES(?, ?, '[]', '[]', '[]', '[]', 'extractive', ?, 1)
                    """, arguments: [mid, briefSummary, ts + 61_000])
        }
        return mid
    }

    private static func insertTranscript(
        _ db: Database, meetingID: Int64, speaker: String, language: String, text: String, at ts: Int64
    ) throws -> Int64 {
        let seq = try ArchiveIngest.nextSequence(db)
        try db.execute(
            sql: """
                INSERT INTO transcript_chunks(meeting_id, audio_offset_ms, started_at_ms, ended_at_ms,
                    published_seq, channel, speaker_label, language, engine, text, is_final)
                VALUES(?, 0, ?, ?, ?, 'system', ?, ?, 'whisperkit', ?, 1)
                """, arguments: [meetingID, ts, ts + 5_000, seq, speaker, language, text])
        return db.lastInsertedRowID
    }

    private static func insertSemanticVector(
        _ db: Database, kind: String, itemID: Int64, at ts: Int64, text: String
    ) throws {
        try db.execute(
            sql: """
                INSERT INTO semantic_vectors(item_kind, item_id, captured_at_ms, model, dim, vector_blob, snippet)
                VALUES(?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                kind, itemID, ts, CrossLingualEmbedder.modelID, CrossLingualEmbedder.dimension,
                SemanticVectorCodec.encode(CrossLingualEmbedder.embed(text)), text,
            ])
    }

    private static func insertNeuralWindow(
        _ db: Database, generation: String, kind: String, itemID: Int64, at ts: Int64,
        indexedSeq: Int64, vector: [Float]
    ) throws {
        let blob = try #require(QuantizedVectorCodec.encode(vector))
        try db.execute(
            sql: """
                INSERT INTO neural_windows(generation, item_kind, item_id, ordinal, captured_at_ms,
                    indexed_seq, source_revision, dim, vec_q8)
                VALUES(?, ?, ?, 0, ?, ?, X'01', ?, ?)
                """, arguments: [generation, kind, itemID, ts, indexedSeq, vector.count, blob])
    }

    @Test func semanticSearchEnforcesSourceLanguageAndPreLimitFiltering() throws {
        let (paths, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let base: Int64 = 1_774_700_000_000

        var heScreenID: Int64 = 0
        var mixedScreenID: Int64 = 0
        var enMeetingID: Int64 = 0
        var heMeetingID: Int64 = 0
        var heChunkID: Int64 = 0
        var mixedChunkID: Int64 = 0

        try store.pool.write { db in
            try db.execute(
                sql: "INSERT INTO apps(bundle_id, name, last_seen_ms) VALUES('com.example.editor', 'Editor', ?)",
                arguments: [base])
            let appID = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO displays(display_uuid, cg_display_id, pixel_width, pixel_height, scale_factor, last_seen_ms)
                    VALUES('d1', 1, 1440, 900, 2.0, ?)
                    """, arguments: [base])
            let disp = db.lastInsertedRowID

            // Older Hebrew + mixed screens, then 35 newer English screens to exceed FTS5 LIMIT 25.
            heScreenID = try Self.insertFrame(
                db, appID: appID, displayID: disp, appName: "Editor", title: "Hebrew Note",
                body: "בדיקת סוללה וצריכת חשמל במערכת", source: .paddleOCRHe, at: base + 1_000)
            mixedScreenID = try Self.insertFrame(
                db, appID: appID, displayID: disp, appName: "Editor", title: "Mixed Note",
                body: "בדיקת battery power report", source: .paddleOCRHe, at: base + 2_000)
            try Self.insertSemanticVector(
                db, kind: "frame", itemID: heScreenID, at: base + 1_000, text: "בדיקת סוללה וצריכת חשמל במערכת")
            try Self.insertSemanticVector(
                db, kind: "frame", itemID: mixedScreenID, at: base + 2_000, text: "בדיקת battery power report")

            for i in 0..<35 {
                let ts = base + 10_000 + Int64(i) * 1_000
                let fid = try Self.insertFrame(
                    db, appID: appID, displayID: disp, appName: "Editor", title: "EN \(i)",
                    body: "battery power usage report item \(i)", source: .visionOCR, at: ts)
                try Self.insertSemanticVector(
                    db, kind: "frame", itemID: fid, at: ts, text: "battery power usage report item \(i)")
            }

            // Older Hebrew + mixed transcripts, plus 35 newer English transcripts to exceed FTS5 LIMIT 30.
            heMeetingID = try Self.insertMeeting(
                db, title: "שיחת סוללה", at: base + 3_000, briefSummary: "סיכום סוללה ומעבד")
            heChunkID = try Self.insertTranscript(
                db, meetingID: heMeetingID, speaker: "Dana", language: "he",
                text: "הסוללה ירדה מהר מאוד", at: base + 3_500)
            mixedChunkID = try Self.insertTranscript(
                db, meetingID: heMeetingID, speaker: "Dana", language: "he-en",
                text: "ה-battery עבד מצוין", at: base + 4_000)
            try Self.insertSemanticVector(
                db, kind: "brief", itemID: heMeetingID, at: base + 3_000, text: "סיכום סוללה ומעבד")
            try Self.insertSemanticVector(
                db, kind: "transcript", itemID: heChunkID, at: base + 3_500, text: "הסוללה ירדה מהר מאוד")
            try Self.insertSemanticVector(
                db, kind: "transcript", itemID: mixedChunkID, at: base + 4_000, text: "ה-battery עבד מצוין")

            enMeetingID = try Self.insertMeeting(
                db, title: "Battery Review", at: base + 50_000, briefSummary: "Battery power budget approved")
            try Self.insertSemanticVector(
                db, kind: "brief", itemID: enMeetingID, at: base + 50_000, text: "Battery power budget approved")
            for i in 0..<35 {
                let ts = base + 60_000 + Int64(i) * 1_000
                let cid = try Self.insertTranscript(
                    db, meetingID: enMeetingID, speaker: "Alex", language: "en",
                    text: "battery power measurement \(i)", at: ts)
                try Self.insertSemanticVector(
                    db, kind: "transcript", itemID: cid, at: ts, text: "battery power measurement \(i)")
            }
        }

        let service = SearchService(store: store)

        // 1. Meetings-only excludes all frames.
        let meetingsOnly = try service.call(
            .semanticSearch,
            ["query": .string("battery power"), "sources": .array([.string("audio")]), "limit": .int(50)])
        let meetingItems = try #require(meetingsOnly["items"]?.array).compactMap(\.object)
        #expect(!meetingItems.isEmpty)
        #expect(meetingItems.allSatisfy { $0["kind"]?.string == "transcript" || $0["kind"]?.string == "brief" })

        // 2. Screen-only excludes all transcripts and briefs.
        let screenSources = JSON.array(TextSource.allCases.map { .string($0.name) })
        let screenOnly = try service.call(
            .semanticSearch, ["query": .string("battery power"), "sources": screenSources, "limit": .int(50)])
        let screenItems = try #require(screenOnly["items"]?.array).compactMap(\.object)
        #expect(!screenItems.isEmpty)
        #expect(screenItems.allSatisfy { $0["kind"]?.string == "frame" })

        // 3. Language=he filters BEFORE FTS5 LIMIT 25/30 so older Hebrew + mixed matches surface with zero English leaks.
        let hebrewAll = try service.call(
            .semanticSearch, ["query": .string("battery"), "language": .string("he"), "limit": .int(50)])
        let heItems = try #require(hebrewAll["items"]?.array).compactMap(\.object)
        let heFrameIDs = Set(heItems.compactMap { $0["frame_id"]?.int })
        let heChunkIDs = Set(heItems.compactMap { $0["chunk_id"]?.int })
        let heBriefIDs = Set(heItems.filter { $0["kind"] == .string("brief") }.compactMap { $0["meeting_id"]?.int })
        #expect(heFrameIDs == [heScreenID, mixedScreenID])
        #expect(heChunkIDs == [heChunkID, mixedChunkID])
        #expect(heBriefIDs == [heMeetingID])
        #expect(!heBriefIDs.contains(enMeetingID))

        // 4. Language=en excludes pure Hebrew items while retaining mixed EN/HE screen & he-en transcript
        //    (collect across pages since 35 newer EN transcripts + 35 EN screens exceed single-page limit 50).
        var enFrameIDs = Set<Int64>()
        var enChunkIDs = Set<Int64>()
        var enBriefIDs = Set<Int64>()
        var enCursor: String?
        for _ in 0..<4 {
            var args: Object = [
                "query": .string("battery"), "language": .string("en"), "limit": .int(50), "max_chars": .int(32000),
            ]
            if let enCursor { args["cursor"] = .string(enCursor) }
            let page = try service.call(.semanticSearch, args)
            let items = try #require(page["items"]?.array).compactMap(\.object)
            enFrameIDs.formUnion(items.compactMap { $0["frame_id"]?.int })
            enChunkIDs.formUnion(items.compactMap { $0["chunk_id"]?.int })
            enBriefIDs.formUnion(items.filter { $0["kind"] == .string("brief") }.compactMap { $0["meeting_id"]?.int })
            enCursor = page["next_cursor"]?.string
            if enCursor == nil { break }
        }
        #expect(!enFrameIDs.contains(heScreenID))
        #expect(enFrameIDs.contains(mixedScreenID))
        #expect(!enChunkIDs.contains(heChunkID))
        #expect(enChunkIDs.contains(mixedChunkID))
        #expect(!enBriefIDs.contains(heMeetingID))

        // 5. Cursor pagination stays bound to filter fingerprint (mismatched language/source fails closed).
        let page1 = try service.call(
            .semanticSearch,
            [
                "query": .string("battery"), "sources": .array([.string("audio")]), "language": .string("he"),
                "limit": .int(1),
            ])
        let cursor = try #require(page1["next_cursor"]?.string)
        let page2 = try service.call(
            .semanticSearch,
            [
                "query": .string("battery"), "sources": .array([.string("audio")]), "language": .string("he"),
                "limit": .int(1), "cursor": .string(cursor),
            ])
        #expect(page2["items"]?.array?.count == 1)
        #expect(throws: ArchiveError.expired) {
            try service.call(
                .semanticSearch,
                [
                    "query": .string("battery"), "sources": .array([.string("audio")]), "language": .string("en"),
                    "limit": .int(1), "cursor": .string(cursor),
                ])
        }
    }

    @Test func personTimelineEnforcesSourceLanguageMixedAndPreLimitFiltering() throws {
        let (paths, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let base: Int64 = 1_774_800_000_000

        var heScreenID: Int64 = 0
        var mixedScreenID: Int64 = 0
        var heMeetingID: Int64 = 0
        var mixedMeetingID: Int64 = 0
        var enMeetingID: Int64 = 0
        var untranscribedHeMeetingID: Int64 = 0
        var heChunkID: Int64 = 0
        var mixedChunkID: Int64 = 0
        var enChunkID: Int64 = 0

        try store.pool.write { db in
            try db.execute(
                sql: "INSERT INTO apps(bundle_id, name, last_seen_ms) VALUES('com.example.chat', 'Chat', ?)",
                arguments: [base])
            let appID = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO displays(display_uuid, cg_display_id, pixel_width, pixel_height, scale_factor, last_seen_ms)
                    VALUES('d1', 1, 1440, 900, 2.0, ?)
                    """, arguments: [base])
            let disp = db.lastInsertedRowID

            // Older Hebrew/mixed screen mentions, followed by 70 newer English mentions to exceed personScreenLimit (60).
            heScreenID = try Self.insertFrame(
                db, appID: appID, displayID: disp, appName: "Chat", title: "HE Room",
                body: "דנה לוי שלחה עדכון לגבי Jordan", source: .paddleOCRHe, at: base + 1_000)
            mixedScreenID = try Self.insertFrame(
                db, appID: appID, displayID: disp, appName: "Chat", title: "Mixed Room",
                body: "Jordan שלח הערה ב-PR", source: .visionOCR, at: base + 40_000)
            for i in 0..<70 {
                _ = try Self.insertFrame(
                    db, appID: appID, displayID: disp, appName: "Chat", title: "EN Room \(i)",
                    body: "Jordan reviewed patch \(i)", source: .visionOCR, at: base + 100_000 + Int64(i) * 35_000)
            }

            heMeetingID = try Self.insertMeeting(db, title: "שיחת צוות", at: base + 2_000, participant: "Jordan")
            heChunkID = try Self.insertTranscript(
                db, meetingID: heMeetingID, speaker: "Jordan", language: "he",
                text: "הכל מוכן לשחרור", at: base + 2_500)

            mixedMeetingID = try Self.insertMeeting(db, title: "Mixed Sync", at: base + 3_000, participant: "Jordan")
            mixedChunkID = try Self.insertTranscript(
                db, meetingID: mixedMeetingID, speaker: "Jordan", language: "he-en",
                text: "ה-release עבר בדיקות", at: base + 3_500)

            untranscribedHeMeetingID = try Self.insertMeeting(
                db, title: "תכנון שבועי", at: base + 4_000, participant: "Jordan")

            enMeetingID = try Self.insertMeeting(
                db, title: "English Sync", at: base + 3_000_000, participant: "Jordan")
            enChunkID = try Self.insertTranscript(
                db, meetingID: enMeetingID, speaker: "Jordan", language: "en",
                text: "Ready to ship", at: base + 3_000_500)
        }

        let service = SearchService(store: store)

        // Default omits filters and returns all kinds.
        let all = try service.call(.personTimeline, ["person": .string("Jordan"), "limit": .int(50)])
        let allKinds = Set((all["items"]?.array ?? []).compactMap { $0.object?["kind"]?.string })
        #expect(allKinds == ["meeting", "speech", "screen_mention"])

        // Meetings-only excludes screen_mention.
        let meetingsOnly = try service.call(
            .personTimeline,
            ["person": .string("Jordan"), "sources": .array([.string("audio")]), "limit": .int(50)])
        let meetingItems = try #require(meetingsOnly["items"]?.array).compactMap(\.object)
        #expect(!meetingItems.isEmpty)
        #expect(meetingItems.allSatisfy { $0["kind"]?.string != "screen_mention" })

        // Screen-only excludes meetings and speech.
        let screenSources = JSON.array(TextSource.allCases.map { .string($0.name) })
        let screenOnly = try service.call(
            .personTimeline, ["person": .string("Jordan"), "sources": screenSources, "limit": .int(50)])
        let screenItems = try #require(screenOnly["items"]?.array).compactMap(\.object)
        #expect(!screenItems.isEmpty)
        #expect(screenItems.allSatisfy { $0["kind"]?.string == "screen_mention" })

        // Language=he finds older Hebrew screen mentions despite 70 newer English mentions, excludes English meeting/speech.
        let hebrew = try service.call(
            .personTimeline, ["person": .string("Jordan"), "language": .string("he"), "limit": .int(50)])
        let heItems = try #require(hebrew["items"]?.array).compactMap(\.object)
        let heScreens = Set(
            heItems.filter { $0["kind"] == .string("screen_mention") }.compactMap { $0["frame_id"]?.int })
        let heMeetings = Set(heItems.filter { $0["kind"] == .string("meeting") }.compactMap { $0["meeting_id"]?.int })
        let heSpeeches = Set(heItems.filter { $0["kind"] == .string("speech") }.compactMap { $0["chunk_id"]?.int })
        #expect(heScreens == [heScreenID, mixedScreenID])
        #expect(heMeetings == [heMeetingID, mixedMeetingID, untranscribedHeMeetingID])
        #expect(!heMeetings.contains(enMeetingID))
        #expect(heSpeeches == [heChunkID, mixedChunkID])
        #expect(!heSpeeches.contains(enChunkID))

        // Language=en excludes pure Hebrew meeting/speech/untranscribed-Hebrew-title, keeps English + mixed.
        let english = try service.call(
            .personTimeline,
            [
                "person": .string("Jordan"), "sources": .array([.string("audio")]), "language": .string("en"),
                "limit": .int(50),
            ])
        let enItems = try #require(english["items"]?.array).compactMap(\.object)
        let enMeetings = Set(enItems.filter { $0["kind"] == .string("meeting") }.compactMap { $0["meeting_id"]?.int })
        let enSpeeches = Set(enItems.filter { $0["kind"] == .string("speech") }.compactMap { $0["chunk_id"]?.int })
        #expect(enMeetings == [enMeetingID, mixedMeetingID])
        #expect(enSpeeches == [enChunkID, mixedChunkID])

        // Single OCR source filter (paddleocr_he only) isolates paddleOCRHe observations.
        let paddleOnly = try service.call(
            .personTimeline,
            ["person": .string("Jordan"), "sources": .array([.string("paddleocr_he")]), "limit": .int(50)])
        let paddleFrames = Set((paddleOnly["items"]?.array ?? []).compactMap { $0.object?["frame_id"]?.int })
        #expect(paddleFrames == [heScreenID])
    }

    @Test func neuralHybridSearchEnforcesSourceLanguageBeforeRankingAndMaterializesMatchingObservation() throws {
        let (paths, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let base: Int64 = 1_774_900_000_000
        let gen = "test_filter_neural_v1"
        let queryVec = Self.basisVector(index: 0)

        var bilingualFrameID: Int64 = 0
        var enFrameID: Int64 = 0
        var heChunkID: Int64 = 0
        var enChunkID: Int64 = 0
        var heMeetingID: Int64 = 0
        var enMeetingID: Int64 = 0

        try store.pool.write { db in
            try db.execute(
                sql: "INSERT INTO apps(bundle_id, name, last_seen_ms) VALUES('com.example.chat', 'Chat', ?)",
                arguments: [base])
            let appID = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO displays(display_uuid, cg_display_id, pixel_width, pixel_height, scale_factor, last_seen_ms)
                    VALUES('d1', 1, 1440, 900, 2.0, ?)
                    """, arguments: [base])
            let disp = db.lastInsertedRowID

            // Bilingual frame with BOTH English vision_ocr (source_code=0) and Hebrew paddleocr_he (source_code=2).
            bilingualFrameID = try Self.insertFrame(
                db, appID: appID, displayID: disp, appName: "Chat", title: "Bilingual",
                body: "Status bar English only", source: .visionOCR, at: base + 1_000)
            let segID: Int64 = try #require(
                try Int64.fetchOne(db, sql: "SELECT segment_id FROM frames WHERE id=?", arguments: [bilingualFrameID]))
            try Self.addObservation(
                db, frameID: bilingualFrameID, segmentID: segID, appID: appID, appName: "Chat", title: "Bilingual",
                body: "בדיקת שרת ירוקה לחלוטין", source: .paddleOCRHe, at: base + 1_000)

            enFrameID = try Self.insertFrame(
                db, appID: appID, displayID: disp, appName: "Chat", title: "English",
                body: "Pure English server monitor", source: .visionOCR, at: base + 2_000)

            heMeetingID = try Self.insertMeeting(
                db, title: "שיחת שרת", at: base + 3_000, briefSummary: "בדיקת שרת הסתיימה בהצלחה")
            heChunkID = try Self.insertTranscript(
                db, meetingID: heMeetingID, speaker: "Dana", language: "he",
                text: "השרת תקין", at: base + 3_500)

            enMeetingID = try Self.insertMeeting(
                db, title: "Server Sync", at: base + 4_000, briefSummary: "Server check passed cleanly")
            enChunkID = try Self.insertTranscript(
                db, meetingID: enMeetingID, speaker: "Alex", language: "en",
                text: "Server is healthy", at: base + 4_500)

            let lastSeq = try Int64.fetchOne(db, sql: "SELECT last_seq FROM publication_counter") ?? 0
            try Self.insertNeuralWindow(
                db, generation: gen, kind: "frame", itemID: bilingualFrameID, at: base + 1_000, indexedSeq: lastSeq,
                vector: queryVec)
            try Self.insertNeuralWindow(
                db, generation: gen, kind: "frame", itemID: enFrameID, at: base + 2_000, indexedSeq: lastSeq,
                vector: queryVec)
            try Self.insertNeuralWindow(
                db, generation: gen, kind: "brief", itemID: heMeetingID, at: base + 3_000, indexedSeq: lastSeq,
                vector: queryVec)
            try Self.insertNeuralWindow(
                db, generation: gen, kind: "transcript", itemID: heChunkID, at: base + 3_500, indexedSeq: lastSeq,
                vector: queryVec)
            try Self.insertNeuralWindow(
                db, generation: gen, kind: "brief", itemID: enMeetingID, at: base + 4_000, indexedSeq: lastSeq,
                vector: queryVec)
            try Self.insertNeuralWindow(
                db, generation: gen, kind: "transcript", itemID: enChunkID, at: base + 4_500, indexedSeq: lastSeq,
                vector: queryVec)
        }

        let embedder = NeuralQueryEmbedder(
            generation: gen, dimension: 64,
            embedQuery: { _ in queryVec },
            dotProduct: { q, blob in QuantizedVectorCodec.dot(query: q, payload: blob) })
        let service = SearchService(store: store, neural: embedder)

        // Language=he + screen-only: excludes enFrame, transcripts, briefs, AND materializes the Hebrew observation!
        let heScreen = try service.call(
            .semanticSearch,
            [
                "query": .string("server health"),
                "sources": .array(TextSource.allCases.map { .string($0.name) }),
                "language": .string("he"),
                "limit": .int(20),
            ])
        let heScreenItems = try #require(heScreen["items"]?.array).compactMap(\.object)
        #expect(heScreenItems.count == 1)
        #expect(heScreenItems.first?["frame_id"]?.int == bilingualFrameID)
        #expect(heScreenItems.first?["excerpt"]?.string?.contains("בדיקת שרת") == true)

        // Language=he + meetings-only: returns only Hebrew transcript + Hebrew brief, zero screens or English meetings.
        let heMeetings = try service.call(
            .semanticSearch,
            [
                "query": .string("server health"),
                "sources": .array([.string("audio")]),
                "language": .string("he"),
                "limit": .int(20),
            ])
        let heMeetingItems = try #require(heMeetings["items"]?.array).compactMap(\.object)
        let returnedChunks = Set(heMeetingItems.compactMap { $0["chunk_id"]?.int })
        let returnedBriefs = Set(
            heMeetingItems.filter { $0["kind"] == .string("brief") }.compactMap { $0["meeting_id"]?.int })
        #expect(heMeetingItems.allSatisfy { $0["kind"]?.string != "frame" })
        #expect(returnedChunks == [heChunkID])
        #expect(returnedBriefs == [heMeetingID])
        #expect(!returnedChunks.contains(enChunkID))
        #expect(!returnedBriefs.contains(enMeetingID))
    }
}
