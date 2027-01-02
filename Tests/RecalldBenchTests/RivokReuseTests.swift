import CoreGraphics
import CoreText
import Foundation
import RecalldCore
import Testing

@testable import RecalldMedia

private let models = LocalModels(
    root: ProcessInfo.processInfo.environment["RECALLD_PERF_MODELS"].map { URL(filePath: $0) }
        ?? RecalldPaths.testScratch("models"))

private struct SyntheticScreen {
    let glyphs: [BGRImage]

    init() throws {
        let font = CTFontCreateWithName("Arial Hebrew" as CFString, 24, nil)
        glyphs = try ["שלום", "עולם", "בדיקה", "Atlas", "Ready"].map { word in
            let canvas = try StillStore.canvas(width: 80, height: 32)
            canvas.setFillColor(gray: 1, alpha: 1)
            canvas.fill(CGRect(x: 0, y: 0, width: 80, height: 32))
            canvas.setFillColor(gray: 0, alpha: 1)
            let text = NSAttributedString(
                string: word, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            canvas.textPosition = CGPoint(x: 4, y: 7)
            CTLineDraw(CTLineCreateWithAttributedString(text), canvas)
            return try BGRImage(#require(canvas.makeImage()))
        }
    }

    /// Move every box. A single pixel tags the crop and changes on exactly
    /// the requested fraction of boxes each frame. Detection is outside timing.
    func detection(reused: Int, round: Int, count: Int = 100, pairs: Bool = false) -> RivokOCR.Detection {
        let width = 900, height = ((count + 9) / 10) * 40
        var image = BGRImage(width: width, height: height, data: Array(repeating: 255, count: width * height * 3))
        var boxes: [(x1: Int, y1: Int, x2: Int, y2: Int)] = []
        for index in 0..<count {
            let tag = pairs ? index / 2 : index
            let glyph = glyphs[tag % glyphs.count]
            let x = 90 * (index % 10) + round % 7
            let y = 40 * (index / 10) + round % 5
            boxes.append((x, y, x + glyph.width, y + glyph.height))
            for row in 0..<glyph.height {
                let first = ((y + row) * width + x) * 3
                let start = row * glyph.width * 3
                image.data[first..<(first + glyph.width * 3)] = glyph.data[start..<(start + glyph.width * 3)]
            }
            let pixel = (y * width + x) * 3
            image.data[pixel] = UInt8(truncatingIfNeeded: tag)
            image.data[pixel + 1] = tag < reused ? 0 : UInt8(round + 1)
            if tag >= 256 { image.data[pixel + 2] = UInt8(tag >> 8) }
        }
        return RivokOCR.Detection(image: image, boxes: boxes, result: OCRResult())
    }
}

private struct Output: Equatable {
    struct Crop: Equatable {
        let ctc, prediction: [UInt8]
        let confidence: UInt64
        let usedNRTR: Bool
        let geometry: [Int]
    }
    let crops: [Crop]
    let text: [UInt8]
    let layout: Data
    let fallbacks: Int

    init(_ result: OCRResult, image: BGRImage) throws {
        let observation = RivokOCR.observation(result.lines, width: image.width, height: image.height)
        text = Array(observation.text.utf8)
        layout = try RCL1Codec.encode(observation.lines)
        fallbacks = result.fallbackCount
        crops = result.crops.map {
            Crop(
                ctc: Array($0.ctcText.utf8), prediction: Array($0.prediction.utf8),
                confidence: $0.confidence.bitPattern, usedNRTR: $0.usedNRTR,
                geometry: [$0.box.x1, $0.box.y1, $0.box.x2, $0.box.y2, $0.tensorWidth ?? -1])
        }
    }
}

private func recognizer(
    bytes: Int, recognitionModels: LiveCTCModels? = nil, firstSource: OCRHints.Source = .archive
) throws -> RivokOCR {
    var config = RivokOCRConfiguration.word
    config.ctc = "server-svtrv2/ctc.int8.onnx"
    config.nrtrHebrewOnlyGate = true
    config.maxNRTRFallbacks = 0
    config.hebrewProbeCount = 8
    config.maxSide = 960
    config.maxWidth = 256
    config.batchSize = 1
    config.recognitionCacheBytes = bytes
    config.concurrentBatches = min(3, max(2, ProcessInfo.processInfo.activeProcessorCount / 5))
    return try RivokOCR(
        runtime: OrtRuntime(intraOpThreads: 1), modelsDirectory: models.rivok.path, configuration: config,
        recognitionModels: recognitionModels, firstSource: firstSource)
}

extension PerformanceTests {
    @Test(.enabled(if: models.rivokReady, "Set RECALLD_PERF_MODELS to the locally provisioned models directory"))
    func rivokPeerParity() throws {
        let screen = try SyntheticScreen()
        let group = LiveCTCModels()
        let direct = try recognizer(bytes: 0)
        let first = try recognizer(bytes: 8 << 20, recognitionModels: group)
        let next = try recognizer(bytes: 8 << 20, recognitionModels: group)
        for round in 0..<3 {
            let detection = screen.detection(reused: round == 2 ? 11 : 12, round: round, count: 12)
            let worker = round == 0 ? first : next
            let before = worker.recognitionCache.inferredBatches
            let expected = try direct.read(detection, latinRegions: [])
            let actual = try worker.read(detection, latinRegions: [])
            let lhs = try Output(expected, image: detection.image)
            let rhs = try Output(actual, image: detection.image)
            try #require(expected.crops.count == 12 && lhs == rhs)
            // The second worker sees moved identical crops, then one changed image.
            try #require(worker.recognitionCache.inferredBatches - before == [12, 0, 1][round])
        }
    }

    @Test(.enabled(if: models.rivokReady, "Set RECALLD_PERF_MODELS to the locally provisioned models directory"))
    func rivokRepeatedAndDenseParity() throws {
        let screen = try SyntheticScreen()
        let reference = try recognizer(bytes: 0)
        for pairs in [true, false] {
            let cached = try recognizer(bytes: 8 << 20)
            let count = pairs ? 100 : 540
            for round in 0..<2 {
                let detection = screen.detection(reused: count, round: round, count: count, pairs: pairs)
                let before = cached.recognitionCache.inferredBatches
                let expected = try reference.read(detection, latinRegions: [])
                let actual = try cached.read(detection, latinRegions: [])
                try #require(expected.crops.count == count)
                let lhs = try Output(expected, image: detection.image)
                let rhs = try Output(actual, image: detection.image)
                try #require(lhs == rhs)
                // The dense second pass should reuse all 512 retained batches.
                let calls = pairs ? [50, 0] : [540, 28]
                try #require(cached.recognitionCache.inferredBatches - before == calls[round])
                try #require(cached.recognitionCache.payloadBytes <= 8 << 20)
            }
        }
    }

    @Test(.enabled(if: models.rivokReady, "Set RECALLD_PERF_MODELS to the locally provisioned models directory"))
    func rivokReuse() throws {
        defer { Bench.resources("rivokReuse") }
        let screen = try SyntheticScreen()
        let old = try recognizer(bytes: 0)
        for reused in [0, 50, 90, 98] {
            // Screens in different scenarios share some pixels. Isolate their
            // caches so the measured reuse rate comes only from this workload.
            let new = try recognizer(bytes: 8 << 20)
            var initial = 0
            var before = Bench.Times()
            var after = Bench.Times()
            for i in 0..<24 {
                if i == 3 {
                    initial = new.recognitionCache.inferredBatches
                    before = Bench.Times()
                    after = Bench.Times()
                }
                let detection = screen.detection(reused: reused, round: i + reused)
                let lhs: OCRResult
                let rhs: OCRResult
                if i.isMultiple(of: 2) {
                    lhs = try before.sample { try old.read(detection, latinRegions: []) }
                    rhs = try after.sample { try new.read(detection, latinRegions: []) }
                } else {
                    rhs = try after.sample { try new.read(detection, latinRegions: []) }
                    lhs = try before.sample { try old.read(detection, latinRegions: []) }
                }
                try #require(lhs.crops.count == 100)
                let reference = try Output(lhs, image: detection.image)
                let result = try Output(rhs, image: detection.image)
                try #require(reference == result)
                try #require(
                    lhs.lines.contains { $0.text.unicodeScalars.contains(where: HebrewPostProcessor.isHebrewBlock) })
            }
            let calls = new.recognitionCache.inferredBatches - initial
            try #require(calls == (100 - reused) * 21)
            try #require(new.recognitionCache.payloadBytes <= 8 << 20)
            print("CTC reuse=\(reused) before=2100 after=\(calls) payload_bytes=\(new.recognitionCache.payloadBytes)")
            print("BENCH rivok-\(reused) n=21 before \(before.summary) after \(after.summary)")
        }
        // Probe and continuation order are recomputed on each frame, even for hits.
        let new = try recognizer(bytes: 8 << 20)
        let moved = screen.detection(reused: 98, round: 177)
        for forceFull in [false, true, false] {
            let left = try old.read(moved, latinRegions: [], forceFull: forceFull)
            let right = try new.read(moved, latinRegions: [], forceFull: forceFull)
            try #require(try Output(left, image: moved.image) == Output(right, image: moved.image))
        }
    }
}

private let liveGraph = ProcessInfo.processInfo.environment["RECALLD_LIVE_CTC_MODEL"].map { URL(filePath: $0) }

private actor PairedReader {
    let engine: RivokOCR
    let source: OCRHints.Source

    init(group: LiveCTCModels, source: OCRHints.Source) throws {
        self.source = source
        engine = try recognizer(bytes: 8 << 20, recognitionModels: group, firstSource: source)
    }

    func run(_ detection: RivokOCR.Detection) throws -> (Output, Int) {
        let count = engine.recognitionCache.inferredBatches
        let value = try engine.read(detection, latinRegions: [], source: source)
        return (try Output(value, image: detection.image), engine.recognitionCache.inferredBatches - count)
    }
}

extension PerformanceTests {
    // A live-reader speedup must survive a zero-byte recognition cache. Keep
    // detection, reference inference and equality checks outside the timed read.
    @Test(.enabled(if: models.rivokReady && liveGraph != nil))
    func liveCTCUncachedWords() throws {
        let screen = try SyntheticScreen()
        let group = LiveCTCModels(liveResource: liveGraph)
        let live = try recognizer(bytes: 0, recognitionModels: group, firstSource: .liveRing)
        let stock = try recognizer(bytes: 0)
        _ = try live.read(screen.detection(reused: 0, round: 99, count: 6), latinRegions: [], source: .liveRing)
        for count in [24, 160, 480] {
            let frame = screen.detection(reused: 0, round: 1, count: count)
            let expected = try Output(stock.read(frame, latinRegions: []), image: frame.image)
            try #require(expected.crops.count == count)
            for round in 1...(Bench.stress ? 5 : 1) {
                let before = EnergyCounters.shared.snapshot()
                let start = Bench.Instant()
                let result = try live.read(frame, latinRegions: [], source: .liveRing)
                let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start.cpu
                let wall = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start.wall
                let after = EnergyCounters.shared.snapshot()
                try #require(after.liveCTCBatches - before.liveCTCBatches == Int64(count))
                try #require(after.liveCTCFallbacks == before.liveCTCFallbacks)
                try #require(after.stockCTCBatches == before.stockCTCBatches)
                let actual = try Output(result, image: frame.image)
                try #require(actual == expected)
                print("FRESH words=\(count) round=\(round) cpu_ns=\(cpu) wall_ns=\(wall)")
            }
        }
    }

