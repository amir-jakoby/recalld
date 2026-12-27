import Foundation
import RecalldCore
import Synchronization
import Testing

@testable import RecalldMedia

private final class RequestCounter: URLProtocol {
    static let attempts = Mutex(0)
    override class func canInit(with request: URLRequest) -> Bool {
        guard let scheme = request.url?.scheme, ["http", "https"].contains(scheme) else { return false }
        attempts.withLock { $0 += 1 }
        return true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

struct SpeechTests {
    @Test func vadRetainsOriginalClockAndFinalTail() {
        let rate = VADChunker.rate
        func audio(_ seconds: Int, _ value: Float) -> [Float] { .init(repeating: value, count: seconds * rate) }
        let chunker = VADChunker()
        #expect(chunker.ranges(in: audio(32, 0)).isEmpty)
        let samples = audio(2, 0) + audio(12, 0.1) + audio(8, 0) + audio(27, 0.2)
        let ranges = chunker.ranges(in: samples)
        #expect(ranges.count == 3)
        #expect(ranges.first?.lowerBound == rate * 2 - rate / 5)
        #expect(ranges.first?.upperBound == rate * 14 + rate / 2)
        #expect(ranges.dropFirst().first?.lowerBound == rate * 22 - rate / 5)
        #expect(ranges.dropFirst().first?.count == rate * 25)
        #expect(ranges.last?.upperBound == samples.count)
        #expect(ranges.dropLast().allSatisfy { (10 * rate...25 * rate).contains($0.count) })
        #expect(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound <= $1.lowerBound })
    }

    @Test func routingAndDTWUseByteOffsets() {
        #expect(MeetingLanguageMode.auto.language(detected: "en") == "en")
        #expect(MeetingLanguageMode.auto.language(detected: "he") == "he")
        #expect(MeetingLanguageMode.he.language(detected: "en") == "he")
        #expect(MeetingLanguageMode.en.language(detected: "he") == "en")
        let body = "שלום deploy deploy"
        let data = WordTimings.pack(
            text: body,
            words: [
                TimedWord(text: " שלום", start: 0, end: 0.5),
                TimedWord(text: " deploy", start: 0.6, end: 0.9),
                TimedWord(text: " deploy", start: 1, end: 1.9),
            ], durationMS: 1500)
        let fields = data.withUnsafeBytes { raw in
            stride(from: 0, to: raw.count, by: 4).map {
                UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0, as: UInt32.self))
            }
        }
        #expect(fields == [0, 8, 0, 500, 8, 7, 600, 900, 15, 7, 1000, 1500])
    }

