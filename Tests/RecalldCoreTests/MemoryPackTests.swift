import Foundation
import GRDB
import RecalldCore
import RecalldReplay
import RecalldTestKit
import Testing

struct MemoryPackTests {
    @Test func crossLingualEmbedderMatchesEnglishQueryToHebrewSpeech() {
        let en = CrossLingualEmbedder.embed("postgres migration lock timeout")
        let he = CrossLingualEmbedder.embed("המיגרציה של הפוסטגרס נתקעה על לוק בדאטאבייס")
        let unrelated = CrossLingualEmbedder.embed("lunch menu salad avocado")
        let simMatch = SemanticVectorCodec.cosine(en, he)
        let simUnrelated = SemanticVectorCodec.cosine(en, unrelated)
        #expect(simMatch > 0.45)
        #expect(simMatch > simUnrelated + 0.35)

        let packed = SemanticVectorCodec.encode(en)
        let unpacked = SemanticVectorCodec.decode(packed, dim: CrossLingualEmbedder.dimension)
        #expect(unpacked?.count == CrossLingualEmbedder.dimension)
        #expect(SemanticVectorCodec.cosine(en, unpacked ?? []) > 0.999)
    }

    @Test func extractiveMeetingBrieferCapturesBilingualDecisionsActionsQuestionsAndRefs() {
        let brief = ExtractiveMeetingBriefer.build(
            meetingID: 7,
            title: "Infra Sync",
            utterances: [
                ("Alex", "החלטנו שנלך על v7 schema השבוע"),
                ("Jordan", "I'll open ENG-421 and push the fix by tomorrow"),
                ("Maya", "Should we enable watch windows by default?"),
            ],
            onScreenTexts: ["Tracking https://example.test/issues/ENG-421 and PR #984"],
            nowMS: 1_700_000_000_000)
        #expect(brief.decisions.count == 1 && brief.decisions[0].contains("החלטנו"))
        #expect(brief.actionItems.count == 1 && brief.actionItems[0].contains("ENG-421"))
        #expect(brief.openQuestions.count == 1 && brief.openQuestions[0].contains("watch windows"))
        #expect(brief.linksAndRefs.contains("https://example.test/issues/ENG-421"))
        #expect(brief.linksAndRefs.contains("ENG-421"))
        #expect(brief.linksAndRefs.contains("#984"))
    }

    @Test func watchedWindowsPinListAndUnpinAndAgentMemoryPackQueriesWork() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recalld-pack-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try DatabaseStore(RecalldPaths(home: dir), readOnly: false)

        let now = Timestamp.now
        try store.pool.write { db in
            let pinnedID = try WatchedWindowRecord.pin(
                in: db, bundleID: "com.google.Chrome", appName: "Chrome",
                windowTitle: "Prod Grafana", windowID: 42, nowMS: now)
            #expect(try WatchedWindowRecord.listEnabled(from: db).map(\.id) == [pinnedID])
            try WatchedWindowRecord.unpin(in: db, id: pinnedID)
            #expect(try WatchedWindowRecord.listEnabled(from: db).isEmpty)

            // Seed a frame with a compiler error & a mention of Alex, plus a Hebrew meeting utterance.
            var cursor = SegmentCursor()
            let f = Frame(
                timeMS: now - 60_000, monotonicNS: 1_000_000_000,
                display: Display(uuid: "d1", width: 1280, height: 800, scale: 2),
                bundle: "com.apple.Terminal", app: "Terminal", title: "cargo build — Alex",
                url: "https://example.test/org/project")
            let seg = try cursor.record(db, frame: f)
            let disp =
                try Int64.fetchOne(db, sql: "SELECT id FROM displays LIMIT 1")
                ?? {
                    try db.execute(
                        sql: """
                            INSERT INTO displays(display_uuid,cg_display_id,pixel_width,pixel_height,scale_factor,last_seen_ms)
                            VALUES('d1',1,1280,800,2,?)
                            """, arguments: [now])
                    return db.lastInsertedRowID
                }()
            try db.execute(
                sql: """
                    INSERT INTO media_chunks(display_id,kind,codec,timescale,quality,gop_length,pixel_width,pixel_height,file_rel_path,started_at_ms,ended_at_ms,frame_count,byte_size,status)
                    VALUES(?,'heic_still','heic',1000000,0.78,1,1280,800,'m.heic',?,?,1,100,'finalized')
                    """, arguments: [disp, now - 60_000, now - 60_000])
            let chunkID = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,
                        frame_index,pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor,ocr_status)
                    VALUES(?,?,?,?,?,0,0,1,0,1280,800,2,'done')
                    """, arguments: [now - 60_000, 1_000_000_000, seg, disp, chunkID])
            let frameID = db.lastInsertedRowID
            try ArchiveIngest.publish(
                db, frameID: frameID,
                observation: Observation(.axLite, "error[E0382]: borrow of moved value\nDiscussed with Alex"))

            try db.execute(
                sql:
                    "INSERT INTO meetings(started_at_ms,ended_at_ms,title,source_bundle_id) VALUES(?,?,'DB Sync','us.zoom.xos')",
                arguments: [now - 120_000, now - 30_000])
            let meetingID = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO meeting_participants(meeting_id,display_name) VALUES(?,'Alex Rivera')",
                arguments: [meetingID])
            try db.execute(
                sql: """
                    INSERT INTO transcript_chunks(meeting_id,audio_segment_id,audio_offset_ms,started_at_ms,ended_at_ms,
                        published_seq,channel,speaker_label,language,engine,text)
                    VALUES(?,NULL,0,?,?,?,'system','Alex Rivera','he','whisperkit_ivrit_turbo',
                        'המיגרציה של הפוסטגרס נתקעה על לוק, החלטנו לדחות לבוקר')
                    """,
                arguments: [meetingID, now - 90_000, now - 80_000, try ArchiveIngest.nextSequence(db)])
        }

        let service = SearchService(store: store)
        let recent = try service.call(.recentContext, ["minutes": .int(15)])
        #expect((recent["items"]?.array?.count ?? 0) >= 2)

        let brief = try service.call(.meetingBrief, [:])
        let briefItem = try #require(brief["items"]?.array?.first?.object)
        #expect(briefItem["title"] == .string("DB Sync"))
        #expect((briefItem["decisions"]?.array?.count ?? 0) == 1)

        let errs = try service.call(.errorsSeen, [:])
        let errItem = try #require(errs["items"]?.array?.first?.object)
        #expect(errItem["pattern"] == .string("compiler_error"))

        let person = try service.call(.personTimeline, ["person": .string("Alex")])
        #expect((person["items"]?.array?.count ?? 0) >= 2)

        let semantic = try service.call(.semanticSearch, ["query": .string("postgres migration lock timeout")])
        let topSemantic = try #require(semantic["items"]?.array?.first?.object)
        #expect(topSemantic["kind"] == .string("transcript"))
    }
}