    @Test(.enabled(if: models.rivokReady && liveGraph != nil))
    func liveCTCPairedScreens() async throws {
        try await pairedScreens(source: .liveRing)
    }

    @Test(.enabled(if: models.rivokReady))
    func archiveCTCPairedScreens() async throws {
        let before = EnergyCounters.shared.snapshot()
        try await pairedScreens(source: .archive)
        let after = EnergyCounters.shared.snapshot()
        #expect(after.liveCTCLoads == before.liveCTCLoads)
        #expect(after.liveCTCBatches == before.liveCTCBatches)
        #expect(after.stockCTCBatches > before.stockCTCBatches)
    }

    // Simultaneous frames must keep the layout, confidence bits and decoded strings
    // of independent uncached stock reads, including after text changes.
    private func pairedScreens(source: OCRHints.Source) async throws {
        let screen = try SyntheticScreen()
        let direct = try recognizer(bytes: 0)
        let group = LiveCTCModels(liveResource: liveGraph)
        let a = try PairedReader(group: group, source: source)
        let b = try PairedReader(group: group, source: source)
        let warm = screen.detection(reused: 0, round: 200, count: 6)
        _ = try await a.run(warm)
        _ = try await b.run(warm)
        // Run the dense stress case first, before an earlier pair can prime any of its crops.
        var cases = [(0, 160, 0), (2, 160, 144), (4, 160, 144), (6, 600, 580), (8, 600, 580)]
        if Bench.stress { cases.insert((10, 1200, 1180), at: 0) }
        for (round, count, common) in cases {
            let left = screen.detection(reused: common, round: round, count: count)
            let right = screen.detection(reused: common, round: round + 1, count: count)
            let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            let wall = clock_gettime_nsec_np(CLOCK_MONOTONIC)
            async let first = a.run(left)
            async let second = b.run(right)
            let (lhs, rhs) = try await (first, second)
            let wallMS = (clock_gettime_nsec_np(CLOCK_MONOTONIC) - wall) / 1_000_000
            let cpuMS = (clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpu) / 1_000_000
            print(
                "PAIRED frame=\(round) words=\(count) common=\(common) calls=\(lhs.1+rhs.1) cpu_ms=\(cpuMS) wall_ms=\(wallMS)"
            )
            let expectedLeft = try Output(direct.read(left, latinRegions: []), image: left.image)
            let expectedRight = try Output(direct.read(right, latinRegions: []), image: right.image)
            #expect(lhs.0 == expectedLeft)
            #expect(rhs.0 == expectedRight)
        }
    }
}

extension PerformanceTests {
    @Test(.enabled(if: models.rivokReady))
    func liveCTCRoutesAndRetries() throws {
        let scratch = RecalldPaths.testScratch()
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let graph = scratch.appending(path: LiveCTCGraph.cacheName)
        let detection = try SyntheticScreen().detection(reused: 16, round: 1, count: 16)
        let group = LiveCTCModels(liveResource: nil, cache: graph)
        let reader = try recognizer(bytes: 8 << 20, recognitionModels: group)
        func output(_ worker: RivokOCR, _ source: OCRHints.Source, full: Bool = true) throws -> Output {
            let result = try worker.read(detection, latinRegions: [], forceFull: full, source: source)
            return try Output(result, image: detection.image)
        }
        let start = EnergyCounters.shared.snapshot()
        let original = try output(reader, .archive)
        #expect(!FileManager.default.fileExists(atPath: graph.path))
        #expect(EnergyCounters.shared.snapshot().liveCTCLoads == start.liveCTCLoads)
        #expect(try output(reader, .liveRing) == original)
        let firstBuild = try #require(LiveCTCModels.Revision(path: graph.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: graph.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        if let liveGraph {
            #expect(FileManager.default.contentsEqual(atPath: graph.path, andPath: liveGraph.path))
        }
        #expect(try output(reader, .archive) == original)
        let other = try recognizer(bytes: 0, recognitionModels: group, firstSource: .liveRing)
        #expect(try output(other, .liveRing, full: false) == output(other, .archive, full: false))
        let hot = EnergyCounters.shared.snapshot()
        #expect(hot.liveCTCLoads - start.liveCTCLoads == 1)
        #expect(hot.liveCTCBatches - start.liveCTCBatches > 16)
        #expect(hot.stockCTCBatches - start.stockCTCBatches > 16)
        #expect(hot.liveCTCFallbacks == start.liveCTCFallbacks)
        group.live.unload()
        #expect(try output(other, .liveRing) == original)
        #expect(EnergyCounters.shared.snapshot().liveCTCLoads - start.liveCTCLoads == 2)
        #expect(LiveCTCModels.Revision(path: graph.path) == firstBuild)

