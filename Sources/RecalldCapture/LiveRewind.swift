import AVFAudio
import Foundation
import RecalldCore
import RecalldMedia

public struct InstantRewindResult: Sendable, Equatable {
    public let text: String
    public let speaker: String?
    public let language: String
    public let durationSeconds: Double

    public init(text: String, speaker: String?, language: String, durationSeconds: Double) {
        self.text = text
        self.speaker = speaker
        self.language = language
        self.durationSeconds = durationSeconds
    }
}

/// Bounded in-memory rolling 16 kHz mono PCM ring buffer (~2.8 MiB for 45 s) for
/// zero-idle-CPU on-demand "What did they just say?" instant rewind during live calls.
struct LiveRewindBuffer: Sendable {
    static let targetRate = 16_000
    private let maxSamples: Int
    private var samples: [Float] = []

    init(maxSeconds: Int = 50) {
        self.maxSamples = max(1, maxSeconds) * Self.targetRate
        self.samples.reserveCapacity(min(self.maxSamples, Self.targetRate * 10))
    }

    mutating func append(samples incoming: [Float], sampleRate: Int) {
        guard !incoming.isEmpty, sampleRate >= 8_000 else { return }
        let resampled: [Float]
        if sampleRate == Self.targetRate {
            resampled = incoming
        } else {
            let ratio = Double(sampleRate) / Double(Self.targetRate)
            let outCount = max(1, Int((Double(incoming.count) / ratio).rounded(.down)))
            var out = [Float]()
            out.reserveCapacity(outCount)
            for i in 0..<outCount {
                let src = min(incoming.count - 1, Int((Double(i) * ratio).rounded(.down)))
                out.append(incoming[src])
            }
            resampled = out
        }
        self.samples.append(contentsOf: resampled)
        if self.samples.count > maxSamples {
            let excess = self.samples.count - maxSamples
            self.samples.removeFirst(excess)
        }
    }

    func snapshot(lastSeconds: Int) -> [Float] {
        let count = min(samples.count, max(1, lastSeconds) * Self.targetRate)
        guard count > 0 else { return [] }
        return Array(samples.suffix(count))
    }

    mutating func clear() {
        samples.removeAll(keepingCapacity: false)
    }

    /// Writes mono 16 kHz Float32 PCM to a temporary WAV file (`0o600`) for WhisperKit transcription.
    static func writeTempWAV(_ samples: [Float]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("recalld-rewind-\(UUID().uuidString).wav")
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: Double(targetRate), channels: 1, interleaved: false),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
        else { throw ArchiveError.damaged }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                channel.update(from: base, count: samples.count)
            }
        }
        let file = try AVAudioFile(
            forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }
}
