import Foundation
import ImageIO
import RecalldCore
import Testing

@testable import RecalldMedia

/// Optional heavyweight, synthetic-only integration checks. Point the variable
/// at the Phase 0 scratch directory, never at a live archive.
@Suite(
    .enabled(
        if: ProcessInfo.processInfo.environment["RECALLD_PHASE0_FIXTURES"] != nil,
        "Opt-in Phase 0 synthetic model tests"))
struct LocalModelTests {
    private var root: URL? {
        ProcessInfo.processInfo.environment["RECALLD_PHASE0_FIXTURES"].map { URL(filePath: $0) }
    }

    @Test func localRivokOracle() throws {
        guard let root else { return }
        let url = root.appending(path: "golden/img/screen_3456x2234.png")
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let bgr = try BGRImage(image)
        let runtime = try OrtRuntime()
        let directory = root.appending(path: "models/rivok").path
        struct Golden: Decodable {
            struct Line: Decodable {
                let text: String
                let bbox: [Int]
            }
            struct Crop: Decodable {
                let ctc: String
                let pred: String
                let bbox: [Int]
            }
            let lines: [Line]
            let words: [Line]
            let crops: [Crop]
            let n_fallback: Int
        }
        var int8 = RivokOCRConfiguration.word
        int8.ctc = "server-svtrv2/ctc.int8.onnx"
        for (name, configuration) in [("word", RivokOCRConfiguration.word), ("word.int8", int8), ("line", .line)] {
            let engine = try RivokOCR(runtime: runtime, modelsDirectory: directory, configuration: configuration)
            let result = try engine.read(bgr)
            let url = root.appending(path: "golden/out/screen.\(name).exact.json")
            let golden = try JSONDecoder().decode(Golden.self, from: Data(contentsOf: url))
            #expect(result.fallbackCount == golden.n_fallback)
            #expect(result.lines.count == golden.lines.count)
            #expect(result.words.count == golden.words.count)
            #expect(result.crops.count == golden.crops.count)
            for (line, expected) in zip(result.lines, golden.lines) {
                let matches = line.text.utf8.elementsEqual(expected.text.utf8)
                #expect(matches)
                #expect([line.box.x1, line.box.y1, line.box.x2, line.box.y2] == expected.bbox)
            }
            for (word, expected) in zip(result.words, golden.words) {
                let matches = word.text.utf8.elementsEqual(expected.text.utf8)
                #expect(matches)
                #expect([word.box.x1, word.box.y1, word.box.x2, word.box.y2] == expected.bbox)
            }
            for (index, pair) in zip(result.crops, golden.crops).enumerated() {
                let (crop, expected) = pair
                // Phase 0's raw diagnostic uses batch 1. The independent CPU
                // Python reference at batch 4 differs for exactly this crop
                // because the INT8 graph computes scales over the whole batch.
                let ctc = name == "word.int8" && index == 180 ? "build" : expected.ctc
                let ctcMatches = crop.ctcText.utf8.elementsEqual(ctc.utf8)
                let predictionMatches = crop.prediction.utf8.elementsEqual(expected.pred.utf8)
                #expect(ctcMatches, "CTC \(name) crop \(index)")
                #expect(predictionMatches, "Prediction \(name) crop \(index)")
                #expect([crop.box.x1, crop.box.y1, crop.box.x2, crop.box.y2] == expected.bbox)
            }
        }
        int8.nrtrHebrewOnlyGate = true
        let gated = try RivokOCR(runtime: runtime, modelsDirectory: directory, configuration: int8).read(bgr)
        #expect(gated.crops.allSatisfy { $0.usedNRTR == int8.needsNRTR(text: $0.ctcText, confidence: $0.confidence) })
        #expect(gated.lines.contains { $0.text.unicodeScalars.contains(where: HebrewPostProcessor.isHebrewBlock) })
    }

