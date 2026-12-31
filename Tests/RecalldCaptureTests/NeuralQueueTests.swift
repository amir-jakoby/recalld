import CryptoKit
import Darwin
import Foundation
import GRDB
@testable import RecalldCapture
import RecalldCore
import RecalldEmbed
import Testing

/// Stop an accidental retry loop before it can hang the test runner.
private actor CountingEncoder: NeuralEmbeddingBackend {
    nonisolated let generation = "queue_fixture_v1"
    nonisolated let dimension = 384
    private let real: BekkoNeuralBackend?
    private let ceiling: Int
    private let reject: String?
    private(set) var calls = 0

    init(ceiling: Int, reject: String? = nil, real: BekkoNeuralBackend? = nil) {
        self.ceiling = ceiling
        self.reject = reject
        self.real = real
    }

    func embedWindow(_ text: String, tokenLimit: Int) async throws -> Data? {
        calls += 1
        guard calls <= ceiling else { throw CancellationError() }
        if let reject, text.contains(reject) { return nil }
        if text.contains("oversizefixture") { throw EmbedError.tokenOverflow }
        if let real { return try await real.embedWindow(text, tokenLimit: tokenLimit) }
        return Data(repeating: 1, count: 388)
    }

    func releaseMemory() async { await real?.releaseMemory() }
}

struct NeuralQueueTests {
    private func seed(_ store: DatabaseStore, visits: [[[Observation]]]) throws {
        try store.pool.write { db in
            var cursor = SegmentCursor()
            var id: Int64 = 0
            let display = Display(uuid: "synthetic", width: 1024, height: 768, scale: 2)
            for (visit, frames) in visits.enumerated() {
                for observations in frames {
                    id += 1
                    let frame = Frame(
                        timeMS: 1_730_000_000_000 + id * 2000, monotonicNS: id * 2_000_000_000,
                        display: display, bundle: "test.editor", app: "Editor", title: "Notes \(visit)")
                    let segment = try cursor.record(db, frame: frame)
                    let displayID = try ArchiveIngest.displayID(db, frame: frame)
                    try db.execute(
                        sql: """
                            INSERT INTO frames(id, captured_at_ms, monotonic_ns, segment_id, display_id,
                                               pixel_width, pixel_height, scale_factor, ocr_status)
                            VALUES(?, ?, ?, ?, ?, 1024, 768, 2, 'done')
                            """, arguments: [id, frame.timeMS, frame.monotonicNS, segment, displayID])
                    for observation in observations {
                        try ArchiveIngest.publish(db, frameID: id, observation: observation)
                    }
                }
            }
        }
    }

