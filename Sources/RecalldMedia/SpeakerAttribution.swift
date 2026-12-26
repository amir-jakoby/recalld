import Foundation

public struct SpeakerTurn: Sendable, Equatable {
    public let speakerID: Int
    public let startMS: Int64
    public let endMS: Int64

    public init(speakerID: Int, startMS: Int64, endMS: Int64) {
        self.speakerID = speakerID
        self.startMS = startMS
        self.endMS = endMS
    }
}

public struct DiarizationOutput: Sendable, Equatable {
    public let turns: [SpeakerTurn]
    public let centroids: [Int: [Float]]

    public init(turns: [SpeakerTurn], centroids: [Int: [Float]] = [:]) {
        self.turns = turns
        self.centroids = centroids
    }
}

public struct SpeakerHint: Sendable, Equatable {
    public let observedAtMS: Int64
    public let speakerName: String
    public let source: String

    public init(observedAtMS: Int64, speakerName: String, source: String) {
        self.observedAtMS = observedAtMS
        self.speakerName = speakerName
        self.source = source
    }
}

public struct SavedVoiceprint: Sendable, Equatable {
    public let id: Int64
    public let displayName: String
    public let embedding: [Float]
    public let sampleCount: Int

    public init(id: Int64, displayName: String, embedding: [Float], sampleCount: Int) {
        self.id = id
        self.displayName = displayName
        self.embedding = embedding
        self.sampleCount = sampleCount
    }
}

public struct TranscriptSpan: Sendable, Equatable {
    public let id: Int64
    public let startMS: Int64
    public let endMS: Int64

    public init(id: Int64, startMS: Int64, endMS: Int64) {
        self.id = id
        self.startMS = startMS
        self.endMS = endMS
    }
}

public struct VoiceprintUpdate: Sendable, Equatable {
    public let name: String
    public let embedding: [Float]

    public init(name: String, embedding: [Float]) {
        self.name = name
        self.embedding = embedding
    }
}

public struct AttributionPlan: Sendable, Equatable {
    public let chunkLabels: [Int64: String]
    public let voiceprintUpdates: [VoiceprintUpdate]
    /// Normalized centroid per assigned speaker label (including unnamed `Speaker N`) so a later
    /// manual rename in the HUD can teach the local voiceprint library without re-diarizing audio.
    public let meetingCentroids: [String: [Float]]

    public init(
        chunkLabels: [Int64: String], voiceprintUpdates: [VoiceprintUpdate] = [],
        meetingCentroids: [String: [Float]] = [:]
    ) {
        self.chunkLabels = chunkLabels
        self.voiceprintUpdates = voiceprintUpdates
        self.meetingCentroids = meetingCentroids
    }
}

/// Packs/unpacks L2-normalized Float32 voiceprint centroids stored in SQLite `speakers.embedding_blob`.
public enum VoiceprintCodec {
    public static func normalize(_ vector: [Float]) -> [Float] {
        var sumSq: Float = 0
        for v in vector where v.isFinite { sumSq += v * v }
        let norm = sqrt(sumSq)
        guard norm > 1e-8 else { return [] }
        return vector.map { $0.isFinite ? $0 / norm : 0 }
    }

    public static func pack(_ vector: [Float]) -> Data {
        let unit = normalize(vector)
        var data = Data(capacity: unit.count * 4)
        for v in unit {
            var bits = v.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    public static func unpack(_ data: Data) -> [Float] {
        guard !data.isEmpty, data.count % 4 == 0 else { return [] }
        let count = data.count / 4
        var result: [Float] = []
        result.reserveCapacity(count)
        data.withUnsafeBytes { bytes in
            for i in stride(from: 0, to: data.count, by: 4) {
                let raw = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt32.self))
                result.append(Float(bitPattern: raw))
            }
        }
        return result
    }

