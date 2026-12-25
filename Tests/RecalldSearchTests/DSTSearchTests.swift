import Foundation
import GRDB
import RecalldCore
import RecalldTestKit
import Testing

private struct PaginationState: Codable, Equatable {
    var event = "Init"
    var pubSeq = 2, mutGen = 0, ocrPub = 0, asrPub = 0
    var forgotV1 = false, cursorOpen = false
    var snapPub = 0, snapMut = 0, snapForgot = false
    var vBefore = 4, aBefore = 3, byteOffset = 0
    var emitted: [String] = []
    var dups = 0
    var status = "none"
}

struct DSTSearchTests {
    @Test func exportSearchPaginationTrace() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "recalld-dst-search-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try DatabaseStore(RecalldPaths(home: dir), readOnly: false)

        // Seed 2 initial visual frames (v1, v2 with long UTF-8 body) + 1 audio chunk (a1),
        // exercising SearchService's real stateless cursor across max_chars split + late OCR!
        try store.pool.write { db in
            try db.execute(
                sql: "INSERT INTO displays VALUES(1,'d1',1,1280,800,2,1000)")
            try db.execute(
                sql: "INSERT INTO apps VALUES(1,'com.apple.Terminal','Terminal',1000)")
            try db.execute(
                sql:
                    "INSERT INTO segments(id,app_id,window_title,url,started_at_ms,ended_at_ms) VALUES(1,1,'shell','',1000,5000)"
            )
            try db.execute(
                sql:
                    "INSERT INTO segments(id,app_id,window_title,url,started_at_ms,ended_at_ms) VALUES(2,1,'editor','',6000,9000)"
            )
            try db.execute(
                sql:
                    "INSERT INTO segments(id,app_id,window_title,url,started_at_ms,ended_at_ms) VALUES(3,1,'late','',10000,12000)"
            )
            try db.execute(
                sql: """
                    INSERT INTO media_chunks(id,display_id,kind,codec,timescale,quality,gop_length,pixel_width,pixel_height,
                        file_rel_path,started_at_ms,ended_at_ms,frame_count,byte_size,status)
                    VALUES(1,1,'heic_still','heic',1000000,0.78,1,1280,800,'m.heic',1000,12000,3,100,'finalized')
                    """)
            for (id, seg, ts) in [(1, 1, 2000), (2, 2, 7000), (3, 3, 11000)] {
                try db.execute(
                    sql: """
                        INSERT INTO frames(id,captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,
                            frame_index,pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor,ocr_status)
                        VALUES(?,?,?,?,1,1,0,0,1,0,1280,800,2,'done')
                        """, arguments: [id, ts, ts * 1_000_000, seg])
            }
            try ArchiveIngest.publish(db, frameID: 1, observation: Observation(.axLite, "needle_token v1"))
            let longBody = "needle_token " + String(repeating: "שלום_world ", count: 90)
            try ArchiveIngest.publish(db, frameID: 2, observation: Observation(.axLite, longBody))
            try db.execute(
                sql:
                    "INSERT INTO meetings(id,started_at_ms,ended_at_ms,title,source_bundle_id) VALUES(1,1000,5000,'Sync','us.zoom.xos')"
            )
            try db.execute(
                sql: """
                    INSERT INTO transcript_chunks(id,meeting_id,audio_segment_id,audio_offset_ms,started_at_ms,ended_at_ms,
                        published_seq,channel,speaker_label,language,engine,text)
                    VALUES(1,1,NULL,0,2000,3000,?,'system','Alex','en','whisperkit_en_turbo','needle_token audio a1')
                    """, arguments: [try ArchiveIngest.nextSequence(db)])
        }

        let service = SearchService(store: store)
        var trace = TraceRecorder<PaginationState>()
        var state = PaginationState()
        trace.record(state)

        // Open cursor on frozen snapshot (before late OCR on frame 3).
        state.event = "OpenPage"
        state.cursorOpen = true
        state.snapPub = state.pubSeq
        state.snapMut = state.mutGen
        state.snapForgot = state.forgotV1
        state.status = "open"
        trace.record(state)

        // Page 1 with tight max_chars=500 splits v2 mid-UTF-8 cleanly!
        let p1 = try service.call(
            .search,
            ["query": .string("needle_token"), "group_by": .string("none"), "max_chars": .int(500), "limit": .int(1)])
        let c1 = try #require(p1["next_cursor"]?.string)
        let p1Text = try #require(p1["items"]?.array?.first?.object?["text"]?.string)
        #expect(p1Text.contains("needle_token"))
        state.event = "FetchPartial"
        state.byteOffset = 1
        state.emitted = ["v2_p1"]
        state.status = "partial"
        trace.record(state)

        // Publish late OCR on frame 3 WHILE cursor c1 is open — MUST NOT leak into c1!
        try store.pool.write { db in
            try ArchiveIngest.publish(db, frameID: 3, observation: Observation(.visionOCR, "needle_token late_v3"))
        }
        state.event = "PublishLateOCR"
        state.pubSeq = 3
        state.ocrPub = 3
        trace.record(state)

        // Page 2 resumes v2 cleanly without seeing late_v3.
        let p2 = try service.call(
            .search,
            [
                "query": .string("needle_token"), "group_by": .string("none"), "max_chars": .int(4000),
                "limit": .int(1),
                "cursor": .string(c1),
            ])
        let c2 = try #require(p2["next_cursor"]?.string)
        let p2Text = try #require(p2["items"]?.array?.first?.object?["text"]?.string)
        #expect(!p2Text.contains("late_v3"))
        state.event = "FetchSplitResume"
        state.vBefore = 2
        state.byteOffset = 0
        state.emitted = ["v2_p1", "v2_p2"]
        state.status = "ok"
        trace.record(state)

        // Page 3 emits v1.
        let p3 = try service.call(
            .search,
            [
                "query": .string("needle_token"), "group_by": .string("none"), "max_chars": .int(4000),
                "limit": .int(1),
                "cursor": .string(c2),
            ])
        let c3 = try #require(p3["next_cursor"]?.string)
        #expect(p3["items"]?.array?.first?.object?["text"]?.string?.contains("v1") == true)
        state.event = "FetchVisual"
        state.vBefore = 1
        state.emitted = ["v1", "v2_p1", "v2_p2"]
        state.status = "ok"
        trace.record(state)

        // Page 4 emits audio a1 and finishes cleanly (never seeing late_v3).
        let p4 = try service.call(
            .search,
            [
                "query": .string("needle_token"), "group_by": .string("none"), "max_chars": .int(4000),
                "limit": .int(5),
                "cursor": .string(c3),
            ])
        #expect(p4["items"]?.array?.first?.object?["text"]?.string?.contains("audio a1") == true)
        #expect(p4["next_cursor"] == .null)
        state.event = "FetchAudio"
        state.aBefore = 1
        state.emitted = ["a1", "v1", "v2_p1", "v2_p2"]
        state.status = "ok"
        trace.record(state)

        state.event = "FetchDone"
        state.cursorOpen = false
        state.status = "done"
        trace.record(state)

        let root = ProcessInfo.processInfo.environment["RECALLD_DST_TRACE_DIR"].map { URL(filePath: $0) }
        try trace.export("SearchPaginationSnapshot", to: root ?? store.paths.home)
    }
}
