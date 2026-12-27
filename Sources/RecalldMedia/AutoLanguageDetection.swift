import Foundation

/// Outcome of one bounded Whisper language-detection pass under `Auto EN/HE`.
public struct AutoLanguageVerdict: Sendable, Equatable {
    public enum Certainty: Sendable, Equatable {
        case confident
        case uncertain
    }

    public let language: String
    public let certainty: Certainty
    /// Validated winner softmax probability (`exp(logScore)`) in `0...1`, or `nil` when the
    /// sparse log-probability entry was missing, non-finite, or positive.
    public let winnerConfidence: Float?
    /// Total voiced duration (in milliseconds) fed into the detection window.
    public let voicedDurationMS: Int

    public init(language: String, certainty: Certainty, winnerConfidence: Float?, voicedDurationMS: Int) {
        self.language = language
        self.certainty = certainty
        self.winnerConfidence = winnerConfidence
        self.voicedDurationMS = voicedDurationMS
    }

    /// Calibrated value persisted into `transcript_chunks.confidence` for auto-detected utterances:
    /// - Confident substantial English (`>= 3s`, `>= 0.80`): `>= 0.80` (preserved & vetoes channel promotion)
    /// - High-confidence short English greeting (`< 3s`, `>= 0.80`): `nil` (preserved from repair, uncertain for promotion)
    /// - Low-confidence English (`< 0.80` or invalid logProb): `< 0.80` (eligible for bounded repair)
    /// - Confident Hebrew (`>= 3s`, `>= 0.50`, Hebrew script decoded): `>= 0.50` (counts toward channel promotion)
    /// - Uncertain Hebrew: `< 0.50` (decodes with `ivrit-ai`, does not count as a promotion vote)
    public func persistedConfidence(decodedText: String) -> Float? {
        if language == "en" {
            switch certainty {
            case .confident:
                return max(
                    SpeechLanguageDetector.englishConfidentThreshold,
                    min(1.0, winnerConfidence ?? SpeechLanguageDetector.englishConfidentThreshold))
            case .uncertain:
                // Never mark a crisp high-probability short English greeting (e.g. p(en) >= 0.80)
                // as repair-eligible solely because the utterance was brief; return `nil` so it is
                // preserved intact while remaining uncertain for meeting-level promotion/veto.
                if let winnerConfidence, winnerConfidence >= SpeechLanguageDetector.englishConfidentThreshold {
                    return nil
                }
                return min(
                    SpeechLanguageDetector.englishConfidentThreshold - 0.01,
                    max(0.0, winnerConfidence ?? 0.0))
            }
        }
        let hasHebrewScript = SpeechLanguageDetector.hebrewScalarCount(in: decodedText) >= 2
        if certainty == .confident && hasHebrewScript {
            return max(
                SpeechLanguageDetector.hebrewConfidentThreshold,
                min(1.0, winnerConfidence ?? SpeechLanguageDetector.hebrewConfidentThreshold))
        }
        return min(
            SpeechLanguageDetector.hebrewConfidentThreshold - 0.01,
            max(0.0, winnerConfidence ?? 0.0))
    }
}

/// Pure voiced-speech extraction, sparse winner log-probability validation, and bounded
/// per-segment language planning for WhisperKit `Auto EN/HE` transcription.
public enum SpeechLanguageDetector {
    /// Minimum winner probability (`exp(logScore)`) required to treat an English detection as
    /// decisive (ineligible for speculative retroactive Hebrew repair).
    public static let englishConfidentThreshold: Float = 0.80
    /// Minimum winner probability (`exp(logScore)`) required to treat a Hebrew detection as a
    /// confirmed segment-level vote toward meeting promotion.
    public static let hebrewConfidentThreshold: Float = 0.50
    /// Minimum voiced speech duration (ms) required before treating any winner as confident.
    public static let minConfidentVoicedMS: Int = 3_000
    /// Whisper's native 30-second encoder window at 16 kHz.
    public static let maxDetectionSamples: Int = 30 * VADChunker.rate

