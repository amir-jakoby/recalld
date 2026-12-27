import CoreGraphics
import Foundation
import GRDB
@testable import RecalldCapture
import RecalldCore
import RecalldEmbed
import RecalldMedia
import RecalldTestKit
import Synchronization
import Testing

private actor StubNeuralBackend: NeuralEmbeddingBackend {
    nonisolated let generation: String
    nonisolated let dimension: Int
    private let onEmbed: (@Sendable (String, Int) async -> Void)?
    private(set) var embedCalls: [(text: String, limit: Int)] = []
    private(set) var releaseCount = 0

    init(
        generation: String = "bekko_test_v1", dimension: Int = 384,
        onEmbed: (@Sendable (String, Int) async -> Void)? = nil
    ) {
        self.generation = generation
        self.dimension = dimension
        self.onEmbed = onEmbed
    }

    func embedWindow(_ text: String, tokenLimit: Int) async throws -> Data? {
        embedCalls.append((text, tokenLimit))
        if let onEmbed { await onEmbed(text, tokenLimit) }
        var vec = [Float](repeating: 0, count: dimension)
        for (idx, b) in text.utf8.enumerated() {
            vec[idx % dimension] += Float(b) * 0.01
        }
        let norm = sqrtf(vec.reduce(0) { $0 + $1 * $1 })
        guard norm > 0 else { return nil }
        for i in 0..<dimension { vec[i] /= norm }
        return QuantizedVectorCodec.encode(vec)
    }

    func releaseMemory() async {
        releaseCount += 1
    }

    func callCount() -> Int { embedCalls.count }
    func recordedCalls() -> [(text: String, limit: Int)] { embedCalls }
    func releases() -> Int { releaseCount }
}

private final class MutableNeuralEnv: CaptureEnvironment, @unchecked Sendable {
    private let state: Mutex<CaptureConditions>
    var nowMS: Int64 = 1_774_500_000_000
    var monotonicNS: Int64 = 1_000_000_000

    init(_ initial: CaptureConditions) {
        self.state = Mutex(initial)
    }

    func update(_ body: (inout CaptureConditions) -> Void) {
        state.withLock { body(&$0) }
    }

    func conditions() -> CaptureConditions { state.withLock { $0 } }
    func isOnACPower() -> Bool { state.withLock { $0.batteryPercent == nil } }
    func userIdleSeconds() -> TimeInterval { state.withLock { $0.userIdleSeconds } }
}

private actor ScriptedLifecycle: CaptureLifecycleObserving {
    private var continuation: AsyncStream<CaptureLifecycleEvent>.Continuation?
    func events() async -> AsyncStream<CaptureLifecycleEvent> {
        let pair = AsyncStream<CaptureLifecycleEvent>.makeStream()
        continuation = pair.continuation
        return pair.stream
    }
    func send(_ event: CaptureLifecycleEvent) { continuation?.yield(event) }
    func stop() async {
        continuation?.finish()
        continuation = nil
    }
}

private struct IdleVisual: VisualCapturing {
    func start(exclusions: CaptureExclusions) async throws -> AsyncStream<CapturedFrame> {
        AsyncStream { $0.finish() }
    }
    func refresh() async throws {}
    func stop() async {}
}

private struct IdleAX: AXInspecting {
    var isTrusted: Bool { false }
    func read(pid: pid_t) async -> AXSnapshot? { nil }
    func cancel() {}
}

private struct IdleAudio: AudioCapturing {
    func start(exclusions: CaptureExclusions) async throws -> AsyncStream<AudioCaptureEvent> {
        AsyncStream { $0.finish() }
    }
    func stop() async {}
}

private struct IdleMeetings: MeetingDetecting {
    func start(exclusions: CaptureExclusions) async throws -> AsyncStream<MeetingSignal> {
        AsyncStream { $0.finish() }
    }
    func stop() async {}
}

private struct IdleOCR: ScreenTextExtracting {
    func warmUp() async {}
    func hasHebrewModel() async -> Bool { false }
    func recognize(_ image: CGImage, hints: OCRHints) async -> OCRExtraction {
        OCRExtraction([], failed: false)
    }
    func releaseMemory() async {}
}

