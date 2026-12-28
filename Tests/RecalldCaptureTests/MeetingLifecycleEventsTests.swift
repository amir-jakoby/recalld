import Foundation
import GRDB
import RecalldCore
import RecalldMedia
import Synchronization
import Testing

@testable import RecalldCapture

/// Scriptable context observer that verifies calendar match pinning & attendee email persistence.
private final class ScriptedContextObserver: MeetingContextObserving, Sendable {
    let snapshots: Mutex<[MeetingContextSnapshot]>
    let pinnedArgs = Mutex<[String?]>([])

    init(_ items: [MeetingContextSnapshot]) {
        self.snapshots = Mutex(items)
    }

    func observe(pid: pid_t, bundle: String, at nowMS: Int64) async -> MeetingContextSnapshot? {
        await observe(pid: pid, bundle: bundle, at: nowMS, pinnedCalendarUID: nil)
    }

    func observe(pid: pid_t, bundle: String, at nowMS: Int64, pinnedCalendarUID: String?) async
        -> MeetingContextSnapshot?
    {
        pinnedArgs.withLock { $0.append(pinnedCalendarUID) }
        return snapshots.withLock { list in
            guard !list.isEmpty else { return nil }
            return list.count == 1 ? list[0] : list.removeFirst()
        }
    }
}

struct MeetingLifecycleEventsTests {
    @Test func calendarPinningBlocksBackToBackInviteeLeakAndPersistsEmails() async throws {
        let observer = ScriptedContextObserver([
            // Initial poll matches the active call ("Q4 Planning") with Dana's email.
            MeetingContextSnapshot(
                title: "Q4 Planning",
                calendarUID: "cal-q4",
                calendarAttendeeDetails: [CalendarAttendee(name: "Dana Cohen", email: "dana@example.com")],
                participants: ["Dana Cohen"],
                callWindowOpen: true),
            // Next poll returns a back-to-back call ("1:1 With Alex") starting in <5 min.
            // MeetingRecorder must ignore the foreign calendar event completely!
            MeetingContextSnapshot(
                title: "1:1 With Alex",
                calendarUID: "cal-next",
                calendarAttendeeDetails: [CalendarAttendee(name: "Alex Wrong", email: "alex@wrong.example")],
                participants: ["Dana Cohen"],
                callWindowOpen: true),
        ])

        let store = try captureStore()
        let clock = ReplayClock()
        let indexer = ArchiveIndexer(
            store: store, frames: LiveFrameRing(), ocr: ReplayOCR(), speech: ReplaySpeech())
        let recorder = MeetingRecorder(
            store: store, clock: clock, writer: AudioChunkWriter(store: store, encoding: .pcm), indexer: indexer,
            system: ReplayFeed<AudioCaptureEvent>(), microphone: ReplayFeed<AudioCaptureEvent>(),
            contextObserver: observer, graceWindow: .zero, pollInterval: .milliseconds(25))

        try await recorder.start(exclusions: CaptureExclusions())
        try await recorder.detect(.input(42, bundle: "us.zoom.xos"))
        try await eventually { observer.pinnedArgs.withLock { $0.count >= 2 } }
        try await recorder.detect(.idle)
        try await recorder.stop()

        // Second poll must have received the pinned calendar UID.
        let seenPinned = observer.pinnedArgs.withLock { $0 }
        #expect(seenPinned.first == .some(nil))
        #expect(seenPinned.dropFirst().contains("cal-q4"))

        try await store.pool.read { db in
            let row = try #require(try Row.fetchOne(db, sql: "SELECT title, calendar_uid FROM meetings WHERE id=1"))
            #expect(row["title"] as String? == "Q4 Planning")
            #expect(row["calendar_uid"] as String? == "cal-q4")

            let people = try Row.fetchAll(
                db, sql: "SELECT display_name, email, invited, in_call FROM meeting_participants WHERE meeting_id=1")
            #expect(people.count == 1)
            #expect(people[0]["display_name"] as String? == "Dana Cohen")
            #expect(people[0]["email"] as String? == "dana@example.com")
            #expect((people[0]["invited"] as Int?) == 1)
            #expect((people[0]["in_call"] as Int?) == 1)
        }
    }

