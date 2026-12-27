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

    @Test func pointQueriesScopeCoverageGapsToQueriedItemWindow() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recalld-gaps-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try DatabaseStore(RecalldPaths(home: dir), readOnly: false)
        let now = Timestamp.now
        var targetFrameID: Int64 = 0
        var meetingID: Int64 = 0

        try store.pool.write { db in
            // Seed an unrelated old capture gap 2 hours ago and a gap inside a meeting 30 minutes ago.
            try db.execute(
                sql: "INSERT INTO capture_gaps(started_at_ms,ended_at_ms,pipeline,reason) VALUES(?,?,'all','sleep')",
                arguments: [now - 7_200_000, now - 7_100_000])
            try db.execute(
                sql:
                    "INSERT INTO capture_gaps(started_at_ms,ended_at_ms,pipeline,reason) VALUES(?,?,'audio','device_changed')",
                arguments: [now - 1_850_000, now - 1_840_000])

            var cursor = SegmentCursor()
            let frameTime = now - 30_000
            let f = Frame(
                timeMS: frameTime, monotonicNS: 1_000_000_000,
                display: Display(uuid: "d1", width: 1280, height: 800, scale: 2),
                bundle: "dev.herdr.app", app: "Herdr", title: "Main")
            let seg = try cursor.record(db, frame: f)
            try db.execute(
                sql: """
                    INSERT INTO displays(display_uuid,cg_display_id,pixel_width,pixel_height,scale_factor,last_seen_ms)
                    VALUES('d1',1,1280,800,2,?)
                    """, arguments: [now])
            let disp = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO media_chunks(display_id,kind,codec,timescale,quality,gop_length,pixel_width,pixel_height,file_rel_path,started_at_ms,ended_at_ms,frame_count,byte_size,status)
                    VALUES(?,'heic_still','heic',1000000,0.78,1,1280,800,'m.heic',?,?,1,100,'finalized')
                    """, arguments: [disp, frameTime, frameTime])
            let chunkID = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,
                        frame_index,pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor,ocr_status)
                    VALUES(?,?,?,?,?,0,0,1,0,1280,800,2,'done')
                    """, arguments: [frameTime, 1_000_000_000, seg, disp, chunkID])
            targetFrameID = db.lastInsertedRowID
            try ArchiveIngest.publish(
                db, frameID: targetFrameID, observation: Observation(.visionOCR, "All systems nominal"))

            try db.execute(
                sql:
                    "INSERT INTO meetings(started_at_ms,ended_at_ms,title,source_bundle_id) VALUES(?,?,'Sync','us.zoom.xos')",
                arguments: [now - 1_900_000, now - 1_800_000])
            meetingID = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO transcript_chunks(meeting_id,audio_segment_id,audio_offset_ms,started_at_ms,ended_at_ms,
                        published_seq,channel,speaker_label,language,engine,text)
                    VALUES(?,NULL,0,?,?,?,'mic','me','en','whisperkit','hello team')
                    """,
                arguments: [meetingID, now - 1_890_000, now - 1_880_000, try ArchiveIngest.nextSequence(db)])
        }

        let service = SearchService(store: store)

        // get_frame_context & get_recent_context (10m) should NOT return the 2h-old sleep or 30m-old audio gap.
        let frameCtx = try service.call(.frame, ["frame_id": .int(targetFrameID), "window_seconds": .int(5)])
        #expect(frameCtx["coverage"]?.object?["gaps"]?.array?.isEmpty == true)
        #expect(frameCtx["coverage"]?.object?["complete"] == .bool(true))

        let recent = try service.call(.recentContext, ["minutes": .int(10)])
        #expect(recent["coverage"]?.object?["gaps"]?.array?.isEmpty == true)
        #expect(recent["coverage"]?.object?["complete"] == .bool(true))

        // get_screenshot should not return unrelated gaps either (media is nil -> returns metadata only? Wait: test via mock or direct check).
        // get_meeting_brief and get_meeting_transcript should include ONLY the audio gap inside that meeting, NOT the 2h-old sleep gap.
        let brief = try service.call(.meetingBrief, ["meeting_id": .int(meetingID)])
        let briefGaps = try #require(brief["coverage"]?.object?["gaps"]?.array)
        #expect(briefGaps.count == 1)
        #expect(briefGaps.first?.object?["reason"] == .string("device_changed"))

        let transcript = try service.call(.transcript, ["meeting_id": .int(meetingID)])
        let txGaps = try #require(transcript["coverage"]?.object?["gaps"]?.array)
        #expect(txGaps.count == 1)
        #expect(txGaps.first?.object?["reason"] == .string("device_changed"))
    }

    @Test func activitySummaryExcludesSystemAuthOverlaysUnlessExplicitlyScoped() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recalld-act-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try DatabaseStore(RecalldPaths(home: dir), readOnly: false)
        let now = Timestamp.now

        try store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO displays(display_uuid,cg_display_id,pixel_width,pixel_height,scale_factor,last_seen_ms)
                    VALUES('d1',1,1280,800,2,?)
                    """, arguments: [now])
            let disp = db.lastInsertedRowID

            func addSegment(bundle: String, app: String, start: Int64, end: Int64) throws {
                var cursor = SegmentCursor()
                let f = Frame(
                    timeMS: start, monotonicNS: 1_000,
                    display: Display(uuid: "d1", width: 1280, height: 800, scale: 2),
                    bundle: bundle, app: app, title: "Main")
                let segID = try cursor.record(db, frame: f)
                try db.execute(
                    sql: "UPDATE segments SET ended_at_ms = ? WHERE id = ?", arguments: [end, segID])
                try db.execute(
                    sql: """
                        INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,
                            frame_index,pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor,ocr_status)
                        VALUES(?,1000,?,?,NULL,0,0,1,0,1280,800,2,'done')
                        """, arguments: [start, segID, disp])
            }

            // Lingering Touch ID auth sheet (4 hours) + SecurityAgent (1 hour) vs real user apps (30 min, 10 min).
            try addSegment(
                bundle: "com.apple.LocalAuthentication.UIAgent", app: "coreautha",
                start: now - 14_400_000, end: now)
            try addSegment(
                bundle: "com.apple.SecurityAgent", app: "SecurityAgent",
                start: now - 3_600_000, end: now)
            try addSegment(bundle: "dev.herdr.app", app: "Herdr", start: now - 1_800_000, end: now)
            try addSegment(bundle: "com.tinyspeck.slackmacgap", app: "Slack", start: now - 600_000, end: now)
        }

        let startISO = Timestamp.iso(now - 15_000_000)
        let endISO = Timestamp.iso(now + 1_000)
        let defaultResult = try SearchService(store: store).call(
            .activity, ["start_iso": .string(startISO), "end_iso": .string(endISO)])
        let bundles = (defaultResult["items"]?.array ?? []).compactMap { $0.object?["bundle_id"]?.string }
        #expect(bundles == ["dev.herdr.app", "com.tinyspeck.slackmacgap"])

        // Explicitly scoping to LocalAuthentication still allows inspecting it.
        let scoped = try SearchService(store: store, scope: Scope(apps: ["com.apple.LocalAuthentication.UIAgent"]))
            .call(.activity, ["start_iso": .string(startISO), "end_iso": .string(endISO)])
        let scopedBundles = (scoped["items"]?.array ?? []).compactMap { $0.object?["bundle_id"]?.string }
        #expect(scopedBundles == ["com.apple.LocalAuthentication.UIAgent"])
    }

    @Test func semanticSearchFindsCrossLingualHebrewAndEnergyFramesSuppressesNoiseAndDedupsSegments() throws {
        let en = CrossLingualEmbedder.embed("battery energy usage")
        let heDoublePrefix = CrossLingualEmbedder.embed("לא יהרוג לי את המעבד והסוללה?")
        #expect(SemanticVectorCodec.cosine(en, heDoublePrefix) > 0.45)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recalld-sem-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try DatabaseStore(RecalldPaths(home: dir), readOnly: false)
        let now = Timestamp.now

        try store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO displays(display_uuid,cg_display_id,pixel_width,pixel_height,scale_factor,last_seen_ms)
                    VALUES('d1',1,1280,800,2,?)
                    """, arguments: [now])
            let disp = db.lastInsertedRowID

            func addFrame(
                bundle: String, app: String, title: String, timeMS: Int64, body: String,
                reuseSegment: Int64? = nil
            ) throws -> Int64 {
                let segID: Int64
                if let reuseSegment {
                    segID = reuseSegment
                } else {
                    var cursor = SegmentCursor()
                    let f = Frame(
                        timeMS: timeMS, monotonicNS: 1_000,
                        display: Display(uuid: "d1", width: 1280, height: 800, scale: 2),
                        bundle: bundle, app: app, title: title)
                    segID = try cursor.record(db, frame: f)
                }
                try db.execute(
                    sql: """
                        INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,
                            frame_index,pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor,ocr_status)
                        VALUES(?,1000,?,?,NULL,0,0,1,0,1280,800,2,'done')
                        """, arguments: [timeMS, segID, disp])
                let fid = db.lastInsertedRowID
                try ArchiveIngest.publish(db, frameID: fid, observation: Observation(.visionOCR, body))
                return segID
            }

            // 1. Older frame with menu-bar chrome followed by "Using Significant Energy" (plus duplicate in same segment).
            let chrome = String(repeating: "File Edit View Window Help Workspace Sidebar Tabs ", count: 10)
            let energySeg = try addFrame(
                bundle: "com.apple.systemuiserver", app: "ControlCenter", title: "Battery",
                timeMS: now - 3_600_000,
                body: chrome + "\nUsing Significant Energy\nDia.app\nRecalld.app")
            _ = try addFrame(
                bundle: "com.apple.systemuiserver", app: "ControlCenter", title: "Battery",
                timeMS: now - 3_598_000,
                body: chrome + "\nUsing Significant Energy\nDia.app\nRecalld.app",
                reuseSegment: energySeg)

            // 2. Older Hebrew Slack DM mentioning "והסוללה" (double prefix ו+ה) and "המעבד".
            _ = try addFrame(
                bundle: "com.tinyspeck.slackmacgap", app: "Slack", title: "Yogev Kriger (DM)",
                timeMS: now - 3_500_000,
                body: "Yogev Kriger 8:55 AM\nלא יהרוג לי את המעבד והסוללה?\nAmir Jakoby: זה כבר די מאופטם")

            // 3. Noisy unrelated recent Herdr frames (should NOT outrank the real energy/battery frames).
            for i in 0..<5 {
                _ = try addFrame(
                    bundle: "dev.herdr.app", app: "Herdr", title: "Herdr",
                    timeMS: now - Int64(10_000 - i * 1000),
                    body: "File Edit View Herdr Window Help Workspace fleet Compact Promises All tabs Tab 1 Tab 2 Tab 3"
                )
            }
        }

        let res = try SearchService(store: store).call(
            .semanticSearch, ["query": .string("battery energy usage"), "limit": .int(5)])
        let items = try #require(res["items"]?.array).compactMap(\.object)
        #expect(items.count == 2)  // deduped energy frame + Hebrew Slack frame; unrelated Herdr noise excluded!
        let excerpts = items.compactMap { $0["excerpt"]?.string }
        #expect(excerpts.contains { $0.contains("Using Significant Energy") })
        #expect(excerpts.contains { $0.contains("והסוללה") })
    }
}
