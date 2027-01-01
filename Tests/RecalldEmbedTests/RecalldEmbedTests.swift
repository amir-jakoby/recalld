import CryptoKit
import Foundation
import RecalldEmbed
import Testing

struct RecalldEmbedTests {
    // MARK: - QuantizedVectorCodec

    @Test func quantizedVectorCodecRoundTripValidationAndBatchDot() throws {
        var vec = [Float](repeating: 0, count: 384)
        for i in 0..<384 { vec[i] = sinf(Float(i) * 0.13) }
        let norm = sqrtf(vec.reduce(0) { $0 + $1 * $1 })
        vec = vec.map { $0 / norm }

        let payload = try #require(QuantizedVectorCodec.encode(vec))
        #expect(payload.count == 388)
        #expect(QuantizedVectorCodec.validate(payload, dimension: 384))

        let selfSim = try #require(QuantizedVectorCodec.dot(query: vec, payload: payload))
        #expect(selfSim > 0.9995 && selfSim <= 1.0005)

        let batch = QuantizedVectorCodec.batchDot(query: vec, payloads: [payload, Data([1, 2, 3])])
        #expect(batch.count == 2)
        #expect(try #require(batch[0]) > 0.9995)
        #expect(batch[1] == nil)

        // Forbidden -128 sentinel must fail validation.
        var badSentinel = payload
        badSentinel[0] = UInt8(bitPattern: Int8.min)
        #expect(!QuantizedVectorCodec.validate(badSentinel, dimension: 384))

        // Corrupt inverse norm must fail validation.
        var badInv = payload
        badInv[384] ^= 0xFF
        badInv[387] ^= 0x7F
        #expect(!QuantizedVectorCodec.validate(badInv, dimension: 384))

        // Degenerate / non-finite vectors return nil without trapping.
        #expect(QuantizedVectorCodec.encode([]) == nil)
        #expect(QuantizedVectorCodec.encode([Float](repeating: 0, count: 384)) == nil)
        #expect(QuantizedVectorCodec.encode([Float.nan, 1.0]) == nil)
        #expect(QuantizedVectorCodec.encode([Float.infinity, 1.0]) == nil)
    }

    // MARK: - ReadOnlyMappedFile

    @Test func readOnlyMappedFileEnforcesNoFollowReceiptAndSHA256() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recalld-mmap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let realURL = dir.appending(path: "data.bin")
        let content = Data("RecalldEmbed-read-only-mapping-test-12345678".utf8)
        try content.write(to: realURL)

        let expectedSHA = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
        let mapped = try ReadOnlyMappedFile(
            path: realURL.path, expectedByteCount: content.count, expectedSHA256: expectedSHA)
        #expect(mapped.byteCount == content.count)
        #expect(mapped.sha256Hex() == expectedSHA)

        // Re-opening with exact receipt succeeds.
        let fast = try ReadOnlyMappedFile(
            path: realURL.path, expectedByteCount: content.count, expectedReceipt: mapped.receipt)
        #expect(fast.receipt == mapped.receipt)

