import CoreML
import Foundation
import RecalldCore
import WhisperKit

public enum MeetingLanguageMode: String, Codable, Sendable, CaseIterable {
    case auto, he, en

    func language(detected: String) -> String {
        switch self {
        case .en: "en"
        case .he: "he"
        case .auto: detected == "en" ? "en" : "he"
        }
    }
}

public struct TranscribedUtterance: Sendable {
    public let offsetMS: Int64
    public let durationMS: Int64
    public let transcript: Transcript
    /// Calibrated auto-detection confidence in `0...1` when produced in `Auto EN/HE` mode;
    /// `nil` for manual (`en`/`he`), promoted, or repaired transcriptions.
    public let confidence: Float?
    public init(offsetMS: Int64, durationMS: Int64, transcript: Transcript, confidence: Float? = nil) {
        self.offsetMS = offsetMS
        self.durationMS = durationMS
        self.transcript = transcript
        self.confidence = confidence
    }
}

public protocol MeetingTranscribing: Sendable {
    func utterances(_ chunk: RecalldCore.AudioChunk, mode: MeetingLanguageMode) async throws -> [TranscribedUtterance]
    func transcribeSamples(_ samples: [Float], mode: MeetingLanguageMode) async throws -> [TranscribedUtterance]
    func releaseMemory() async
}

extension MeetingTranscribing {
    public func transcribeSamples(_ samples: [Float], mode: MeetingLanguageMode) async throws -> [TranscribedUtterance]
    {
        []
    }
    public func releaseMemory() async {}
}

struct TimedWord: Sendable {
    let text: String
    let start: Float
    let end: Float
}

enum WordTimings {
    static func pack(text: String, words: [TimedWord], durationMS: Int64) -> Data {
        var result = Data()
        let bytes = Data(text.utf8)
        var offset = 0
        for word in words where word.start.isFinite && word.end.isFinite {
            var token = Data(word.text.utf8)
            if offset == 0, !bytes.starts(with: token) {
                token = Data(word.text.drop(while: { $0.isWhitespace }).utf8)
            }
            guard !token.isEmpty, let range = bytes.range(of: token, in: offset..<bytes.count) else { continue }
            let start = UInt32(max(0, min(Double(durationMS), (Double(word.start) * 1000).rounded())))
            let end = UInt32(max(Double(start), min(Double(durationMS), (Double(word.end) * 1000).rounded())))
            for value in [UInt32(range.lowerBound), UInt32(range.count), start, end] {
                withUnsafeBytes(of: value.littleEndian) { result.append(contentsOf: $0) }
            }
            offset = range.upperBound
        }
        return result
    }

    static func joined(_ utterances: [TranscribedUtterance], speaker: String) -> Transcript {
        var text = ""
        var timings = Data()
        for utterance in utterances {
            if !text.isEmpty { text.append("\n") }
            let prefix = UInt32(text.utf8.count)
            text.append(utterance.transcript.text)
            guard let data = utterance.transcript.wordTimings else { continue }
            data.withUnsafeBytes { bytes in
                for i in stride(from: 0, to: bytes.count - 15, by: 16) {
                    for j in [0, 4, 8, 12] {
                        let shift = j == 0 ? prefix : (j == 4 ? 0 : UInt32(utterance.offsetMS))
                        let value = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: i + j, as: UInt32.self))
                        withUnsafeBytes(of: (value + shift).littleEndian) { timings.append(contentsOf: $0) }
                    }
                }
            }
        }
        let languages = Set(utterances.map(\.transcript.language))
        return Transcript(
            text, language: languages.count == 1 ? languages.first! : "he-en",
            speaker: speaker, wordTimings: timings)
    }
}