    /// Cosine distance in `[0, 2]`. Returns `2` when either vector is empty or dimensions differ.
    public static func cosineDistance(_ lhs: [Float], _ rhs: [Float]) -> Float {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return 2 }
        var dot: Float = 0
        var aSq: Float = 0
        var bSq: Float = 0
        for i in 0..<lhs.count {
            let a = lhs[i], b = rhs[i]
            dot += a * b
            aSq += a * a
            bSq += b * b
        }
        let denom = sqrt(aSq) * sqrt(bSq)
        guard denom > 1e-8 else { return 2 }
        let cosine = max(-1, min(1, dot / denom))
        return max(0, min(2, 1 - cosine))
    }

    /// Weighted running average of an existing voiceprint centroid with a newly observed meeting centroid.
    public static func merge(existing: [Float], count: Int, incoming: [Float]) -> [Float] {
        guard existing.count == incoming.count, !existing.isEmpty else { return normalize(incoming) }
        let unitOld = normalize(existing)
        let unitNew = normalize(incoming)
        guard !unitOld.isEmpty, !unitNew.isEmpty else { return unitNew.isEmpty ? unitOld : unitNew }
        let weight = Float(max(1, min(count, 20)))
        var blended = [Float](repeating: 0, count: unitOld.count)
        for i in 0..<unitOld.count {
            blended[i] = (unitOld[i] * weight + unitNew[i]) / (weight + 1)
        }
        return normalize(blended)
    }
}

/// Fuses neural speaker diarization (`SpeakerKit`), background Zoom AX active-speaker observations,
/// saved local voiceprints, and local Calendar attendee lists into clean speaker names per utterance.
public enum SpeakerAttribution {
    public static let defaultVoiceprintThreshold: Float = 0.38