    @Test func localRivokReadingOrder() throws {
        guard let root else { return }
        struct Word: Decodable {
            let bbox: [Int]
            let text: String
            var value: OCRWord { OCRWord(box: (bbox[0], bbox[1], bbox[2], bbox[3]), text: text) }
        }
        struct Row: Decodable {
            let words: [Word]
            let auto, rtl, ltr: [String]
        }
        struct Page: Decodable {
            struct Line: Decodable {
                let direction: String?
                let text: String
            }
            let words: [Word]
            let lines: [Line]
        }
        struct Vectors: Decodable {
            let post_process, geresh_yod: [[String]]
            let rows: [Row]
            let pages: [Page]
        }
        let data = try Data(contentsOf: root.appending(path: "golden/out/post_vectors.json"))
        let vectors = try JSONDecoder().decode(Vectors.self, from: data)
        typealias Post = HebrewPostProcessor
        for pair in vectors.post_process { #expect(Post.postProcess(pair[0]).utf8.elementsEqual(pair[1].utf8)) }
        for pair in vectors.geresh_yod { #expect(Post.fixGereshYod(pair[0]).utf8.elementsEqual(pair[1].utf8)) }
        for row in vectors.rows {
            for (direction, expected) in [(Bool?.none, row.auto), (true, row.rtl), (false, row.ltr)] {
                let ordered = Post.orderRow(row.words.map(\.value), direction: direction)
                #expect(ordered.map { Array($0.text.utf8) } == expected.map { Array($0.utf8) })
            }
        }
        for page in vectors.pages {
            let rows = Post.clusterRows(page.words.map(\.value))
            let directions = Post.rowDirections(rows)
            #expect(rows.count == page.lines.count)
            for (expected, (row, direction)) in zip(page.lines, zip(rows, directions)) {
                let text = Post.orderRow(row, direction: direction).map(\.text).joined(separator: " ")
                #expect(text.utf8.elementsEqual(expected.text.utf8))
                #expect(direction == expected.direction.map { $0 == "rtl" })
            }
        }
    }

    @Test func localWhisperTokenizers() async throws {
        guard let root else { return }
        let models = LocalModels(root: root.appending(path: "models"))
        try models.requireWhisper()
        for directory in [models.tokenizer, models.hebrew] {
            let tokenizer = try await LocalWhisperTokenizer.load(from: directory)
            let ids = tokenizer.base.encode(text: " שלום deploy", addSpecialTokens: false)
            let (words, tokens) = tokenizer.splitToWordTokens(tokenIds: ids)
            #expect(tokens.flatMap { $0 } == ids)
            #expect(words.joined() == " שלום deploy")
            #expect(tokenizer.specialTokens.timeTokenBegin == 50365)
        }
    }

    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["RECALLD_TEST_COREML"] == "1",
            "Opt-in full WhisperKit inference"))
    func localWhisperSpeech() async throws {
        guard let root, ProcessInfo.processInfo.environment["RECALLD_TEST_COREML"] == "1" else { return }
        let paths = RecalldPaths(home: try RecalldPaths.resolve().home.appending(path: UUID().uuidString))
        try paths.prepare()
        let worker = BilingualWhisperTranscriber(
            paths: paths, models: LocalModels(root: root.appending(path: "models")),
            compute: .init(melCompute: .cpuOnly, audioEncoderCompute: .cpuOnly, textDecoderCompute: .cpuOnly))
        for (name, language) in [("en", "en"), ("he", "he"), ("mixed", "he")] {
            let file = name + ".wav"
            try FileManager.default.copyItem(
                at: root.appending(path: "audio/" + file), to: paths.mediaFile(file, audio: true))
            let chunk = AudioChunk(startMS: 0, endMS: 7000, channel: "system", path: file)
            let result = try await worker.transcribe(chunk)
            #expect(result.language == language)
            let hasHebrew = result.text.unicodeScalars.contains(where: HebrewPostProcessor.isHebrewBlock)
            #expect(hasHebrew == (language == "he"))
            let data = try #require(result.wordTimings)
            let utf8 = Array(result.text.utf8)
            #expect(data.count >= 16 && data.count % 16 == 0)
            data.withUnsafeBytes { raw in
                for i in stride(from: 0, to: data.count - 15, by: 16) {
                    let fields = [0, 4, 8, 12].map {
                        Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i + $0, as: UInt32.self)))
                    }
                    let start = fields[0]
                    let end = start + fields[1]
                    let valid =
                        end <= utf8.count && start < end && String(bytes: utf8[start..<end], encoding: .utf8) != nil
                    #expect(valid)
                    #expect(fields[2] <= fields[3])
                }
            }
        }
    }
}