/// The actor admits one segment at a time. The non-Sendable models are owned
/// exclusively by a single worker task even when inference suspends.
public actor BilingualWhisperTranscriber: RecalldCore.Transcriber, MeetingTranscribing {
    private let paths: RecalldPaths
    private let models: LocalModels
    private let gate = OperationGate()
    private let worker: WhisperWorker

    public init(paths: RecalldPaths, models: LocalModels? = nil) {
        self.init(
            paths: paths, models: models ?? LocalModels(paths: paths),
            compute: ModelComputeOptions(
                // Keep MelSpectrogram off the Metal GPU so background ASR never competes with
                // interactive CAMetalLayer drawables in foreground apps.
                melCompute: .cpuOnly,
                audioEncoderCompute: .cpuAndNeuralEngine, textDecoderCompute: .cpuAndNeuralEngine))
    }

    init(paths: RecalldPaths, models: LocalModels, compute: ModelComputeOptions) {
        self.paths = paths
        self.models = models
        worker = WhisperWorker(models: models, compute: compute)
    }

    public func releaseMemory() async {
        await worker.releaseMemory()
    }

    public func transcribe(_ chunk: RecalldCore.AudioChunk) async throws -> Transcript {
        let speech = try await utterances(chunk, mode: .auto)
        return WordTimings.joined(speech, speaker: chunk.channel == "mic" ? "me" : "remote")
    }

    public func utterances(
        _ chunk: RecalldCore.AudioChunk, mode: MeetingLanguageMode
    ) async throws -> [TranscribedUtterance] {
        try models.requireWhisper()
        let url = try paths.mediaFile(chunk.path, audio: true)
        let samples = try AudioProcessor.loadAudioAsFloatArray(fromPath: url.path)
        return try await transcribe(samples: samples, mode: mode, speaker: chunk.channel == "mic" ? "me" : "remote")
    }

    public func transcribeSamples(
        _ samples: [Float], mode: MeetingLanguageMode
    ) async throws -> [TranscribedUtterance] {
        try await transcribe(samples: samples, mode: mode, speaker: "remote")
    }

    public func transcribe(
        samples: [Float], mode: MeetingLanguageMode = .auto, speaker: String = "remote"
    ) async throws -> [TranscribedUtterance] {
        try models.requireWhisper()
        await gate.enter()
        defer { gate.leave() }
        try Task.checkCancellation()
        let ranges = VADChunker().ranges(in: samples)
        guard !ranges.isEmpty else { return [] }

        let verdicts: [AutoLanguageVerdict?]
        if mode == .auto {
            let planned = try await SpeechLanguageDetector.planSegment(in: samples, ranges: ranges) { window in
                try await self.worker.detectLanguage(window)
            }
            verdicts = planned.map(Optional.some)
        } else {
            verdicts = Array(repeating: nil, count: ranges.count)
        }

        var output = [TranscribedUtterance]()
        for (idx, range) in ranges.enumerated() {
            try Task.checkCancellation()
            var input = Array(samples[range])
            let padding = 10 * VADChunker.rate - input.count
            if padding > 0 { input.append(contentsOf: repeatElement(0, count: padding)) }
            let duration = Int64(range.count / 16)
            let verdict = verdicts[idx]
            let chosenLanguage: String =
                switch mode {
                case .en: "en"
                case .he: "he"
                case .auto: verdict?.language ?? "he"
                }
            let releaseOpposite = mode != .auto
            let transcript = try await worker.infer(
                input, language: chosenLanguage, releaseOpposite: releaseOpposite, speaker: speaker, duration: duration)
            if !transcript.text.isEmpty {
                let conf = verdict?.persistedConfidence(decodedText: transcript.text)
                output.append(
                    TranscribedUtterance(
                        offsetMS: Int64(range.lowerBound / 16), durationMS: duration,
                        transcript: transcript, confidence: conf))
            }
        }
        return output
    }
}

private final class WhisperWorker: Sendable {
    private enum Command: Sendable {
        case detect(
            samples: [Float],
            reply: CheckedContinuation<(language: String, langProbs: [String: Float]), any Error>)
        case infer(
            samples: [Float], language: String, releaseOpposite: Bool, speaker: String, duration: Int64,
            reply: CheckedContinuation<Transcript, any Error>)
        case release(CheckedContinuation<Void, Never>)
    }

    private let commands: AsyncStream<Command>.Continuation
    private let task: Task<Void, Never>

