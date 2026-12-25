import AVFoundation
import Foundation
import RecalldCore
import SpeakerKit

public struct DiarizationAudioSegment: Sendable {
    public let url: URL
    public let startMS: Int64
    public let endMS: Int64

    public init(url: URL, startMS: Int64, endMS: Int64) {
        self.url = url
        self.startMS = startMS
        self.endMS = endMS
    }
}

public protocol MeetingDiarizing: Sendable {
    func hasModel() async -> Bool
    func diarize(segments: [DiarizationAudioSegment]) async throws -> DiarizationOutput
    func releaseMemory() async
}

public struct NoSpeakerDiarizer: MeetingDiarizing {
    public init() {}
    public func hasModel() async -> Bool { false }
    public func diarize(segments: [DiarizationAudioSegment]) async throws -> DiarizationOutput {
        DiarizationOutput(turns: [], centroids: [:])
    }
    public func releaseMemory() async {}
}

/// Offline CoreML Pyannote + WeSpeaker + VBx diarizer via Argmax `SpeakerKit`.
/// Loads exclusively from `$RECALLD_HOME/models/speakerkit-coreml` with `download: false`.
public actor CoreMLSpeakerDiarizer: MeetingDiarizing {
    private let models: LocalModels
    private var engine: SpeakerKit?

    public init(paths: RecalldPaths, models: LocalModels? = nil) {
        self.models = models ?? LocalModels(paths: paths)
    }

    public func hasModel() -> Bool {
        engine != nil || models.speakerDiarizationReady
    }

    public func releaseMemory() async {
        if let engine {
            await engine.unloadModels()
            self.engine = nil
        }
    }

    public func diarize(segments: [DiarizationAudioSegment]) async throws -> DiarizationOutput {
        try Task.checkCancellation()
        guard !segments.isEmpty else { return DiarizationOutput(turns: [], centroids: [:]) }
        guard models.speakerDiarizationReady else {
            throw ModelError.notProvisioned(models.speakerDiarization.lastPathComponent)
        }

        // Concatenate finalized remote audio segments into a contiguous 16 kHz mono buffer while
        // maintaining an exact piece-wise map from sample time back to wall-clock milliseconds.
        struct Piece {
            let sampleStartSec: Double
            let sampleEndSec: Double
            let wallStartMS: Int64
        }
        var pcm: [Float] = []
        var pieces: [Piece] = []
        let targetRate: Double = 16_000

        for segment in segments.sorted(by: { $0.startMS < $1.startMS }) {
            try Task.checkCancellation()
            guard let samples = try? Self.decode16kMono(url: segment.url), !samples.isEmpty else { continue }
            let startSec = Double(pcm.count) / targetRate
            pcm.append(contentsOf: samples)
            let endSec = Double(pcm.count) / targetRate
            pieces.append(Piece(sampleStartSec: startSec, sampleEndSec: endSec, wallStartMS: segment.startMS))
        }
        guard pcm.count >= 8_000, !pieces.isEmpty else {
            return DiarizationOutput(turns: [], centroids: [:])
        }

        if engine == nil {
            let config = PyannoteConfig(
                modelFolder: models.speakerDiarization.path,
                download: false,
                load: true,
                verbose: false,
                fullRedundancy: false,
                concurrentSegmenterWorkers: 2,
                concurrentEmbedderWorkers: 2
            )
            engine = try await SpeakerKit(config)
        }
        guard let engine else { throw ModelError.inferenceFailed }
        try Task.checkCancellation()

        let options = PyannoteDiarizationOptions(
            useExclusiveReconciliation: true,
            centroidSource: .finalAssignment
        )
        let result = try await engine.diarize(audioArray: pcm, options: options)

        func toWallMS(_ seconds: Double) -> Int64 {
            let clamped = max(0, seconds)
            for piece in pieces where clamped <= piece.sampleEndSec + 0.001 {
                let offsetMS = Int64(((clamped - piece.sampleStartSec) * 1000.0).rounded())
                return piece.wallStartMS + max(0, offsetMS)
            }
            if let last = pieces.last {
                let offsetMS = Int64(((clamped - last.sampleStartSec) * 1000.0).rounded())
                return last.wallStartMS + max(0, offsetMS)
            }
            return 0
        }

        var turns: [SpeakerTurn] = []
        turns.reserveCapacity(result.segments.count)
        for segment in result.segments {
            guard let id = segment.speaker.speakerId else { continue }
            let startMS = toWallMS(Double(segment.startTime))
            let endMS = max(startMS, toWallMS(Double(segment.endTime)))
            turns.append(SpeakerTurn(speakerID: id, startMS: startMS, endMS: endMS))
        }
        let centroids = result.speakerCentroidEmbeddings.mapValues { VoiceprintCodec.normalize($0) }
        return DiarizationOutput(turns: turns, centroids: centroids)
    }

    private static func decode16kMono(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard
            let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        else { throw ModelError.invalidAudio }

        let sourceFormat = file.processingFormat
        let sourceFrames = AVAudioFrameCount(file.length)
        guard sourceFrames > 0,
            let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: sourceFrames)
        else { return [] }
        try file.read(into: sourceBuffer)

        if sourceFormat.sampleRate == 16_000, sourceFormat.channelCount == 1,
            sourceFormat.commonFormat == .pcmFormatFloat32, let channel = sourceBuffer.floatChannelData?[0]
        {
            return Array(UnsafeBufferPointer(start: channel, count: Int(sourceBuffer.frameLength)))
        }

        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw ModelError.invalidAudio
        }
        let ratio = 16_000.0 / max(1, sourceFormat.sampleRate)
        let outCapacity = AVAudioFrameCount(Double(sourceBuffer.frameLength) * ratio) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
            throw ModelError.invalidAudio
        }

        var error: NSError?
        var consumed = false
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }
        guard status != .error, error == nil, let channel = outBuffer.floatChannelData?[0] else {
            throw ModelError.invalidAudio
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(outBuffer.frameLength)))
    }
}