        // The verifier must reject even a same-length modification, regenerate
        // from the pinned source, and never send the damaged bytes to ORT.
        group.live.unload()
        let verified = try Data(contentsOf: graph)
        var corrupted = verified
        corrupted[corrupted.count / 2] ^= 1
        try corrupted.write(to: graph, options: .atomic)
        #expect(try output(other, .liveRing) == original)
        let repaired = try Data(contentsOf: graph)
        #expect(verified == repaired)

        // Corrupt only a disposable resource. Even after restoring it, the
        // same pipeline must keep using stock, without a retry storm.
        let broken = scratch.appending(path: "invalid.onnx")
        try Data([0, 1, 2]).write(to: broken)
        let damaged = try recognizer(
            bytes: 0, recognitionModels: LiveCTCModels(liveResource: broken), firstSource: .liveRing)
        #expect(try output(damaged, .liveRing) == original)
        try Data(contentsOf: graph).write(to: broken)
        #expect(try output(damaged, .liveRing) == original)
        let after = EnergyCounters.shared.snapshot()
        #expect(after.liveCTCLoads - start.liveCTCLoads == 3)
        #expect(after.liveCTCFallbacks - start.liveCTCFallbacks == 1)
        #expect(after.stockCTCBatches - hot.stockCTCBatches == 32)
    }
}