    init(models: LocalModels, compute: ModelComputeOptions) {
        let (stream, continuation) = AsyncStream<Command>.makeStream()
        commands = continuation
        // `.utility` avoids Darwin's `.background` E-core throttling under macOS Low Power Mode
        // while staying strictly below foreground `.userInteractive` apps.
        task = Task.detached(priority: .utility) {
            // Load models lazily on first need and avoid keeping both 1.5 GB models resident when
            // switched explicitly to Hebrew or English.
            var english: OfflineWhisperKit?
            var hebrew: OfflineWhisperKit?
            for await command in stream {
                switch command {
                case .release(let reply):
                    if english != nil || hebrew != nil {
                        EnergyCounters.shared.increment(\.asrReleaseQueueDrain)
                    }
                    english = nil
                    hebrew = nil
                    reply.resume()
                case .detect(let samples, let reply):
                    do {
                        if english == nil {
                            english = try await Self.load(
                                models.english, tokenizer: models.tokenizer, compute: compute)
                            EnergyCounters.shared.increment(\.asrEnglishLoads)
                        }
                        guard let detector = english else { throw ModelError.inferenceFailed }
                        let result = try await detector.detectLangauge(audioArray: samples)
                        reply.resume(returning: (language: result.language, langProbs: result.langProbs))
                    } catch {
                        reply.resume(throwing: error as? ModelError ?? .inferenceFailed)
                    }
                case .infer(let samples, let language, let releaseOpposite, let speaker, let duration, let reply):
                    do {
                        let engine: OfflineWhisperKit
                        if language == "en" {
                            if releaseOpposite && hebrew != nil {
                                EnergyCounters.shared.increment(\.asrReleaseOppositeLanguage)
                                hebrew = nil
                            }
                            if english == nil {
                                english = try await Self.load(
                                    models.english, tokenizer: models.tokenizer, compute: compute)
                                EnergyCounters.shared.increment(\.asrEnglishLoads)
                            }
                            guard let loaded = english else { throw ModelError.inferenceFailed }
                            engine = loaded
                        } else {
                            if releaseOpposite && english != nil {
                                EnergyCounters.shared.increment(\.asrReleaseOppositeLanguage)
                                english = nil
                            }
                            if hebrew == nil {
                                hebrew = try await Self.load(models.hebrew, tokenizer: models.hebrew, compute: compute)
                                EnergyCounters.shared.increment(\.asrHebrewLoads)
                            }
                            guard let loaded = hebrew else { throw ModelError.inferenceFailed }
                            engine = loaded
                        }
                        // One independent VAD window per invocation. WhisperKit 1.2 has no
                        // condition_on_previous_text switch. Never supply previous prompt tokens.
                        let options = DecodingOptions(
                            task: .transcribe, language: language, temperature: 0, temperatureFallbackCount: 0,
                            usePrefillPrompt: true, detectLanguage: false, skipSpecialTokens: true,
                            withoutTimestamps: false, wordTimestamps: true, promptTokens: nil, prefixTokens: nil,
                            concurrentWorkerCount: 1)
                        let result = try await engine.transcribe(audioArray: samples, decodeOptions: options)
                        let text = result.map(\.text).joined()
                        let words = result.flatMap(\.segments).flatMap { $0.words ?? [] }.map {
                            TimedWord(text: $0.word, start: $0.start, end: $0.end)
                        }
                        let timings = WordTimings.pack(text: text, words: words, durationMS: duration)
                        reply.resume(
                            returning: Transcript(text, language: language, speaker: speaker, wordTimings: timings))
                    } catch {
                        reply.resume(throwing: error as? ModelError ?? .inferenceFailed)
                    }
                }
            }
        }
    }

    deinit {
        commands.finish()
        task.cancel()
    }

    func releaseMemory() async {
        await withCheckedContinuation { reply in
            if case .terminated = commands.yield(.release(reply)) { reply.resume() }
        }
    }

    func detectLanguage(_ samples: [Float]) async throws -> (language: String, langProbs: [String: Float]) {
        try await withCheckedThrowingContinuation { reply in
            let result = commands.yield(.detect(samples: samples, reply: reply))
            if case .terminated = result { reply.resume(throwing: CancellationError()) }
        }
    }

    func infer(
        _ samples: [Float], language: String, releaseOpposite: Bool, speaker: String, duration: Int64
    ) async throws -> Transcript {
        try await withCheckedThrowingContinuation { reply in
            let result = commands.yield(
                .infer(
                    samples: samples, language: language, releaseOpposite: releaseOpposite,
                    speaker: speaker, duration: duration, reply: reply))
            if case .terminated = result { reply.resume(throwing: CancellationError()) }
        }
    }

    private static func load(_ model: URL, tokenizer: URL, compute: ModelComputeOptions) async throws
        -> OfflineWhisperKit
    {
        let config = WhisperKitConfig(
            modelFolder: model.path, tokenizerFolder: tokenizer,
            computeOptions: compute,
            verbose: false, logLevel: .none, prewarm: false, load: true, download: false)
        return try await OfflineWhisperKit(config)
    }
}