    /// Extracts actual voiced frames from across `ranges` (up to `maxSamples`, default 30s)
    /// for language detection ONLY, leaving `ranges` completely untouched for decoding,
    /// archive playback offsets, and word timings.
    public static func detectionWindow(
        in samples: [Float],
        ranges: [Range<Int>],
        rmsThreshold: Float = 0.008,
        maxSamples: Int = maxDetectionSamples
    ) -> (samples: [Float], voicedDurationMS: Int) {
        guard !samples.isEmpty, !ranges.isEmpty, maxSamples > 0 else { return ([], 0) }
        let frameSize = VADChunker.rate / 50  // 20 ms
        let padFrames = 5  // 100 ms onset/tail context around voiced islands
        let thresholdSq = rmsThreshold * rmsThreshold

        var collected: [Float] = []
        collected.reserveCapacity(min(maxSamples, samples.count))
        var voicedSamples = 0

        outer: for range in ranges {
            let lower = max(0, min(range.lowerBound, samples.count))
            let upper = max(lower, min(range.upperBound, samples.count))
            guard upper > lower else { continue }

            let totalFrames = (upper - lower + frameSize - 1) / frameSize
            var isVoiced = [Bool](repeating: false, count: totalFrames)
            for f in 0..<totalFrames {
                let s = lower + f * frameSize
                let e = min(upper, s + frameSize)
                var energy: Float = 0
                for idx in s..<e {
                    let v = samples[idx]
                    energy += v * v
                }
                if energy > thresholdSq * Float(e - s) {
                    isVoiced[f] = true
                    voicedSamples += (e - s)
                }
            }

            // Expand voiced flags by `padFrames` on each side so consonant onsets aren't clipped.
            var keep = [Bool](repeating: false, count: totalFrames)
            for f in 0..<totalFrames where isVoiced[f] {
                let lo = max(0, f - padFrames)
                let hi = min(totalFrames - 1, f + padFrames)
                for k in lo...hi { keep[k] = true }
            }

            for f in 0..<totalFrames where keep[f] {
                let s = lower + f * frameSize
                let e = min(upper, s + frameSize)
                let room = maxSamples - collected.count
                if room <= 0 { break outer }
                let take = min(room, e - s)
                collected.append(contentsOf: samples[s..<(s + take)])
                if collected.count >= maxSamples { break outer }
            }
        }

        if collected.isEmpty {
            // Ranges were non-empty but every frame was sub-threshold; fall back to raw slices
            // while explicitly reporting 0 ms of voiced evidence so classification stays uncertain.
            for range in ranges {
                let lower = max(0, min(range.lowerBound, samples.count))
                let upper = max(lower, min(range.upperBound, samples.count))
                let room = maxSamples - collected.count
                if room <= 0 { break }
                let take = min(room, upper - lower)
                collected.append(contentsOf: samples[lower..<(lower + take)])
            }
            return (collected, 0)
        }

        let voicedMS = (voicedSamples * 1000) / VADChunker.rate
        return (collected, voicedMS)
    }

    /// Parses WhisperKit's sparse winner log-probability (`log(probs[winner])`).
    /// Rejects missing keys, NaN, infinities, and positive log scores as invalid (`nil`).
    public static func winnerConfidence(language: String, langProbs: [String: Float]) -> Float? {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let logScore = langProbs[trimmed] ?? langProbs[trimmed.lowercased()] else { return nil }
        guard logScore.isFinite, logScore <= 0.0 else { return nil }
        let prob = expf(logScore)
        guard prob.isFinite else { return nil }
        return min(1.0, max(0.0, prob))
    }

    /// Classifies a single WhisperKit `detectLangauge` result into a calibrated bilingual verdict.
    /// Never assumes an absent `"he"` entry in `langProbs` implies `p(he) == 0`.
    public static func classify(
        detectedLanguage: String,
        langProbs: [String: Float],
        voicedDurationMS: Int
    ) -> AutoLanguageVerdict {
        let raw = detectedLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let conf = winnerConfidence(language: detectedLanguage, langProbs: langProbs)
        let enoughSpeech = voicedDurationMS >= minConfidentVoicedMS

        switch raw {
        case "he", "iw":
            let certainty: AutoLanguageVerdict.Certainty =
                if enoughSpeech, let conf, conf >= hebrewConfidentThreshold { .confident } else { .uncertain }
            return AutoLanguageVerdict(
                language: "he", certainty: certainty, winnerConfidence: conf, voicedDurationMS: voicedDurationMS)
        case "en":
            let certainty: AutoLanguageVerdict.Certainty =
                if enoughSpeech, let conf, conf >= englishConfidentThreshold { .confident } else { .uncertain }
            return AutoLanguageVerdict(
                language: "en", certainty: certainty, winnerConfidence: conf, voicedDurationMS: voicedDurationMS)
        default:
            // Unsupported or misidentified language token (e.g. Arabic/Malay/Yiddish on Hebrew
            // phonetics). Route to `ivrit-ai` (`he`, which also handles Hebrish), but mark
            // uncertain so it never casts a meeting-level Hebrew promotion vote on its own.
            return AutoLanguageVerdict(
                language: "he", certainty: .uncertain, winnerConfidence: nil, voicedDurationMS: voicedDurationMS)
        }
    }

