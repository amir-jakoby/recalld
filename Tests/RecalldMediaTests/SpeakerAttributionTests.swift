import Foundation
import Testing

@testable import RecalldMedia

struct SpeakerAttributionTests {
    @Test func voiceprintCodecRoundTripsAndBlends() {
        let a: [Float] = [3, 4, 0, 0]
        let packed = VoiceprintCodec.pack(a)
        let unpacked = VoiceprintCodec.unpack(packed)
        #expect(unpacked.count == 4)
        #expect(abs(unpacked[0] - 0.6) < 1e-4 && abs(unpacked[1] - 0.8) < 1e-4)
        #expect(VoiceprintCodec.cosineDistance(unpacked, [0.6, 0.8, 0, 0]) < 1e-5)
        #expect(abs(VoiceprintCodec.cosineDistance([1, 0], [0, 1]) - 1.0) < 1e-5)

        let merged = VoiceprintCodec.merge(existing: [1, 0], count: 1, incoming: [0, 1])
        #expect(abs(merged[0] - merged[1]) < 1e-4)
    }

    @Test func zoomAXOverlapNamesWholeClusterAndTeachesVoiceprint() {
        // Speaker 0 speaks early (when Zoom was readable via AX) AND 30 minutes later (when user switched screens).
        let turns = [
            SpeakerTurn(speakerID: 0, startMS: 1_000, endMS: 10_000),
            SpeakerTurn(speakerID: 1, startMS: 11_000, endMS: 20_000),
            SpeakerTurn(speakerID: 0, startMS: 1_800_000, endMS: 1_815_000),
        ]
        let centroids: [Int: [Float]] = [
            0: [1, 0, 0, 0],
            1: [0, 1, 0, 0],
        ]
        // Only two Zoom AX samples near the start of the call; zero samples 30 min later on Screen 2.
        let hints = [
            SpeakerHint(observedAtMS: 3_000, speakerName: "Daniel Cohen", source: "zoom_ax"),
            SpeakerHint(observedAtMS: 6_000, speakerName: "Daniel Cohen", source: "zoom_ax"),
        ]
        // Saved voiceprint recognizes Noa even without any Zoom AX sample.
        let voiceprints = [
            SavedVoiceprint(id: 1, displayName: "Noa Levi", embedding: [0, 0.99, 0.14, 0], sampleCount: 3)
        ]
        let chunks = [
            TranscriptSpan(id: 10, startMS: 2_000, endMS: 9_000),
            TranscriptSpan(id: 11, startMS: 12_000, endMS: 19_000),
            TranscriptSpan(id: 12, startMS: 1_802_000, endMS: 1_812_000),
        ]
        let plan = SpeakerAttribution.resolve(
            turns: turns, centroids: centroids, hints: hints, voiceprints: voiceprints, chunks: chunks)
        #expect(plan.chunkLabels == [10: "Daniel Cohen", 11: "Noa Levi", 12: "Daniel Cohen"])
        #expect(Set(plan.voiceprintUpdates.map(\.name)) == ["Daniel Cohen", "Noa Levi"])
    }

    @Test func singleRemoteSpeakerUsesCalendarAttendeeAndMultipleUnnamedGetCleanNumbers() {
        let oneTurn = [SpeakerTurn(speakerID: 0, startMS: 0, endMS: 8_000)]
        let onePlan = SpeakerAttribution.resolve(
            turns: oneTurn, centroids: [0: [1, 0]],
            hints: [SpeakerHint(observedAtMS: 0, speakerName: "Maya", source: "calendar")],
            voiceprints: [], chunks: [TranscriptSpan(id: 1, startMS: 1_000, endMS: 6_000)])
        #expect(onePlan.chunkLabels == [1: "Maya"])
        #expect(onePlan.voiceprintUpdates.map(\.name) == ["Maya"])

        let twoTurns = [
            SpeakerTurn(speakerID: 7, startMS: 0, endMS: 5_000),
            SpeakerTurn(speakerID: 3, startMS: 6_000, endMS: 12_000),
        ]
        let twoPlan = SpeakerAttribution.resolve(
            turns: twoTurns, centroids: [:], hints: [], voiceprints: [],
            chunks: [
                TranscriptSpan(id: 1, startMS: 1_000, endMS: 4_000),
                TranscriptSpan(id: 2, startMS: 7_000, endMS: 11_000),
            ])
        #expect(twoPlan.chunkLabels == [1: "Speaker 1", 2: "Speaker 2"])
    }
}
