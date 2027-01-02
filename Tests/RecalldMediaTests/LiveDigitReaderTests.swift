import CoreGraphics
import CoreText
import Foundation
import RecalldCore
import Testing

@testable import RecalldMedia

// Core Text consults the font registry synchronously on first use. Starting
// every fixture at once can strand the entire cooperative thread pool in XPC.
@Suite(.serialized)
struct LiveDigitReaderTests {
    private var file: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "assets/hebrew-digits.f16")
    }

    private func render(
        _ word: String, _ face: String, _ size: CGFloat, dark: Bool, phase: CGFloat = 0,
        margin: Int? = nil, scale: CGFloat = 1, colors: (background: CGFloat, foreground: CGFloat)? = nil
    ) throws -> BGRImage {
        let font: CTFont
        if face == "system" {
            font = try #require(CTFontCreateUIFontForLanguage(.system, size, "he" as CFString))
        } else {
            font = CTFontCreateWithName(face as CFString, size, nil)
        }
        let text = NSAttributedString(
            string: word,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            ])
        let line = CTLineCreateWithAttributedString(text)
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let extent = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        let pad = margin ?? max(2, Int(ceil(size / 10)))
        let width = Int(ceil(extent + phase)) + pad * 2
        let height = Int(ceil(ascent + descent)) + pad * 2
        let canvas = try StillStore.canvas(width: width, height: height)
        canvas.setFillColor(gray: colors?.background ?? (dark ? 0.07 : 1), alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        canvas.setFillColor(gray: colors?.foreground ?? (dark ? 0.95 : 0.05), alpha: 1)
        canvas.textPosition = CGPoint(x: CGFloat(pad) + phase, y: ceil(descent) + CGFloat(pad))
        CTLineDraw(line, canvas)
        let image = try #require(canvas.makeImage())
        if scale == 1 { return try BGRImage(image) }
        return try BGRImage(StillStore.resized(image, width: Int(CGFloat(width) * scale), interpolation: .medium))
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
        let linked = folder.appending(path: "linked.f16")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: file)
        #expect(LiveDigitReader(resource: linked) == nil)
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
        // Leave a clear margin. A caret at the left edge would exercise only
        // the clipping guard and never reach glyph recognition.
        var caret = try render("עד", "Arial Hebrew", 18, dark: true, margin: 4)
        for y in 4..<(caret.height - 4) {
            for channel in 0..<3 { caret.data[3 * (y * caret.width + 2) + channel] = 244 }
        }
        #expect(try recovered(caret, text: "עד") == ["עד"])
        var block = try render("ברוך", "Menlo-Bold", 10, dark: true, margin: 8)
        for y in 10..<16 {
            for x in 4..<7 {
                for channel in 0..<3 { block.data[3 * (y * block.width + x) + channel] = 244 }
            }
        }
        #expect(try recovered(block, text: "ברוך") == ["ברוך"])
    }

    @Test func aDroppedLetterOrPunctuationCannotBecomeANumber() throws {
        // The primary recognizer returned just the stem in these synthetic crops.
        let cases: [(String, String, String, CGFloat, Bool, CGFloat)] = [
            ("לי", "?", "HelveticaNeue", 10, false, 0),
            ("פעם", "O", "Menlo-Bold", 16, true, 0.75),
            ("פעם", "l", "CourierNewPSMT", 12, false, 0.5),
            ("כרטיס", "S", "Verdana", 10, false, 0.75),
            ("פה", "9!", "TimesNewRomanPSMT", 14, true, 0.25),
        ]
        for (stem, suffix, font, size, dark, phase) in cases {
            let crop = try render(stem + suffix, font, size, dark: dark, phase: phase, margin: 8)
            let prediction = try recovered(crop, text: stem)
            #expect(prediction == [stem], "Dropped suffix \(suffix) in \(font)")
        }
        for dark in [false, true] {
            for suffix in ["!", "?", "|", "O", "OO", "O1", "2O", "1.2", "3:5", "-2", " 22"] {
                let crop = try render("דקה" + suffix, "Menlo-Bold", 32, dark: dark, margin: 7, scale: 2048 / 3456)
                let prediction = try recovered(crop, text: "דקה")
                #expect(prediction == ["דקה"], "Resized suffix \(suffix), dark \(dark)")
            }
        }
    }

    @Test func aSeparatorOrLookalikeCannotExtendAnExistingNumber() throws {
        // Reproduce both the faint period and a dash projected into the next digit.
        let decimal = try render(
            "חתימה0.7", "GillSans", 9, dark: false, phase: 0.59, margin: 9, colors: (0.7, 0.31))
        let range = try render(
            "רשת2-9", "Arial-BoldMT", 19, dark: true, phase: 0.95, margin: 9, colors: (0.04, 0.95))
        let separate = try render(
            "עמ 22", "Tahoma-Bold", 32, dark: true, phase: 0.25, margin: 7, scale: 2048 / 7680)
        let capitalO = try render(
            "קבוצה2O", "Monaco", 36, dark: false, phase: 0.5, margin: 7, scale: 2048 / 3456)
        for (crop, stem, digit) in [
            (decimal, "חתימה", "0"), (range, "רשת", "2"), (separate, "עמ", "2"), (capitalO, "קבוצה", "2"),
        ] {
            for text in [stem, stem + digit] {
                #expect(try recovered(crop, text: text) == [text])
            }
        }
    }

    @Test func aCommaBesideATwoCannotMakeAFour() throws {
        // The comma occupies the next column after the 2. Their combined
        // outline can look like a 4, but the tail descends below the digits.
        let price = try render(
            "מחיר52,882", "Tahoma-Bold", 37, dark: true, phase: 0.56, margin: 9,
            scale: 2048 / 3840, colors: (0.12, 0.96))
        for text in ["מחיר", "מחיר5", "מחיר52,882"] {
            #expect(try recovered(price, text: text) == [text])
        }
        let plain = try render(
            "מחיר52882", "Tahoma-Bold", 37, dark: true, phase: 0.56, margin: 9,
            scale: 2048 / 3840, colors: (0.12, 0.96))
        #expect(try recovered(plain, text: "מחיר5") == ["מחיר52882"])
    }

    @Test func resamplingCannotTurnSymbolsIntoDigits() throws {
        let cases: [(String, String, String, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
            ("אורך", "S5", "Verdana", 10, 0.935, 0.9, 0.1, 1),
            ("שורה", "S5", "Tahoma-Bold", 29, 0.106, 0.12, 0.57, 2048 / 7680),
            ("יום", "99%", "HelveticaNeue-Italic", 18, 0.422, 1, 0.08, 1),
            ("מחיר", "€3", "HelveticaNeue-Italic", 37, 0.859, 0.21, 0.67, 2048 / 7680),
            ("מסך", "€3", "Arial-ItalicMT", 23, 0.95, 0.81, 0.33, 2048 / 3840),
            ("דלת", " 3", "Georgia-Italic", 29, 0.295, 0.96, 0.05, 1),
            ("אשראי", " 22", "system", 32, 0.365, 0.36, 0.91, 2048 / 7680),
            ("דלת", " 99", "Georgia-Italic", 24, 0.014, 0.36, 0.91, 1),
        ]
        for (stem, ending, face, size, phase, bg, fg, scale) in cases {
            let image = try render(
                stem + ending, face, size, dark: bg < fg, phase: phase, margin: 9, scale: scale, colors: (bg, fg))
            for text in [stem, stem + ending.filter(\.isNumber)] {
                #expect(try recovered(image, text: text) == [text], "Suffix \(ending) in \(face)")
            }
        }
    }

    @Test func adjacentDigitsMustMatchInHeightAndWidth() throws {
        let comma = try render(
            "תיק24,250", "Tahoma-Bold", 37, dark: false, phase: 0.74, margin: 10,
            scale: 2048 / 3840, colors: (0.93, 0.14))
        let plus = try render(
            "שעה3+1", "CourierNewPS-BoldMT", 32, dark: false, phase: 0.74, margin: 10,
            scale: 2048 / 7680, colors: (0.96, 0.08))
        for (image, stem, number) in [(comma, "תיק", "24250"), (plus, "שעה", "31")] {
            for mask in 0..<(1 << number.count) {
                var partial = stem
                for (i, c) in number.enumerated() where mask & (1 << i) != 0 { partial.append(c) }
                #expect(try recovered(image, text: partial) == [partial])
            }
        }
    }

    @Test func aGapInsideANumberIsNotAWordBoundary() throws {
        let full = try render("קוד123", "Menlo-Bold", 21, dark: true, margin: 10)
        let box = (22, 0, full.width, full.height)
        let crop = try #require(full.crop(box))
        // The detector missed the entire 1 and stopped in a blank column.
        #expect(try recovered(full, text: "קוד") == ["קוד123"])
        let reader = try #require(LiveDigitReader(resource: file))
        var traces = [OCRCropTrace(box: box, ctcText: "קוד", prediction: "קוד")]
        try reader.recover([crop], traces: &traces, frame: full)
        #expect(traces[0].prediction == "קוד")
    }

    @Test func aDroppedHebrewEndingCannotBecomeADigit() throws {
        for (stem, ending) in [("של", "ו"), ("עו", "ז"), ("זמ", "ן"), ("כו", "ס"), ("שלו", "ם")] {
            for face in ["ArialHebrew", "Menlo-Bold", "system"] {
                let image = try render(stem + ending, face, 32, dark: true, margin: 9, scale: 2048 / 3456)
                #expect(try recovered(image, text: stem) == [stem])
            }
        }
    }

    @Test func faintLeadingDigitVetoesRecoveryInsideAndOutsideBox() throws {
        let reader = try #require(LiveDigitReader(resource: file))
        for dark in [false, true] {
            var image = try render("קוד123", "Menlo-Bold", 21, dark: dark, margin: 10)
            let bg = Int(image.data[0])
            for y in 0..<image.height {
                for x in 0..<22 {
                    for c in 0..<3 {
                        let i = 3 * (y * image.width + x) + c
                        image.data[i] = UInt8(bg + (Int(image.data[i]) - bg) * 4 / 10)
                    }
                }
            }
            for left in [0, 22] {
                let box = (left, 0, image.width, image.height)
                let crop = try #require(image.crop(box))
                var traces = [OCRCropTrace(box: box, ctcText: "קוד", prediction: "קוד")]
                try reader.recover([crop], traces: &traces, frame: image)
                #expect(traces[0].prediction == "קוד")
            }
        }
    }

    @Test func italicAmountsAndSpacesAreNotAttachedNumbers() throws {
        for face in ["Arial-ItalicMT", "Georgia-Italic", "HelveticaNeue-Italic"] {
            for (stem, suffix) in [("לי", " 22"), ("שלו", " 38"), ("מחיר", "7.5"), ("מסך", "7.50")] {
                let image = try render(stem + suffix, face, 32, dark: true, margin: 9, scale: 2048 / 3456)
                #expect(try recovered(image, text: stem) == [stem])
            }
        }
    }

    @Test func slantedOnesCannotBecomeSevens() throws {
        for dark in [false, true] {
            let repeated = try render("קומה11", "HelveticaNeue-Italic", 35, dark: dark, phase: 0.21, margin: 9)
            let last = try render("שבוע81", "HelveticaNeue-Italic", 35, dark: dark, phase: 0.95, margin: 9)
            for (crop, text, word) in [(repeated, "קומה", "קומה11"), (last, "שבוע8", "שבוע81")] {
                let prediction = try recovered(crop, text: text)
                #expect(prediction == [text] || prediction == [word])
            }
        }
    }

    @Test func resizedDigitsSurviveWithoutJoiningSeparateTokens() throws {
        for dark in [true, false] {
            let code = try render("מוצר406", "Menlo-Bold", 28, dark: dark, margin: 7, scale: 2048 / 3456)
            let bold = try render("קוד84", "Verdana-Bold", 56, dark: dark, margin: 7, scale: 2048 / 7680)
            #expect(try recovered(code, text: "מוצר46") == ["מוצר406"])
            #expect(try recovered(bold, text: "קוד") == ["קוד84"])
            for face in ["Arial-ItalicMT", "Georgia-Italic", "HelveticaNeue-Italic", "system"] {
                for scale: CGFloat in [1, 2048 / 3456] {
                    for suffix in [" 22", " 206", " 38", "O1"] {
                        let image = try render("דקה" + suffix, face, 32, dark: dark, margin: 9, scale: scale)
                        #expect(try recovered(image, text: "דקה") == ["דקה"])
                    }
                }
            }
        }
        let space = try render(
            "דלת 38", "Georgia-Italic", 21, dark: true, margin: 9, scale: 2048 / 3456)
        #expect(try recovered(space, text: "דלת") == ["דלת"])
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
        var masked = frame
        for y in 0..<frame.height {
            for x in 0..<box.0 {
                for channel in 0..<3 { masked.data[3 * (y * frame.width + x) + channel] = 0 }
            }
        }
        #expect(try read(masked) == "כרטיס2")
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
        func engine(_ group: LiveCTCModels, fallbacks: Int? = 0) throws -> RivokOCR {
            var config = RivokOCRConfiguration.word
            config.ctc = "server-svtrv2/ctc.int8.onnx"
            config.maxNRTRFallbacks = fallbacks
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
        // Only the context changes. Caching the final decision would port a
        // valid repair across to a crop with another digit just out of view.
        let crop = crops[protected.count]
        func withNeighbor(_ present: Bool) throws -> String {
            var frame = BGRImage(width: crop.width + 6, height: crop.height, data: [])
            for y in 0..<crop.height {
                frame.data += [UInt8](repeating: 255, count: 15)
                frame.data += [UInt8](repeating: present ? 0 : 255, count: 3)
                frame.data += crop.data[(3 * y * crop.width)..<(3 * (y + 1) * crop.width)]
            }
            var traces = [OCRCropTrace(box: (6, 0, frame.width, frame.height))]
            var timings: [String: Double] = [:]
            _ = try peer.recognize([crop], traces: &traces, timings: &timings, source: .liveRing, frame: frame)
            #expect(traces[0].ctcText == "עד2")
            return traces[0].prediction
        }
        #expect(try withNeighbor(false) == "עד22")
        #expect(try withNeighbor(true) == "עד2")
        #expect(try withNeighbor(false) == "עד22")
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
        // Allowing attention fallback makes this a stock reader, including
        // on a live frame. Exercise a real fallback alongside a skipped one.
        func attention(_ models: LiveCTCModels) throws -> [OCRCropTrace] {
            let stock = try engine(models, fallbacks: nil)
            var traces = crops.map { OCRCropTrace(box: (0, 0, $0.width, $0.height)) }
            var timings: [String: Double] = [:]
            let count = try stock.recognize(crops, traces: &traces, timings: &timings, source: .liveRing)
            #expect(count > 0 && count < crops.count)
            #expect(traces.filter(\.usedNRTR).count == count)
            #expect(traces.map(\.ctcText) == original)
            #expect(timings["rec_digits_ms"] == nil)
            return traces
        }
        let stock = try attention(LiveCTCModels(liveResource: resource, digits: nil))
        let configured = try attention(group)
        #expect(configured.map(\.usedNRTR) == stock.map(\.usedNRTR))
        #expect(configured.map(\.prediction) == stock.map(\.prediction))
    }
}
