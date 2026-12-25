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
        let home = try RecalldPaths.resolve().home.appending(path: UUID().uuidString)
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
}
