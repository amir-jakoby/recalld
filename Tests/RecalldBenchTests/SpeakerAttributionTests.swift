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

// Frozen v7 resolver. Compare the entire plan, including voiceprint update order.
private enum LinearAttribution {
    static let defaultVoiceprintThreshold: Float = 0.38

    static func resolve(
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
        var votesBySpeaker: [Int: [String: Int]] = [:]
        for hint in zoomHints {
            if let speakerID = activeSpeakerID(at: hint.observedAtMS, turns: turns) {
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
            if let speakerID = dominantSpeakerID(for: chunk, turns: turns), let name = assignedNames[speakerID] {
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

    private static func activeSpeakerID(at timeMS: Int64, turns: [SpeakerTurn]) -> Int? {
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
