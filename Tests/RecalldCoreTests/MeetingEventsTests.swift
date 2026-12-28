import Foundation
import GRDB
import RecalldCore
import Testing

@Suite struct MeetingEventsTests {
    private let home = RecalldPaths.testScratch("meeting-events-\(UUID().uuidString)")
    private let store: DatabaseStore

    init() throws {
        store = try DatabaseStore(RecalldPaths(home: home), readOnly: false)
    }

    @Test func speechMSComputesExactIntervalUnionWithoutDoubleCountingOverlap() {
        // Simultaneous mic + system tracks totaling 18s raw cover only 13s of wall speech.
        let intervals: [(Int64, Int64)] = [
            (1_000, 10_000),  // 9s
            (5_000, 14_000),  // 9s overlapping by 5s -> union [1_000, 14_000] = 13s
        ]
        #expect(MeetingEvents.computeSpeechMS(intervals) == 13_000)
        #expect(MeetingEvents.computeSpeechMS([(100, 500), (800, 1200), (500, 700)]) == 1_000)
        #expect(MeetingEvents.computeSpeechMS([(500, 500), (900, 400)]) == 0)
    }

    @Test func deepLinkParsingHandlesMeetingsOffsetsChunksISOTimeFramesAndValidation() {
        #expect(MeetingDeepLink.meetingURL(id: 42) == "recalld://meeting/42")
        #expect(MeetingDeepLink.meetingURL(id: 42, offsetMS: 842_000) == "recalld://meeting/42?t=842000")
        #expect(MeetingDeepLink.meetingURL(id: 42, chunkID: 99) == "recalld://meeting/42?chunk=99")
        #expect(MeetingDeepLink.frameURL(id: 77) == "recalld://frame/77")

        #expect(
            MeetingDeepLink.parse(URL(string: "recalld://meeting/42?t=842000")!)
                == .meeting(id: 42, offsetMS: 842_000, chunkID: nil, isoTimeMS: nil))
        #expect(
            MeetingDeepLink.parse(URL(string: "recalld-dev://meeting/42?chunk=9912")!)
                == .meeting(id: 42, offsetMS: nil, chunkID: 9912, isoTimeMS: nil))
        #expect(
            MeetingDeepLink.parse(URL(string: "recalld://meeting/42?t=2026-12-28T09:00:00Z")!)
                == .meeting(
                    id: 42, offsetMS: nil, chunkID: nil,
                    isoTimeMS: try? Timestamp.parse("2026-12-28T09:00:00Z")))
        #expect(MeetingDeepLink.parse(URL(string: "recalld://frame/918273")!) == .frame(id: 918273))

        // Reject malformed, negative, unknown schemes, or extra parameters.
        for bad in [
            "https://meeting/42",
            "recalld://meeting/0",
            "recalld://meeting/-5",
            "recalld://meeting/42?t=-1",
            "recalld://meeting/42?t=notadate",
            "recalld://meeting/42?chunk=0",
            "recalld://meeting/42?autoplay=1",
            "recalld://frame/10?t=5",
            "recalld://unknown/10",
        ] {
            #expect(MeetingDeepLink.parse(URL(string: bad)!) == nil, "Expected nil for \(bad)")
        }
    }

    @Test func lifecyclePublicationRevisionDigestCheckpointsAndRevisionPinning() throws {
        let base: Int64 = 1_760_000_000_000
        let meetingID: Int64 = try store.pool.write { [paths = store.paths] db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(started_at_ms, ended_at_ms, title, source_bundle_id, language_mode, calendar_uid)
                    VALUES (?, NULL, 'Architecture Sync', 'us.zoom.xos', 'auto', 'cal-event-123')
                    """, arguments: [base])
            let id = db.lastInsertedRowID
            try MeetingEvents.recordStarted(db, paths: paths, meetingID: id, atMS: base)
            try MeetingEvents.upsertParticipant(
                db, meetingID: id, displayName: "Dana Cohen", email: "Dana@Example.com", invited: true, inCall: false)
            try MeetingEvents.upsertParticipant(
                db, meetingID: id, displayName: "Dana Cohen", email: nil, invited: false, inCall: true)
            try MeetingEvents.upsertParticipant(
                db, meetingID: id, displayName: "Ron Levi", email: "ron@example.com", invited: true, inCall: false)
            try db.execute(
                sql: """
                    INSERT INTO audio_segments(meeting_id, channel, file_rel_path, status, sample_rate_hz,
                        started_at_ms, ended_at_ms, monotonic_start_ns, byte_size, asr_status)
                    VALUES (?, 'system', 'a1.m4a', 'finalized', 16000, ?, ?, 1, 1024, 'done')
                    """, arguments: [id, base, base + 60_000])
            let segID = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO transcript_chunks(meeting_id, audio_segment_id, audio_offset_ms, started_at_ms,
                        ended_at_ms, published_seq, channel, speaker_label, language, engine, text)
                    VALUES (?, ?, 5000, ?, ?, ?, 'system', 'Speaker 1', 'en', 'whisperkit_en_turbo',
                        'We decided to ship v10 on Monday')
                    """, arguments: [id, segID, base + 5_000, base + 25_000, try ArchiveIngest.nextSequence(db)])
            try db.execute(
                sql: "UPDATE meetings SET ended_at_ms = ? WHERE id = ?", arguments: [base + 60_000, id])
            try MeetingEvents.recordEnded(
                db, paths: paths, meetingID: id, atMS: base + 60_000, interrupted: false)
            let rev1 = try MeetingEvents.publishReadyIfChanged(
                db, paths: paths, meetingID: id, nowMS: base + 70_000)
            #expect(rev1 == 1)
            // Identical re-check must NOT bump revision.
            let noop = try MeetingEvents.publishReadyIfChanged(
                db, paths: paths, meetingID: id, nowMS: base + 75_000)
            #expect(noop == nil)
            return id
        }

        // Signal file must exist and hold the latest sequence number.
        let signalText = try String(contentsOf: store.paths.meetingSignal, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(Int64(signalText) == 3)

        let service = SearchService(store: store)
        let eventsResp = try service.call(.meetingEvents, ["after": .string("beginning")])
        let items = try #require(eventsResp["items"]?.array)
        #expect(items.count == 3)
        #expect(items.map { $0.object?["event"]?.string } == ["meeting_started", "meeting_ended", "transcript_ready"])
        // Never leak titles or names in the event feed.
        let serialized = String(decoding: try encoded(eventsResp), as: UTF8.self)
        #expect(!serialized.contains("Architecture Sync"))
        #expect(!serialized.contains("Dana Cohen"))
        #expect(!serialized.contains("ship v10"))

        let checkpoint1 = try #require(eventsResp["checkpoint"]?.string)
        // Resuming from checkpoint1 returns zero items AND still includes a durable checkpoint.
        let emptyResp = try service.call(.meetingEvents, ["after": .string(checkpoint1)])
        #expect(emptyResp["items"]?.array?.isEmpty == true)
        #expect(emptyResp["checkpoint"]?.string == checkpoint1)

        // Changing filters against an existing checkpoint must fail closed with CURSOR_EXPIRED.
        #expect(throws: ArchiveError.expired) {
            _ = try service.call(
                .meetingEvents, ["after": .string(checkpoint1), "events": .array([.string("transcript_ready")])])
        }

        // Transcript reads include offset_ms, moment_url, transcript_revision, and honor if_revision.
        let transcriptResp = try service.call(.transcript, ["meeting_id": .int(meetingID), "if_revision": .int(1)])
        let chunk = try #require(transcriptResp["items"]?.array?.first?.object)
        #expect(chunk["offset_ms"] == .int(5_000))
        #expect(chunk["moment_url"] == .string("recalld://meeting/\(meetingID)?t=5000"))
        #expect(chunk["transcript_revision"] == .int(1))

        // Brief exposes structured people with email + invited/in_call provenance (without clobbering).
        let briefResp = try service.call(.meetingBrief, ["meeting_id": .int(meetingID)])
        let briefItem = try #require(briefResp["items"]?.array?.first?.object)
        #expect(briefItem["calendar_event_id"] == .string("cal-event-123"))
        #expect(briefItem["meeting_url"] == .string("recalld://meeting/\(meetingID)"))
        let people = try #require(briefItem["people"]?.array)
        let dana = try #require(people.first { $0.object?["name"] == .string("Dana Cohen") }?.object)
        #expect(dana["email"] == .string("dana@example.com"))
        #expect(dana["invited"] == .bool(true))
        #expect(dana["in_call"] == .bool(true))

        // Mutating speaker label bumps revision to 2, invalidates if_revision=1, and delivers 1 new event.
        try store.pool.write { [paths = store.paths] db in
            try db.execute(
                sql: "UPDATE transcript_chunks SET speaker_label = 'Dana Cohen' WHERE meeting_id = ?",
                arguments: [meetingID])
            let rev2 = try MeetingEvents.publishReadyIfChanged(
                db, paths: paths, meetingID: meetingID, nowMS: base + 90_000)
            #expect(rev2 == 2)
        }
        #expect(throws: ArchiveError.revisionChanged) {
            _ = try service.call(.transcript, ["meeting_id": .int(meetingID), "if_revision": .int(1)])
        }
        let delta = try service.call(.meetingEvents, ["after": .string(checkpoint1)])
        let deltaItems = try #require(delta["items"]?.array)
        #expect(deltaItems.count == 1)
        #expect(deltaItems[0].object?["event"] == .string("transcript_ready"))
        #expect(deltaItems[0].object?["revision"] == .int(2))

        // Event retention pruning advances floor_seq and expires older checkpoints.
        try store.pool.write { db in
            let pruned = try MeetingEvents.pruneOldEvents(db, nowMS: base + 120 * 86_400_000)
            #expect(pruned == 4)
        }
        #expect(throws: ArchiveError.expired) {
            _ = try service.call(.meetingEvents, ["after": .string(checkpoint1)])
        }
    }

    @Test func transcriptRetentionMarksMeetingExpiredAndBlocksFuturePublication() throws {
        let oldTime: Int64 = 1_700_000_000_000
        let now: Int64 = oldTime + 10 * 86_400_000
        let meetingID: Int64 = try store.pool.write { [paths = store.paths] db in
            try db.execute(
                sql: "UPDATE retention_policies SET max_age_days = 5 WHERE tier = 'transcripts'")
            try db.execute(
                sql: """
                    INSERT INTO meetings(started_at_ms, ended_at_ms, title, source_bundle_id)
                    VALUES (?, ?, 'Old Call', 'us.zoom.xos')
                    """, arguments: [oldTime, oldTime + 60_000])
            let id = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO transcript_chunks(meeting_id, audio_offset_ms, started_at_ms, ended_at_ms,
                        published_seq, channel, speaker_label, language, engine, text)
                    VALUES (?, 0, ?, ?, ?, 'mic', 'me', 'en', 'whisperkit_en_turbo', 'Old transcript text')
                    """, arguments: [id, oldTime, oldTime + 10_000, try ArchiveIngest.nextSequence(db)])
            try MeetingEvents.publishReadyIfChanged(db, paths: paths, meetingID: id, nowMS: oldTime + 65_000)
            return id
        }
        try RetentionWorker(store: store).run(freeBytes: 50 * RetentionWorker.gib, now: now)
        try store.pool.write { [paths = store.paths] db in
            let state = try String.fetchOne(
                db, sql: "SELECT transcript_state FROM meetings WHERE id = ?", arguments: [meetingID])
            #expect(state == "expired")
            let republished = try MeetingEvents.publishReadyIfChanged(
                db, paths: paths, meetingID: meetingID, nowMS: now)
            #expect(republished == nil)
        }
    }
}
