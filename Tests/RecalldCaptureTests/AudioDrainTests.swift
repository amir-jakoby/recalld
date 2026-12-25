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
