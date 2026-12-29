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
/// and saved local voiceprints into clean speaker names per utterance.
/// Roster-only metadata (`calendar` / `meeting_participants`) is intentionally NEVER used to
/// auto-rename transcripts or write persistent voiceprints; ambiguous or roster-only candidates
/// surface as click-to-confirm suggestions in the HUD via `SpeakerSuggestionEngine`.
public enum SpeakerAttribution {
    public static let defaultVoiceprintThreshold: Float = 0.32
    public static let defaultVoiceprintMargin: Float = 0.06
    public static let voiceprintAutoLearnThreshold: Float = 0.28
    public static let voiceprintAutoLearnMargin: Float = 0.08
    public static let minZoomAXVotes: Int = 2
    public static let minZoomAXShare: Double = 0.75

    public static func resolve(
        turns: [SpeakerTurn], centroids: [Int: [Float]], hints: [SpeakerHint],
        voiceprints: [SavedVoiceprint], chunks: [TranscriptSpan],
        voiceprintThreshold: Float = defaultVoiceprintThreshold,
        ownerNames: [String] = []
    ) -> AttributionPlan {
        let zoomHints = hints.filter {
            $0.source == "zoom_ax"
                && SpeakerIdentitySanitizer.classify($0.speakerName, ownerNames: ownerNames) == .human
        }
        let manualHints = hints.filter {
            $0.source == "manual"
                && SpeakerIdentitySanitizer.classify($0.speakerName, ownerNames: ownerNames) == .human
        }

        // Graceful path when diarization turns are unavailable: attribute ONLY from grounded manual
        // hints or non-conflicting multi-chunk Zoom AX hints — never from unverified roster guesses.
        let chunkIndex = ChunkIndex(chunks)
        let substantial = Set(chunks.lazy.filter { $0.endMS - $0.startMS >= 1500 }.map(\.id))
        guard !turns.isEmpty else {
            var labels: [Int64: String] = [:]
            // An observation belongs to one interval. A shared boundary or two short
            // adjacent utterances must not turn one poll into independent votes.
            for hint in manualHints {
                if let id = chunkIndex.nearestChunkID(at: hint.observedAtMS) { labels[id] = hint.speakerName }
            }
            var namesByChunk = [Int64: Set<String>]()
            var display = [String: String]()
            for hint in zoomHints {
                guard let id = chunkIndex.nearestChunkID(at: hint.observedAtMS), labels[id] == nil,
                    substantial.contains(id)
                else { continue }
                let key = hint.speakerName.lowercased()
                namesByChunk[id, default: []].insert(key)
                display[key] = hint.speakerName
            }
            var votes = [String: [Int64]]()
            for (id, names) in namesByChunk where names.count == 1 {
                if let name = names.first { votes[name, default: []].append(id) }
            }
            for (name, ids) in votes where ids.count >= minZoomAXVotes {
                for id in ids { labels[id] = display[name] }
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

        let index = TurnIndex(turns)

        // 0. Explicit manual overrides (preserved across EN/HE repair re-runs).
        //    Hints arrive in ascending (observed_at_ms, id) order; the latest correction wins so
        //    changing a manual rename never ties with or reverts to a stale earlier name.
        if !manualHints.isEmpty {
            var latestManualBySpeaker: [Int: String] = [:]
            for hint in manualHints {
                let nearby = index.candidates(
                    from: hint.observedAtMS, through: hint.observedAtMS, before: 2500, after: 1500)
                if let speakerID = activeSpeakerID(at: hint.observedAtMS, turns: nearby) {
                    latestManualBySpeaker[speakerID] = hint.speakerName
                }
            }
            for speakerID in orderedSpeakers {
                guard let name = latestManualBySpeaker[speakerID] else { continue }
                assignedNames[speakerID] = name
                usedNames.insert(name.lowercased())
            }
        }

        // 1. Zoom AX temporal overlap deduplicated by distinct remote chunk.
        //    Multiple polls inside a single chunk count as 1 unit, never >= 2
        //    independent votes. Any conflicting AX speaker within a chunk or across a cluster marks
        //    the cluster as conflicted so it is never auto-renamed or enrolled into `speakers`.
        let manuallyAssigned = Set(assignedNames.keys)
        var axNamesByChunk: [Int64: Set<String>] = [:]
        var axEntries: [(speakerID: Int, name: String, chunkID: Int64?)] = []
        axEntries.reserveCapacity(zoomHints.count)
        for hint in zoomHints {
            let nearby = index.candidates(
                from: hint.observedAtMS, through: hint.observedAtMS, before: 2500, after: 1500)
            guard let turn = activeTurn(at: hint.observedAtMS, turns: nearby) else { continue }
            if let cid = chunkIndex.nearestChunkID(at: hint.observedAtMS) {
                axNamesByChunk[cid, default: []].insert(hint.speakerName.lowercased())
                axEntries.append((turn.speakerID, hint.speakerName, cid))
            } else {
                axEntries.append((turn.speakerID, hint.speakerName, nil))
            }
        }

        var unitsBySpeakerAndKey: [Int: [String: Set<Int64>]] = [:]
        var displayBySpeakerAndKey: [Int: [String: String]] = [:]
        var allAXKeysBySpeaker: [Int: Set<String>] = [:]
        var conflictedAXSpeakers: Set<Int> = []
        for entry in axEntries {
            let key = entry.name.lowercased()
            allAXKeysBySpeaker[entry.speakerID, default: []].insert(key)
            // A conflicting name still vetoes learning. A poll over silence or a tiny
            // fragment cannot itself supply positive evidence for a speaker.
            if let id = entry.chunkID, substantial.contains(id) {
                unitsBySpeakerAndKey[entry.speakerID, default: [:]][key, default: []].insert(id)
            }
            displayBySpeakerAndKey[entry.speakerID, default: [:]][key] = entry.name
            if let cid = entry.chunkID, (axNamesByChunk[cid]?.count ?? 0) > 1 {
                conflictedAXSpeakers.insert(entry.speakerID)
            }
        }
        for (speakerID, keys) in allAXKeysBySpeaker where keys.count > 1 {
            conflictedAXSpeakers.insert(speakerID)
        }

        var axCandidates: [(speakerID: Int, name: String, votes: Int)] = []
        for (speakerID, unitMap) in unitsBySpeakerAndKey
        where assignedNames[speakerID] == nil && !conflictedAXSpeakers.contains(speakerID) {
            guard unitMap.count == 1, let (key, units) = unitMap.first, units.count >= minZoomAXVotes,
                let name = displayBySpeakerAndKey[speakerID]?[key]
            else { continue }
            axCandidates.append((speakerID, name, units.count))
        }
        axCandidates.sort {
            if $0.votes != $1.votes { return $0.votes > $1.votes }
            return $0.speakerID < $1.speakerID
        }
        for candidate in axCandidates {
            guard assignedNames[candidate.speakerID] == nil, !usedNames.contains(candidate.name.lowercased()) else {
                continue
            }
            assignedNames[candidate.speakerID] = candidate.name
            usedNames.insert(candidate.name.lowercased())
            if let emb = centroids[candidate.speakerID], !emb.isEmpty {
                updates.append(VoiceprintUpdate(name: candidate.name, embedding: VoiceprintCodec.normalize(emb)))
            }
        }

        // 2. Saved local voiceprints: require BOTH a strict distance threshold AND a clear margin
        //    over the second-closest saved speaker, AND zero conflicting AX hints on this cluster.
        let cleanVoiceprints = voiceprints.filter {
            SpeakerIdentitySanitizer.classify($0.displayName, ownerNames: ownerNames) == .human
        }
        var vpCandidates: [(speakerID: Int, name: String, distance: Float, margin: Float)] = []
        for speakerID in orderedSpeakers
        where assignedNames[speakerID] == nil && !conflictedAXSpeakers.contains(speakerID) {
            guard let centroid = centroids[speakerID], !centroid.isEmpty else { continue }
            let scored =
                cleanVoiceprints
                .map { (name: $0.displayName, distance: VoiceprintCodec.cosineDistance(centroid, $0.embedding)) }
                .sorted { $0.distance < $1.distance }
            guard let best = scored.first, best.distance < voiceprintThreshold,
                !usedNames.contains(best.name.lowercased())
            else {
                continue
            }
            // If AX observed a different human name on this cluster, treat as conflict: do not
            // auto-rename or reinforce the saved voiceprint.
            if let axKeys = allAXKeysBySpeaker[speakerID], !axKeys.isEmpty,
                !axKeys.contains(best.name.lowercased())
            {
                continue
            }
            let secondDist: Float = scored.dropFirst().first?.distance ?? 2.0
            let margin = secondDist - best.distance
            if margin >= defaultVoiceprintMargin {
                vpCandidates.append((speakerID, best.name, best.distance, margin))
            }
        }
        vpCandidates.sort { $0.distance < $1.distance }
        for candidate in vpCandidates {
            guard assignedNames[candidate.speakerID] == nil, !usedNames.contains(candidate.name.lowercased()) else {
                continue
            }
            assignedNames[candidate.speakerID] = candidate.name
            usedNames.insert(candidate.name.lowercased())
            // Only reinforce an existing voiceprint when the match is very strong and unambiguous,
            // preventing gradual unsupervised centroid drift.
            if candidate.distance < voiceprintAutoLearnThreshold && candidate.margin >= voiceprintAutoLearnMargin,
                let emb = centroids[candidate.speakerID], !emb.isEmpty
            {
                updates.append(VoiceprintUpdate(name: candidate.name, embedding: VoiceprintCodec.normalize(emb)))
            }
        }

        // 3. Clean numbered labels for remaining unnamed clusters.
        //    Roster-only evidence (`calendar` / `in_call`) never auto-renames transcripts or learns
        //    voiceprints here; it surfaces cleanly in the HUD for explicit user confirmation.
        var nextIndex = 1
        for speakerID in orderedSpeakers where assignedNames[speakerID] == nil {
            var label = "Speaker \(nextIndex)"
            while usedNames.contains(label.lowercased()) {
                nextIndex += 1
                label = "Speaker \(nextIndex)"
            }
            assignedNames[speakerID] = label
            usedNames.insert(label.lowercased())
            nextIndex += 1
        }

        // 4. Align each remote transcript chunk to its dominant speaker turn.
        var chunkLabels: [Int64: String] = [:]
        for chunk in chunks {
            let nearby = index.candidates(from: chunk.startMS, through: chunk.endMS, before: 3000, after: 3000)
            if let speakerID = dominantSpeakerID(for: chunk, turns: nearby), let name = assignedNames[speakerID] {
                chunkLabels[chunk.id] = name
            }
        }
        var meetingCentroids: [String: [Float]] = [:]
        // Repair may restore a manual name. It cannot infer consent to rebuild a
        // cross-meeting identity from that name after the user disabled learning.
        for (speakerID, label) in assignedNames where !manuallyAssigned.contains(speakerID) {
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

    /// Prefix-maximum index over remote chunks so AX observations deduplicate by distinct chunk in O(log N).
    struct ChunkIndex {
        let chunks: [TranscriptSpan]
        let ends: [Int64]

        init(_ raw: [TranscriptSpan]) {
            let sorted = raw.sorted { $0.startMS != $1.startMS ? $0.startMS < $1.startMS : $0.id < $1.id }
            self.chunks = sorted
            var ends = [Int64]()
            ends.reserveCapacity(sorted.count)
            var latest = Int64.min
            for chunk in sorted {
                latest = max(latest, chunk.endMS)
                ends.append(latest)
            }
            self.ends = ends
        }

        func nearestChunkID(at timeMS: Int64) -> Int64? {
            guard !chunks.isEmpty else { return nil }
            let lower = max(timeMS, Int64.min + 750) - 750
            let upper = min(timeMS, Int64.max - 750) + 750
            var low = 0
            var high = chunks.count
            while low < high {
                let mid = low + (high - low) / 2
                if ends[mid] < lower { low = mid + 1 } else { high = mid }
            }
            var bestID: Int64?
            var bestGap: Int64 = Int64.max
            var i = low
            while i < chunks.count && chunks[i].startMS <= upper {
                let c = chunks[i]
                if c.startMS <= timeMS && timeMS < c.endMS {
                    return c.id
                }
                let gap: Int64
                if timeMS < c.startMS {
                    gap = c.startMS - timeMS
                    if gap > 750 {
                        i += 1
                        continue
                    }
                } else {
                    gap = timeMS - c.endMS
                    if gap > 750 {
                        i += 1
                        continue
                    }
                }
                if gap < bestGap {
                    bestGap = gap
                    bestID = c.id
                }
                i += 1
            }
            return bestID
        }
    }

    private static func activeTurn(at timeMS: Int64, turns: ArraySlice<SpeakerTurn>) -> SpeakerTurn? {
        // Use the same half-open intervals as ChunkIndex. A handoff belongs to the
        // next turn. Allow [-2500, +1500] ms for AX polling latency in gaps.
        if let exact = turns.first(where: { $0.startMS <= timeMS && timeMS < $0.endMS }) {
            return exact
        }
        var bestTurn: SpeakerTurn?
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
                bestTurn = turn
            }
        }
        return bestTurn
    }

    private static func activeSpeakerID(at timeMS: Int64, turns: ArraySlice<SpeakerTurn>) -> Int? {
        activeTurn(at: timeMS, turns: turns)?.speakerID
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

}