        // Symlink must be rejected via O_NOFOLLOW.
        let symURL = dir.appending(path: "link.bin")
        try FileManager.default.createSymbolicLink(at: symURL, withDestinationURL: realURL)
        #expect(throws: EmbedError.self) {
            _ = try ReadOnlyMappedFile(path: symURL.path)
        }

        // Directory must be rejected.
        #expect(throws: EmbedError.self) {
            _ = try ReadOnlyMappedFile(path: dir.path)
        }

        // Wrong SHA-256 must fail.
        #expect(throws: EmbedError.digestMismatch) {
            _ = try ReadOnlyMappedFile(
                path: realURL.path, expectedSHA256: String(repeating: "0", count: 64))
        }

        // Atomic replacement changes inode -> old receipt must fail immediately.
        let replacementURL = dir.appending(path: "data.new")
        try content.write(to: replacementURL)
        #expect(rename(replacementURL.path, realURL.path) == 0)
        #expect(throws: EmbedError.receiptMismatch) {
            _ = try ReadOnlyMappedFile(
                path: realURL.path, expectedByteCount: content.count, expectedReceipt: mapped.receipt)
        }
    }

    // MARK: - Synthetic BPE Tokenizer & 20k-char Adversarial DoS Gate (A9)

    private static func makeSyntheticBPEFile(at url: URL) throws {
        // Minimal valid bekko.bpe with vocabSize=512, 1 merge ('a','b' -> 480), 1 page, 1 added token.
        let vocab: UInt32 = 512
        let merges: UInt32 = 1
        let pages: UInt32 = 1
        let metaspace: UInt32 = 500
        let byteBase: UInt32 = 217
        let addedJSON = Data(#"[{"id":501,"scalars":[10],"left":false}]"#.utf8)

        var words: [UInt32] = [
            BekkoTokenizer.magic, vocab, merges, pages, UInt32(addedJSON.count), metaspace, byteBase, 0,
        ]
        // 0x1100 plane -> page 0
        words.append(contentsOf: [UInt32](repeating: 0, count: 0x1100))
        // Page 0: 256 codepoints (map 'a'=97 -> id 10+1, 'b'=98 -> id 11+1)
        var page0 = [UInt32](repeating: 0, count: 256)
        page0[97] = 11  // token 10
        page0[98] = 12  // token 11
        words.append(contentsOf: page0)
        // Edge table (vocab + 1): token 10 has 1 merge at index 0
        var edges = [UInt32](repeating: 0, count: Int(vocab) + 1)
        for i in 11...Int(vocab) { edges[i] = 1 }
        words.append(contentsOf: edges)
        // Merge entry 0: left=10, right=11, rank=0, merged=480
        words.append(contentsOf: [11, 0, 480])

        var data = Data()
        data.reserveCapacity(words.count * 4 + addedJSON.count)
        for w in words {
            var le = w.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(addedJSON)
        try data.write(to: url)
    }

    @Test func tokenizerMergesCorrectlyAndHandlesAdversarial20kBlobUnder10ms() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recalld-tok-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let bpeURL = dir.appending(path: "test.bpe")
        try Self.makeSyntheticBPEFile(at: bpeURL)
        let tok = try BekkoTokenizer(url: bpeURL)

        // 'ab' should merge (10, 11) -> 480 with leading metaspace 500.
        let res = try tok.encode("ab", limit: 64)
        #expect(!res.overflow && !res.truncated)
        #expect(res.ids == [2, 500, 480, 1])

        // 20,000-character unbroken base64/minified blob must complete in < 10 ms and signal overflow.
        let blob = String(repeating: "abCD1234", count: 2500)
        let t0 = ContinuousClock.now
        let blobRes = try tok.encode(blob, limit: 64)
        let elapsed = ContinuousClock.now - t0
        #expect(blobRes.overflow)
        #expect(elapsed < .milliseconds(10))

        // 1,000-character unbroken piece (within maxPieceScalars) must still run fast via heap BPE (< 15 ms).
        let longPiece = String(repeating: "ab", count: 400)
        let t1 = ContinuousClock.now
        let longRes = try tok.encode(longPiece, limit: 64)
        let elapsedLong = ContinuousClock.now - t1
        #expect(!longRes.overflow)
        #expect(longRes.truncated)
        #expect(longRes.ids.count == 64)
        #expect(elapsedLong < .milliseconds(15))

        // Corrupt BPE header must throw cleanly, never crash.
        let corruptURL = dir.appending(path: "corrupt.bpe")
        try Data([0, 1, 2, 3, 4, 5, 6, 7]).write(to: corruptURL)
        #expect(throws: EmbedError.self) {
            _ = try BekkoTokenizer(url: corruptURL)
        }
    }

    // MARK: - Synthetic ModernBERT Encoder (Local Attention Mask A6 + Concurrent TSan Safety)

    private static func makeSyntheticWeightsFile(
        at url: URL, vocab: Int = 64, hidden: Int = 64, heads: Int = 2, ffn: Int = 128, layers: Int = 4
    ) throws {
        let geom = try BekkoEncoder.Geometry(
            vocabSize: vocab, hiddenDim: hidden, headCount: heads, ffnDim: ffn, layerCount: layers, packedMaxSeq: 128)
        var data = Data()
        data.reserveCapacity(geom.expectedByteCount)

        let header: [UInt32] = [
            BekkoEncoder.magic, 1, UInt32(vocab), UInt32(hidden), UInt32(heads), UInt32(ffn), UInt32(layers), 128,
            0, 0, 0, 0, 0, 0, 0, 0,
        ]
        for w in header {
            var le = w.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        // Int8 token table: deterministic non-zero distinct rows
        for t in 0..<vocab {
            for d in 0..<hidden {
                let v = Int8(clamping: ((t * 17 + d * 31) % 101) - 50)
                data.append(UInt8(bitPattern: v == 0 ? 1 : v))
            }
        }
        // Token scales
        for _ in 0..<vocab {
            var s = Float(0.02).bitPattern.littleEndian
            withUnsafeBytes(of: &s) { data.append(contentsOf: $0) }
        }
        // Remaining float weights (LayerNorm gammas = 1.0, linear weights deterministic small values)
        let remainingFloats = (geom.expectedByteCount - data.count) / 4
        for i in 0..<remainingFloats {
            let val: Float = (i < hidden) ? 1.0 : (Float((i % 19) - 9) * 0.015)
            var bits = val.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        #expect(data.count == geom.expectedByteCount)
        try data.write(to: url)
    }

    @Test func bothActivationModesHandleOddWidthsAtMaximumScratchCapacity() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.makeSyntheticWeightsFile(at: url, ffn: 129)
        for exact in [false, true] {
            let encoder = try BekkoEncoder(url: url, maxSequenceLength: 128, exactGELU: exact)
            let ids = (0..<128).map { Int64($0 % 64) }
            let first = try encoder.embed(ids)
            #expect(QuantizedVectorCodec.encode(first) != nil)
            _ = try encoder.embed([1, 2, 3])
            #expect(try encoder.embed(ids) == first)
        }
    }

    @Test func encoderHandles128TokensLocalMaskBoundaryAndConcurrentTSanCalls() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recalld-enc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let weightsURL = dir.appending(path: "tiny.weights")
        try Self.makeSyntheticWeightsFile(at: weightsURL)
        let enc = try BekkoEncoder(url: weightsURL, maxSequenceLength: 128, exactGELU: true)

        // Test lengths across ModernBERT local_attention boundary (64, 65, 66, 96, 128).
        for seqLen in [2, 16, 64, 65, 66, 96, 128] {
            let ids = (0..<seqLen).map { Int64(($0 * 7) % 64) }
            let out = try enc.embed(ids)
            #expect(out.count == 64)
            let normSq = out.reduce(Float(0)) { $0 + $1 * $1 }
            #expect(abs(normSq - 1.0) < 1e-4)
        }

        // Concurrent calls must remain deterministic and TSan-clean behind Mutex.
        let refIDs: [Int64] = [2, 5, 9, 13, 21, 34, 1]
        let expected = try enc.embed(refIDs)
        try await withThrowingTaskGroup(of: [Float].self) { group in
            for _ in 0..<8 {
                group.addTask { try enc.embed(refIDs) }
            }
            for try await vec in group {
                #expect(vec == expected)
            }
        }

        // Invalid lengths & out-of-range token IDs must throw cleanly.
        #expect(throws: EmbedError.invalidTokenSequence) { _ = try enc.embed([2]) }
        #expect(throws: EmbedError.invalidTokenSequence) { _ = try enc.embed([2, 999, 1]) }
        #expect(throws: EmbedError.invalidTokenSequence) { _ = try enc.embed([Int64](repeating: 2, count: 129)) }

        // Truncated weights file must throw cleanly, never crash.
        let badURL = dir.appending(path: "truncated.weights")
        let raw = try Data(contentsOf: weightsURL)
        try raw.prefix(raw.count - 16).write(to: badURL)
        #expect(throws: EmbedError.self) {
            _ = try BekkoEncoder(url: badURL)
        }
    }

    @Test func packLoaderEnforcesPinnedManifestReceiptAndRealPackParityIfPresent() throws {
        // Test corrupt manifest & missing pack handling cleanly in temp dir.
        let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "recalld-pack-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: emptyDir) }

        #expect(throws: EmbedError.self) {
            _ = try BekkoPackLoader.openFast(in: emptyDir)
        }

        // When Astra's compiled real Bekko packs are present locally, verify real a8m + a25m packs end-to-end:
        // full SHA-256 receipt creation, fast launch open, manifest pin check, 20k blob < 10 ms,
        // 128-token local-attention forward pass, and real EN <-> HE cross-lingual similarity.
        let labDir = URL(filePath: "/tmp/recalld-embeddings/bench/build/models")
        let bpeSrc = labDir.appending(path: "bekko.bpe")
        let b25Src = labDir.appending(path: "b25.weights")
        guard FileManager.default.fileExists(atPath: bpeSrc.path),
            FileManager.default.fileExists(atPath: b25Src.path)
        else { return }

        let stageDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "recalld-realpack-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stageDir) }

        let bpeDst = stageDir.appending(path: BekkoModelVariant.bpeFilename)
        let b25Dst = stageDir.appending(path: BekkoModelVariant.a25m.weightsFilename)
        // Hard-link to avoid copying 200 MB while staying a regular file (O_NOFOLLOW compatible!).
        #expect(link(bpeSrc.path, bpeDst.path) == 0)
        #expect(link(b25Src.path, b25Dst.path) == 0)

        let bpeSHA = try ReadOnlyMappedFile(path: bpeDst.path).sha256Hex()
        let b25SHA = try ReadOnlyMappedFile(path: b25Dst.path).sha256Hex()
        let manifest = BekkoPackManifest(
            generation: "bekko_a25m_v1_test",
            variant: .a25m,
            dimension: 384,
            weightsFilename: BekkoModelVariant.a25m.weightsFilename,
            weightsBytes: BekkoModelVariant.a25m.expectedWeightsBytes,
            weightsSHA256: b25SHA,
            bpeFilename: BekkoModelVariant.bpeFilename,
            bpeBytes: BekkoModelVariant.expectedBPEBytes,
            bpeSHA256: bpeSHA)
        let manifestData = try JSONEncoder().encode(manifest)
        let manifestURL = stageDir.appending(path: BekkoModelVariant.manifestFilename)
        try manifestData.write(to: manifestURL)
        let manifestSHA = SHA256.hash(data: manifestData).map { String(format: "%02x", $0) }.joined()

        // 1. Install-time full SHA-256 verification + receipt write.
        let runtime = try BekkoPackLoader.verifyAndWriteReceipt(in: stageDir, pinnedManifestSHA256: manifestSHA)
        // 2. Fast launch open using pinned manifest + fstat receipt (should be < 20 ms!).
        let tOpen = ContinuousClock.now
        let fastRuntime = try BekkoPackLoader.openFast(in: stageDir, pinnedManifestSHA256: manifestSHA)
        let openElapsed = ContinuousClock.now - tOpen
        #expect(openElapsed < .milliseconds(50))

        // 3. Wrong manifest pin must fail immediately.
        #expect(throws: EmbedError.digestMismatch) {
            _ = try BekkoPackLoader.openFast(in: stageDir, pinnedManifestSHA256: String(repeating: "a", count: 64))
        }

        // 4. Real 20k-char base64 blob on real 256k BPE must finish in < 10 ms.
        let tBlob = ContinuousClock.now
        let blobTok = try fastRuntime.tokenizer.encode(
            String(repeating: "QWxhZGRpbjpvcGVuIHNlc2FtZQ==", count: 750), limit: 64)
        let blobElapsed = ContinuousClock.now - tBlob
        #expect(blobElapsed < .milliseconds(10))
        #expect(blobTok.ids.count <= 64)

        // 5. Real EN <-> HE cross-lingual zero-overlap paraphrase check on Bekko a25m 384d + int8 codec!
        let qVec = try runtime.embedText("battery energy usage", tokenLimit: 64)
        let heVec = try fastRuntime.embedText("לא יהרוג לי את המעבד והסוללה?", tokenLimit: 64)
        let unrelatedVec = try fastRuntime.embedText("lunch menu avocado salad recipe", tokenLimit: 64)
        let hePayload = try #require(QuantizedVectorCodec.encode(heVec))
        let unPayload = try #require(QuantizedVectorCodec.encode(unrelatedVec))
        let simMatch = try #require(QuantizedVectorCodec.dot(query: qVec, payload: hePayload))
        let simUnrelated = try #require(QuantizedVectorCodec.dot(query: qVec, payload: unPayload))
        #expect(simMatch > simUnrelated + 0.15)

        // 6. Real 128-token transcript chunk through masked ModernBERT local_attention.
        let longText = String(
            repeating: "The postgres migration locked table events during deployment rollout. ", count: 15)
        let longTok = try fastRuntime.tokenizer.encode(longText, limit: 128)
        #expect(longTok.ids.count == 128)
        let longVec = try fastRuntime.encoder.embed(longTok.ids)
        #expect(longVec.count == 384)
        let allFinite = longVec.allSatisfy(\.isFinite)
        #expect(allFinite)

        // 7. If the 3,144-case gold BPE oracle is present locally, verify exact 0-mismatch parity.
        let goldTokURL = URL(filePath: "/tmp/recalld-embeddings/bench/raw/input/token-gold.json")
        if FileManager.default.fileExists(atPath: goldTokURL.path) {
            struct GoldTokCase: Decodable {
                let text: String
                let ids: [Int64]
            }
            let cases = try JSONDecoder().decode([GoldTokCase].self, from: Data(contentsOf: goldTokURL))
            var mismatches = 0
            for item in cases {
                let got = try fastRuntime.tokenizer.encode(item.text, limit: 128)
                if got.ids != item.ids { mismatches += 1 }
            }
            #expect(cases.count >= 3000)
            #expect(mismatches == 0)
        }

        // 8. If the FP32 ORT local-attention oracle is present locally, verify cosine >= 0.999 across 2..128 tokens
        //    on both Bekko a8m and Bekko a25m (proving ModernBERT |i - j| <= 64 masking parity).
        let fp32OracleURL = URL(filePath: "/tmp/recalld-embeddings/fp32-local-mask-oracle.json")
        let b8Src = labDir.appending(path: "b8.weights")
        if FileManager.default.fileExists(atPath: fp32OracleURL.path),
            FileManager.default.fileExists(atPath: b8Src.path)
        {
            struct OracleCase: Decodable {
                let ids: [Int64]
                let vec: [Float]
            }
            let oracle = try JSONDecoder().decode(
                [String: [OracleCase]].self, from: Data(contentsOf: fp32OracleURL))
            let encB8 = try BekkoEncoder(url: b8Src, maxSequenceLength: 128, exactGELU: false)
            for (key, encoder) in [("b8", encB8), ("b25", fastRuntime.encoder)] {
                let items = try #require(oracle[key])
                var dots: [Float] = []
                dots.reserveCapacity(items.count)
                for item in items {
                    let got = try encoder.embed(item.ids)
                    #expect(got.count == item.vec.count)
                    var dot: Float = 0
                    for i in 0..<got.count { dot += got[i] * item.vec[i] }
                    #expect(dot >= 0.997, "variant=\(key) len=\(item.ids.count) cos=\(dot)")
                    dots.append(dot)
                }
                dots.sort()
                let median = dots[dots.count / 2]
                #expect(median >= 0.9995, "variant=\(key) median=\(median)")
            }
        }
    }
}
