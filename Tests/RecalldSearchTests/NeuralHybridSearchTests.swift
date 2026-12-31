import CryptoKit
import Foundation
import GRDB
import RecalldCapture
import RecalldCore
import RecalldEmbed
import RecalldTestKit
import Testing

struct NeuralHybridSearchTests {
    private func makeStore() throws -> (RecalldPaths, DatabaseStore) {
        let dir = RecalldPaths.testScratch("neural-hybrid-\(UUID().uuidString)")
        let paths = RecalldPaths(home: dir)
        let store = try DatabaseStore(paths, readOnly: false)
        return (paths, store)
    }

    private static func basisVector(index: Int, dim: Int = 384) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        v[index % dim] = 1.0
        return v
    }

    private static func blendVector(_ a: Int, _ wa: Float, _ b: Int, _ wb: Float, dim: Int = 384) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        v[a % dim] += wa
        v[b % dim] += wb
        let n = sqrtf(v.reduce(0) { $0 + $1 * $1 })
        return v.map { $0 / n }
    }

    private static func insertNeuralWindow(
        _ db: Database, generation: String, kind: String, itemID: Int64, ordinal: Int = 0,
        capturedAtMS: Int64, indexedSeq: Int64, vector: [Float]
    ) throws {
        let blob = try #require(QuantizedVectorCodec.encode(vector))
        try db.execute(
            sql: """
                INSERT INTO neural_windows(
                    generation, item_kind, item_id, ordinal, captured_at_ms,
                    indexed_seq, source_revision, dim, vec_q8
                ) VALUES(?, ?, ?, ?, ?, ?, X'01', ?, ?)
                """,
            arguments: [generation, kind, itemID, ordinal, capturedAtMS, indexedSeq, vector.count, blob])
    }

    private func seedArchive(in store: DatabaseStore, nowMS: Int64 = 1_774_600_000_000) throws -> (
        slackFrame: Int64, secretAppFrame: Int64, transcriptID: Int64, meetingID: Int64, lastSeq: Int64
    ) {
        try store.pool.write { db in
            try db.execute(
                sql: "INSERT INTO apps(bundle_id, name, last_seen_ms) VALUES('com.tinyspeck.slackmacgap', 'Slack', ?)",
                arguments: [nowMS])
            let slackApp = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO apps(bundle_id, name, last_seen_ms) VALUES('com.private.vault', 'Vault', ?)",
                arguments: [nowMS])
            let vaultApp = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO displays(display_uuid, cg_display_id, pixel_width, pixel_height, scale_factor, last_seen_ms)
                    VALUES('d1', 1, 1440, 900, 2.0, ?)
                    """, arguments: [nowMS])
            let disp = db.lastInsertedRowID

            func addFrame(appID: Int64, appName: String, title: String, body: String, at ts: Int64) throws -> Int64 {
                try db.execute(
                    sql: """
                        INSERT INTO segments(app_id, window_id, window_title, url, file_path, started_at_ms, ended_at_ms, frame_count)
                        VALUES(?, 1, ?, '', '', ?, ?, 1)
                        """, arguments: [appID, title, ts, ts])
                let seg = db.lastInsertedRowID
                try db.execute(
                    sql: """
                        INSERT INTO frames(captured_at_ms, monotonic_ns, segment_id, display_id, pixel_width, pixel_height, scale_factor, ocr_status)
                        VALUES(?, 1, ?, ?, 1440, 900, 2.0, 'done')
                        """, arguments: [ts, seg, disp])
                let fid = db.lastInsertedRowID
                try db.execute(
                    sql: """
                        INSERT INTO text_contents(segment_id, source_code, content_layout_hash, body, layout_blob, byte_count)
                        VALUES(?, 0, ?, ?, X'52434C3100000000', ?)
                        """, arguments: [seg, fid * 31, body, body.utf8.count])
                let tc = db.lastInsertedRowID
                let seq = try ArchiveIngest.nextSequence(db)
                try db.execute(
                    sql: """
                        INSERT INTO text_observations(id, frame_id, segment_id, app_id, source_code, captured_at_ms,
                            published_seq, text_content_id, body, window_title, url, app_name)
                        VALUES(?, ?, ?, ?, 0, ?, ?, ?, ?, ?, '', ?)
                        """, arguments: [4 * fid, fid, seg, appID, ts, seq, tc, body, title, appName])
                return fid
            }

            let slackFrame = try addFrame(
                appID: slackApp, appName: "Slack", title: "DM Yogev",
                body: "לא יהרוג לי את המעבד והסוללה?", at: nowMS - 10_000)
            let secretAppFrame = try addFrame(
                appID: vaultApp, appName: "Vault", title: "Confidential",
                body: "battery energy usage secret vault ledger", at: nowMS - 5_000)

            try db.execute(
                sql: """
                    INSERT INTO meetings(started_at_ms, ended_at_ms, title, source_bundle_id, language_mode, brief_status)
                    VALUES(?, ?, 'Battery & Energy Review', 'com.tinyspeck.slackmacgap', 'auto', 'done')
                    """, arguments: [nowMS - 20_000, nowMS - 15_000])
            let mid = db.lastInsertedRowID
            let tSeq = try ArchiveIngest.nextSequence(db)
            try db.execute(
                sql: """
                    INSERT INTO transcript_chunks(meeting_id, audio_offset_ms, started_at_ms, ended_at_ms, published_seq,
                        channel, speaker_label, language, engine, is_final, text)
                    VALUES(?, 0, ?, ?, ?, 'system', 'Yogev', 'he', 'whisperkit_ivrit_turbo', 1, ?)
                    """, arguments: [mid, nowMS - 18_000, nowMS - 16_000, tSeq, "צריכת החשמל והמעבד בזמן אינדוקס"])
            let tid = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO meeting_briefs(meeting_id, summary, decisions_json, action_items_json,
                        open_questions_json, links_and_refs_json, engine, generated_at_ms, source_chunk_count)
                    VALUES(?, 'הוחלט לאנדקס רק בטעינה בזמן מנוחה', '[]', '[]', '[]', '[]', 'extractive_bilingual', ?, 1)
                    """, arguments: [mid, nowMS - 14_000])

            let seq = try Int64.fetchOne(db, sql: "SELECT last_seq FROM publication_counter") ?? 0
            return (slackFrame, secretAppFrame, tid, mid, seq)
        }
    }

    @Test func denseFrameExcerptUsesTheAuthorizedIndexedSource() throws {
        let (paths, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let seeded = try seedArchive(in: store)
        let body = "Supplemental Hebrew evidence תכנון עבודה"
        try store.pool.write { db in
            try ArchiveIngest.publish(db, frameID: seeded.slackFrame, observation: Observation(.paddleOCRHe, body))
            let published = try #require(
                try Int64.fetchOne(
                    db,
                    sql:
                        "SELECT published_seq FROM text_observations WHERE frame_id = ? AND source_code = 2",
                    arguments: [seeded.slackFrame]))
            let revision = NeuralWindowBuilder.sourceRevision(
                kind: "frame", itemID: seeded.slackFrame, publishedSeq: published, content: body)
            try Self.insertNeuralWindow(
                db, generation: "gen_a", kind: "frame", itemID: seeded.slackFrame, capturedAtMS: 1_774_599_990_000,
                indexedSeq: try ArchiveIngest.nextSequence(db), vector: Self.basisVector(index: 0))
            try db.execute(sql: "UPDATE neural_windows SET source_revision = ?", arguments: [revision])
        }
        let model = NeuralQueryEmbedder(
            generation: "gen_a", dimension: 384, embedQuery: { _ in Self.basisVector(index: 0) },
            dotProduct: { q, blob in QuantizedVectorCodec.dot(query: q, payload: blob) })
        let query: Object = ["query": .string("planning schedule")]
        let allowed = SearchService(store: store, scope: Scope(apps: ["com.tinyspeck.slackmacgap"]), neural: model)
        let page = try allowed.call(.semanticSearch, query)
        #expect(page["items"]?.array?.first?.object?["excerpt"] == .string(body))
        let outside = SearchService(store: store, scope: Scope(apps: ["test.outside"]), neural: model)
        let hidden = try outside.call(.semanticSearch, query)
        #expect(hidden["items"]?.array?.isEmpty == true)
    }

    @Test func hybridRRFRespectsScopeAuthorizationsBriefParityCursorPinningAndV1Fallback() throws {
        let (paths, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let nowMS: Int64 = 1_774_600_000_000
        let seeded = try seedArchive(in: store, nowMS: nowMS)

        // Seed neural windows under generation "gen_a":
        // - brief has highest cosine (0.98) with zero English lexical overlap (tests Neon N6 brief normalization!)
        // - slackFrame has strong cosine (0.90) with zero English lexical overlap
        // - secretAppFrame has cosine 1.00 AND exact English lexical overlap, but is in com.private.vault
        // - transcript has cosine 0.80
        try store.pool.write { db in
            let seq = try ArchiveIngest.nextSequence(db)
            try Self.insertNeuralWindow(
                db, generation: "gen_a", kind: "brief", itemID: seeded.meetingID,
                capturedAtMS: nowMS - 20_000, indexedSeq: seq, vector: Self.blendVector(0, 0.98, 1, 0.2))
            try Self.insertNeuralWindow(
                db, generation: "gen_a", kind: "frame", itemID: seeded.slackFrame,
                capturedAtMS: nowMS - 10_000, indexedSeq: seq, vector: Self.blendVector(0, 0.90, 2, 0.43))
            try Self.insertNeuralWindow(
                db, generation: "gen_a", kind: "frame", itemID: seeded.secretAppFrame,
                capturedAtMS: nowMS - 5_000, indexedSeq: seq, vector: Self.basisVector(index: 0))
            try Self.insertNeuralWindow(
                db, generation: "gen_a", kind: "transcript", itemID: seeded.transcriptID,
                capturedAtMS: nowMS - 18_000, indexedSeq: seq, vector: Self.blendVector(0, 0.80, 3, 0.6))
        }

        let embedderA = NeuralQueryEmbedder(
            generation: "gen_a", dimension: 384,
            embedQuery: { _ in Self.basisVector(index: 0) },
            dotProduct: { q, blob in QuantizedVectorCodec.dot(query: q, payload: blob) })

        // 1. Scoped to Slack only: secretAppFrame MUST NEVER appear, and brief (rank #1 dense) must be top-ranked!
        let scopedService = SearchService(
            store: store, scope: Scope(apps: ["com.tinyspeck.slackmacgap"]), neural: embedderA)
        let page1 = try scopedService.call(
            .semanticSearch, ["query": .string("battery energy usage"), "limit": .int(1), "max_chars": .int(500)])
        let p1Items = try #require(page1["items"]?.array)
        #expect(p1Items.count == 1)
        #expect(p1Items[0].object?["kind"] == .string("brief"))
        #expect(p1Items[0].object?["meeting_id"] == .int(seeded.meetingID))
        let cursor = try #require(page1["next_cursor"]?.string)

        // 2. Page 2 with same generation succeeds with zero duplicates and never leaks Vault!
        let page2 = try scopedService.call(
            .semanticSearch,
            ["query": .string("battery energy usage"), "limit": .int(5), "cursor": .string(cursor)])
        let p2Items = try #require(page2["items"]?.array)
        #expect(p2Items.count == 2)
        let returnedKinds = Set(p2Items.compactMap { $0.object?["kind"]?.string })
        #expect(returnedKinds == ["frame", "transcript"])
        #expect(!p2Items.contains { $0.object?["frame_id"] == .int(seeded.secretAppFrame) })

        // 3. Swapping generation or removing neural embedder mid-cursor MUST throw ArchiveError.expired (Opus A4)!
        let embedderB = NeuralQueryEmbedder(
            generation: "gen_b", dimension: 384,
            embedQuery: { _ in Self.basisVector(index: 0) },
            dotProduct: { q, blob in QuantizedVectorCodec.dot(query: q, payload: blob) })
        let swappedService = SearchService(
            store: store, scope: Scope(apps: ["com.tinyspeck.slackmacgap"]), neural: embedderB)
        #expect(throws: ArchiveError.expired) {
            _ = try swappedService.call(
                .semanticSearch, ["query": .string("battery energy usage"), "cursor": .string(cursor)])
        }
        let v1OnlyService = SearchService(store: store, scope: Scope(apps: ["com.tinyspeck.slackmacgap"]))
        #expect(throws: ArchiveError.expired) {
            _ = try v1OnlyService.call(
                .semanticSearch, ["query": .string("battery energy usage"), "cursor": .string(cursor)])
        }

        // 4. Page 1 with a failing embedder MUST cleanly fall back to v1 without throwing!
        let failingEmbedder = NeuralQueryEmbedder(
            generation: "gen_a", dimension: 384,
            embedQuery: { _ in throw EmbedError.nonFiniteOutput },
            dotProduct: { _, _ in nil })
        let fallbackService = SearchService(
            store: store, scope: Scope(apps: ["com.tinyspeck.slackmacgap"]), neural: failingEmbedder)
        let fallbackRes = try fallbackService.call(.semanticSearch, ["query": .string("battery energy usage")])
        let fallbackItems = try #require(fallbackRes["items"]?.array)
        #expect(!fallbackItems.isEmpty)
    }

    @Test func endToEndRealBekkoA25mIndexAndHybridSearchIfLabPackPresent() async throws {
        let labDir = URL(filePath: "/tmp/recalld-embeddings/bench/build/models")
        let bpeSrc = labDir.appending(path: "bekko.bpe")
        let b25Src = labDir.appending(path: "b25.weights")
        guard FileManager.default.fileExists(atPath: bpeSrc.path),
            FileManager.default.fileExists(atPath: b25Src.path)
        else { return }

        let (paths, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let packDir = paths.neuralModels
        try FileManager.default.createDirectory(at: packDir, withIntermediateDirectories: true)

        let bpeDst = packDir.appending(path: BekkoModelVariant.bpeFilename)
        let b25Dst = packDir.appending(path: BekkoModelVariant.a25m.weightsFilename)
        #expect(link(bpeSrc.path, bpeDst.path) == 0)
        #expect(link(b25Src.path, b25Dst.path) == 0)

        let bpeSHA = try ReadOnlyMappedFile(path: bpeDst.path).sha256Hex()
        let b25SHA = try ReadOnlyMappedFile(path: b25Dst.path).sha256Hex()
        let manifest = BekkoPackManifest(
            generation: "bekko_a25m_e2e_v1",
            variant: .a25m,
            dimension: 384,
            weightsFilename: BekkoModelVariant.a25m.weightsFilename,
            weightsBytes: BekkoModelVariant.a25m.expectedWeightsBytes,
            weightsSHA256: b25SHA,
            bpeFilename: BekkoModelVariant.bpeFilename,
            bpeBytes: BekkoModelVariant.expectedBPEBytes,
            bpeSHA256: bpeSHA)
        try JSONEncoder().encode(manifest).write(to: packDir.appending(path: BekkoModelVariant.manifestFilename))
        let runtime = try BekkoPackLoader.verifyAndWriteReceipt(in: packDir)

        let seeded = try seedArchive(in: store)
        // Index archive via real BekkoNeuralBackend + NeuralIndexer.
        let backend = BekkoNeuralBackend(
            packDirectory: packDir, generation: runtime.manifest.generation, dimension: 384)
        let indexer = NeuralIndexer(store: store, backend: backend)
        await indexer.setEnabled(true)
        await indexer.waitUntilIdle()

        // Search with real Bekko a25m 384d + Hybrid RRF (scoped to Slack so zero English lexical overlap exists!).
        let fast = try #require(BekkoPackLoader.discoverVerifiedPack(in: packDir))
        let queryEmbedder = NeuralQueryEmbedder(
            generation: fast.manifest.generation,
            dimension: fast.manifest.dimension,
            embedQuery: { q in try fast.embedText(q, tokenLimit: 64) },
            dotProduct: { q, blob in QuantizedVectorCodec.dot(query: q, payload: blob) })
        let service = SearchService(
            store: store, scope: Scope(apps: ["com.tinyspeck.slackmacgap"]), neural: queryEmbedder)

        // Warm one call, then measure warm query latency (Release builds meet <= 40 ms overhead gate!).
        _ = try service.call(.semanticSearch, ["query": .string("battery energy usage"), "limit": .int(5)])
        let t0 = ContinuousClock.now
        let result = try service.call(.semanticSearch, ["query": .string("battery energy usage"), "limit": .int(5)])
        let elapsed = ContinuousClock.now - t0
        #if DEBUG
            #expect(elapsed < .milliseconds(400))
        #else
            #expect(elapsed < .milliseconds(40))
        #endif

        let items = try #require(result["items"]?.array)
        #expect(!items.isEmpty)
        let topIDs = Set(items.compactMap { $0.object?["frame_id"]?.int })
        #expect(topIDs.contains(seeded.slackFrame))
    }
}
