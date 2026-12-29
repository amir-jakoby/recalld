import AppKit
import Foundation
import GRDB
import RecalldCore
import RecalldReplay
import RecalldTestKit
import Testing

@testable import RecalldUI

@MainActor
struct DeepLinkTests {
    private func overlappingTurns() -> FakeData {
        let data = FakeData()
        data.state.withLock {
            $0.moments = movieMoments(80)
            $0.recents = [HUDResult(id: "latest", kind: .screen(frameID: 80), appName: "Editor", timeMS: 1_158_000)]
            $0.meetings[42] = MeetingDetail(
                id: 42, title: "Fixture", startMS: 1_000_000, endMS: 1_120_000,
                chunks: [
                    TranscriptChunk(
                        id: 101, audioSegmentID: nil, startMS: 1_058_000, endMS: 1_064_000,
                        channel: "mic", speaker: "me", language: "en", text: "hello",
                        words: [WordTiming(utf8Start: 0, utf8Length: 5, startMS: 0, endMS: 2_500)]),
                    TranscriptChunk(
                        id: 102, audioSegmentID: nil, startMS: 1_060_016, endMS: 1_072_000,
                        channel: "system", speaker: "Speaker 1", language: "en", text: "world"),
                ])
        }
        return data
    }

    @Test func openingWhileTheHUDLoadsRecentsKeepsTheLinkedMeeting() async throws {
        let data = overlappingTurns()
        try await withModel(data) { model in
            model.activate()
            let url = try #require(URL(string: "recalld://meeting/42?t=60016"))
            model.openDeepLink(try #require(MeetingDeepLink.parse(url)))
            await model.searchTask?.value
            await model.meetingTask?.value
            await model.windowTask?.value
            #expect(model.meeting?.id == 42)
            #expect(model.playback?.positionMS == 1_060_016)
            #expect(model.playheadMS == 1_060_016)
            #expect(model.playback?.isPlaying == false)
            #expect(model.selectedChunk == 1)
            #expect(model.activeWord == nil)
            #expect(model.currentMoment?.id == 31)
        }
    }

    @Test func staleSearchCannotDismissADeepLinkAfterItOpens() async throws {
        let data = overlappingTurns()
        data.hold("delayed")
        try await withModel(data) { model in
            model.setQuery("delayed")
            try await eventually { data.isWaiting("delayed") }
            let stale = model.searchTask
            model.openDeepLink(.meeting(id: 42, offsetMS: 60_321, chunkID: nil, isoTimeMS: nil))
            await model.meetingTask?.value
            data.release("delayed", SearchPage(results: data.state.withLock { $0.recents }))
            await stale?.value
            await model.windowTask?.value
            #expect(model.meeting?.id == 42)
            #expect(model.playback?.positionMS == 1_060_321)
            #expect(model.playheadMS == 1_060_321)
            #expect(model.selectedChunk == 1)
            #expect(model.activeWord == nil)
        }
    }

    @Test func explicitChunkWinsOverConcurrentWordsAndMissingChunkDoesNotResetPlayback() async throws {
        let data = overlappingTurns()
        try await withModel(data) { model in
            model.openDeepLink(.meeting(id: 42, offsetMS: nil, chunkID: 102, isoTimeMS: nil))
            await model.meetingTask?.value
            #expect(model.playheadMS == 1_060_016)
            #expect(model.selectedChunk == 1)
            #expect(model.activeWord == nil)
            model.openDeepLink(.meeting(id: 42, offsetMS: nil, chunkID: 999, isoTimeMS: nil))
            await model.meetingTask?.value
            #expect(model.toast == "Transcript segment unavailable")
            #expect(model.playheadMS == 1_060_016)
            #expect(model.selectedChunk == 1)
            #expect(model.playback?.isPlaying == false)
        }
    }

    @Test func pasteAndReturnOpensOnlyValidLocalLinksWithoutRunningASearchOrPlaying() async throws {
        let data = overlappingTurns()
        try await withModel(data) { model in
            model.setLayoutMode(.screen)
            model.setQuery("  recalld://meeting/42?t=60321&chunk=102  ")
            #expect(model.meeting == nil)
            #expect(model.handle(.enter))
            await model.meetingTask?.value
            await model.searchTask?.value
            await model.windowTask?.value
            #expect(model.query.isEmpty)
            #expect(model.layoutMode == .split)
            #expect(model.meeting?.id == 42)
            #expect(model.playheadMS == 1_060_321)
            #expect(model.selectedChunk == 1)
            #expect(model.playback?.isPlaying == false)
            #expect(model.actions == nil)
            for invalid in ["recalld://meeting/42?autoplay=1", "recalld-dev://meeting/42"] {
                model.setQuery(invalid)
                #expect(model.handle(.open))
                #expect(model.toast == "Invalid link for this Recalld app")
                #expect(model.playheadMS == 1_060_321)
                #expect(model.playback?.isPlaying == false)
            }
            #expect(data.state.withLock { $0.searchRequests.isEmpty })
        }
    }

    @Test func boundsAndSimultaneousTurnsPreserveTheRequestedInstant() async throws {
        let data = overlappingTurns()
        let detail = try #require(try await data.meeting(id: 42))
        let mic = try #require(detail.linkTarget(offsetMS: 60_016, chunkID: 101, isoTimeMS: nil))
        #expect(mic.chunk == 0 && mic.timeMS == 1_060_016)
        #expect(mic.word == WordRef(chunk: 0, word: 0))
        let middle = try #require(detail.linkTarget(offsetMS: nil, chunkID: nil, isoTimeMS: 1_070_500))
        #expect(middle.chunk == 1 && middle.timeMS == 1_070_500)
        #expect(detail.linkTarget(offsetMS: 1_000, chunkID: 102, isoTimeMS: nil) == nil)
        let end = try #require(detail.linkTarget(offsetMS: .max, chunkID: nil, isoTimeMS: nil))
        #expect(end.clamped && end.timeMS == detail.endMS && end.chunk == nil)
    }

    @Test func frameLinksWorkBeforeAnyMomentHasBeenLoadedAndLoseToNewerNavigation() async throws {
        let data = overlappingTurns()
        try await withModel(data) { model in
            model.activate()
            model.openDeepLink(.frame(id: 22))
            await model.meetingTask?.value
            await model.searchTask?.value
            await model.windowTask?.value
            #expect(model.currentMoment?.id == 22)
            data.holdWindows()
            model.openDeepLink(.frame(id: 60))
            let previous = model.meetingTask
            try await eventually { data.state.withLock { !$0.windowWaiters.isEmpty } }
            model.openDeepLink(.meeting(id: 42, offsetMS: 60_016, chunkID: nil, isoTimeMS: nil))
            data.releaseWindows()
            await previous?.value
            await model.meetingTask?.value
            await model.windowTask?.value
            #expect(model.meeting?.id == 42 && model.currentMoment?.id == 31)
            #expect(model.playheadMS == 1_060_016)
            #expect(model.playback?.isPlaying == false)
        }
    }

    @Test func firstLayoutScrollsToTheLinkedTurn() throws {
        let rows: [TranscriptChunk] = (0..<40).map { index in
            let start = Int64(index) * 3_000
            return TranscriptChunk(
                id: Int64(index + 1), audioSegmentID: nil, startMS: start, endMS: start + 2_800,
                channel: "system", speaker: "Speaker 1", language: "en", text: "Synthetic line \(index)")
        }
        let player = MeetingPlayerView(frame: .zero)
        player.show(MeetingDetail(id: 42, title: "Fixture", startMS: 0, endMS: 120_000, chunks: rows))
        player.update(positionMS: 90_000, playing: false, rate: 1, hasAudio: true, activeWord: nil, selectedChunk: 30)
        player.frame = CGRect(x: 0, y: 0, width: 460, height: 350)
        player.layoutSubtreeIfNeeded()
        let scroll = try #require(player.subviews.compactMap { $0 as? NSScrollView }.first)
        let text = try #require(scroll.documentView as? NSTextView)
        let container = try #require(text.textContainer)
        let manager = try #require(text.layoutManager)
        let glyphs = manager.glyphRange(forCharacterRange: player.transcript.ranges[30], actualCharacterRange: nil)
        let bounds = manager.boundingRect(forGlyphRange: glyphs, in: container)
        #expect(scroll.documentVisibleRect.intersects(bounds))
        #expect(text.accessibilityHelp()?.contains("1:30") == true)
    }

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
