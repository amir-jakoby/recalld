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
        // Two consistent Zoom AX observations across TWO distinct chunks (early and 30 min later).
        let hints = [
            SpeakerHint(observedAtMS: 3_000, speakerName: "Daniel Cohen", source: "zoom_ax"),
            SpeakerHint(observedAtMS: 1_804_000, speakerName: "Daniel Cohen", source: "zoom_ax"),
        ]
        // Saved voiceprint recognizes Noa unambiguously even without any Zoom AX sample.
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

    @Test func rosterEvidenceNeverAutoRenamesOrLearnsVoiceprints() {
        // Calendar/roster-only evidence must leave transcripts untouched as numbered speakers and
        // never write persistent voiceprints until the user explicitly confirms in the HUD.
        let oneTurn = [SpeakerTurn(speakerID: 0, startMS: 0, endMS: 8_000)]
        let onePlan = SpeakerAttribution.resolve(
            turns: oneTurn, centroids: [0: [1, 0]],
            hints: [SpeakerHint(observedAtMS: 0, speakerName: "Maya", source: "calendar")],
            voiceprints: [], chunks: [TranscriptSpan(id: 1, startMS: 1_000, endMS: 6_000)])
        #expect(onePlan.chunkLabels == [1: "Speaker 1"])
        #expect(onePlan.voiceprintUpdates.isEmpty)
        #expect(onePlan.meetingCentroids["Speaker 1"] != nil)

        // Single stray Zoom AX poll hit (1 vote < minZoomAXVotes) also stays unnamed.
        let strayPlan = SpeakerAttribution.resolve(
            turns: oneTurn, centroids: [0: [1, 0]],
            hints: [SpeakerHint(observedAtMS: 2_000, speakerName: "Maya", source: "zoom_ax")],
            voiceprints: [], chunks: [TranscriptSpan(id: 1, startMS: 1_000, endMS: 6_000)])
        #expect(strayPlan.chunkLabels == [1: "Speaker 1"])
        #expect(strayPlan.voiceprintUpdates.isEmpty)

        // Multiple unnamed speakers get deterministic first-appearance numbers.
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

    @Test func ambiguousCloseVoiceprintsStayUnnamedAndManualHintsOverride() {
        let turns = [SpeakerTurn(speakerID: 0, startMS: 0, endMS: 10_000)]
        let centroid: [Float] = [1, 0, 0, 0]
        // Two saved voices within 0.03 cosine distance of each other -> below safety margin (0.06).
        let closeVoiceprints = [
            SavedVoiceprint(id: 1, displayName: "Alex Rivera", embedding: [0.90, 0.435, 0, 0], sampleCount: 3),
            SavedVoiceprint(id: 2, displayName: "Jordan Kim", embedding: [0.88, 0.475, 0, 0], sampleCount: 3),
        ]
        let ambiguousPlan = SpeakerAttribution.resolve(
            turns: turns, centroids: [0: centroid], hints: [], voiceprints: closeVoiceprints,
            chunks: [TranscriptSpan(id: 1, startMS: 1_000, endMS: 9_000)])
        #expect(ambiguousPlan.chunkLabels == [1: "Speaker 1"])
        #expect(ambiguousPlan.voiceprintUpdates.isEmpty)

        // Explicit manual rename hint survives re-attribution without mutating global voiceprints automatically.
        let manualPlan = SpeakerAttribution.resolve(
            turns: turns, centroids: [0: centroid],
            hints: [SpeakerHint(observedAtMS: 2_000, speakerName: "Dana Levi", source: "manual")],
            voiceprints: closeVoiceprints,
            chunks: [TranscriptSpan(id: 1, startMS: 1_000, endMS: 9_000)])
        #expect(manualPlan.chunkLabels == [1: "Dana Levi"])
        #expect(manualPlan.voiceprintUpdates.isEmpty)
        #expect(manualPlan.meetingCentroids["Dana Levi"] == nil)
    }

    @Test func oneObservationCannotVoteForTwoAdjacentChunksOrLearnFromSilence() {
        let chunks = [
            TranscriptSpan(id: 11, startMS: 0, endMS: 10_000),
            TranscriptSpan(id: 12, startMS: 10_000, endMS: 20_000),
        ]
        func observation(_ ms: Int64, name: String = "Dana Levi", source: String = "zoom_ax") -> SpeakerHint {
            SpeakerHint(observedAtMS: ms, speakerName: name, source: source)
        }
        func withoutTurns(_ hints: [SpeakerHint]) -> [Int64: String] {
            SpeakerAttribution.resolve(
                turns: [], centroids: [:], hints: hints, voiceprints: [], chunks: chunks
            ).chunkLabels
        }
        #expect(withoutTurns([observation(9_800)]).isEmpty)
        #expect(withoutTurns([observation(10_000, source: "manual")]) == [12: "Dana Levi"])
        #expect(withoutTurns([observation(2_000), observation(10_000)]) == [11: "Dana Levi", 12: "Dana Levi"])
        let handoff = SpeakerAttribution.resolve(
            turns: [
                SpeakerTurn(speakerID: 0, startMS: 0, endMS: 10_000),
                SpeakerTurn(speakerID: 1, startMS: 10_000, endMS: 20_000),
            ], centroids: [0: [1, 0], 1: [0, 1]], hints: [observation(2_000), observation(10_000)],
            voiceprints: [], chunks: chunks)
        #expect(handoff.voiceprintUpdates.isEmpty)
        #expect(handoff.chunkLabels == [11: "Speaker 1", 12: "Speaker 2"])
        #expect(
            withoutTurns([observation(2_000), observation(5_000, name: "Alex Rivera"), observation(15_000)]).isEmpty)
        let turns = [SpeakerTurn(speakerID: 0, startMS: 0, endMS: 50_000)]
        let unlinked = SpeakerAttribution.resolve(
            turns: turns, centroids: [0: [1, 0]], hints: [observation(2_000), observation(40_000)],
            voiceprints: [], chunks: chunks)
        #expect(unlinked.voiceprintUpdates.isEmpty)
        #expect(unlinked.chunkLabels == [11: "Speaker 1", 12: "Speaker 1"])
        let fragments = SpeakerAttribution.resolve(
            turns: turns, centroids: [0: [1, 0]], hints: [observation(2100), observation(4100)],
            voiceprints: [],
            chunks: [
                TranscriptSpan(id: 13, startMS: 2000, endMS: 2300),
                TranscriptSpan(id: 14, startMS: 4000, endMS: 4200),
            ])
        #expect(fragments.voiceprintUpdates.isEmpty)
        #expect(fragments.chunkLabels == [13: "Speaker 1", 14: "Speaker 1"])
    }

    @Test func sanitizerRejectsMixedCyrillicLatinBotRoomsOwnerAndPlaceholders() {
        // Mixed Cyrillic ('О' U+041E, 'е' U+0435) + Latin brand + English 'Notetaker'.
        let homoglyphBot = "\u{041E}tt\u{0435}r Notetaker"
        let homoglyphBrandOnly = "Fir\u{0435}fli\u{0435}s"
        #expect(SpeakerIdentitySanitizer.hasMixedConfusableScriptToken(homoglyphBot))
        #expect(SpeakerIdentitySanitizer.classify(homoglyphBot) == .bot)
        #expect(SpeakerIdentitySanitizer.classify(homoglyphBrandOnly) == .bot)
        #expect(SpeakerIdentitySanitizer.classify("Acme AI Notetaker") == .bot)
        #expect(SpeakerIdentitySanitizer.classify("Boardroom West") == .roomOrResource)
        #expect(
            SpeakerIdentitySanitizer.classify("Room 3B", email: "c_123@resource.calendar.google.com") == .roomOrResource
        )
        #expect(SpeakerIdentitySanitizer.classify("+1 (415) 555-0199") == .roomOrResource)
        #expect(SpeakerIdentitySanitizer.classify("Guest 2") == .placeholder)
        #expect(SpeakerIdentitySanitizer.classify("Alex's iPhone") == .placeholder)
        #expect(SpeakerIdentitySanitizer.classify("alex@example.com") == .emailOnly)
        #expect(SpeakerIdentitySanitizer.classify("Jordan Lee", ownerNames: ["Jordan Lee"]) == .owner)

        // Legitimate English, Hebrew, and pure Cyrillic human names pass cleanly.
        #expect(SpeakerIdentitySanitizer.classify("Alex Rivera") == .human)
        #expect(SpeakerIdentitySanitizer.classify("נועה לוי") == .human)
        #expect(SpeakerIdentitySanitizer.classify("Иван Петров") == .human)
    }

    @Test func rosterCanonicalizerResolvesUniqueAliasesWithoutMergingAmbiguousCollisions() {
        // Unique in_call short name + invited email local-part correlates cleanly while keeping human name.
        let (clean, filtered) = SpeakerIdentitySanitizer.canonicalizeRoster(
            [
                RosterParticipantInput(displayName: "Alex", email: nil, invited: false, inCall: true),
                RosterParticipantInput(
                    displayName: "alex@example.com", email: "alex@example.com", invited: true, inCall: false),
                RosterParticipantInput(
                    displayName: "dana@example.com", email: "dana@example.com", invited: true, inCall: false),
                RosterParticipantInput(
                    displayName: "\u{041E}tt\u{0435}r Notetaker", email: nil, invited: false, inCall: true),
                RosterParticipantInput(
                    displayName: "Jordan Lee", email: "jordan@example.com", invited: true, inCall: true),
            ],
            ownerNames: ["Jordan Lee"],
            ownerEmails: ["jordan@example.com"]
        )
        #expect(filtered == 1)
        #expect(clean.count == 2)
        #expect(clean[0].displayName == "Alex")
        #expect(clean[0].inCall && clean[0].invited && clean[0].email == "alex@example.com")
        #expect(clean[0].correlatedViaEmailLocalPart)
        #expect(clean[1].displayName == "dana@example.com" && clean[1].kind == .emailOnly && !clean[1].inCall)

        // Ambiguous collision: one in_call "Alex" with TWO invited "alex.*" emails must NOT merge!
        let (ambiguous, _) = SpeakerIdentitySanitizer.canonicalizeRoster([
            RosterParticipantInput(displayName: "Alex", email: nil, invited: false, inCall: true),
            RosterParticipantInput(
                displayName: "alex.kim@example.com", email: "alex.kim@example.com", invited: true, inCall: false),
            RosterParticipantInput(
                displayName: "alex.meyer@example.com", email: "alex.meyer@example.com", invited: true, inCall: false),
        ])
        #expect(ambiguous.count == 3)
        #expect(ambiguous.first(where: { $0.displayName == "Alex" })?.invited == false)
    }

    @Test func scenarioA_SoleVisiblePersonDominantSpeakerVsTinySecondaryCluster() {
        // Mirrors anonymized Scenario A: 4 invite rows (emails), 1 seen in-call human,
        // Speaker 1 x25 (~271.5s span), Speaker 2 x2 (~20s span), zero saved voices.
        var chunks: [SpeakerChunkInput] = []
        for i in 0..<25 {
            let start = Int64(i * 11_000)
            chunks.append(
                SpeakerChunkInput(
                    index: i, id: Int64(i + 1), startMS: start, endMS: start + 10_860,
                    channel: "system", speakerLabel: "Speaker 1",
                    text: "שלום אנחנו בודקים את התוכנית לשבוע הקרוב \(i)"))
        }
        for i in 0..<2 {
            let start = Int64(300_000 + i * 11_000)
            chunks.append(
                SpeakerChunkInput(
                    index: 25 + i, id: Int64(26 + i), startMS: start, endMS: start + 10_000,
                    channel: "system", speakerLabel: "Speaker 2",
                    text: "משפט קצר מהדובר השני \(i)"))
        }
        let participants = [
            RosterParticipantInput(displayName: "Dana", email: nil, invited: false, inCall: true),
            RosterParticipantInput(
                displayName: "dana@example.com", email: "dana@example.com", invited: true, inCall: false),
            RosterParticipantInput(
                displayName: "noa@example.com", email: "noa@example.com", invited: true, inCall: false),
            RosterParticipantInput(
                displayName: "ori@example.com", email: "ori@example.com", invited: true, inCall: false),
            RosterParticipantInput(
                displayName: "tal@example.com", email: "tal@example.com", invited: true, inCall: false),
        ]
        let centroids: [String: [Float]] = ["Speaker 1": [1, 0, 0, 0], "Speaker 2": [0, 1, 0, 0]]

        // Dominant cluster gets conservative click-to-confirm suggestion; Known voices stays empty!
        let sheet1 = SpeakerSuggestionEngine.build(
            selectedLabel: "Speaker 1", chunks: chunks, meetingCentroids: centroids,
            participants: participants, hints: [], savedVoiceprints: [])
        #expect(sheet1.suggested.count == 1)
        #expect(sheet1.suggested[0].name == "Dana")
        #expect(sheet1.suggested[0].source == .soleInCallDominant)
        #expect(sheet1.suggested[0].requiresConfirmation)
        #expect(sheet1.knownVoices.isEmpty)
        #expect(sheet1.invitedOnly.count == 3)
        #expect(sheet1.invitedOnly.allSatisfy { $0.isEmailOnly })
        #expect(sheet1.defaultLearnVoice)

        // Tiny secondary cluster MUST NOT receive the sole-in-call dominant suggestion.
        let sheet2 = SpeakerSuggestionEngine.build(
            selectedLabel: "Speaker 2", chunks: chunks, meetingCentroids: centroids,
            participants: participants, hints: [], savedVoiceprints: [])
        #expect(sheet2.suggested.isEmpty)
        #expect(sheet2.seenInCall.map(\.name) == ["Dana"])
        #expect(sheet2.metrics?.isTinyCluster == true)
        #expect(sheet2.guidanceNote != nil)
    }

    @Test func scenarioB_MoreLabelsThanNamedPeopleSuggestsSameMeetingSplitWithoutAutoMerging() {
        // Mirrors Scenario B: 2 visible in-call, 3 invited, 4 remote labels (x5, x18, x75, x2).
        // Once the main cluster is named "Alex Rivera", a tiny split cluster with a close centroid
        // gets a click-to-confirm merge suggestion instead of an auto-collapse.
        var chunks: [SpeakerChunkInput] = []
        var idx = 0
        func add(_ label: String, count: Int, durMS: Int64) {
            for i in 0..<count {
                let start = Int64(idx * 12_000)
                chunks.append(
                    SpeakerChunkInput(
                        index: idx, id: Int64(idx + 1), startMS: start, endMS: start + durMS,
                        channel: "system", speakerLabel: label, text: "דיון טכני על המוצר \(label) \(i)"))
                idx += 1
            }
        }
        add("Alex Rivera", count: 75, durMS: 11_386)
        add("Speaker 2", count: 18, durMS: 12_105)
        add("Speaker 3", count: 5, durMS: 10_460)
        add("Speaker 4", count: 2, durMS: 11_700)

        let participants = [
            RosterParticipantInput(displayName: "Alex Rivera", email: "alex@example.com", invited: true, inCall: true),
            RosterParticipantInput(displayName: "Sam Chen", email: "sam@example.com", invited: true, inCall: true),
            RosterParticipantInput(displayName: "Maya Levi", email: "maya@example.com", invited: true, inCall: false),
        ]
        // Speaker 4's centroid is close to Alex Rivera's centroid (likely a split), while Speaker 2 is distinct.
        let centroids: [String: [Float]] = [
            "Alex Rivera": [1, 0, 0, 0],
            "Speaker 2": [0, 1, 0, 0],
            "Speaker 3": [0, 0, 1, 0],
            "Speaker 4": [0.95, 0.31, 0, 0],
        ]

        let splitSheet = SpeakerSuggestionEngine.build(
            selectedLabel: "Speaker 4", chunks: chunks, meetingCentroids: centroids,
            participants: participants, hints: [], savedVoiceprints: [])
        #expect(splitSheet.suggested.first?.name == "Alex Rivera")
        #expect(splitSheet.suggested.first?.source == .sameMeetingSimilarVoice)
        #expect(splitSheet.seenInCall.first?.name == "Sam Chen")
        #expect(splitSheet.guidanceNote != nil)

        // For distinct Speaker 2, unassigned Sam Chen is sorted ahead of already-assigned Alex Rivera.
        let distinctSheet = SpeakerSuggestionEngine.build(
            selectedLabel: "Speaker 2", chunks: chunks, meetingCentroids: centroids,
            participants: participants, hints: [], savedVoiceprints: [])
        #expect(distinctSheet.seenInCall.map(\.name) == ["Sam Chen", "Alex Rivera"])
        #expect(distinctSheet.seenInCall[0].alreadyAssignedInMeeting == false)
        #expect(distinctSheet.seenInCall[1].alreadyAssignedInMeeting == true)
    }

    @Test func scenarioC_ShortFragmentBurstNotRankedDominantAndBotFilteredAndLongSamplePicked() {
        // Mirrors Scenario C: 90-row cluster where 85 rows are < 1.5s, 49 < 2 words, 21 exact repeats
        // (only ~13% of remote span), plus a mixed Cyrillic+Latin Notetaker bot in the roster.
        var chunks: [SpeakerChunkInput] = []
        var idx = 0
        // 85 short fragmented rows for Speaker 4 (first 21 exact repeats of a 1-word token).
        for i in 0..<85 {
            let start = Int64(idx * 2_000)
            let text = i < 21 ? "כן" : (i < 49 ? "אוקיי" : "כן נכון \(i)")
            chunks.append(
                SpeakerChunkInput(
                    index: idx, id: Int64(idx + 1), startMS: start, endMS: start + 900,
                    channel: "system", speakerLabel: "Speaker 4", text: text))
            idx += 1
        }
        // 5 longer real utterances for Speaker 4 (representative sample should pick one of these!).
        let longSampleIndex = idx + 2
        for i in 0..<5 {
            let start = Int64(idx * 10_000)
            let dur: Int64 = i == 2 ? 9_500 : 4_000
            let text =
                i == 2 ? "אנחנו צריכים לעדכן את כל הלקוחות לגבי השחרור החדש השבוע" : "נקודה נוספת לגבי הבדיקות \(i)"
            chunks.append(
                SpeakerChunkInput(
                    index: idx, id: Int64(idx + 1), startMS: start, endMS: start + dur,
                    channel: "system", speakerLabel: "Speaker 4", text: text))
            idx += 1
        }
        // Real substantial speakers carrying ~87% of total remote span.
        for label in ["Speaker 1", "Speaker 2", "Speaker 3"] {
            for i in 0..<18 {
                let start = Int64(idx * 15_000)
                chunks.append(
                    SpeakerChunkInput(
                        index: idx, id: Int64(idx + 1), startMS: start, endMS: start + 14_000,
                        channel: "system", speakerLabel: label, text: "הסבר מפורט של \(label) בחלק \(i)"))
                idx += 1
            }
        }
        let participants = [
            RosterParticipantInput(
                displayName: "\u{041E}tt\u{0435}r Notetaker", email: nil, invited: false, inCall: true),
            RosterParticipantInput(displayName: "Alex", email: nil, invited: false, inCall: true),
            RosterParticipantInput(displayName: "Dana", email: nil, invited: false, inCall: true),
            RosterParticipantInput(displayName: "Noa", email: nil, invited: false, inCall: true),
            RosterParticipantInput(displayName: "Ori", email: nil, invited: false, inCall: true),
            RosterParticipantInput(displayName: "Tal", email: nil, invited: false, inCall: true),
        ]

        let sheet = SpeakerSuggestionEngine.build(
            selectedLabel: "Speaker 4", chunks: chunks,
            meetingCentroids: ["Speaker 4": [1, 0, 0, 0]],
            participants: participants, hints: [], savedVoiceprints: [])

        #expect(sheet.filteredNonHumanCount == 1)
        #expect(!sheet.seenInCall.contains(where: { $0.name.contains("Notetaker") }))
        #expect(sheet.metrics?.isMostlyFragmentNoise == true)
        #expect(sheet.defaultLearnVoice == false)
        // Representative playback sample must land on the long clean utterance, NOT index 0 ("כן").
        #expect(sheet.metrics?.representativeChunkIndex == longSampleIndex)
        #expect(sheet.suggested.isEmpty)
        #expect(sheet.guidanceNote != nil)
    }

    @Test func priorMeetingCorroboratedCentroidSuggestsWithoutSavedVoiceprintAndVoiceprintWinsConflict() {
        let chunks = [
            SpeakerChunkInput(
                index: 0, id: 1, startMS: 0, endMS: 45_000, channel: "system", speakerLabel: "Speaker 1",
                text: "היי זה עדכון מלא על הארכיטקטורה החדשה")
        ]
        let participants = [
            RosterParticipantInput(displayName: "Alex Rivera", email: "alex@example.com", invited: true, inCall: true)
        ]
        let centroids: [String: [Float]] = ["Speaker 1": [1, 0, 0, 0]]
        let prior = [
            PriorMeetingSpeakerCentroid(
                meetingID: 99, speakerLabel: "Speaker 1", embedding: [0.99, 0.14, 0, 0],
                corroboratedName: "Alex Rivera", explicitlyNamedInPriorMeeting: false)
        ]

        // Prior-meeting centroid corroborated by roster surfaces .priorMeetingVoice even with empty `speakers`.
        let priorSheet = SpeakerSuggestionEngine.build(
            selectedLabel: "Speaker 1", chunks: chunks, meetingCentroids: centroids,
            participants: participants, hints: [], savedVoiceprints: [], priorMeetingCentroids: prior)
        #expect(priorSheet.suggested.first?.name == "Alex Rivera")
        #expect(priorSheet.suggested.first?.source == .priorMeetingVoice)

        // Strong saved voiceprint of a DIFFERENT person overrides the sole-in-call dominant fallback.
        let conflictingVP = [
            SavedVoiceprint(id: 5, displayName: "Jordan Kim", embedding: [0.995, 0.1, 0, 0], sampleCount: 4)
        ]
        let conflictSheet = SpeakerSuggestionEngine.build(
            selectedLabel: "Speaker 1", chunks: chunks, meetingCentroids: centroids,
            participants: participants, hints: [], savedVoiceprints: conflictingVP)
        #expect(conflictSheet.suggested.map(\.name) == ["Jordan Kim"])
        #expect(conflictSheet.suggested[0].source == .savedVoiceprint)
        #expect(conflictSheet.seenInCall.map(\.name) == ["Alex Rivera"])
    }

    @Test func mixedSpeakerChunkAndConflictedAXDisableAutoVoiceLearningAndDeduplicateByChunk() {
        // Mirrors visual-findings.md: repeated frames on a single 10-25s remote chunk where two
        // different speakers were highlighted mid-chunk -> must deduplicate by chunk, flag mixed
        // cluster guidance, disable default voice learning, and never train a conflicted voiceprint.
        let chunks = [
            SpeakerChunkInput(
                index: 0, id: 100, startMS: 0, endMS: 20_000, channel: "system", speakerLabel: "Speaker 2",
                text: "משפט ראשון שמכיל מעבר בין שני דוברים שונים באותו קטע"),
            SpeakerChunkInput(
                index: 1, id: 101, startMS: 25_000, endMS: 45_000, channel: "system", speakerLabel: "Speaker 2",
                text: "משפט שני של הדובר הראשון"),
        ]
        // 5 repeated frames for Alex + 1 frame for Dana inside chunk 100 alone.
        let hints = [
            SpeakerHint(observedAtMS: 2_000, speakerName: "Alex Rivera", source: "zoom_ax"),
            SpeakerHint(observedAtMS: 4_000, speakerName: "Alex Rivera", source: "zoom_ax"),
            SpeakerHint(observedAtMS: 6_000, speakerName: "Alex Rivera", source: "zoom_ax"),
            SpeakerHint(observedAtMS: 8_000, speakerName: "Alex Rivera", source: "zoom_ax"),
            SpeakerHint(observedAtMS: 10_000, speakerName: "Alex Rivera", source: "zoom_ax"),
            SpeakerHint(observedAtMS: 15_000, speakerName: "Dana Levi", source: "zoom_ax"),
            SpeakerHint(observedAtMS: 30_000, speakerName: "Alex Rivera", source: "zoom_ax"),
        ]
        let participants = [
            RosterParticipantInput(displayName: "Alex Rivera", email: nil, invited: true, inCall: true),
            RosterParticipantInput(displayName: "Dana Levi", email: nil, invited: true, inCall: true),
        ]
        let sheet = SpeakerSuggestionEngine.build(
            selectedLabel: "Speaker 2", chunks: chunks,
            meetingCentroids: ["Speaker 2": [1, 0, 0, 0]],
            participants: participants, hints: hints, savedVoiceprints: [])
        #expect(sheet.defaultLearnVoice == false)
        #expect(sheet.suggested.isEmpty)
        #expect(sheet.guidanceNote?.contains("Multiple speakers") == true)

        // SpeakerAttribution must also refuse to write a persistent voiceprint when AX hints conflict.
        let plan = SpeakerAttribution.resolve(
            turns: [SpeakerTurn(speakerID: 0, startMS: 0, endMS: 45_000)],
            centroids: [0: [1, 0, 0, 0]],
            hints: hints,
            voiceprints: [],
            chunks: [
                TranscriptSpan(id: 100, startMS: 0, endMS: 20_000),
                TranscriptSpan(id: 101, startMS: 25_000, endMS: 45_000),
            ])
        #expect(plan.chunkLabels == [100: "Speaker 1", 101: "Speaker 1"])
        #expect(plan.voiceprintUpdates.isEmpty)
    }

    @Test func duplicateAXPollsInOneChunkAndThreeToOneConflictsNeverAutoNameOrReinforceVoiceprints() {
        let turns = [
            SpeakerTurn(speakerID: 0, startMS: 0, endMS: 20_000),
            SpeakerTurn(speakerID: 0, startMS: 25_000, endMS: 45_000),
            SpeakerTurn(speakerID: 0, startMS: 50_000, endMS: 70_000),
            SpeakerTurn(speakerID: 0, startMS: 75_000, endMS: 95_000),
        ]
        let chunks = [
            TranscriptSpan(id: 1, startMS: 0, endMS: 20_000),
            TranscriptSpan(id: 2, startMS: 25_000, endMS: 45_000),
            TranscriptSpan(id: 3, startMS: 50_000, endMS: 70_000),
            TranscriptSpan(id: 4, startMS: 75_000, endMS: 95_000),
        ]
        let centroid: [Float] = [1, 0, 0, 0]

        // 1. Five repeated AX polls inside ONE single chunk count as 1 distinct chunk, NOT >= 2 votes.
        let duplicateChunkHints = (0..<5).map { i in
            SpeakerHint(observedAtMS: Int64(2_000 + i * 2_000), speakerName: "Alex Rivera", source: "zoom_ax")
        }
        let dupPlan = SpeakerAttribution.resolve(
            turns: turns, centroids: [0: centroid], hints: duplicateChunkHints, voiceprints: [], chunks: chunks)
        #expect(dupPlan.chunkLabels.values.allSatisfy { $0 == "Speaker 1" })
        #expect(dupPlan.voiceprintUpdates.isEmpty)

        // 2. 3:1 conflicting distinct-chunk AX votes must NOT rename a mixed cluster or write voiceprints,
        //    even when a strong saved voiceprint matches the majority speaker!
        let threeToOneHints = [
            SpeakerHint(observedAtMS: 5_000, speakerName: "Alex Rivera", source: "zoom_ax"),
            SpeakerHint(observedAtMS: 30_000, speakerName: "Alex Rivera", source: "zoom_ax"),
            SpeakerHint(observedAtMS: 55_000, speakerName: "Alex Rivera", source: "zoom_ax"),
            SpeakerHint(observedAtMS: 80_000, speakerName: "Dana Levi", source: "zoom_ax"),
        ]
        let strongAlexVP = [
            SavedVoiceprint(id: 1, displayName: "Alex Rivera", embedding: [0.995, 0.1, 0, 0], sampleCount: 5)
        ]
        let conflictPlan = SpeakerAttribution.resolve(
            turns: turns, centroids: [0: centroid], hints: threeToOneHints,
            voiceprints: strongAlexVP, chunks: chunks)
        #expect(conflictPlan.chunkLabels.values.allSatisfy { $0 == "Speaker 1" })
        #expect(conflictPlan.voiceprintUpdates.isEmpty)

        // 3. Single-chunk AX hint contradicting a saved voiceprint also blocks auto-rename & reinforcement.
        let contradictingAX = [SpeakerHint(observedAtMS: 5_000, speakerName: "Dana Levi", source: "zoom_ax")]
        let contradictedVPPlan = SpeakerAttribution.resolve(
            turns: turns, centroids: [0: centroid], hints: contradictingAX,
            voiceprints: strongAlexVP, chunks: chunks)
        #expect(contradictedVPPlan.chunkLabels.values.allSatisfy { $0 == "Speaker 1" })
        #expect(contradictedVPPlan.voiceprintUpdates.isEmpty)

        // 4. Non-conflicting strong saved voiceprint still matches & reinforces cleanly.
        let cleanVPPlan = SpeakerAttribution.resolve(
            turns: turns, centroids: [0: centroid], hints: [], voiceprints: strongAlexVP, chunks: chunks)
        #expect(cleanVPPlan.chunkLabels.values.allSatisfy { $0 == "Alex Rivera" })
        #expect(cleanVPPlan.voiceprintUpdates.map(\.name) == ["Alex Rivera"])

        // 5. Later manual correction wins over stale earlier manual hint at the same timestamp.
        let updatedManualPlan = SpeakerAttribution.resolve(
            turns: turns, centroids: [0: centroid],
            hints: [
                SpeakerHint(observedAtMS: 5_000, speakerName: "Alex Rivera", source: "manual"),
                SpeakerHint(observedAtMS: 5_000, speakerName: "Dana Levi", source: "manual"),
            ],
            voiceprints: strongAlexVP, chunks: chunks)
        #expect(updatedManualPlan.chunkLabels.values.allSatisfy { $0 == "Dana Levi" })
        #expect(updatedManualPlan.voiceprintUpdates.isEmpty)
    }
}