    /// Plans per-VAD-range language verdicts for one 60-second segment in `Auto EN/HE` mode:
    /// - Silence (`0` ranges): `0` detector passes.
    /// - Single range: `1` detector pass (short voiced spans `< 3s` remain `.uncertain`).
    /// - Multi-range (`>= 2` ranges): bounded independent **onset** (`ranges[0]`) vs **body**
    ///   (`ranges[1...]`) two-probe check:
    ///   - On agreement (`onset.language == body.language`): returns immediately (**2 passes**).
    ///   - On conflict (`onset.language != body.language`): advances linearly across `ranges[1...]`
    ///     until the first range matching `body.language` (bounded to at most `ranges.count + 1`
    ///     passes, typically `3–4` on a 60s segment), preserving substantial opening speech
    ///     (e.g. `EN EN HE HE HE`) while keeping short greetings uncertain for promotion.
    public static func planSegment(
        in samples: [Float],
        ranges: [Range<Int>],
        rmsThreshold: Float = 0.008,
        detect: @Sendable ([Float]) async throws -> (language: String, langProbs: [String: Float])
    ) async throws -> [AutoLanguageVerdict] {
        guard !ranges.isEmpty else { return [] }

        let onsetWindow = detectionWindow(in: samples, ranges: [ranges[0]], rmsThreshold: rmsThreshold)
        let onsetRaw = try await detect(onsetWindow.samples)
        let onsetVerdict = classify(
            detectedLanguage: onsetRaw.language, langProbs: onsetRaw.langProbs,
            voicedDurationMS: onsetWindow.voicedDurationMS)

        if ranges.count == 1 {
            return [onsetVerdict]
        }

        let bodyRanges = Array(ranges.dropFirst())
        let bodyWindow = detectionWindow(in: samples, ranges: bodyRanges, rmsThreshold: rmsThreshold)
        let bodyRaw = try await detect(bodyWindow.samples)
        let bodyVerdict = classify(
            detectedLanguage: bodyRaw.language, langProbs: bodyRaw.langProbs,
            voicedDurationMS: bodyWindow.voicedDurationMS)

        if onsetVerdict.language == bodyVerdict.language {
            let totalVoicedMS = onsetWindow.voicedDurationMS + bodyWindow.voicedDurationMS
            let bestConf: Float? =
                switch (onsetVerdict.winnerConfidence, bodyVerdict.winnerConfidence) {
                case (let a?, let b?): max(a, b)
                case (let a?, nil): a
                case (nil, let b?): b
                case (nil, nil): nil
                }
            let threshold =
                onsetVerdict.language == "en" ? englishConfidentThreshold : hebrewConfidentThreshold
            let agreedCertainty: AutoLanguageVerdict.Certainty =
                if totalVoicedMS >= minConfidentVoicedMS, let bestConf, bestConf >= threshold {
                    .confident
                } else {
                    .uncertain
                }
            let agreed = AutoLanguageVerdict(
                language: onsetVerdict.language, certainty: agreedCertainty,
                winnerConfidence: bestConf, voicedDurationMS: totalVoicedMS)
            return Array(repeating: agreed, count: ranges.count)
        }

        // Onset vs body conflict: resolve exact transition boundary inside `bodyRanges`.
        var result: [AutoLanguageVerdict] = [onsetVerdict]
        result.reserveCapacity(ranges.count)
        if bodyRanges.count == 1 {
            result.append(bodyVerdict)
            return result
        }

        for idx in 0..<bodyRanges.count {
            let remaining = bodyRanges.count - idx
            if remaining == 1 {
                // Only the final range remains; assign body verdict without an extra redundant probe.
                result.append(bodyVerdict)
                break
            }
            let sliceWindow = detectionWindow(in: samples, ranges: [bodyRanges[idx]], rmsThreshold: rmsThreshold)
            let sliceRaw = try await detect(sliceWindow.samples)
            let sliceVerdict = classify(
                detectedLanguage: sliceRaw.language, langProbs: sliceRaw.langProbs,
                voicedDurationMS: sliceWindow.voicedDurationMS)
            if sliceVerdict.language == bodyVerdict.language {
                // Transition reached: assign `bodyVerdict` to this range and all remaining body ranges.
                let tailVerdict =
                    sliceVerdict.certainty == .confident ? sliceVerdict : bodyVerdict
                result.append(contentsOf: repeatElement(tailVerdict, count: remaining))
                break
            }
            result.append(sliceVerdict)
        }
        return result
    }

    public static func hebrewScalarCount(in text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars {
            if (0x0590...0x05FF).contains(scalar.value) { count += 1 }
        }
        return count
    }
}