    public static func resolve(
        turns: [SpeakerTurn], centroids: [Int: [Float]], hints: [SpeakerHint],
        voiceprints: [SavedVoiceprint], chunks: [TranscriptSpan],
        voiceprintThreshold: Float = defaultVoiceprintThreshold
    ) -> AttributionPlan {
        let zoomHints = hints.filter { $0.source == "zoom_ax" }
        let calendarNames = Array(Set(hints.filter { $0.source == "calendar" }.map(\.speakerName))).sorted()

        // Graceful path when diarization turns are unavailable: still attribute directly from Zoom AX / Calendar.
        guard !turns.isEmpty else {
            var labels: [Int64: String] = [:]
            for chunk in chunks {
                if let name = dominantZoomName(in: (chunk.startMS - 2500)...(chunk.endMS + 1500), hints: zoomHints) {
                    labels[chunk.id] = name
                } else if calendarNames.count == 1 {
                    labels[chunk.id] = calendarNames[0]
                }
            }
            return AttributionPlan(chunkLabels: labels, voiceprintUpdates: [])
        }

        // Order speaker clusters by first appearance in the meeting.
        var firstSeen: [Int: Int64] = [:]
        for turn in turns {
            firstSeen[turn.speakerID] = min(firstSeen[turn.speakerID] ?? turn.startMS, turn.startMS)
        }
        let orderedSpeakers = firstSeen.keys.sorted {
            if firstSeen[$0]! != firstSeen[$1]! { return firstSeen[$0]! < firstSeen[$1]! }
            return $0 < $1
        }

        var assignedNames: [Int: String] = [:]
        var usedNames: Set<String> = []
        var updates: [VoiceprintUpdate] = []

        // 1. Zoom AX temporal overlap: even a short window where Zoom was readable names the whole cluster.
        let index = TurnIndex(turns)
        var votesBySpeaker: [Int: [String: Int]] = [:]
        for hint in zoomHints {
            let nearby = index.candidates(
                from: hint.observedAtMS, through: hint.observedAtMS, before: 2500, after: 1500)
            if let speakerID = activeSpeakerID(at: hint.observedAtMS, turns: nearby) {
                votesBySpeaker[speakerID, default: [:]][hint.speakerName, default: 0] += 1
            }
        }
        var axCandidates: [(speakerID: Int, name: String, votes: Int, share: Double)] = []
        for (speakerID, counts) in votesBySpeaker {
            let total = counts.values.reduce(0, +)
            guard total > 0, let best = counts.max(by: { $0.value < $1.value }) else { continue }
            let share = Double(best.value) / Double(total)
            if share >= 0.60 {
                axCandidates.append((speakerID, best.key, best.value, share))
            }
        }
        axCandidates.sort {
            if $0.votes != $1.votes { return $0.votes > $1.votes }
            return $0.share > $1.share
        }
        for candidate in axCandidates {
            guard assignedNames[candidate.speakerID] == nil, !usedNames.contains(candidate.name) else { continue }
            assignedNames[candidate.speakerID] = candidate.name
            usedNames.insert(candidate.name)
            if let emb = centroids[candidate.speakerID], !emb.isEmpty {
                updates.append(VoiceprintUpdate(name: candidate.name, embedding: VoiceprintCodec.normalize(emb)))
            }
        }

        // 2. Saved local voiceprints: recognize repeat speakers even if Zoom stayed hidden all call.
        var vpCandidates: [(speakerID: Int, name: String, distance: Float)] = []
        for speakerID in orderedSpeakers where assignedNames[speakerID] == nil {
            guard let centroid = centroids[speakerID], !centroid.isEmpty else { continue }
            for vp in voiceprints where !usedNames.contains(vp.displayName) {
                let distance = VoiceprintCodec.cosineDistance(centroid, vp.embedding)
                if distance < voiceprintThreshold {
                    vpCandidates.append((speakerID, vp.displayName, distance))
                }
            }
        }
        vpCandidates.sort { $0.distance < $1.distance }
        for candidate in vpCandidates {
            guard assignedNames[candidate.speakerID] == nil, !usedNames.contains(candidate.name) else { continue }
            assignedNames[candidate.speakerID] = candidate.name
            usedNames.insert(candidate.name)
            if let emb = centroids[candidate.speakerID], !emb.isEmpty {
                updates.append(VoiceprintUpdate(name: candidate.name, embedding: VoiceprintCodec.normalize(emb)))
            }
        }

        // 3. 1:1 Calendar attendee fallback: single remote cluster + single non-self attendee.
        if orderedSpeakers.count == 1, let lone = orderedSpeakers.first, assignedNames[lone] == nil,
            calendarNames.count == 1
        {
            let name = calendarNames[0]
            assignedNames[lone] = name
            usedNames.insert(name)
            if let emb = centroids[lone], !emb.isEmpty {
                updates.append(VoiceprintUpdate(name: name, embedding: VoiceprintCodec.normalize(emb)))
            }
        }

        // 4. Clean numbered labels for remaining unnamed clusters.
        var nextIndex = 1
        for speakerID in orderedSpeakers where assignedNames[speakerID] == nil {
            var label = "Speaker \(nextIndex)"
            while usedNames.contains(label) {
                nextIndex += 1
                label = "Speaker \(nextIndex)"
            }
            assignedNames[speakerID] = label
            usedNames.insert(label)
            nextIndex += 1
        }

        // 5. Align each remote transcript chunk to its dominant speaker turn.
        var chunkLabels: [Int64: String] = [:]
        for chunk in chunks {
            let nearby = index.candidates(from: chunk.startMS, through: chunk.endMS, before: 3000, after: 3000)
            if let speakerID = dominantSpeakerID(for: chunk, turns: nearby), let name = assignedNames[speakerID] {
                chunkLabels[chunk.id] = name
            }
        }
        var meetingCentroids: [String: [Float]] = [:]
        for (speakerID, label) in assignedNames {
            if let emb = centroids[speakerID], !emb.isEmpty {
                let unit = VoiceprintCodec.normalize(emb)
                if !unit.isEmpty { meetingCentroids[label] = unit }
            }
        }
        return AttributionPlan(
            chunkLabels: chunkLabels, voiceprintUpdates: updates, meetingCentroids: meetingCentroids)
    }