    @Test func missingWeightsAndBrokenTokenizerAreOffline() async throws {
        let home = RecalldPaths.testScratch()
        let paths = RecalldPaths(home: home)
        let local = LocalModels(paths: paths)
        let transcriber = BilingualWhisperTranscriber(paths: paths)
        let input = AudioChunk(startMS: 10, endMS: 200, channel: "mic", path: "missing.m4a")
        try #require(URLProtocol.registerClass(RequestCounter.self))
        defer { URLProtocol.unregisterClass(RequestCounter.self) }
        await #expect(throws: ModelError.notProvisioned(local.tokenizer.lastPathComponent)) {
            try await transcriber.transcribe(input)
        }
        try FileManager.default.createDirectory(at: local.tokenizer, withIntermediateDirectories: true)
        for name in ["tokenizer.json", "tokenizer_config.json"] {
            try Data("{broken".utf8).write(to: local.tokenizer.appending(path: name))
        }
        await #expect(throws: ModelError.notProvisioned(local.english.lastPathComponent)) {
            try await transcriber.transcribe(input)
        }
        await #expect(throws: ModelError.invalidTokenizer) {
            try await LocalWhisperTokenizer.load(from: local.tokenizer)
        }
        #expect(RequestCounter.attempts.withLock { $0 } == 0)
    }

    @Test func sparseWinnerLogProbValidationAndClassification() throws {
        // Valid sparse winner log-probabilities (log(softmax prob) <= 0).
        let p95 = try #require(SpeechLanguageDetector.winnerConfidence(language: "en", langProbs: ["en": logf(0.95)]))
        #expect(abs(p95 - 0.95) < 1e-4)
        #expect(SpeechLanguageDetector.winnerConfidence(language: "en", langProbs: ["en": 0.0]) == 1.0)

        // Missing, NaN, infinities, and positive log scores must all be rejected as nil (uncertain).
        #expect(SpeechLanguageDetector.winnerConfidence(language: "en", langProbs: [:]) == nil)
        #expect(SpeechLanguageDetector.winnerConfidence(language: "he", langProbs: ["en": logf(0.9)]) == nil)
        #expect(SpeechLanguageDetector.winnerConfidence(language: "en", langProbs: ["en": .nan]) == nil)
        #expect(SpeechLanguageDetector.winnerConfidence(language: "en", langProbs: ["en": .infinity]) == nil)
        #expect(SpeechLanguageDetector.winnerConfidence(language: "en", langProbs: ["en": -.infinity]) == nil)
        #expect(SpeechLanguageDetector.winnerConfidence(language: "en", langProbs: ["en": 0.25]) == nil)

        // Decisive English (>= 3s voiced, exp(logProb) >= 0.80) is confident and ineligible for repair.
        let enStrong = SpeechLanguageDetector.classify(
            detectedLanguage: "en", langProbs: ["en": logf(0.92)], voicedDurationMS: 5_000)
        #expect(enStrong.language == "en" && enStrong.certainty == .confident)
        #expect((enStrong.persistedConfidence(decodedText: "Alpha synthetic English sample phrase") ?? 0) >= 0.80)

        // Low-confidence English (< 0.80) stays English initially and is marked repair-eligible (< 0.80).
        let enWeak = SpeechLanguageDetector.classify(
            detectedLanguage: "en", langProbs: ["en": logf(0.62)], voicedDurationMS: 5_000)
        #expect(enWeak.language == "en" && enWeak.certainty == .uncertain)
        let weakConf = try #require(enWeak.persistedConfidence(decodedText: "Beta short neutral sample"))
        #expect(weakConf < 0.80)

        // High-confidence short English greeting (< 3s, e.g. en_only_tail @ 0.990) stays uncertain
        // for promotion/veto AND returns nil persistedConfidence so it is NEVER overwritten by repair!
        let enShort = SpeechLanguageDetector.classify(
            detectedLanguage: "en", langProbs: ["en": logf(0.99)], voicedDurationMS: 1_700)
        #expect(enShort.language == "en" && enShort.certainty == .uncertain)
        #expect(enShort.persistedConfidence(decodedText: "Gamma brief sample") == nil)

        // Confident Hebrew requires >= 3s voiced, exp(logProb) >= 0.50, AND Hebrew script to vote >= 0.50.
        let heStrong = SpeechLanguageDetector.classify(
            detectedLanguage: "he", langProbs: ["he": logf(0.85)], voicedDurationMS: 6_000)
        #expect(heStrong.language == "he" && heStrong.certainty == .confident)
        #expect((heStrong.persistedConfidence(decodedText: "דוגמת בדיקה סינתטית בעברית") ?? 0) >= 0.50)
        #expect((heStrong.persistedConfidence(decodedText: "Latin characters only sample") ?? 1) < 0.50)

        // Unsupported language token routes to ivrit-ai (`he`) as uncertain (never self-votes).
        let unsupported = SpeechLanguageDetector.classify(
            detectedLanguage: "id", langProbs: ["id": logf(0.70)], voicedDurationMS: 5_000)
        #expect(unsupported.language == "he" && unsupported.certainty == .uncertain)
        #expect(unsupported.winnerConfidence == nil)
        #expect((unsupported.persistedConfidence(decodedText: "בדיקה") ?? 1) < 0.50)
    }

    @Test func voicedWindowExtractionAndBoundedSegmentPlanPreserveVADOffsets() async throws {
        let rate = VADChunker.rate
        // Build a 60s timeline: 1.5s greeting at 0.4s (tag amp 0.05) + 4x 5s speech islands (tag amp 0.25).
        // Detection window must gather actual voiced speech (~21.5s) across the segment in 1 pass,
        // while VAD ranges remain untouched for decoding/offsets.
        var samples = [Float](repeating: 0, count: 60 * rate)
        func fill(_ startMS: Int, _ endMS: Int, amp: Float) {
            let lo = (startMS * rate) / 1000
            let hi = min(samples.count, (endMS * rate) / 1000)
            for i in lo..<hi { samples[i] = amp }
        }
        fill(400, 1_900, amp: 0.05)  // short opening greeting
        fill(12_000, 17_000, amp: 0.25)
        fill(23_000, 28_000, amp: 0.25)
        fill(34_000, 39_000, amp: 0.25)
        fill(46_000, 51_000, amp: 0.25)

        let ranges = VADChunker().ranges(in: samples)
        #expect(ranges.count == 5)
        #expect(ranges[0].lowerBound == (200 * rate) / 1000)

        let window = SpeechLanguageDetector.detectionWindow(in: samples, ranges: ranges)
        #expect(window.voicedDurationMS >= 20_000)
        #expect(window.samples.count <= SpeechLanguageDetector.maxDetectionSamples)

        // Pure confident Hebrew segment runs exactly 2 probes (onset + body agreement, no extra split).
        let calls1 = Mutex(0)
        let plan1 = try await SpeechLanguageDetector.planSegment(in: samples, ranges: ranges) { _ in
            calls1.withLock { $0 += 1 }
            return ("he", ["he": logf(0.91)])
        }
        #expect(calls1.withLock { $0 } == 2)
        #expect(plan1.count == 5)
        #expect(plan1.allSatisfy { $0.language == "he" && $0.certainty == .confident })

        // Mixed-segment switch (2 substantial EN ranges amp=0.05 + 3 HE ranges amp=0.25):
        // Even when the body returns a confident HE winner (e.g. p=0.81..0.99), onset vs body
        // conflict resolves exact boundary -> deterministic EN EN HE HE HE in 4 probes!
        var mixed = [Float](repeating: 0, count: 60 * rate)
        func fillMixed(_ startMS: Int, _ endMS: Int, amp: Float) {
            let lo = (startMS * rate) / 1000
            let hi = min(mixed.count, (endMS * rate) / 1000)
            for i in lo..<hi { mixed[i] = amp }
        }
        fillMixed(400, 5_000, amp: 0.05)  // substantial EN range 0 (> 3s)
        fillMixed(12_000, 16_500, amp: 0.05)  // substantial EN range 1 (> 3s)
        fillMixed(23_000, 28_000, amp: 0.25)  // HE range 2
        fillMixed(34_000, 39_000, amp: 0.25)  // HE range 3
        fillMixed(46_000, 51_000, amp: 0.25)  // HE range 4
        let mixedRanges = VADChunker().ranges(in: mixed)
        #expect(mixedRanges.count == 5)

        let callsMixed = Mutex(0)
        let planMixed = try await SpeechLanguageDetector.planSegment(in: mixed, ranges: mixedRanges) { win in
            callsMixed.withLock { $0 += 1 }
            let highCount = win.count { $0 > 0.15 }
            let lowCount = win.count { $0 > 0.02 && $0 <= 0.15 }
            return highCount > lowCount ? ("he", ["he": logf(0.81)]) : ("en", ["en": logf(0.999)])
        }
        #expect(callsMixed.withLock { $0 } == 4)
        #expect(planMixed.map(\.language) == ["en", "en", "he", "he", "he"])
        #expect(planMixed.allSatisfy { $0.certainty == .confident })

        // Short opening EN greeting (< 3s) followed by 4 HE ranges -> EN (uncertain) + 4 HE (confident) in 3 probes!
        let callsGreet = Mutex(0)
        let planGreet = try await SpeechLanguageDetector.planSegment(in: samples, ranges: ranges) { win in
            callsGreet.withLock { $0 += 1 }
            let highCount = win.count { $0 > 0.15 }
            let lowCount = win.count { $0 > 0.02 && $0 <= 0.15 }
            return highCount > lowCount ? ("he", ["he": logf(0.992)]) : ("en", ["en": logf(0.990)])
        }
        #expect(callsGreet.withLock { $0 } == 3)
        #expect(planGreet.map(\.language) == ["en", "he", "he", "he", "he"])
        #expect(planGreet[0].certainty == .uncertain)
        #expect(planGreet.dropFirst().allSatisfy { $0.certainty == .confident })

        // Silence produces 0 ranges and 0 detector passes.
        let callsSilence = Mutex(0)
        let silencePlan = try await SpeechLanguageDetector.planSegment(
            in: [Float](repeating: 0, count: 60 * rate), ranges: []
        ) { _ in
            callsSilence.withLock { $0 += 1 }
            return ("en", ["en": logf(0.99)])
        }
        #expect(callsSilence.withLock { $0 } == 0)
        #expect(silencePlan.isEmpty)

        // If the local synthetic timeline WAV fixtures are present, verify VAD + voiced extraction on all 10!
        let manifestURL = URL(
            filePath:
                "/Users/amirjakoby/Documents/Codex/2026-12-27/lo-2/work/integrate/hc-review/timelines/manifest.json"
        )
        if FileManager.default.fileExists(atPath: manifestURL.path) {
            struct Manifest: Decodable {
                struct CaseInfo: Decodable {
                    let baseline_vad_ms: [[Int]]
                }
                let cases: [String: CaseInfo]
            }
            let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
            let wavDir = manifestURL.deletingLastPathComponent()
            for (name, info) in manifest.cases {
                let wavData = try Data(contentsOf: wavDir.appending(path: "\(name).wav"))
                // Standard 44-byte PCM16 mono WAV header.
                let pcmBytes = wavData.dropFirst(44)
                let count = pcmBytes.count / 2
                var wavSamples = [Float](repeating: 0, count: count)
                pcmBytes.withUnsafeBytes { raw in
                    for i in 0..<count {
                        let s = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                        wavSamples[i] = Float(s) / 32768.0
                    }
                }
                let gotRanges = VADChunker().ranges(in: wavSamples)
                #expect(gotRanges.count == info.baseline_vad_ms.count, "case=\(name)")
                let det = SpeechLanguageDetector.detectionWindow(in: wavSamples, ranges: gotRanges)
                if name == "silence" {
                    #expect(det.samples.isEmpty && det.voicedDurationMS == 0)
                } else if name.hasSuffix("_only_tail") {
                    #expect(det.voicedDurationMS < SpeechLanguageDetector.minConfidentVoicedMS, "case=\(name)")
                } else {
                    #expect(det.voicedDurationMS >= SpeechLanguageDetector.minConfidentVoicedMS, "case=\(name)")
                }
            }
        }
    }
}
