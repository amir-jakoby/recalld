import Foundation
import GRDB
import RecalldCore
import RecalldReplay
import RecalldTestKit
import Testing

@testable import RecalldUI

@MainActor
struct DeepLinkTests {
    @Test func openDeepLinkNavigatesToMeetingOffsetChunkAndFrameWithoutAutoplay() async throws {
        let store = try scratchStore()
        try ReplayDriver(store: store).ingest(Fixtures.load("bilingual-meeting"))
        try ReplayDriver(store: store).ingest(Fixtures.load("terminal-compiler-error"))

        let (meetingID, meetingStart, chunkID, frameID): (Int64, Int64, Int64, Int64) = try await store.pool.read {
            db in
            let m = try #require(
                try Row.fetchOne(db, sql: "SELECT id, started_at_ms FROM meetings ORDER BY id LIMIT 1"))
            let c = try #require(
                try Int64.fetchOne(
                    db, sql: "SELECT id FROM transcript_chunks WHERE meeting_id=? ORDER BY started_at_ms DESC LIMIT 1",
                    arguments: [m["id"] as Int64]))
            let f = try #require(try Int64.fetchOne(db, sql: "SELECT id FROM frames ORDER BY id LIMIT 1"))
            return (m["id"], m["started_at_ms"], c, f)
        }

        try await withModel(HUDArchive(store: store)) { model in
            // 1. Open meeting by relative offset `t=1000` (must NOT autoplay).
            model.openDeepLink(.meeting(id: meetingID, offsetMS: 1000, chunkID: nil, isoTimeMS: nil))
            try await eventually { model.meeting?.id == meetingID && model.playback != nil }
            #expect(model.playback?.isPlaying == false)
            #expect(model.playheadMS >= meetingStart)

            // 2. Open meeting by explicit `chunk_id`.
            model.openDeepLink(.meeting(id: meetingID, offsetMS: nil, chunkID: chunkID, isoTimeMS: nil))
            try await eventually {
                guard let idx = model.selectedChunk, let m = model.meeting else { return false }
                return m.chunks[idx].id == chunkID
            }
            #expect(model.playback?.isPlaying == false)

            // 3. Invalid meeting ID shows toast without replacing the loaded meeting.
            model.openDeepLink(.meeting(id: 999_999, offsetMS: 0, chunkID: nil, isoTimeMS: nil))
            try await eventually { model.toast == "Meeting unavailable" }
            #expect(model.meeting?.id == meetingID)

            // 4. Open valid frame.
            model.openDeepLink(.frame(id: frameID))
            try await eventually { model.meeting == nil && model.currentMoment?.id == frameID }

            // 5. Invalid frame ID shows toast and preserves current frame.
            model.openDeepLink(.frame(id: 999_999))
            try await eventually { model.toast == "Frame unavailable" }
            #expect(model.currentMoment?.id == frameID)
        }
    }

    @Test func renameSpeakerWithoutCentroidStillInvalidatesBriefAndPublishesRevision() async throws {
        let store = try scratchStore()
        let base: Int64 = 1_760_100_000_000
        let meetingID: Int64 = try await store.pool.write { [paths = store.paths] db in
            try db.execute(
                sql:
                    "INSERT INTO meetings(started_at_ms, ended_at_ms, title, brief_status) VALUES (?, ?, 'Sync', 'done')",
                arguments: [base, base + 60_000])
            let id = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO meeting_briefs(meeting_id, summary, engine, generated_at_ms, source_chunk_count)
                    VALUES (?, 'Old summary', 'extractive_bilingual', ?, 1)
                    """, arguments: [id, base + 65_000])
            try db.execute(
                sql: """
                    INSERT INTO transcript_chunks(meeting_id, audio_offset_ms, started_at_ms, ended_at_ms,
                        published_seq, channel, speaker_label, language, engine, text)
                    VALUES (?, 0, ?, ?, ?, 'system', 'Speaker 1', 'en', 'whisperkit_en_turbo', 'I will send the spec')
                    """, arguments: [id, base, base + 10_000, try ArchiveIngest.nextSequence(db)])
            try MeetingEvents.publishReadyIfChanged(db, paths: paths, meetingID: id, nowMS: base + 70_000)
            return id
        }

        let archive = HUDArchive(store: store)
        // No centroid exists in `meeting_speakers`, so learned returns false — yet brief must be
        // invalidated and transcript_revision must advance to 2!
        let learned = try await archive.renameSpeaker(meetingID: meetingID, from: "Speaker 1", to: "Yael")
        #expect(learned == false)
        try await store.pool.read { db in
            let briefCount = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM meeting_briefs WHERE meeting_id=?", arguments: [meetingID])
            let briefStatus = try String.fetchOne(
                db, sql: "SELECT brief_status FROM meetings WHERE id=?", arguments: [meetingID])
            let rev = try Int64.fetchOne(
                db, sql: "SELECT transcript_revision FROM meetings WHERE id=?", arguments: [meetingID])
            #expect(briefCount == 0)
            #expect(briefStatus == "pending")
            #expect(rev == 2)
        }
    }
}
