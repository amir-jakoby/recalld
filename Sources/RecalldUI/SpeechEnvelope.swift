import Foundation

/// The shape of a track lane, derived from the transcript: how much of each slice of the
/// meeting one side spent speaking. It is not loudness, and no audio file is opened to draw it.
public enum SpeechEnvelope {
    /// `count` levels from 0 (silent) to 1 across the meeting, for one channel.
    public static func levels(
        _ chunks: [TranscriptChunk], channel: String, startMS: Int64, endMS: Int64, count: Int
    ) -> [Float] {
        guard count > 0, endMS > startMS else { return [] }
        let slot = Double(endMS - startMS) / Double(count)
        var levels = [Double](repeating: 0, count: count)
        /// Adds `weight` to every slice, scaled by the share of the slice the interval covers.
        func add(_ from: Int64, _ to: Int64, weight: Double) {
            let lower = max(0, Double(from - startMS) / slot)
            let upper = min(Double(count), Double(to - startMS) / slot)
            guard upper > lower else { return }
            for index in Int(lower)..<min(count, Int(upper.rounded(.up))) {
                levels[index] += weight * (min(upper, Double(index + 1)) - max(lower, Double(index)))
            }
        }
        for chunk in chunks where chunk.channel == channel {
            // An utterance without word timings still shows when it was spoken.
            add(chunk.startMS, chunk.endMS, weight: chunk.words.isEmpty ? 0.55 : 0.18)
            for word in chunk.words {
                // Longer words carry more voice than short ones.
                let letters = chunk.text.utf8Slice(word.utf8Range)?.count ?? 1
                add(
                    chunk.startMS + word.startMS, chunk.startMS + word.endMS,
                    weight: 0.82 * min(1, 0.3 + Double(letters) / 11))
            }
        }
        return levels.map { Float(min(1, $0)) }
    }
}
