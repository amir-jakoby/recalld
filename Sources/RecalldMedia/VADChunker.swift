import Foundation

/// Energy VAD on mono Whisper samples. Retain original sample indices, including
/// skipped silence, so DTW offsets still refer to the recorded AAC timeline.
public struct VADChunker: Sendable {
    public static let rate = 16_000
    private let threshold: Float
    public init(rmsThreshold: Float = 0.008) { threshold = rmsThreshold }

    public func ranges(in samples: [Float]) -> [Range<Int>] {
        let frame = Self.rate / 50
        let minimum = 10 * Self.rate
        let maximum = 25 * Self.rate
        let hangover = Self.rate / 2
        let preRoll = Self.rate / 5
        var result: [Range<Int>] = []
        var start: Int?
        var lastVoice = 0
        var position = 0
        while position < samples.count {
            let end = min(position + frame, samples.count)
            var energy: Float = 0
            for value in samples[position..<end] { energy += value * value }
            let voice = energy > threshold * threshold * Float(end - position)
            if voice {
                if start == nil { start = max(result.last?.upperBound ?? 0, position - preRoll) }
                lastVoice = end
            }
            if let first = start, end - first >= maximum || (end - first >= minimum && end - lastVoice >= hangover) {
                let limit = min(first + maximum, end)
                result.append(first..<limit)
                start = nil
                position = limit
            } else {
                position = end
            }
        }
        // A short final utterance (or a meeting shorter than ten seconds)
        // is padded for inference, without extending archive playback bounds.
        if let start, lastVoice > start { result.append(start..<samples.count) }
        return result
    }
}
