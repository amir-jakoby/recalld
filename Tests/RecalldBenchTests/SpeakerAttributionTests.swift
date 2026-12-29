import RecalldMedia
import Testing

private struct Meeting {
    var turns: [SpeakerTurn] = []
    var hints: [SpeakerHint] = []
    var chunks: [TranscriptSpan] = []
    let centroids: [Int: [Float]]
    let voiceprints: [SavedVoiceprint]

    init(count: Int) {
        let order = [0, 1, 2, 3, 4, 0, 1, 2, 3, 0, 1, 2, 0, 1, 0]
        let speakers = (0..<5).map { "Name \($0)" }
        centroids = Dictionary(uniqueKeysWithValues: (0..<5).map { i in (i, (0..<5).map { $0 == i ? Float(1) : 0 }) })
        voiceprints = [SavedVoiceprint(id: 1, displayName: "Saved", embedding: [0, 0, 1, 0, 0], sampleCount: 3)]
        for i in 0..<count {
            let start = Int64(i * 5000)
            turns.append(SpeakerTurn(speakerID: order[i % order.count], startMS: start, endMS: start + 4_900))
        }
        for i in 0..<(count * 10 / 3) {
            let time = i * 1_500
            let name = speakers[turns[time / 5000].speakerID]
            hints.append(SpeakerHint(observedAtMS: Int64(time), speakerName: name, source: "zoom_ax"))
        }
        for i in 0..<(count / 2) {
            let start = Int64(i * 10_000)
            chunks.append(TranscriptSpan(id: Int64(i), startMS: start, endMS: start + 10_000))
        }
    }

    func plan(baseline: Bool) -> AttributionPlan {
        if baseline {
            return LinearAttribution.resolve(
                turns: turns, centroids: centroids, hints: hints, voiceprints: voiceprints, chunks: chunks)
        }
        return SpeakerAttribution.resolve(
            turns: turns, centroids: centroids, hints: hints, voiceprints: voiceprints, chunks: chunks)
    }
}

extension PerformanceTests {
    @Test func speakerAttribution() throws {
        let meeting = Meeting(count: 1_440)
        try #require(meeting.hints.count == 4_800 && meeting.chunks.count == 720)
        try Bench.compare(
            "attribution-120min", before: { meeting.plan(baseline: true) }, after: { meeting.plan(baseline: false) })
    }
}

struct AttributionParityTests {
    @Test func inclusivityOverlapAndShuffledSpeakerTurns() {
        var meeting = Meeting(count: 90)
        #expect(meeting.plan(baseline: true) == meeting.plan(baseline: false))
        meeting.hints.reverse()
        meeting.chunks.reverse()
        meeting.turns.reverse()
        #expect(meeting.plan(baseline: true) == meeting.plan(baseline: false))
        meeting.turns.reverse()
        meeting.hints = []
        #expect(meeting.plan(baseline: true) == meeting.plan(baseline: false))
        meeting.turns = [
            SpeakerTurn(speakerID: 4, startMS: 0, endMS: 1_000),
            SpeakerTurn(speakerID: 3, startMS: 0, endMS: 24_000),
            SpeakerTurn(speakerID: 2, startMS: 4_000, endMS: 5_000),
            SpeakerTurn(speakerID: 1, startMS: 5_000, endMS: 19_000),
            SpeakerTurn(speakerID: 0, startMS: 29_000, endMS: 35_000),
        ]
        meeting.chunks = stride(from: -5_000, to: 40_000, by: 125).map {
            TranscriptSpan(id: Int64($0), startMS: Int64($0), endMS: Int64($0 + 500))
        }
        for time: Int64 in [-1501, -1500, 0, 1000, 1001, 5000, 24000, 26500, 26501, 27499, 27500, 37500, 37501] {
            meeting.hints = [SpeakerHint(observedAtMS: time, speakerName: "נעמה", source: "zoom_ax")]
            #expect(meeting.plan(baseline: true) == meeting.plan(baseline: false))
        }
        meeting.turns = []
        #expect(meeting.plan(baseline: true) == meeting.plan(baseline: false))
    }
}

// Frozen linear-scan reference matching current high-precision SpeakerAttribution rules
// so AttributionParityTests strictly verifies TurnIndex equivalence.
private enum LinearAttribution {
    static let defaultVoiceprintThreshold: Float = SpeakerAttribution.defaultVoiceprintThreshold
    static let defaultVoiceprintMargin: Float = SpeakerAttribution.defaultVoiceprintMargin

