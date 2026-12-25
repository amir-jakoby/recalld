import Foundation
import GRDB
import RecalldCore
import RecalldMedia
import RecalldTestKit
import Testing

@testable import RecalldCapture

private struct GraceIndexingState: Codable, Equatable {
    var event = "Init"
    var active = false, guardBlocked = false, extCall = false
    var indexWhilePaused = false, autoTranscribe = true, manual = false
    var signal = "idle", meeting = "none", grace = "idle", callPoller = "off"
    var meetingGen = 0, graceGen = 0, pendingAud = 0
    var picEnabled = false, audEnabled = false, forceAud = false
    var audRunning = false, picRunning = false
}

/// Deterministic barrier observer that suspends `finishGraceWindow()` across an actor reentrancy
/// window so tests can interleave `.input(...)` and prove stale observations are discarded.
private actor BarrierMeetingContext: MeetingContextObserving {
    private var openResult = false
    private var entered: CheckedContinuation<Void, Never>?
    private var releases: [CheckedContinuation<Void, Never>] = []
    private var armed = false

    func arm(callWindowOpen: Bool) {
        openResult = callWindowOpen
        armed = true
    }

    func waitUntilObserving() async {
        if !releases.isEmpty { return }
        await withCheckedContinuation { entered = $0 }
    }

    func finishObserving() {
        armed = false
        let waiting = releases
        releases.removeAll()
        for cont in waiting { cont.resume() }
    }

    func observe(pid: pid_t, bundle: String, at nowMS: Int64) async -> MeetingContextSnapshot? {
        if armed {
            await withCheckedContinuation { cont in
                releases.append(cont)
                entered?.resume()
                entered = nil
            }
        }
        return MeetingContextSnapshot(
            title: "Sync", activeSpeaker: nil, calendarUID: nil, calendarAttendees: [],
            callWindowOpen: openResult)
    }
}

struct DSTMeetingGraceTests {
    @Test func exportMeetingGraceAndIndexingTrace() async throws {
        let observer = BarrierMeetingContext()
        let test = try ReplaySession(
            meetingContext: observer, meetingGraceWindow: .milliseconds(30))
        let capture = test.coordinator
        var trace = TraceRecorder<GraceIndexingState>()
        var state = GraceIndexingState()
        trace.record(state)

        func syncGates(_ event: String) {
            state.event = event
            let inCall = state.meeting != "none" || state.extCall
            let canIndex = !state.guardBlocked && (state.active || state.indexWhilePaused)
            state.picEnabled = canIndex && !inCall
            state.audEnabled = canIndex && (!inCall || state.autoTranscribe)
            state.callPoller =
                (state.active && (state.meeting == "zoom" || state.meeting == "teams")) ? state.meeting : "off"
            trace.record(state)
        }

        // 1. Start capture -> detects Zoom meeting -> real MeetingRecorder & Coordinator gates engage.
        try await capture.start()
        try await eventually { await test.system.active }
        state.active = true
        syncGates("StartCapture")

        await test.meetings.send(.input(510, bundle: "us.zoom.xos"))
        try await eventually { await capture.status().meetingID == 1 }
        state.signal = "zoom"
        state.meeting = "zoom"
        state.meetingGen = 1
        syncGates("DetectInput")

        // 2. Idle triggers grace window; arm barrier so observe() suspends, then interleave .input()!
        await observer.arm(callWindowOpen: false)
        await test.meetings.send(.idle)
        state.signal = "idle"
        state.grace = "armed"
        state.graceGen = state.meetingGen
        syncGates("DetectIdle")

        await observer.waitUntilObserving()
        state.event = "BeginGraceObserve"
        state.grace = "observing"
        state.graceGen = state.meetingGen
        trace.record(state)

        // Interleave a Teams call while Zoom's finishGraceWindow() is suspended across await observe().
        // Waiting for meetingBundle == "com.microsoft.teams2" deterministically proves the signal reached
        // MeetingRecorder before we release Zoom's stale observe(open=false).
        await test.meetings.send(.input(510, bundle: "com.microsoft.teams2"))
        try await eventually { await capture.status().meetingBundle == "com.microsoft.teams2" }
        state.signal = "teams"
        state.meeting = "teams"
        state.meetingGen = 2
        syncGates("DetectInput")

        // Release Zoom's suspended observe(open=false) — reentrancy guard MUST discard it and keep Teams open!
        await observer.finishObserving()
        await capture.tick()
        #expect(await capture.status().meetingBundle == "com.microsoft.teams2")
        state.event = "FinishGraceDiscard"
        state.grace = "idle"
        trace.record(state)

        // 3. Real idle -> grace closes cleanly when callWindowOpen == false.
        await observer.arm(callWindowOpen: false)
        await test.meetings.send(.idle)
        state.signal = "idle"
        state.grace = "armed"
        state.graceGen = state.meetingGen
        syncGates("DetectIdle")

        await observer.waitUntilObserving()
        state.event = "BeginGraceObserve"
        state.grace = "observing"
        state.graceGen = state.meetingGen
        trace.record(state)

        await observer.finishObserving()
        try await eventually { await capture.status().meetingID == nil }
        await capture.tick()
        state.grace = "idle"
        state.meeting = "none"
        syncGates("FinishGraceClose")

        // 4. Pause capture, seed a finalized pending audio segment, and prove one-shot Index Now drains it!
        await test.system.send(.samples(tone(.system, start: 0)))
        try await eventually { try test.count("SELECT count(*) FROM audio_segments") >= 1 }
        try await capture.pause()
        state.active = false
        state.signal = "idle"
        state.manual = false
        state.meeting = "none"
        state.grace = "idle"
        syncGates("PauseCapture")

        // Ensure there is a pending finalized audio segment while paused.
        let pendingBefore = try test.count(
            "SELECT count(*) FROM audio_segments WHERE asr_status='pending' AND status='finalized'")
        if pendingBefore == 0 {
            try await test.store.pool.write { db in
                try db.execute(
                    sql:
                        "UPDATE audio_segments SET asr_status='pending', status='finalized', ended_at_ms=started_at_ms+1000"
                )
            }
        }
        state.event = "ArriveAudio"
        state.pendingAud = 1
        trace.record(state)

        await capture.indexNow()
        state.event = "ForceIndexNow"
        state.forceAud = true
        trace.record(state)

        state.event = "StartAud"
        state.audRunning = true
        trace.record(state)

        await capture.waitForIndexing()
        try await eventually {
            try test.count("SELECT count(*) FROM audio_segments WHERE asr_status='done'") >= 1
        }
        state.event = "FinishAud"
        state.audRunning = false
        state.pendingAud = 0
        state.forceAud = false
        trace.record(state)

        try await capture.stop()
        let root = ProcessInfo.processInfo.environment["RECALLD_DST_TRACE_DIR"].map { URL(filePath: $0) }
        try trace.export("MeetingGraceAndIndexing", to: root ?? test.store.paths.home)
    }
}