    @Test(arguments: [1, 2, 16]) func shortPrimaryAndRepeatedPrimaryStillIndexDistinctSecondarySources(batch: Int)
        async throws
    {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let store = try DatabaseStore(paths, readOnly: false)
        let sidebar = Observation(.visionOCR, "Sidebar")
        let first = Observation(.paddleOCRHe, "חלון ראשון")
        let second = Observation(.paddleOCRHe, "חלון נוסף")
        try seed(
            store,
            visits: [
                [[Observation(.visionOCR, "ok"), first]],
                [[sidebar, first], [sidebar, second], [sidebar, second]],
            ])
        let backend = CountingEncoder(ceiling: 12)
        let indexer = NeuralIndexer(store: store, backend: backend, policy: .init(batchSize: batch))
        await indexer.setEnabled(true)
        await indexer.waitUntilIdle()
        let ids = try await store.pool.read { db in
            try Int.fetchAll(db, sql: "SELECT item_id FROM neural_windows ORDER BY item_id")
        }
        #expect(ids == [1, 2, 3])
        #expect(await backend.calls == 3)
        #expect(await indexer.indexedItemCount == 3)
        let selected = try await store.pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT w.item_id, w.source_revision, o.published_seq, o.body
                    FROM neural_windows w JOIN text_observations o ON w.item_id = o.frame_id
                    WHERE o.source_code = CASE w.item_id WHEN 2 THEN 0 ELSE 2 END
                    """
            ).map { row in
                let expected = NeuralWindowBuilder.sourceRevision(
                    kind: "frame", itemID: row["item_id"], publishedSeq: row["published_seq"], content: row["body"])
                return expected == (row["source_revision"] as Data)
            }
        }
        #expect(selected == [true, true, true])
    }

    @Test(arguments: [1, 2, 16]) func secondaryIsNotRepresentedByANeighboringPrimary(batch: Int) async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let store = try DatabaseStore(paths, readOnly: false)
        let pair = [Observation(.visionOCR, "Sidebar"), Observation(.paddleOCRHe, "פרויקט")]
        try seed(store, visits: [[pair, pair, pair]])
        let backend = CountingEncoder(ceiling: 6)
        let indexer = NeuralIndexer(store: store, backend: backend, policy: .init(batchSize: batch))
        await indexer.setEnabled(true)
        await indexer.waitUntilIdle()
        #expect(await backend.calls == 2)
        let ids = try await store.pool.read { db in
            try Int.fetchAll(db, sql: "SELECT item_id FROM neural_windows ORDER BY item_id")
        }
        #expect(ids == [1, 2])
    }

    @Test func onlyOneEncodePerFrameAndNoSpinWhenOneItemHasNoVector() async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let store = try DatabaseStore(paths, readOnly: false)
        try seed(
            store,
            visits: [
                [
                    [
                        Observation(.visionOCR, "first"), Observation(.axLite, "second"),
                        Observation(.paddleOCRHe, "שלישי"),
                    ]
                ],
                [[Observation(.visionOCR, "degenerate")]],
                [[Observation(.visionOCR, "newest")]],
            ])
        let backend = CountingEncoder(ceiling: 16, reject: "degenerate")
        let indexer = NeuralIndexer(store: store, backend: backend, policy: .init(batchSize: 2))
        await indexer.setEnabled(true)
        await indexer.waitUntilIdle()
        #expect(await backend.calls == 3)
        #expect(await indexer.indexedItemCount == 2)
        #expect(await indexer.lastError == nil)
    }

    @Test func unencodablePrimaryCannotStarveSiblingOrLaterFrames() async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let store = try DatabaseStore(paths, readOnly: false)
        try seed(
            store,
            visits: [
                [
                    [
                        Observation(.visionOCR, "oversizefixture"), Observation(.axLite, "degenerate"),
                        Observation(.paddleOCRHe, "מקור נוסף"),
                    ],
                    [Observation(.visionOCR, "another screen")],
                ]
            ])
        let backend = CountingEncoder(ceiling: 6, reject: "degenerate")
        let indexer = NeuralIndexer(store: store, backend: backend, policy: .init(batchSize: 1))
        await indexer.setEnabled(true)
        await indexer.waitUntilIdle()
        #expect(await backend.calls == 4)
        #expect(await indexer.indexedItemCount == 2)
        #expect(await indexer.lastError == nil)
    }

    @Test(arguments: [1, 16])
    func fallbackSkipsAlreadyIndexedSidebarForNewHebrewText(batch: Int) async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let store = try DatabaseStore(paths, readOnly: false)
        let sidebar = Observation(.axLite, "Repeated sidebar")
        try seed(
            store,
            visits: [
                [
                    [sidebar],
                    [Observation(.visionOCR, "oversizefixture"), sidebar, Observation(.paddleOCRHe, "חדש בעברית")],
                ]
            ])
        let backend = CountingEncoder(ceiling: 6)
        let indexer = NeuralIndexer(store: store, backend: backend, policy: .init(batchSize: batch))
        await indexer.setEnabled(true)
        await indexer.waitUntilIdle()
        let matched = try await store.pool.read { db in
            let row = try #require(
                try Row.fetchOne(
                    db,
                    sql: """
                        SELECT w.source_revision, o.published_seq, o.body
                        FROM neural_windows w JOIN text_observations o ON w.item_id = o.frame_id
                        WHERE w.item_id = 2 AND o.source_code = 2
                        """))
            let expected = NeuralWindowBuilder.sourceRevision(
                kind: "frame", itemID: 2, publishedSeq: row["published_seq"], content: row["body"])
            return expected == (row["source_revision"] as Data)
        }
        #expect(matched)
        #expect(await backend.calls == 3)
    }

    @Test func drainedHeartbeatOnlyWakesAfterSourceCommit() async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let store = try DatabaseStore(paths, readOnly: false)
        try seed(store, visits: [[[Observation(.visionOCR, "degenerate")]]])
        let backend = CountingEncoder(ceiling: 10, reject: "degenerate")
        let indexer = NeuralIndexer(store: store, backend: backend)
        await indexer.setEnabled(true)
        await indexer.waitUntilIdle()
        for _ in 0..<8 {
            await indexer.scheduleIfNeeded()
            await indexer.waitUntilIdle()
        }
        #expect(await backend.calls == 1)
        try await store.pool.write { db in
            try db.execute(
                sql: "UPDATE text_observations SET body = 'updated', published_seq = ? WHERE frame_id = 1",
                arguments: [try ArchiveIngest.nextSequence(db)])
        }
        await indexer.scheduleIfNeeded()
        await indexer.waitUntilIdle()
        #expect(await backend.calls == 2)
        #expect(await indexer.indexedItemCount == 1)
    }

    @Test(arguments: [1, 34, 257])
    func lateInsertionsCanPrecedeNewerEvidenceWithoutPollingOldRows(count: Int) async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let store = try DatabaseStore(paths, readOnly: false)
        var visits = Array(repeating: [[Observation]()], count: count)
        visits.append([[Observation(.visionOCR, "degenerate")]])
        visits.append([[Observation(.visionOCR, "newest")]])
        try seed(store, visits: visits)
        let backend = CountingEncoder(ceiling: count + 10, reject: "degenerate")
        let indexer = NeuralIndexer(store: store, backend: backend, policy: .init(batchSize: 5))
        await indexer.setEnabled(true)
        await indexer.waitUntilIdle()
        #expect(await backend.calls == 2)
        do {
            try await store.pool.write { db in
                try ArchiveIngest.publish(db, frameID: 1, observation: Observation(.axLite, "rolled back"))
                throw CancellationError()
            }
        } catch is CancellationError {}
        await indexer.scheduleIfNeeded()
        await indexer.waitUntilIdle()
        #expect(await backend.calls == 2)
        try await store.pool.write { db in
            for frame in (1...count).reversed() {
                try ArchiveIngest.publish(
                    db, frameID: Int64(frame), observation: Observation(.paddleOCRHe, "מאוחר \(frame)"))
            }
        }
        await indexer.scheduleIfNeeded()
        await indexer.waitUntilIdle()
        #expect(await indexer.indexedItemCount == count + 1)
        // An oversized burst falls back to a full scan, retrying the nil-vector row once.
        let attempts = await backend.calls
        #expect(attempts == count + 2 + (count > 256 ? 1 : 0))
        #expect(await indexer.lastError == nil)
    }

    @Test func deletingAnIndexedSourceRevisitsItsSiblingAndReenableFindsMissedWrites() async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let store = try DatabaseStore(paths, readOnly: false)
        try seed(
            store, visits: [[[Observation(.visionOCR, "first"), Observation(.axLite, "sibling")], []]])
        let backend = CountingEncoder(ceiling: 8)
        let indexer = NeuralIndexer(store: store, backend: backend)
        await indexer.setEnabled(true)
        await indexer.waitUntilIdle()
        try await store.pool.write { db in
            try db.execute(sql: "DELETE FROM text_observations WHERE id = 4")
        }
        await indexer.scheduleIfNeeded()
        await indexer.waitUntilIdle()
        #expect(await indexer.indexedItemCount == 2)
        await indexer.setEnabled(false)
        try await store.pool.write { db in
            try ArchiveIngest.publish(db, frameID: 2, observation: Observation(.visionOCR, "new while active"))
        }
        await indexer.setEnabled(true)
        await indexer.waitUntilIdle()
        #expect(await indexer.indexedItemCount == 3)
    }

    @Test func advancesAcrossVisitPagesAndRechecksMutatedSecondaryEvidence() async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let store = try DatabaseStore(paths, readOnly: false)
        try seed(
            store,
            visits: (0..<70).map { visit in
                [[Observation(.visionOCR, "ok"), Observation(.axLite, "Revision \(visit)")]]
            })
        let backend = CountingEncoder(ceiling: 100)
        let indexer = NeuralIndexer(store: store, backend: backend, policy: .init(batchSize: 40))
        await indexer.setEnabled(true)
        await indexer.waitUntilIdle()
        #expect(await backend.calls == 70)
        #expect(await indexer.indexedItemCount == 70)
        try await store.pool.write { db in
            try db.execute(
                sql: "UPDATE text_observations SET body = 'changed', published_seq = ? WHERE id = 5",
                arguments: [try ArchiveIngest.nextSequence(db)])
        }
        await indexer.scheduleIfNeeded()
        await indexer.waitUntilIdle()
        #expect(await backend.calls == 71)
        #expect(await indexer.indexedItemCount == 71)
    }

    /// Optional synthetic benchmark. Only counts, elapsed CPU and digests of synthetic vectors leave the fixture.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RECALLD_TEST_BEKKO_PACK"] != nil))
    func measureSyntheticIndex() async throws {
        let pack = try #require(ProcessInfo.processInfo.environment["RECALLD_TEST_BEKKO_PACK"])
        let directory = RecalldPaths.testScratch()
        try FileManager.default.copyItem(at: URL(filePath: pack), to: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let generation = try BekkoPackLoader.verifyAndWriteReceipt(in: directory).manifest.generation
        for profile in ["normal", "multisource", "short", "repeated"] {
            let paths = RecalldPaths(home: RecalldPaths.testScratch())
            defer { try? FileManager.default.removeItem(at: paths.home) }
            let store = try DatabaseStore(paths, readOnly: false)
            var visits: [[[Observation]]] = []
            for i in 0..<12 {
                var frames: [[Observation]] = []
                for j in 0..<8 {
                    let marker = profile == "repeated" ? j : i * 8 + j
                    let text =
                        "Item \(marker)\n"
                        + String(
                            repeating: "local bilingual search benchmark תזכורת היום נכתוב בדיקה \(marker) ", count: 8)
                    switch profile {
                    case "multisource":
                        frames.append([
                            Observation(.visionOCR, text), Observation(.axLite, "Accessible " + text),
                            Observation(.paddleOCRHe, "חדשות " + text),
                        ])
                    case "short":
                        frames.append([Observation(.visionOCR, "ok"), Observation(.paddleOCRHe, text)])
                    default:
                        frames.append([Observation(.visionOCR, text)])
                    }
                }
                visits.append(frames)
            }
            try seed(store, visits: visits)
            let real = BekkoNeuralBackend(packDirectory: directory, generation: generation)
            let backend = CountingEncoder(ceiling: 640, real: real)
            let paced = ProcessInfo.processInfo.environment["RECALLD_TEST_NEURAL_PACING"] == "1"
            let indexer = NeuralIndexer(
                store: store, backend: backend,
                policy: .init(interWindowPause: paced ? .milliseconds(40) : .zero))
            let start = clock_gettime_nsec_np(CLOCK_MONOTONIC)
            let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            await indexer.setEnabled(true)
            await indexer.waitUntilIdle()
            let cpuMS = (clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpu) / 1_000_000
            let wallMS = (clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / 1_000_000
            let vectors = try await store.pool.read { db in
                try Data.fetchAll(db, sql: "SELECT vec_q8 FROM neural_windows ORDER BY item_id, ordinal")
            }
            var hash = SHA256()
            for vector in vectors { hash.update(data: vector) }
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            let calls = await backend.calls
            let items = await indexer.indexedItemCount
            print(
                "SYNTHETIC profile=\(profile) calls=\(calls) items=\(items) vectors=\(vectors.count) cpu_ms=\(cpuMS) wall_ms=\(wallMS) hash=\(digest)"
            )
            #expect(items == 96)
            #expect(calls == vectors.count)
        }
    }
}