    static func resolve(
        turns: [SpeakerTurn], centroids: [Int: [Float]], hints: [SpeakerHint],
        voiceprints: [SavedVoiceprint], chunks: [TranscriptSpan],
        voiceprintThreshold: Float = defaultVoiceprintThreshold
    ) -> AttributionPlan {
        let zoomHints = hints.filter {
            $0.source == "zoom_ax" && SpeakerIdentitySanitizer.classify($0.speakerName) == .human
        }
        let manualHints = hints.filter {
            $0.source == "manual" && SpeakerIdentitySanitizer.classify($0.speakerName) == .human
        }

        let sortedChunks = chunks.sorted { $0.startMS != $1.startMS ? $0.startMS < $1.startMS : $0.id < $1.id }
        let substantial = Set(chunks.lazy.filter { $0.endMS - $0.startMS >= 1500 }.map(\.id))
        guard !turns.isEmpty else {
            var labels: [Int64: String] = [:]
            // An observation belongs to one interval. A shared boundary or two short
            // adjacent utterances must not turn one poll into independent votes.
            for hint in manualHints {
                if let id = nearestChunkID(at: hint.observedAtMS, in: sortedChunks) { labels[id] = hint.speakerName }
            }
            var namesByChunk = [Int64: Set<String>]()
            var display = [String: String]()
            for hint in zoomHints {
                guard let id = nearestChunkID(at: hint.observedAtMS, in: sortedChunks), labels[id] == nil,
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
            for (name, ids) in votes where ids.count >= SpeakerAttribution.minZoomAXVotes {
                for id in ids { labels[id] = display[name] }
            }
            return AttributionPlan(chunkLabels: labels, voiceprintUpdates: [])
        }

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

        if !manualHints.isEmpty {
            var latestManualBySpeaker: [Int: String] = [:]
            for hint in manualHints {
                if let speakerID = activeSpeakerID(at: hint.observedAtMS, turns: turns) {
                    latestManualBySpeaker[speakerID] = hint.speakerName
                }
            }
            for speakerID in orderedSpeakers {
                guard let name = latestManualBySpeaker[speakerID] else { continue }
                assignedNames[speakerID] = name
                usedNames.insert(name.lowercased())
            }
        }

        let manuallyAssigned = Set(assignedNames.keys)
        var axNamesByChunk: [Int64: Set<String>] = [:]
        var axEntries: [(speakerID: Int, name: String, chunkID: Int64?)] = []
        for hint in zoomHints {
            guard let turn = activeTurn(at: hint.observedAtMS, turns: turns) else { continue }
            if let cid = nearestChunkID(at: hint.observedAtMS, in: sortedChunks) {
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
            guard unitMap.count == 1, let (key, units) = unitMap.first,
                units.count >= SpeakerAttribution.minZoomAXVotes,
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

        let cleanVoiceprints = voiceprints.filter { SpeakerIdentitySanitizer.classify($0.displayName) == .human }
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
            if candidate.distance < SpeakerAttribution.voiceprintAutoLearnThreshold
                && candidate.margin >= SpeakerAttribution.voiceprintAutoLearnMargin,
                let emb = centroids[candidate.speakerID], !emb.isEmpty
            {
                updates.append(VoiceprintUpdate(name: candidate.name, embedding: VoiceprintCodec.normalize(emb)))
            }
        }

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

        var chunkLabels: [Int64: String] = [:]
        for chunk in chunks {
            if let speakerID = dominantSpeakerID(for: chunk, turns: turns), let name = assignedNames[speakerID] {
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

    private static func nearestChunkID(at timeMS: Int64, in chunks: [TranscriptSpan]) -> Int64? {
        var bestID: Int64?
        var bestGap: Int64 = Int64.max
        for c in chunks {
            if c.startMS <= timeMS && timeMS < c.endMS { return c.id }
            let gap: Int64
            if timeMS < c.startMS {
                gap = c.startMS - timeMS
                if gap > 750 { continue }
            } else {
                gap = timeMS - c.endMS
                if gap > 750 { continue }
            }
            if gap < bestGap {
                bestGap = gap
                bestID = c.id
            }
        }
        return bestID
    }

    private static func activeTurn(at timeMS: Int64, turns: [SpeakerTurn]) -> SpeakerTurn? {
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

    private static func activeSpeakerID(at timeMS: Int64, turns: [SpeakerTurn]) -> Int? {
        activeTurn(at: timeMS, turns: turns)?.speakerID
    }

    private static func dominantSpeakerID(for chunk: TranscriptSpan, turns: [SpeakerTurn]) -> Int? {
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
