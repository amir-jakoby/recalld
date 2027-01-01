import CoreGraphics
import CoreText
import CoreVideo
import Foundation
import ImageIO
import RecalldCore
import Synchronization
import Testing
import Vision

@testable import RecalldMedia

struct OCRTests {
    private func render() throws -> (CGImage, NormalizedRect) {
        let context = try StillStore.canvas(width: 1000, height: 420)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1000, height: 420))
        context.setFillColor(gray: 0, alpha: 1)
        let font = CTFontCreateWithName("Helvetica" as CFString, 62, nil)
        let text = NSAttributedString(
            string: "Project Atlas",
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ])
        context.textPosition = CGPoint(x: 140, y: 315)
        let line = CTLineCreateWithAttributedString(text)
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            .offsetBy(dx: context.textPosition.x, dy: context.textPosition.y)
        CTLineDraw(line, context)
        return (
            try #require(context.makeImage()), NormalizedRect(imageRect: bounds, in: CGSize(width: 1000, height: 420))
        )
    }

    static var supportsSurfaces: Bool {
        var attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA), size: .init(width: 64, height: 64))
        attributes.backing = .ioSurface
        do {
            _ = try CVMutablePixelBuffer(attributes)
            return true
        } catch { return false }
    }

    /// Virtualized Apple Silicon CI VMs can allocate IOSurfaces while lacking E5RT ANE/GPU
    /// compilation for Vision's `RecognizeTextRequest`. Guard only when Vision itself fails to
    /// compile on the host, while always exercising real Vision OCR on bare-metal Macs.
    static var supportsVisionCompiler: Bool {
        guard supportsSurfaces else { return false }
        let isCI = ProcessInfo.processInfo.environment["CI"] != nil
        guard isCI else { return true }
        let supported = Mutex(false)
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            defer { sem.signal() }
            if let ctx = try? StillStore.canvas(width: 64, height: 32) {
                ctx.setFillColor(gray: 1, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
                if let img = ctx.makeImage(), (try? await VisionOCREngine().recognize(img)) != nil {
                    supported.withLock { $0 = true }
                }
            }
        }
        _ = sem.wait(timeout: .now() + 10)
        return supported.withLock { $0 }
    }

    @Test func coreTextBoundsConvertToRCL1() throws {
        let (_, rect) = try render()
        try verify(VisionOCREngine.observation([("Project Atlas", rect)]))
    }

    @Test(.enabled(if: Self.supportsVisionCompiler, "Vision E5RT compiler unavailable on this host"))
    func visionMatchesRenderedTopLeftGeometry() async throws {
        let (image, _) = try render()
        try verify(await VisionOCREngine().recognize(image))
    }

    @Test func liveVisionBandExpandsInPreparedCoordinates() {
        let ticket = LiveVisionReuse(
            key: .init(segmentID: 1, chunkID: 1, hints: OCRHints()), target: LiveVisionSlot(),
            sourceHeight: 840, source: LiveVisionSlot(), changedRows: 400..<420)
        func allowed(_ y: CGFloat) -> Bool {
            ticket.unchanged(CGRect(x: 5, y: y, width: 100, height: 12), height: 420)
        }
        #expect(allowed(156))
        #expect(!allowed(157))
        #expect(!allowed(209))
        #expect(!allowed(241))
        #expect(allowed(242))
        #expect(!allowed(-1))
        #expect(!allowed(409))
    }

    @Test(.enabled(if: Self.supportsVisionCompiler, "Vision E5RT compiler unavailable on this host"))
    func liveVisionMatchesAllCoverageAfterEditsAndExactReturns() async throws {
        let (image, _) = try render()
        let size = CGSize(width: image.width, height: image.height)
        let engine = VisionOCREngine()
        let slot = LiveVisionSlot()
        let key = LiveVisionReuse.Key(segmentID: 1, chunkID: 1, hints: OCRHints())
        let first = LiveVisionReuse(key: key, target: slot, sourceHeight: 420)
        let value = try await engine.recognizeWithCoverage(image, reuse: first)
        #expect(!value.rows.isEmpty)
        first.save(value)
        func compare(_ a: VisionCoverage, _ b: VisionCoverage) {
            #expect(a.observation.text.utf8.elementsEqual(b.observation.text.utf8))
            #expect(a.observation.lines == b.observation.lines)
            #expect(a.latinRegions == b.latinRegions)
            #expect(a.latinWords == b.latinWords)
            #expect(a.strictASCII == b.strictASCII)
        }
        let exact = LiveVisionReuse(
            key: key, target: LiveVisionSlot(), sourceHeight: 420, source: slot, changedRows: 0..<0)
        compare(try await engine.recognizeWithCoverage(image, reuse: exact), value)
        let context = try StillStore.canvas(width: 1000, height: 420)
        context.draw(image, in: CGRect(origin: .zero, size: size))
        context.setFillColor(gray: 0.3, alpha: 1)
        context.fill(CGRect(x: 5, y: 5, width: 50, height: 10))
        let changed = try #require(context.makeImage())
        let patch = LiveVisionReuse(
            key: key, target: LiveVisionSlot(), sourceHeight: 420, source: slot, changedRows: 405..<415)
        let stock = try await engine.recognizeWithCoverage(changed)
        compare(try await engine.recognizeWithCoverage(changed, reuse: patch), stock)
        slot.retire()
        #expect(exact.previous(size: size, maxWidth: 2048) == nil)
    }

    @Test(.enabled(if: Self.supportsVisionCompiler, "Vision E5RT compiler unavailable on this host"))
    func liveVisionPublishesOnlyCompletedLiveResults() async throws {
        let (image, _) = try render()
        let empty = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let pipeline = BilingualOCRPipeline(models: LocalModels(root: empty))
        for (live, bilingual) in [(true, false), (true, true), (false, false)] {
            var hints = OCRHints(alwaysBilingual: bilingual)
            hints.source = live ? .liveRing : .archive
            let key = LiveVisionReuse.Key(segmentID: 1, chunkID: 2, hints: hints)
            let target = LiveVisionSlot()
            hints.liveVision = LiveVisionReuse(key: key, target: target, sourceHeight: image.height)
            let first = await pipeline.recognize(image, hints: hints)
            #expect(first.failed == bilingual)
            #expect(first.observations.map(\.source) == [.visionOCR])
            #expect((target.available(for: key) == true) == (live && !bilingual))
            if live && !bilingual {
                let next = LiveVisionSlot()
                let ticket = LiveVisionReuse(
                    key: key, target: next, sourceHeight: image.height, source: target, changedRows: 0..<0)
                hints.liveVision = ticket
                let saved = try #require(
                    ticket.previous(size: CGSize(width: image.width, height: image.height), maxWidth: 1920))
                #expect(saved.latinRegions.isEmpty && saved.latinWords.isEmpty)
                #expect(saved.strictASCII.isEmpty && saved.rows.isEmpty)
                let stock = try await VisionOCREngine().recognizeWithCoverage(image, maxWidth: 1920)
                #expect(!stock.latinRegions.isEmpty && !stock.latinWords.isEmpty)
                #expect(stock.observation.lines == saved.observation.lines)
                #expect(stock.observation.text.utf8.elementsEqual(saved.observation.text.utf8))
                let repeated = await pipeline.recognize(image, hints: hints)
                #expect(!repeated.failed)
                #expect(repeated.observations.first?.lines == first.observations.first?.lines)
                try verify(#require(repeated.observations.first))
                #expect(next.available(for: key) == true)
            }
        }
        await pipeline.releaseMemory()
    }

    @Test func bilingualReturnRequiresExactLiveProofAndDiesWithTheSlot() throws {
        var hints = OCRHints(hebrewKeyboard: true)
        hints.source = .liveRing
        let size = CGSize(width: 480, height: 320)
        let key = LiveVisionReuse.Key(segmentID: 3, chunkID: 7, hints: hints)
        let primary = VisionCoverage(
            observation: Observation(.visionOCR, "Local"), latinRegions: [], latinWords: [], strictASCII: [],
            size: size, maxWidth: 2048, rows: [:])
        let second = try #require(
            LiveVisionReuse.Hebrew(observation: Observation(.paddleOCRHe, "בדיקה"), worker: 0, generation: UUID()))
        let oversized = Observation(.paddleOCRHe, String(repeating: "א", count: 32_769))
        #expect(LiveVisionReuse.Hebrew(observation: oversized, worker: 0, generation: UUID()) == nil)
        let slot = LiveVisionSlot()
        let first = LiveVisionReuse(key: key, target: slot, sourceHeight: 320)
        first.save(primary, hebrew: second)
        func probe(_ rows: Range<Int>) -> LiveVisionReuse {
            LiveVisionReuse(
                key: key, target: LiveVisionSlot(), sourceHeight: 320, source: slot, changedRows: rows)
        }
        let exact = probe(0..<0)
        #expect(exact.matches(hints))
        #expect(exact.exact(size: size, maxWidth: 2048)?.hebrew === second)
        #expect(exact.exact(size: size, maxWidth: 1920) == nil)
        #expect(exact.exact(size: .zero, maxWidth: 2048) == nil)
        #expect(probe(0..<1).exact(size: size, maxWidth: 2048) == nil)
        hints.hebrewScript = true
        #expect(!exact.matches(hints))
        hints.hebrewScript = false
        hints.source = .archive
        #expect(!exact.matches(hints))
        slot.retire()
        first.save(primary, hebrew: second)
        #expect(exact.exact(size: size, maxWidth: 2048) == nil)
    }

    @Test func linearResizeMatchesDirectBilinearWeights() {
        // Evaluate all four source samples directly. Include single pixels, edges,
        // repeatedly reused rows, skipped rows and both odd and even dimensions.
        func factors(_ i: Int, _ from: Int, _ to: Int) -> [(Int, Int)] {
            let position = (Double(i) + 0.5) / (Double(to) / Double(from)) - 0.5
            let left = Int(floor(position))
            let far = Int(((position - Double(left)) * 256).rounded(.toNearestOrEven))
            return [(max(0, left), 256 - far), (min(from - 1, left + 1), far)]
        }
        for (sw, sh) in [(1, 1), (1, 17), (8, 1), (13, 9), (56, 63), (113, 8)] {
            let bytes = (0..<(sw * sh * 3)).map { UInt8(truncatingIfNeeded: $0 * 37 + $0 / 3) }
            let source = BGRImage(width: sw, height: sh, data: bytes)
            for (w, h) in [(sw, sh), (1, 1), (31, 37), (7, 3), (48, 16), (64, 48)] {
                let result = resizeLinear(source, width: w, height: h)
                var expected: [UInt8] = []
                for y in 0..<h {
                    for x in 0..<w {
                        for c in 0..<3 {
                            var value = 0
                            for (sy, wy) in factors(y, sh, h) {
                                for (sx, wx) in factors(x, sw, w) {
                                    value += Int(bytes[(sy * sw + sx) * 3 + c]) * wx * wy
                                }
                            }
                            expected.append(UInt8((value + 32768) >> 16))
                        }
                    }
                }
                #expect(result.width == w && result.height == h)
                #expect(result.data.elementsEqual(expected))
            }
        }
    }

    @Test(.enabled(if: Self.supportsVisionCompiler, "Vision E5RT compiler unavailable on this host"))
    func missingHebrewModelKeepsVisionOutput() async throws {
        let (image, _) = try render()
        let empty = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let pipeline = BilingualOCRPipeline(models: LocalModels(root: empty))
        let extraction = await pipeline.recognize(image, hints: OCRHints(alwaysBilingual: true))
        #expect(extraction.failed)
        #expect(extraction.observations.map(\.source) == [.visionOCR])
        let vision = try #require(extraction.observations.first)
        try verify(vision)
        let available = await pipeline.hasHebrewModel()
        #expect(!available)
        await pipeline.releaseMemory()
    }

    @Test func cancelledOCRReturnsNoPartialResults() async throws {
        let (image, _) = try render()
        let empty = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let pipeline = BilingualOCRPipeline(models: LocalModels(root: empty))
        let extraction = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await pipeline.recognize(image, hints: OCRHints(alwaysBilingual: true))
        }.value
        #expect(!extraction.failed)
        #expect(extraction.observations.isEmpty)
    }

    private func verify(_ result: Observation) throws {
        #expect(result.source == .visionOCR)
        #expect(result.text.lowercased().contains("atlas"))
        let decoded = try RCL1Codec.decode(RCL1Codec.encode(result.lines))
        let line = try #require(decoded.first)
        let rect = line.rect(width: 1000, height: 420)
        #expect((120...160).contains(rect[0]))
        #expect((40...85).contains(rect[1]))
        #expect((25...90).contains(rect[3]))
        #expect(line.start == 0)
        #expect(Int(line.length) <= result.text.utf8.count)
    }

    @Test func hebrewGateAndLayoutUseLogicalUTF8() throws {
        #expect(!OCRHints(title: "Docs").needsHebrew)
        #expect(OCRHints(title: "Docs אב").needsHebrew)
        #expect(OCRHints(axText: "\u{05fe}").needsHebrew)
        #expect(OCRHints(hebrewKeyboard: true).needsHebrew)
        #expect(OCRHints(hebrewApp: true).needsHebrew)
        #expect(OCRHints(alwaysBilingual: true).needsHebrew)
        var config = RivokOCRConfiguration.word
        config.batchSize = 32
        #expect(config.batchLimit(width: 624) == 4)
        #expect(config.batchLimit(width: 640) == 1)
        #expect(config.needsNRTR(text: "deploy", confidence: 0.5))
        config.nrtrHebrewOnlyGate = true
        #expect(!config.needsNRTR(text: "deploy2", confidence: 0.5))
        #expect(config.needsNRTR(text: "deploy2", confidence: 0.499))
        #expect(!config.needsNRTR(text: "בדיקה", confidence: 0.8))
        #expect(config.needsNRTR(text: "בדיקה7", confidence: 0.8))
        #expect(config.needsNRTR(text: "בדיקהCI", confidence: 0.8))
        let result = RivokOCR.observation(
            [
                OCRLine(box: (10, 20, 110, 40), text: "בדיקה CI", wordCount: 2),
                OCRLine(box: (30, 50, 130, 80), text: "שלום", wordCount: 1),
            ], width: 200, height: 100)
        #expect(result.source == .paddleOCRHe)
        #expect(result.text == "בדיקה CI\nשלום")
        #expect(result.lines[1].start == UInt32("בדיקה CI\n".utf8.count))
        #expect(result.lines[1].length == 8)
        #expect(result.lines[0].minY == 13107)
        #expect(try RCL1Codec.decode(RCL1Codec.encode(result.lines)) == result.lines)
    }

    @Test func visionCoverageKeepsAmbiguousCropsForRivok() {
        #expect(VisionOCREngine.isConfidentLatin("Build step 42", confidence: 1))
        #expect(VisionOCREngine.isConfidentLatin("Has items (1) • Needs me (1) — Tab-5", confidence: 0.9))
        #expect(!VisionOCREngine.isConfidentLatin("Build step 42", confidence: 0.4))
        #expect(!VisionOCREngine.isConfidentLatin("Build שלום", confidence: 1))
        #expect(!VisionOCREngine.isConfidentLatin("...", confidence: 1))
        let word = (x1: 30, y1: 20, x2: 90, y2: 40)
        #expect(RivokOCR.covered(word, by: [CGRect(x: 34, y: 22, width: 52, height: 16)]))
        #expect(!RivokOCR.covered(word, by: []))
        #expect(!RivokOCR.covered(word, by: [CGRect(x: 10, y: 22, width: 52, height: 16)]))
        #expect(!RivokOCR.covered(word, by: [CGRect(x: 10, y: 38, width: 100, height: 16)]))
        #expect(!RivokOCR.covered(word, by: [CGRect(x: 10, y: 29, width: 100, height: 3)]))
    }

    @Test func visionCoverageRequiresConsensusAndKeepsUncoveredWords() {
        let boxes = (0..<20).map { i in (x1: i * 20, y1: 10, x2: i * 20 + 16, y2: 30) }
        let region = CGRect(x: 0, y: 10, width: 360, height: 20)
        let remaining = RivokOCR.recognitionBoxes(boxes, latinRegions: [region])
        #expect(remaining.map(\.x1) == [360, 380])
        #expect(RivokOCR.recognitionBoxes(Array(boxes.prefix(3)), latinRegions: [region]).count == 3)
        #expect(RivokOCR.recognitionBoxes(boxes, latinRegions: [region.offsetBy(dx: -160, dy: 0)]).count == 20)
        #expect(RivokOCR.recognitionBoxes(boxes, latinRegions: []).count == 20)
        let partial = region.offsetBy(dx: -100, dy: 0)
        let code = (x1: 20, y1: 10, x2: 180, y2: 30)
        let mixed = RivokOCR.recognitionBoxes(boxes + [code], latinRegions: [partial])
        #expect(mixed.map(\.x1) == [260, 280, 300, 320, 340, 360, 380, 20])
    }

    @Test func mixedScreensRequireAWholeVisionWordForLongCrops() {
        let short = (0..<16).map { i in (x1: i * 20, y1: 10, x2: i * 20 + 15, y2: 30) }
        let long = (x1: 50, y1: 40, x2: 150, y2: 60)
        let boxes = short + [long]
        let lines = [CGRect(x: 0, y: 10, width: 200, height: 20), CGRect(x: 0, y: 40, width: 250, height: 20)]
        func kept(_ word: CGRect) -> Bool {
            RivokOCR.recognitionBoxes(boxes, latinRegions: lines, latinWords: [word]).contains { $0.y1 == 40 }
        }
        #expect(!kept(CGRect(x: 55, y: 42, width: 90, height: 16)))
        #expect(kept(CGRect(x: 55, y: 42, width: 47, height: 16)))
        #expect(kept(CGRect(x: 55, y: 23, width: 90, height: 16)))
    }

    @Test func ortScratchAlignmentAndBounds() throws {
        #expect(OrtScratch.allocate(0) == nil)
        #expect(OrtScratch.allocate(Int.max) == nil)
        OrtScratch.release(nil)
        for size in [1, OrtScratch.threshold - 1, OrtScratch.threshold, OrtScratch.threshold + 1] {
            let buffer = try #require(OrtScratch.allocate(size))
            defer { OrtScratch.release(buffer) }
            #expect(Int(bitPattern: buffer) % 64 == 0)
            buffer.storeBytes(of: UInt8(5), toByteOffset: size - 1, as: UInt8.self)
            #expect(buffer.load(fromByteOffset: size - 1, as: UInt8.self) == 5)
        }
    }

    @Test func overlappingRuntimesKeepTheirAllocator() async {
        // A fresh process gives the first runtime an empty ORT environment.
        await #expect(processExitsWith: .success) {
            for releaseFirst in [true, false] {
                var first: OrtRuntime? = try OrtRuntime()
                var second: OrtRuntime? = try OrtRuntime()
                guard first?.usesScratch == true, second?.usesScratch == true else { exit(1) }
                if releaseFirst { first = nil } else { second = nil }
                guard let survivor = first ?? second else { exit(2) }
                var shared = Optional(survivor.allocator)
                try survivor.check(
                    survivor.api.pointee.GetSharedAllocator(
                        survivor.env, survivor.cpuMemory, &shared))
                guard let shared, shared != survivor.allocator,
                    let memory = shared.pointee.Alloc(shared, OrtScratch.threshold)
                else { exit(3) }
                shared.pointee.Free(shared, memory)
                withExtendedLifetime(survivor) {}
            }
        }
    }

    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["RECALLD_PHASE0_FIXTURES"] != nil,
            "Opt-in Phase 0 synthetic model tests"))
    func parallelSingleCropsPreserveSerialResultsAndOrder() throws {
        let root = try #require(ProcessInfo.processInfo.environment["RECALLD_PHASE0_FIXTURES"])
        let directory = URL(filePath: root).appending(path: "models/rivok").path
        let runtime = try OrtRuntime()
        let image = try BGRImage(render().0)
        let samples = try [(125, 530), (132, 333), (350, 510), (165, 279)].map { left, right in
            try #require(image.crop((left, 40, right, 128)))
        }
        // Include repeated widths, a partial final group and independent INT8 scales.
        let crops = (0..<17).map { samples[$0 % samples.count] }
        func recognize(workers: Int) throws -> [OCRCropTrace] {
            var config = RivokOCRConfiguration.word
            config.ctc = "server-svtrv2/ctc.int8.onnx"
            config.batchSize = 1
            config.concurrentBatches = workers
            config.maxWidth = 256
            config.maxNRTRFallbacks = 0
            let engine = try RivokOCR(runtime: runtime, modelsDirectory: directory, configuration: config)
            var traces = crops.map { OCRCropTrace(box: (0, 0, $0.width, $0.height)) }
            var timings: [String: Double] = [:]
            _ = try engine.recognize(crops, traces: &traces, timings: &timings)
            return traces
        }
        let serial = try recognize(workers: 1)
        let parallel = try recognize(workers: 3)
        #expect(Set(serial.map(\.ctcText)).count > 1)
        #expect(parallel.count == serial.count)
        for (actual, expected) in zip(parallel, serial) {
            let identical = actual.ctcText.utf8.elementsEqual(expected.ctcText.utf8)
            #expect(identical)
            #expect(actual.confidence == expected.confidence)
            #expect(actual.tensorWidth == expected.tensorWidth)
        }
    }

    @Test func bgrImagePreservesExactChannelOrder() throws {
        let context = try StillStore.canvas(width: 2, height: 1)
        context.setFillColor(red: 0x12 / 255.0, green: 0x34 / 255.0, blue: 0x56 / 255.0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        context.setFillColor(red: 0xAA / 255.0, green: 0xBB / 255.0, blue: 0xCC / 255.0, alpha: 1)
        context.fill(CGRect(x: 1, y: 0, width: 1, height: 1))
        let image = try #require(context.makeImage())
        let bgr = try BGRImage(image)
        #expect(bgr.width == 2 && bgr.height == 1)
        #expect(bgr.data == [0x56, 0x34, 0x12, 0xCC, 0xBB, 0xAA])
    }

    @Test func lumaGridFiltersIsolatedNoiseAndExtractsDirtyROI() throws {
        func makeFrame(block: CGRect?) throws -> CGImage {
            let ctx = try StillStore.canvas(width: 640, height: 400)
            ctx.setFillColor(gray: 0.12, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
            if let block {
                ctx.setFillColor(gray: 0.92, alpha: 1)
                ctx.fill(block)
            }
            return try #require(ctx.makeImage())
        }
        let base = try #require(LumaGrid(image: makeFrame(block: nil)))
        let identical = try #require(LumaGrid(image: makeFrame(block: nil)))
        #expect(base.diff(against: identical).changedRatio == 0)
        #expect(base.diff(against: identical).dirtyRect == .zero)
        #expect(base.textEdgeDiff(against: identical) == 0)

        // A single 4x4 pixel dot (smaller than 1 cell cluster) is filtered out by 3x3 clustering.
        let dot = try #require(LumaGrid(image: makeFrame(block: CGRect(x: 100, y: 100, width: 4, height: 4))))
        #expect(base.diff(against: dot).changedRatio == 0)

        // A localized 160x100 UI update in the lower-right produces a compact dirty ROI (< 30% area).
        let updated = try #require(LumaGrid(image: makeFrame(block: CGRect(x: 420, y: 40, width: 160, height: 100))))
        let diff = base.diff(against: updated)
        #expect(diff.changedRatio > 0.04 && diff.changedRatio < 0.20)
        #expect(diff.dirtyArea > 0.05 && diff.dirtyArea < 0.35)
        #expect(diff.dirtyRect.minX > 0.55)
        #expect(base.textEdgeDiff(against: updated) > 0.5)
    }

    @Test func roiMergeRemapsCoordinatesAndPreservesUntouchedParentLines() throws {
        let parent = Observation.lines(
            [
                ("Header untouched", CGRect(x: 0.05, y: 0.08, width: 0.40, height: 0.04)),
                ("Old chat line", CGRect(x: 0.55, y: 0.55, width: 0.35, height: 0.04)),
                ("Footer untouched", CGRect(x: 0.05, y: 0.90, width: 0.40, height: 0.04)),
            ], source: .visionOCR)
        let roiRect = CGRect(x: 0.50, y: 0.50, width: 0.50, height: 0.20)
        let roiObs = Observation.lines(
            [("New chat reply", CGRect(x: 0.10, y: 0.25, width: 0.60, height: 0.20))],
            source: .visionOCR)
        let merged = Observation.mergingROI(roiObs, roiRect: roiRect, into: parent)
        #expect(merged.source == .visionOCR)
        #expect(merged.text == "Header untouched\nNew chat reply\nFooter untouched")
        #expect(merged.lines.count == 3)
        let decoded = try RCL1Codec.decode(RCL1Codec.encode(merged.lines))
        let midRect = decoded[1].rect(width: 1000, height: 1000)
        #expect((545...555).contains(midRect[0]))
        #expect((545...555).contains(midRect[1]))
    }

    @Test func confirmedHebrewRejectsIsolatedTwoLetterArtifacts() {
        #expect(!BilingualOCRPipeline.hasConfirmedHebrew(Observation(.paddleOCRHe, "יס")))
        #expect(!BilingualOCRPipeline.hasConfirmedHebrew(Observation(.paddleOCRHe, "Build step רי ok")))
        #expect(BilingualOCRPipeline.hasConfirmedHebrew(Observation(.paddleOCRHe, "שלום נועה")))
        #expect(BilingualOCRPipeline.hasConfirmedHebrew(Observation(.paddleOCRHe, "בדיקה")))
    }

    @Test func probeSelectionPrioritizesVisionUncoveredBoxesOverEnglishChrome() {
        // 40 English boxes covered by Vision's Latin mask + 4 uncovered Hebrew chat boxes.
        let english = (0..<40).map { i in (x1: 20, y1: 20 + i * 24, x2: 180, y2: 38 + i * 24) }
        let hebrew = (0..<4).map { i in (x1: 420, y1: 600 + i * 30, x2: 640, y2: 622 + i * 30) }
        let all = english + hebrew
        let latinRegions = [CGRect(x: 10, y: 10, width: 200, height: 1000)]
        let selected = RivokOCR.selectProbeIndices(all, probeCount: 8, latinRegions: latinRegions, latinWords: [])
        #expect(selected.count == 8)
        for heIdx in 40..<44 {
            #expect(selected.contains(heIdx), "Expected uncovered Hebrew box \(heIdx) to be probed")
        }
    }

    @Test func probeDetectsHebrewExpandsOnRealTwoAndThreeLetterWords() {
        var shortReal = OCRCropTrace(box: (0, 0, 40, 20))
        shortReal.prediction = "זה"
        shortReal.confidence = 0.85
        #expect(RivokOCR.probeDetectsHebrew([shortReal]))

        var lowConfNoise = OCRCropTrace(box: (0, 0, 40, 20))
        lowConfNoise.prediction = "זה"
        lowConfNoise.confidence = 0.50
        #expect(!RivokOCR.probeDetectsHebrew([lowConfNoise]))

        var threeLetter = OCRCropTrace(box: (0, 0, 80, 20))
        threeLetter.prediction = "מגניב"
        threeLetter.confidence = 0.62
        #expect(RivokOCR.probeDetectsHebrew([threeLetter]))

        var english = OCRCropTrace(box: (0, 0, 80, 20))
        english.prediction = "Slack"
        english.confidence = 0.99
        #expect(!RivokOCR.probeDetectsHebrew([english]))
    }
}