    /// Sorted starts and prefix-maximum ends bound a slice of the original array.
    /// Prefix maxima retain long overlapping turns. Never reorder simultaneous
    /// speakers or shuffled input, since containment and distance ties use first.
    private struct TurnIndex {
        let turns: [SpeakerTurn]
        let ends: [Int64]

        init(_ turns: [SpeakerTurn]) {
            self.turns = turns
            var ends = [Int64]()
            ends.reserveCapacity(turns.count)
            var previous = Int64.min
            var latest = Int64.min
            for turn in turns {
                guard turn.startMS >= previous && turn.endMS >= turn.startMS else {
                    self.ends = []
                    return
                }
                previous = turn.startMS
                latest = max(latest, turn.endMS)
                ends.append(latest)
            }
            self.ends = ends
        }

        func candidates(from: Int64, through: Int64, before: Int64, after: Int64) -> ArraySlice<SpeakerTurn> {
            guard !ends.isEmpty, from <= through else { return turns[...] }
            let lower = max(from, Int64.min + before) - before
            let upper = min(through, Int64.max - after) + after
            var low = 0
            var high = turns.count
            while low < high {
                let mid = low + (high - low) / 2
                if ends[mid] < lower { low = mid + 1 } else { high = mid }
            }
            var end = low
            while end < turns.count && turns[end].startMS <= upper { end += 1 }
            return turns[low..<end]
        }
    }

    private static func activeSpeakerID(at timeMS: Int64, turns: ArraySlice<SpeakerTurn>) -> Int? {
        // Prefer exact containment first, then within [-2500, +1500] ms to absorb AX polling latency.
        if let exact = turns.first(where: { $0.startMS <= timeMS && timeMS <= $0.endMS }) {
            return exact.speakerID
        }
        var bestID: Int?
        var bestGap: Int64 = Int64.max
        for turn in turns {
            let gap: Int64
            if timeMS < turn.startMS {
                gap = turn.startMS - timeMS
                if gap > 1500 { continue }
            } else {
                gap = timeMS - turn.endMS
                if gap > 2500 { continue }
            }
            if gap < bestGap {
                bestGap = gap
                bestID = turn.speakerID
            }
        }
        return bestID
    }

    private static func dominantSpeakerID(for chunk: TranscriptSpan, turns: ArraySlice<SpeakerTurn>) -> Int? {
        var overlapBySpeaker: [Int: Int64] = [:]
        for turn in turns {
            let start = max(chunk.startMS, turn.startMS)
            let end = min(chunk.endMS, turn.endMS)
            if end > start {
                overlapBySpeaker[turn.speakerID, default: 0] += (end - start)
            }
        }
        if let best = overlapBySpeaker.max(by: { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return lhs.key > rhs.key
        }) {
            return best.key
        }
        // Fallback to nearest turn within 3 seconds for short utterances.
        let mid = (chunk.startMS + chunk.endMS) / 2
        var nearestID: Int?
        var nearestGap: Int64 = 3001
        for turn in turns {
            let gap = mid < turn.startMS ? (turn.startMS - mid) : (mid > turn.endMS ? (mid - turn.endMS) : 0)
            if gap < nearestGap {
                nearestGap = gap
                nearestID = turn.speakerID
            }
        }
        return nearestID
    }

    private static func dominantZoomName(in range: ClosedRange<Int64>, hints: [SpeakerHint]) -> String? {
        var counts: [String: Int] = [:]
        for hint in hints where range.contains(hint.observedAtMS) {
            counts[hint.speakerName, default: 0] += 1
        }
        return counts.max(by: { $0.value < $1.value })?.key
    }
}