    @Test func lockInterruptionReopensSameMeetingWithinWindowAndSettlesAfterExpiry() async throws {
        let store = try captureStore()
        let clock = ReplayClock()
        let meetings = ReplayFeed<MeetingSignal>()
        let system = ReplayFeed<AudioCaptureEvent>()
        let mic = ReplayFeed<AudioCaptureEvent>()
        let speech = ReplaySpeech()
        let coordinator = CaptureCoordinator(
            store: store, environment: clock, lifecycle: ReplayFeed<CaptureLifecycleEvent>(),
            visual: ReplayFeed<CapturedFrame>(), ax: ReplayAX(), system: system, mic: mic,
            meetings: meetings, ocr: ReplayOCR(), transcriber: speech,
            meetingReopenWindow: .seconds(600),
            audioWriter: AudioChunkWriter(store: store, encoding: .pcm))

        try await coordinator.start()
        await meetings.send(.input(101, bundle: "us.zoom.xos"))
        try await eventually { await coordinator.status().meetingID == 1 }

        // Screen lock interrupts the call without emitting `meeting_ended`.
        await coordinator.handle(.lock)
        try await eventually { await coordinator.status().meetingID == nil }
        try await store.pool.read { db in
            let reason = try String.fetchOne(db, sql: "SELECT end_reason FROM meetings WHERE id=1")
            let endedEvents = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM meeting_events WHERE meeting_id=1 AND event='meeting_ended'")
            #expect(reason == "interrupted")
            #expect(endedEvents == 0)
        }

        // Unlock 2 minutes later and resume same Zoom bundle -> must reopen meeting #1!
        clock.advance(120_000)
        await coordinator.handle(.unlock)
        try await eventually { await meetings.active }
        await meetings.send(.input(101, bundle: "us.zoom.xos"))
        try await eventually { await coordinator.status().meetingID == 1 }
        try await store.pool.read { db in
            let meetingCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM meetings")
            let startedEvents = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM meeting_events WHERE event='meeting_started'")
            let reason = try String.fetchOne(db, sql: "SELECT end_reason FROM meetings WHERE id=1")
            #expect(meetingCount == 1)
            #expect(startedEvents == 1)
            #expect(reason == nil)
        }

        // Lock again and let the 10-minute reopen window expire -> tick settles `meeting_ended`!
        await coordinator.handle(.lock)
        try await eventually { await coordinator.status().meetingID == nil }
        clock.advance(601_000)
        await coordinator.tick()
        try await store.pool.read { db in
            let endedEvents = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM meeting_events WHERE meeting_id=1 AND event='meeting_ended'")
            #expect(endedEvents == 1)
        }
        try await coordinator.stop()
    }

    @Test func missingSpeakerKitDoesNotBlockTranscriptReadyAndNormalCloseEmitsEvents() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        try await capture.start()

        await test.meetings.send(.input(77, bundle: "us.zoom.xos"))
        try await eventually { await capture.status().meetingID == 1 }
        try await eventually { await test.mic.active }
        await test.mic.send(.samples(tone(.mic, start: test.clock.nowMS, ms: 2000)))
        try await eventually {
            try test.count("SELECT count(*) FROM audio_segments WHERE meeting_id=1 AND channel='mic'") == 1
        }
        test.clock.advance(5000)
        await test.meetings.send(.idle)
        try await eventually {
            try test.count("SELECT count(*) FROM meeting_events WHERE meeting_id=1 AND event='transcript_ready'") == 1
        }
        await capture.waitForIndexing()

        try await test.store.pool.read { db in
            let events = try String.fetchAll(
                db, sql: "SELECT event FROM meeting_events WHERE meeting_id=1 ORDER BY seq ASC")
            let state = try String.fetchOne(db, sql: "SELECT transcript_state FROM meetings WHERE id=1")
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_revision FROM meetings WHERE id=1")
            let speech = try Int64.fetchOne(db, sql: "SELECT speech_ms FROM meetings WHERE id=1") ?? 0
            #expect(events == ["meeting_started", "meeting_ended", "transcript_ready"])
            #expect(state == "ready")
            #expect(rev == 1)
            #expect(speech > 0)
        }
        try await capture.stop()
    }
}
