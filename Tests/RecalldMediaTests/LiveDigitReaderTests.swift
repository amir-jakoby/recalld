import CoreGraphics
import CoreText
import Foundation
import RecalldCore
import Testing

@testable import RecalldMedia

struct LiveDigitReaderTests {
    private var file: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "assets/hebrew-digits.f16")
    }

    private func render(
        _ word: String, _ face: String, _ size: CGFloat, dark: Bool, phase: CGFloat = 0
    ) throws -> BGRImage {
        let font = CTFontCreateWithName(face as CFString, size, nil)
        let text = NSAttributedString(
            string: word,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            ])
        let line = CTLineCreateWithAttributedString(text)
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let extent = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        let pad = max(2, Int(ceil(size / 10)))
        let width = Int(ceil(extent + phase)) + pad * 2
        let height = Int(ceil(ascent + descent)) + pad * 2
        let canvas = try StillStore.canvas(width: width, height: height)
        canvas.setFillColor(gray: dark ? 0.07 : 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        canvas.setFillColor(gray: dark ? 0.95 : 0.05, alpha: 1)
        canvas.textPosition = CGPoint(x: CGFloat(pad) + phase, y: ceil(descent) + CGFloat(pad))
        CTLineDraw(line, canvas)
        return try BGRImage(#require(canvas.makeImage()))
    }

    // Splitting these crops duplicated a letter, lost an interior zero, collapsed
    // repeated digits or dropped a hyphen. Always exercise the original pixels.
    private var protected: [(String, String, CGFloat, Bool)] {
        [
            ("לי43", "Menlo", 26, true), ("לי246", "Menlo", 26, true),
            ("מוצר406", "Arial Hebrew", 24, false), ("עד22", "Helvetica Neue", 20, true),
            ("לי-43", "Menlo", 18, false), ("לי-43", "Menlo", 26, true),
        ]
    }

    private func recovered(_ image: BGRImage, text: String, count: Int = 1) throws -> [String] {
        let reader = try #require(LiveDigitReader(resource: file))
        let trace = OCRCropTrace(box: (0, 0, image.width, image.height), ctcText: text, prediction: text)
        var traces = Array(repeating: trace, count: count)
        try reader.recover(Array(repeating: image, count: count), traces: &traces)
        return traces.map(\.prediction)
    }

    @Test func rejectsUnavailableOrUnverifiedWeights() throws {
        let folder = RecalldPaths.testScratch()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bad = folder.appending(path: "damaged.f16")
        #expect(LiveDigitReader(resource: folder) == nil)
        #expect(LiveDigitReader(resource: bad) == nil)
        var data = try Data(contentsOf: file)
        try data.prefix(16).write(to: bad)
        #expect(LiveDigitReader(resource: bad) == nil)
        data[0] ^= 1
        try data.write(to: bad)
        #expect(LiveDigitReader(resource: bad) == nil)
        #expect(LiveDigitReader(resource: file) != nil)
    }

    @Test func preservesAllSixWholeWordsAndRecoversMissingDigits() throws {
        for (word, font, size, dark) in protected {
            let image = try render(word, font, size, dark: dark)
            #expect(try recovered(image, text: word) == [word])
        }
        let repeated = try render("עד22", "Arial Hebrew", 12, dark: false)
        let partial = try render("עוד39", "Arial Hebrew", 18, dark: true)
        for n in [1, 2, 5] {
            #expect(try recovered(repeated, text: "עד2", count: n) == Array(repeating: "עד22", count: n))
            #expect(try recovered(partial, text: "עוד", count: n) == Array(repeating: "עוד39", count: n))
            #expect(try recovered(partial, text: "עוד9", count: n) == Array(repeating: "עוד39", count: n))
        }
    }

    @Test func recognizesShortWordsAndIgnoresACaret() throws {
        // A single three-glyph crop exercises the vector path in both layers.
        var short = try render("פה9", "Arial Hebrew", 18, dark: true)
        #expect(try recovered(short, text: "פה") == ["פה9"])
        // A colored background and foreground with the same relative contrast.
        for i in stride(from: 0, to: short.data.count, by: 3) {
            short.data[i] = 60 + short.data[i] / 2
            short.data[i + 2] /= 2
        }
        #expect(try recovered(short, text: "פה") == ["פה9"])
        var caret = try render("עד", "Arial Hebrew", 18, dark: true)
        for y in 1..<(caret.height - 1) {
            for channel in 0..<3 { caret.data[3 * y * caret.width + channel] = 244 }
        }
        #expect(try recovered(caret, text: "עד") == ["עד"])
    }

    @Test func aClippedSixCannotBecomeAFive() throws {
        let frame = try render("כרטיס62", "HelveticaNeue-Medium", 31, dark: false, phase: 0.5)
        let box = (8, 13, frame.width - 9, 34)
        let part = try #require(frame.crop(box))
        // The truncated six has the outline of a high-confidence five.
        let result = try recovered(part, text: "כרטיס2")
        #expect(result == ["כרטיס2"])
        let reader = try #require(LiveDigitReader(resource: file))
        func read(_ source: BGRImage) throws -> String {
            var traces = [OCRCropTrace(box: box, ctcText: "כרטיס2", prediction: "כרטיס2")]
            try reader.recover([part], traces: &traces, frame: source)
            #expect(traces[0].ctcText == "כרטיס2")
            #expect(traces[0].box == box)
            return traces[0].prediction
        }
        #expect(try read(frame) == "כרטיס62")
        #expect(try read(part) == "כרטיס2")
        #expect(try read(BGRImage(width: Int.max, height: 4, data: [])) == "כרטיס2")
        var atEdge = [
            OCRCropTrace(box: (0, 0, part.width, part.height), ctcText: "כרטיס2", prediction: "כרטיס2")
        ]
        try reader.recover([part], traces: &atEdge, frame: part)
        #expect(atEdge[0].prediction == "כרטיס2")
        var ruled = frame
        for x in 0..<box.0 {
            for channel in 0..<3 { ruled.data[3 * (19 * frame.width + x) + channel] = 0 }
        }
        #expect(try read(ruled) == "כרטיס2")
    }

    @Test func preservesExistingCharactersAndSkipsAmbiguity() throws {
        let image = try render("עוד39", "Arial Hebrew", 18, dark: true)
        for text in [
            "", "3", "39עוד", "עוד93", "עוד5", "עוד-9", "עוד 9", "עוד:", "עודa", "עו9ד", "עמד", "עו", "word", "עודּ",
        ] {
            #expect(try recovered(image, text: text) == [text])
        }
        let long = try render("עוד312", "Menlo", 13, dark: true)
        #expect(try recovered(long, text: "עוד21") == ["עוד21"])
        for word in ["דקה 206", "דקה   206", "דקה|", "דקה:", "דקה-", "דקה.", "דקה1.2", "206דקה"] {
            let control = try render(word, "ArialHebrew", 20, dark: false)
            #expect(try recovered(control, text: "דקה") == ["דקה"])
        }
        for dark in [false, true] {
            let control = try render("תקווה", "Menlo", 13, dark: dark)
            #expect(try recovered(control, text: "תקווה") == ["תקווה"])
        }
    }

    @Test func rejectsMalformedOrFlatCrops() throws {
        let reader = try #require(LiveDigitReader(resource: file))
        let image = try render("עוד39", "Arial Hebrew", 18, dark: true)
        for crop in [
            BGRImage(width: Int.max, height: 2, data: []),
            BGRImage(width: image.width, height: image.height, data: image.data + [0]),
            BGRImage(width: 3, height: 2, data: [UInt8](repeating: 127, count: 18)),
            BGRImage(width: image.width, height: image.height, data: image.data.map { 100 + $0 / 9 }),
        ] {
            #expect(try recovered(crop, text: "עוד") == ["עוד"])
        }
        var traces = [OCRCropTrace]()
        try reader.recover([image], traces: &traces)
        #expect(traces.isEmpty)
    }

    @Test func doesNotOverrideAnExistingDecisionOrCancellation() async throws {
        let reader = try #require(LiveDigitReader(resource: file))
        let image = try render("עוד39", "Arial Hebrew", 18, dark: true)
        var traces = [
            OCRCropTrace(box: (0, 0, 10, 10), ctcText: "עוד", prediction: "עוד", usedNRTR: true),
            OCRCropTrace(box: (0, 0, 10, 10), ctcText: "עוד", prediction: "עוד3"),
        ]
        try reader.recover([image, image], traces: &traces)
        #expect(traces.map(\.prediction) == ["עוד", "עוד3"])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var input = [OCRCropTrace(box: (0, 0, 10, 10), ctcText: "עוד", prediction: "עוד")]
            try reader.recover([image], traces: &input)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["RECALLD_PERF_MODELS"] != nil))
    func onlyLiveAcceleratedResultsCanRecoverMissingDigits() throws {
        let env = ProcessInfo.processInfo.environment
        let models = LocalModels(root: URL(filePath: try #require(env["RECALLD_PERF_MODELS"])))
        let inputs = protected + [("עד22", "Arial Hebrew", 12, false), ("עוד39", "Arial Hebrew", 18, true)]
        let crops = try inputs.map { try render($0.0, $0.1, $0.2, dark: $0.3) }
        let original = protected.map { $0.0 } + ["עד2", "עוד"]
        let expected = inputs.map { $0.0 }
        func engine(_ group: LiveCTCModels) throws -> RivokOCR {
            var config = RivokOCRConfiguration.word
            config.ctc = "server-svtrv2/ctc.int8.onnx"
            config.maxNRTRFallbacks = 0
            config.batchSize = 1
            config.maxWidth = 256
            config.recognitionCacheBytes = 1 << 20
            return try RivokOCR(
                runtime: OrtRuntime(intraOpThreads: 1), modelsDirectory: models.rivok.path,
                configuration: config, recognitionModels: group, firstSource: .liveRing)
        }
        func read(_ reader: RivokOCR, _ source: OCRHints.Source) throws -> [OCRCropTrace] {
            var traces = crops.map { OCRCropTrace(box: (0, 0, $0.width, $0.height)) }
            var timings: [String: Double] = [:]
            let count = try reader.recognize(crops, traces: &traces, timings: &timings, source: source)
            #expect(count == 0)
            #expect(traces.map(\.ctcText) == original)
            return traces
        }
        let resource = env["RECALLD_LIVE_CTC_MODEL"].map { URL(filePath: $0) }
        let digits = try #require(LiveDigitReader(resource: file))
        let group = LiveCTCModels(liveResource: resource, digits: digits)
        let reader = try engine(group)
        let first = try read(reader, .liveRing)
        #expect(first.map(\.prediction) == expected)
        let batches = reader.recognitionCache.inferredBatches
        let repeated = try read(reader, .liveRing)
        #expect(repeated.map(\.prediction) == expected)
        #expect(reader.recognitionCache.inferredBatches == batches)
        let peer = try engine(group)
        let shared = try read(peer, .liveRing)
        #expect(shared.map(\.prediction) == expected)
        #expect(peer.recognitionCache.inferredBatches == 0)
        let absent = try engine(LiveCTCModels(liveResource: resource, digits: nil))
        #expect(try read(absent, .liveRing).map(\.prediction) == original)
        let fallback = try engine(LiveCTCModels(liveResource: file, digits: digits))
        #expect(try read(fallback, .liveRing).map(\.prediction) == original)
        let archive = try read(reader, .archive)
        #expect(archive.map(\.prediction) == original)
        for (fast, stock) in zip(first, archive) {
            #expect(fast.confidence == stock.confidence)
            #expect(fast.box == stock.box)
            #expect(!fast.usedNRTR)
        }
    }
}
