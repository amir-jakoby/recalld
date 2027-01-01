import Foundation
import Synchronization
import Testing

@testable import RecalldCapture

struct CallIndicatorTests {
    private func waitFor(at location: SourceLocation = #_sourceLocation, _ check: () async throws -> Bool) async throws
    {
        do {
            try await eventually(check)
        } catch {
            Issue.record("Expected recording transition did not arrive", sourceLocation: location)
            throw error
        }
    }

    @Test func callIndicatorFollowsWrittenAudioAcrossRoutesAndCalls() async throws {
        let replay = try ReplaySession()
        let capture = replay.coordinator
        let stream = await capture.meetingRecordingUpdates()
        let states = Mutex<[Bool]>([])
        let observer = Task {
            for await flag in stream { states.withLock { $0.append(flag) } }
        }
        defer { observer.cancel() }
        func expectStates(_ expected: [Bool], at location: SourceLocation = #_sourceLocation) async throws {
            try await waitFor(at: location) { states.withLock { $0 == expected } }
        }

        try await expectStates([false])
        try await capture.start()
        try await waitFor { await replay.system.active }
        await replay.system.send(.samples(tone(.system, start: 0)))
        try await waitFor { try replay.count("SELECT count(*) FROM audio_segments WHERE meeting_id IS NULL") == 1 }
        await replay.meetings.send(.input(510, bundle: "us.zoom.xos"))
        try await waitFor { await replay.mic.active }
        // An open meeting and a granted mic do not prove an audio write.
        await replay.mic.send(.samples(tone(.mic, start: 1000, rate: 4000)))
        try await waitFor { await capture.status().lastError == "audio_write_failed" }
        try await expectStates([false])
        await replay.mic.send(.samples(tone(.mic, start: 1000)))
        try await expectStates([false, true])
        await replay.system.send(.samples(tone(.system, start: 1000)))
        // The writer opens a database row before the first append finishes.
        // A subsequent event from the same stream fences the successful write.
        await replay.system.send(.silent(true))
        try await waitFor { await capture.status().audioSilent }
        try await waitFor {
            try replay.count("SELECT count(*) FROM audio_segments WHERE meeting_id IS NOT NULL AND status='open'") == 2
        }
        // Losing one input must not hide the other. Use a second event on the
        // same feed as a barrier before invalidating the remaining input.
        await replay.system.send(.routeChanged)
        await replay.system.send(.silent(false))
        try await waitFor { await !capture.status().audioSilent }
        try await expectStates([false, true])
        await replay.mic.send(.unavailable)
        try await expectStates([false, true, false])
        await replay.system.send(.samples(tone(.system, start: 2000)))
        try await expectStates([false, true, false, true])
        await replay.meetings.send(.idle)
        try await waitFor { await capture.status().meetingID == nil }
        try await expectStates([false, true, false, true, false])
        try await capture.setManualMicrophone(true)
        try await waitFor { await replay.mic.active }
        let silence = PCMBlock(
            channel: .mic, sampleRate: 16000, timeMS: 13000, monotonicNS: 3_000_000_000,
            samples: Array(repeating: 0, count: 1600))
        await replay.mic.send(.samples(silence))
        try await expectStates([false, true, false, true, false, true])
        try await capture.stop()
        try await expectStates([false, true, false, true, false, true, false])
    }

    @Test func callIndicatorRestoresCurrentStateAndClearsAfterWriteFailure() async throws {
        let replay = try ReplaySession()
        let capture = replay.coordinator
        try await capture.start()
        try await capture.setManualMicrophone(true)
        try await waitFor { await replay.system.active }
        await replay.system.send(.samples(tone(.system, start: 0)))
        await replay.system.send(.silent(true))
        try await waitFor { await capture.status().audioSilent }
        var first = await capture.meetingRecordingUpdates().makeAsyncIterator()
        let active = await first.next()
        #expect(active == true)
        var next = await capture.meetingRecordingUpdates().makeAsyncIterator()
        let initial = await next.next()
        #expect(initial == true)
        let finished = await first.next()
        #expect(finished == nil)
        await replay.system.send(.samples(tone(.system, start: 2000, rate: 4000)))
        try await waitFor { await capture.status().lastError == "audio_write_failed" }
        var current = await capture.meetingRecordingUpdates().makeAsyncIterator()
        let stopped = await current.next()
        #expect(stopped == false)
        try await capture.stop()
    }
}