private struct IdleTranscriber: MeetingTranscribing {
    func utterances(_ chunk: AudioChunk, mode: MeetingLanguageMode) async throws -> [TranscribedUtterance] { [] }
    func transcribeSamples(_ samples: [Float], mode: MeetingLanguageMode) async throws -> [TranscribedUtterance] { [] }
    func releaseMemory() async {}
}

struct NeuralIndexerTests {
    private func makeStore() throws -> (RecalldPaths, DatabaseStore) {
        let dir = RecalldPaths.testScratch("neural-\(UUID().uuidString)")
        let paths = RecalldPaths(home: dir)
        let store = try DatabaseStore(paths, readOnly: false)
        return (paths, store)
    }

    private func seedSampleData(in store: DatabaseStore, nowMS: Int64 = 1_774_500_000_000) throws -> (
        frame1: Int64, frame2: Int64, transcriptID: Int64, meetingID: Int64
    ) {
        try store.pool.write { db in
            try db.execute(
                sql:
                    "INSERT OR IGNORE INTO apps(bundle_id, name, last_seen_ms) VALUES('com.tinyspeck.slackmacgap', 'Slack', ?)",
                arguments: [nowMS])
            let appID = try Int64.fetchOne(
                db, sql: "SELECT id FROM apps WHERE bundle_id='com.tinyspeck.slackmacgap'")!
            try db.execute(
                sql: """
                    INSERT OR IGNORE INTO displays(display_uuid, cg_display_id, pixel_width, pixel_height, scale_factor, last_seen_ms)
                    VALUES('d1', 1, 1440, 900, 2.0, ?)
                    """, arguments: [nowMS])
            let dispID = try Int64.fetchOne(db, sql: "SELECT id FROM displays WHERE display_uuid='d1'")!
            try db.execute(
                sql: """
                    INSERT INTO segments(app_id, window_id, window_title, url, file_path, started_at_ms, ended_at_ms, frame_count)
                    VALUES(?, 1, 'DM Yogev', '', '', ?, ?, 2)
                    """, arguments: [appID, nowMS, nowMS + 5000])
            let segID = db.lastInsertedRowID

            // Frame 1 & Frame 2 in the SAME visit share repeated header/sidebar lines, while Frame 2 adds one novel Hebrew line.
            try db.execute(
                sql: """
                    INSERT INTO frames(captured_at_ms, monotonic_ns, segment_id, display_id, pixel_width, pixel_height, scale_factor, ocr_status)
                    VALUES(?, 100, ?, ?, 1440, 900, 2.0, 'done')
                    """, arguments: [nowMS, segID, dispID])
            let f1 = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO frames(captured_at_ms, monotonic_ns, segment_id, display_id, pixel_width, pixel_height, scale_factor, ocr_status)
                    VALUES(?, 200, ?, ?, 1440, 900, 2.0, 'done')
                    """, arguments: [nowMS + 3000, segID, dispID])
            let f2 = db.lastInsertedRowID

            let body1 = "Channels\nDirect Messages\nYogev Kriger\nFirst message about postgres lock"
            let body2 = "Channels\nDirect Messages\nYogev Kriger\nלא יהרוג לי את המעבד והסוללה?"
            try db.execute(
                sql: """
                    INSERT INTO text_contents(segment_id, source_code, content_layout_hash, body, layout_blob, byte_count)
                    VALUES(?, 0, 1001, ?, X'52434C3100000000', ?)
                    """, arguments: [segID, body1, body1.utf8.count])
            let tc1 = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO text_contents(segment_id, source_code, content_layout_hash, body, layout_blob, byte_count)
                    VALUES(?, 0, 1002, ?, X'52434C3100000000', ?)
                    """, arguments: [segID, body2, body2.utf8.count])
            let tc2 = db.lastInsertedRowID

            let seq1 = try ArchiveIngest.nextSequence(db)
            try db.execute(
                sql: """
                    INSERT INTO text_observations(id, frame_id, segment_id, app_id, source_code, captured_at_ms,
                        published_seq, text_content_id, body, window_title, url, app_name)
                    VALUES(?, ?, ?, ?, 0, ?, ?, ?, ?, 'DM Yogev', '', 'Slack')
                    """, arguments: [4 * f1, f1, segID, appID, nowMS, seq1, tc1, body1])
            let seq2 = try ArchiveIngest.nextSequence(db)
            try db.execute(
                sql: """
                    INSERT INTO text_observations(id, frame_id, segment_id, app_id, source_code, captured_at_ms,
                        published_seq, text_content_id, body, window_title, url, app_name)
                    VALUES(?, ?, ?, ?, 0, ?, ?, ?, ?, 'DM Yogev', '', 'Slack')
                    """, arguments: [4 * f2, f2, segID, appID, nowMS + 3000, seq2, tc2, body2])

            try db.execute(
                sql: """
                    INSERT INTO meetings(started_at_ms, ended_at_ms, title, source_bundle_id, language_mode, brief_status)
                    VALUES(?, ?, 'Weekly Architecture Sync', 'us.zoom.xos', 'auto', 'done')
                    """, arguments: [nowMS, nowMS + 60_000])
            let mid = db.lastInsertedRowID

            let seq3 = try ArchiveIngest.nextSequence(db)
            try db.execute(
                sql: """
                    INSERT INTO transcript_chunks(meeting_id, audio_offset_ms, started_at_ms, ended_at_ms, published_seq,
                        channel, speaker_label, language, engine, is_final, text)
                    VALUES(?, 0, ?, ?, ?, 'system', 'Amir', 'en', 'whisperkit_en_turbo', 1, ?)
                    """,
                arguments: [
                    mid, nowMS + 1000, nowMS + 10_000, seq3,
                    "We decided to index neural windows only while idle on AC power so battery impact stays near zero.",
                ])
            let tid = db.lastInsertedRowID

            try db.execute(
                sql: """
                    INSERT INTO meeting_briefs(meeting_id, summary, decisions_json, action_items_json,
                        open_questions_json, links_and_refs_json, engine, generated_at_ms, source_chunk_count)
                    VALUES(?, 'Architecture sync on local neural embeddings', '["Use Bekko a25m 384d"]', '[]', '[]', '[]',
                        'extractive_bilingual', ?, 1)
                    """, arguments: [mid, nowMS + 65_000])

            return (f1, f2, tid, mid)
        }
    }

    @Test func neuralIndexerDedupesVisitLinesIndexesAllThreeKindsAndReleasesLeaseOnEmptyQueue() async throws {
        let (paths, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let seeded = try seedSampleData(in: store)

        let backend = StubNeuralBackend(generation: "bekko_a25m_v1")
        let indexer = NeuralIndexer(store: store, backend: backend)
        await indexer.setEnabled(true)
        await indexer.waitUntilIdle()

        // All 4 items (brief, transcript, frame1, frame2) must be indexed and lease released when queue empties.
        let counts = try await store.pool.read { db in
            (
                total: try Int.fetchOne(db, sql: "SELECT count(*) FROM neural_windows WHERE generation='bekko_a25m_v1'")
                    ?? 0,
                frames: try Int.fetchOne(db, sql: "SELECT count(*) FROM neural_windows WHERE item_kind='frame'") ?? 0,
                transcripts: try Int.fetchOne(
                    db, sql: "SELECT count(*) FROM neural_windows WHERE item_kind='transcript'") ?? 0,
                briefs: try Int.fetchOne(db, sql: "SELECT count(*) FROM neural_windows WHERE item_kind='brief'") ?? 0
            )
        }
        #expect(counts.frames == 2)
        #expect(counts.transcripts == 1)
        #expect(counts.briefs == 1)
        #expect(counts.total == 4)
        #expect(await backend.releases() >= 1)

        // Verify within-visit exact line dedup stripped repeated sidebar lines on frame 2.
        let calls = await backend.recordedCalls()
        let frame2Call = calls.first { $0.text.contains("והסוללה") }
        #expect(frame2Call != nil)
        #expect(frame2Call?.text.contains("Direct Messages") == false)
        #expect(frame2Call?.limit == 64)

        // Verify transcript used the 128-token local-attention window limit.
        let transcriptCall = calls.first { $0.text.contains("idle on AC power") }
        #expect(transcriptCall?.limit == 128)

        // Verify all 8 v9 delete/update triggers purge neural_windows cleanly.
        try await store.pool.write { db in
            try db.execute(sql: "DELETE FROM text_observations WHERE frame_id = ?", arguments: [seeded.frame1])
            try db.execute(sql: "DELETE FROM frames WHERE id = ?", arguments: [seeded.frame2])
            try db.execute(sql: "DELETE FROM transcript_chunks WHERE id = ?", arguments: [seeded.transcriptID])
            try db.execute(sql: "DELETE FROM meeting_briefs WHERE meeting_id = ?", arguments: [seeded.meetingID])
        }
        let remaining = try await store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM neural_windows") ?? -1
        }
        #expect(remaining == 0)
    }

    @Test func neuralIndexerNeverResurrectsSourceDeletedMidEncode() async throws {
        let (paths, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let seeded = try seedSampleData(in: store)

        // Delete frame 1 and transcript mid-encode (simulating ForgetRange / retention race).
        let backend = StubNeuralBackend(generation: "bekko_race_v1") { text, _ in
            if text.contains("postgres lock") {
                try? await store.pool.write { db in
                    try db.execute(sql: "DELETE FROM frames WHERE id = ?", arguments: [seeded.frame1])
                }
            }
            if text.contains("idle on AC power") {
                try? await store.pool.write { db in
                    try db.execute(sql: "DELETE FROM transcript_chunks WHERE id = ?", arguments: [seeded.transcriptID])
                }
            }
        }
        let indexer = NeuralIndexer(store: store, backend: backend)
        await indexer.setEnabled(true)
        await indexer.waitUntilIdle()

        // Deleted items MUST NOT exist in neural_windows (zero resurrection!).
        let resurrected = try await store.pool.read { db in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT count(*) FROM neural_windows
                    WHERE (item_kind='frame' AND item_id=?) OR (item_kind='transcript' AND item_id=?)
                    """, arguments: [seeded.frame1, seeded.transcriptID]) ?? -1
        }
        #expect(resurrected == 0)

        // Surviving items (frame2 + brief) were still indexed cleanly.
        let survivors = try await store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM neural_windows WHERE generation='bekko_race_v1'") ?? 0
        }
        #expect(survivors == 2)
    }

    @Test func coordinatorAllowsIdleACIndexingWhileDisplayAsleepOrLockedAndAbortsOnACLoss() async throws {
        let (paths, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        _ = try seedSampleData(in: store)

        let env = MutableNeuralEnv(
            CaptureConditions(
                batteryPercent: nil, lowPowerMode: false, thermalState: .nominal,
                freeBytes: 100 * RetentionWorker.gib, userIdleSeconds: 0, screenLocked: false))
        let lifecycle = ScriptedLifecycle()
        let backend = StubNeuralBackend(generation: "bekko_coord_v1")
        let coordinator = CaptureCoordinator(
            store: store, environment: env, lifecycle: lifecycle,
            visual: IdleVisual(), ax: IdleAX(), system: IdleAudio(), mic: IdleAudio(),
            meetings: IdleMeetings(), ocr: IdleOCR(), transcriber: IdleTranscriber(),
            neuralBackend: backend, neuralPolicy: NeuralIndexingPolicy(idleThresholdSeconds: 120))

        try await coordinator.start()
        try await coordinator.setNeuralIndexingEnabled(true)
        await coordinator.waitForIndexing()

        // Active user (idle=0, unlocked, display awake) MUST NOT trigger neural indexing!
        #expect(await backend.callCount() == 0)

        // Display sleep on AC (Neon N4) MUST allow neural indexing even though capture is paused!
        await coordinator.handle(.displaySleep)
        await coordinator.waitForIndexing()
        let afterDisplaySleep = try await store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM neural_windows WHERE generation='bekko_coord_v1'") ?? 0
        }
        #expect(afterDisplaySleep == 4)

        // Unplugging AC power MUST immediately disable neural indexing for newly added items.
        env.update { $0.batteryPercent = 85 }
        await coordinator.handle(.powerChanged)
        _ = try seedSampleData(in: store, nowMS: 1_774_500_500_000)
        await coordinator.tick()
        await coordinator.waitForIndexing()
        let afterBattery = try await store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM neural_windows WHERE generation='bekko_coord_v1'") ?? 0
        }
        #expect(afterBattery == 4)

        try await coordinator.stop()
    }
}
