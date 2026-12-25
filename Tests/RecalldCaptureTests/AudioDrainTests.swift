import Foundation
import GRDB
import RecalldCore
import RecalldMedia
import Testing

@testable import RecalldCapture

private actor SuspendedRelease: MeetingTranscribing {
    var waiting: CheckedContinuation<Void, Never>?
    private var first = true

    func releaseMemory() async {
        guard first else { return }
        first = false
        await withCheckedContinuation { waiting = $0 }
    }

    func resume() {
        waiting?.resume()
        waiting = nil
    }

    func utterances(_ chunk: AudioChunk, mode: MeetingLanguageMode) async throws -> [TranscribedUtterance] { [] }
}

struct AudioDrainTests {
    @Test func onlyDigitalZeroIsSuppressedAndParkedRewindAgesOut() async throws {
        let store = try captureStore()
        let clock = ReplayClock()
        let system = ReplayFeed<AudioCaptureEvent>()
        let mic = ReplayFeed<AudioCaptureEvent>()
        let recorder = MeetingRecorder(
            store: store, clock: clock, writer: AudioChunkWriter(store: store, encoding: .pcm),
            indexer: ArchiveIndexer(store: store, frames: LiveFrameRing(), ocr: ReplayOCR(), speech: ReplaySpeech()),
            system: system, microphone: mic)
        try await recorder.start(exclusions: CaptureExclusions())
        try await eventually { await system.active }

        func send(_ level: Float) async {
            let block = PCMBlock(
                channel: .system, sampleRate: 16_000, timeMS: clock.nowMS, monotonicNS: clock.monotonicNS,
                samples: Array(repeating: level, count: 16_000))
            await system.send(.samples(block))
            clock.advance(1000)
        }
        await send(0)
        await send(0.000001)
        await send(0)
        await system.send(.systemIdle)
        await system.send(.silent(true))
        try await eventually { await recorder.health.silent }
        let ambient = try await store.pool.read { db in
            try Int64.fetchAll(db, sql: "SELECT started_at_ms FROM audio_segments WHERE status='finalized'")
        }
        #expect(ambient == [11_000])
        clock.advance(1000)
        let recent = await recorder.snapshotSystemRewind(seconds: 3).samples
        #expect(recent.count == 48_000)
        #expect(recent.first == 0.000001)
        #expect(recent.last == 0)
        clock.advance(51_000)
        let expired = await recorder.snapshotSystemRewind().samples
        #expect(expired.allSatisfy { $0 == 0 })

        try await recorder.setManual(true)
        await send(0)
        await system.send(.silent(false))
        try await eventually { await !recorder.health.silent }
        try await recorder.stop()
        let count = try await store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM audio_segments WHERE meeting_id IS NOT NULL")
        }
        #expect(count == 1)
        #expect(await recorder.snapshotSystemRewind().samples.isEmpty)
    }

    @Test func segmentSealedDuringModelReleaseIsConsumedWithoutATimerTick() async throws {
        let store = try captureStore()
        let speech = SuspendedRelease()
        let indexer = ArchiveIndexer(store: store, frames: LiveFrameRing(), ocr: ReplayOCR(), speech: speech)
        await indexer.setEnabled(true, pictures: false)
        try await eventually { await speech.waiting != nil }
        let writer = AudioChunkWriter(store: store, encoding: .pcm)
        try await writer.append(tone(.system, start: 0), meetingID: nil)
        try await writer.seal()
        await indexer.scheduleAudio()
        await speech.resume()
        await indexer.waitUntilIdle()
        let done = try await store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM audio_segments WHERE asr_status='done'")
        }
        #expect(done == 1)
        await indexer.setEnabled(false)
    }
}
