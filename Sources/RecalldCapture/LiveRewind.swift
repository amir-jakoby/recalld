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
    private var next = 0

    init(maxSeconds: Int = 50) {
        self.maxSamples = max(1, maxSeconds) * Self.targetRate
        self.samples.reserveCapacity(min(self.maxSamples, Self.targetRate * 10))
    }

    mutating func append(samples incoming: [Float], sampleRate: Int) {
        guard !incoming.isEmpty, sampleRate >= 8_000 else { return }
        let ratio = Double(sampleRate) / Double(Self.targetRate)
        let count = max(1, Int((Double(incoming.count) / ratio).rounded(.down)))
        // Keep the existing per-packet resampling phase. Once full, overwrite only the oldest
        // samples instead of moving the entire 50-second window on every IO packet.
        for i in max(0, count - maxSamples)..<count {
            let sample = incoming[min(incoming.count - 1, Int(Double(i) * ratio))]
            if samples.count < maxSamples {
                samples.append(sample)
            } else {
                samples[next] = sample
                next += 1
                if next == maxSamples { next = 0 }
            }
        }
    }

    func snapshot(lastSeconds: Int) -> [Float] {
        let count = min(samples.count, max(1, lastSeconds) * Self.targetRate)
        guard count > 0 else { return [] }
        if next == 0 { return Array(samples.suffix(count)) }
        if next >= count { return Array(samples[(next - count)..<next]) }
        return Array(samples.suffix(count - next) + samples.prefix(next))
    }

    mutating func clear() {
        samples.removeAll(keepingCapacity: false)
        next = 0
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
