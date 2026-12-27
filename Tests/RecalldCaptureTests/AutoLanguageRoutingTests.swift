import Foundation
import GRDB
import RecalldCore
import RecalldMedia
import Synchronization
import Testing

@testable import RecalldCapture

private actor ScriptedTranscriber: MeetingTranscribing {
    struct Call: Sendable, Equatable {
        let path: String
        let channel: String
        let mode: MeetingLanguageMode
    }

    private let handler: @Sendable (AudioChunk, MeetingLanguageMode) async throws -> [TranscribedUtterance]
    private(set) var calls: [Call] = []

    init(handler: @escaping @Sendable (AudioChunk, MeetingLanguageMode) async throws -> [TranscribedUtterance]) {
        self.handler = handler
    }

    func utterances(_ chunk: AudioChunk, mode: MeetingLanguageMode) async throws -> [TranscribedUtterance] {
        calls.append(Call(path: chunk.path, channel: chunk.channel, mode: mode))
        return try await handler(chunk, mode)
    }

    func recordedCalls() -> [Call] { calls }
}

struct AutoLanguageRoutingTests {
    private func seedMeeting(in store: DatabaseStore, mode: String = "auto", nowMS: Int64 = 1_774_700_000_000) throws
        -> Int64
    {
        try store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(started_at_ms, ended_at_ms, title, source_bundle_id, language_mode,
                        diarization_status, brief_status)
                    VALUES(?, ?, 'Synthetic Fixture Meeting', 'us.zoom.xos', ?, 'done', 'done')
                    """, arguments: [nowMS, nowMS + 600_000, mode])
            let mid = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO meeting_briefs(meeting_id, summary, decisions_json, action_items_json,
                        open_questions_json, links_and_refs_json, engine, generated_at_ms, source_chunk_count)
                    VALUES(?, 'Stale synthetic fixture summary', '[]', '[]', '[]', '[]', 'extractive_bilingual', ?, 1)
                    """, arguments: [mid, nowMS + 605_000])
            return mid
        }
    }

    private func seedAudioSegment(
        in store: DatabaseStore, meetingID: Int64, channel: String, name: String,
        startMS: Int64, endMS: Int64, createFile: Bool = true
    ) throws -> Int64 {
        if createFile {
            let url = try store.paths.mediaFile(name, audio: true)
            try Data("RIFF0000".utf8).write(to: url)
        }
        return try store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO audio_segments(meeting_id, channel, file_rel_path, status, codec,
                        sample_rate_hz, started_at_ms, ended_at_ms, monotonic_start_ns, byte_size, asr_status)
                    VALUES(?, ?, ?, 'finalized', 'pcm', 16000, ?, ?, 1000, 8, 'pending')
                    """, arguments: [meetingID, channel, name, startMS, endMS])
            return db.lastInsertedRowID
        }
    }

    @Test func splitSingleSegmentDoesNotPromoteWhileTwoDistinctSegmentsPromoteEquivalentlyAcrossRestart() async throws {
        let store = try captureStore()
        let base: Int64 = 1_774_700_000_000
        let mid = try seedMeeting(in: store, mode: "auto", nowMS: base)

        _ = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "seg1.wav", startMS: base, endMS: base + 60_000)

        let speech = ScriptedTranscriber { chunk, mode in
            if chunk.path == "seg1.wav" {
                return [
                    TranscribedUtterance(
                        offsetMS: 100, durationMS: 5_000,
                        transcript: Transcript("דוגמה סינתטית ראשונה א", language: "he", speaker: "me"),
                        confidence: 0.90),
                    TranscribedUtterance(
                        offsetMS: 10_000, durationMS: 5_000,
                        transcript: Transcript("דוגמה סינתטית ראשונה ב", language: "he", speaker: "me"),
                        confidence: 0.88),
                    TranscribedUtterance(
                        offsetMS: 20_000, durationMS: 5_000,
                        transcript: Transcript("דוגמה סינתטית ראשונה ג", language: "he", speaker: "me"),
                        confidence: 0.92),
                ]
            }
            return [
                TranscribedUtterance(
                    offsetMS: 100, durationMS: 5_000,
                    transcript: Transcript("דוגמה סינתטית שנייה בעברית", language: "he", speaker: "me"),
                    confidence: mode == .auto ? 0.86 : nil)
            ]
        }

        // Segment 1 (3 fragments from ONE segment) must NOT promote segment 2 after restart.
        let indexer1 = ArchiveIndexer(store: store, frames: LiveFrameRing(), ocr: ReplayOCR(), speech: speech)
        await indexer1.setEnabled(true, pictures: false)
        await indexer1.waitUntilIdle()
        await indexer1.setEnabled(false)

        _ = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "seg2.wav", startMS: base + 60_000, endMS: base + 120_000)
        let indexer2 = ArchiveIndexer(store: store, frames: LiveFrameRing(), ocr: ReplayOCR(), speech: speech)
        await indexer2.setEnabled(true, pictures: false)
        await indexer2.waitUntilIdle()
        await indexer2.setEnabled(false)

        // After 2 distinct earlier Hebrew segments on mic, segment 3 promotes to `.he` across restart.
        _ = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "seg3.wav", startMS: base + 120_000, endMS: base + 180_000)
        let indexer3 = ArchiveIndexer(store: store, frames: LiveFrameRing(), ocr: ReplayOCR(), speech: speech)
        await indexer3.setEnabled(true, pictures: false)
        await indexer3.waitUntilIdle()
        await indexer3.setEnabled(false)

        let calls = await speech.recordedCalls()
        #expect(calls.map(\.path) == ["seg1.wav", "seg2.wav", "seg3.wav"])
        #expect(calls.map(\.mode) == [.auto, .auto, .he])

        let seg3Conf = try await store.pool.read { db in
            try Double.fetchOne(
                db,
                sql: """
                    SELECT t.confidence FROM transcript_chunks t
                    JOIN audio_segments a ON a.id = t.audio_segment_id WHERE a.file_rel_path = 'seg3.wav'
                    """)
        }
        #expect(seg3Conf == nil)
    }

    @Test func unknownChannelAfterMicVotesAndNewestFirstEarlierEnglishIntroBothStayInAutoDetection() async throws {
        let store = try captureStore()
        let base: Int64 = 1_774_700_000_000
        let mid = try seedMeeting(in: store, mode: "auto", nowMS: base)

        // Case A: First 2 confirmed Hebrew segments on `mic`, then FIRST `system` segment arrives later.
        // Because `system` has 0 confirmed Hebrew segments of its own, it MUST run `.auto` (never forced to `.he`)!
        _ = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "mic1.wav", startMS: base, endMS: base + 60_000)
        _ = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "mic2.wav", startMS: base + 60_000, endMS: base + 120_000)

        let speechA = ScriptedTranscriber { chunk, mode in
            if chunk.channel == "system" {
                return [
                    TranscribedUtterance(
                        offsetMS: 100, durationMS: 5_000,
                        transcript: Transcript(
                            "Synthetic English remote speaker line", language: "en", speaker: "remote"),
                        confidence: 0.94)
                ]
            }
            return [
                TranscribedUtterance(
                    offsetMS: 100, durationMS: 5_000,
                    transcript: Transcript("שורה סינתטית בעברית בערוץ מיקרופון", language: "he", speaker: "me"),
                    confidence: mode == .auto ? 0.90 : nil)
            ]
        }

        let idxA = ArchiveIndexer(store: store, frames: LiveFrameRing(), ocr: ReplayOCR(), speech: speechA)
        await idxA.forceTranscribe(meetingID: mid)
        await idxA.waitUntilIdle()

        // Now add the first `system` segment AFTER the 2 mic Hebrew votes!
        let sysSeg = try seedAudioSegment(
            in: store, meetingID: mid, channel: "system", name: "sys1.wav",
            startMS: base + 120_000, endMS: base + 180_000)
        await idxA.setEnabled(true, pictures: false)
        await idxA.waitUntilIdle()
        await idxA.setEnabled(false)

        let callsA = await speechA.recordedCalls()
        let sysCall = try #require(callsA.first { $0.path == "sys1.wav" })
        #expect(sysCall.mode == .auto)
        let sysLang = try await store.pool.read { db in
            try String.fetchOne(
                db, sql: "SELECT language FROM transcript_chunks WHERE audio_segment_id = ?", arguments: [sysSeg])
        }
        #expect(sysLang == "en")

        // Case B: Newest-first normal queue with a real English introduction at t=0 processed LAST!
        // Queue drains: seg3 (t=120s, HE) -> seg2 (t=60s, HE) -> seg1 (t=0s, real EN intro).
        // Because seg1.startMS < seg2.startMS, seg1 MUST still run `.auto` and preserve its English intro!
        let midB = try seedMeeting(in: store, mode: "auto", nowMS: base + 1_000_000)
        let introSeg = try seedAudioSegment(
            in: store, meetingID: midB, channel: "mic", name: "b_intro.wav",
            startMS: base + 1_000_000, endMS: base + 1_060_000)
        _ = try seedAudioSegment(
            in: store, meetingID: midB, channel: "mic", name: "b_he2.wav",
            startMS: base + 1_060_000, endMS: base + 1_120_000)
        _ = try seedAudioSegment(
            in: store, meetingID: midB, channel: "mic", name: "b_he3.wav",
            startMS: base + 1_120_000, endMS: base + 1_180_000)

        let speechB = ScriptedTranscriber { chunk, mode in
            if chunk.path == "b_intro.wav" {
                return [
                    TranscribedUtterance(
                        offsetMS: 200, durationMS: 5_000,
                        transcript: Transcript(
                            "Synthetic opening English agenda statement", language: "en", speaker: "me"),
                        confidence: mode == .auto ? 0.93 : nil)
                ]
            }
            return [
                TranscribedUtterance(
                    offsetMS: 200, durationMS: 5_000,
                    transcript: Transcript("קטע סינתטי מאוחר בעברית", language: "he", speaker: "me"),
                    confidence: mode == .auto ? 0.91 : nil)
            ]
        }

        let idxB = ArchiveIndexer(store: store, frames: LiveFrameRing(), ocr: ReplayOCR(), speech: speechB)
        await idxB.setEnabled(true, pictures: false)
        await idxB.waitUntilIdle()
        await idxB.setEnabled(false)

        let callsB = await speechB.recordedCalls()
        #expect(callsB.map(\.path) == ["b_he3.wav", "b_he2.wav", "b_intro.wav"])
        #expect(callsB.map(\.mode) == [.auto, .auto, .auto])
        let introLang = try await store.pool.read { db in
            try String.fetchOne(
                db, sql: "SELECT language FROM transcript_chunks WHERE audio_segment_id = ?", arguments: [introSeg])
        }
        #expect(introLang == "en")
    }

    @Test func forcedOldestFirstRepairsUncertainEnglishAndRefreshesFTSAndBriefWhilePreservingConfidentEnglish()
        async throws
    {
        let store = try captureStore()
        let base: Int64 = 1_774_700_000_000
        let mid = try seedMeeting(in: store, mode: "auto", nowMS: base)

        let seg1 = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "seg1.wav", startMS: base, endMS: base + 60_000)
        let segSys = try seedAudioSegment(
            in: store, meetingID: mid, channel: "system", name: "seg_sys.wav",
            startMS: base + 1_000, endMS: base + 61_000)
        _ = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "seg2.wav", startMS: base + 60_000, endMS: base + 120_000)
        _ = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "seg3.wav", startMS: base + 120_000, endMS: base + 180_000)

        let speech = ScriptedTranscriber { chunk, mode in
            switch chunk.path {
            case "seg1.wav":
                if mode == .he {
                    return [
                        TranscribedUtterance(
                            offsetMS: 500, durationMS: 4_000,
                            transcript: Transcript("תיקון סינתטי מלא בעברית תקנית", language: "he", speaker: "me"),
                            confidence: nil)
                    ]
                }
                return [
                    TranscribedUtterance(
                        offsetMS: 500, durationMS: 4_000,
                        transcript: Transcript(
                            "Uncertain synthetic placeholder token_old", language: "en", speaker: "me"),
                        confidence: 0.45)
                ]
            case "seg_sys.wav":
                return [
                    TranscribedUtterance(
                        offsetMS: 500, durationMS: 5_000,
                        transcript: Transcript(
                            "Confident synthetic English system line", language: "en", speaker: "remote"),
                        confidence: 0.95)
                ]
            default:
                return [
                    TranscribedUtterance(
                        offsetMS: 500, durationMS: 5_000,
                        transcript: Transcript("שיחה סינתטית מאומתת בעברית", language: "he", speaker: "me"),
                        confidence: mode == .auto ? 0.91 : nil)
                ]
            }
        }

        let indexer = ArchiveIndexer(store: store, frames: LiveFrameRing(), ocr: ReplayOCR(), speech: speech)
        await indexer.forceTranscribe(meetingID: mid)
        await indexer.waitUntilIdle()

        try await store.pool.read { db in
            let seg1Row = try Row.fetchOne(
                db, sql: "SELECT language, engine, confidence, text FROM transcript_chunks WHERE audio_segment_id = ?",
                arguments: [seg1])
            #expect(seg1Row?["language"] as String? == "he")
            #expect(seg1Row?["engine"] as String? == "whisperkit_ivrit_turbo")
            #expect((seg1Row?["confidence"] as Double?) == nil)
            #expect((seg1Row?["text"] as String?)?.contains("תקנית") == true)

            let sysRow = try Row.fetchOne(
                db, sql: "SELECT language, confidence, text FROM transcript_chunks WHERE audio_segment_id = ?",
                arguments: [segSys])
            #expect(sysRow?["language"] as String? == "en")
            #expect((sysRow?["confidence"] as Double?) ?? 0 >= 0.90)

            let briefSummary = try String.fetchOne(
                db, sql: "SELECT summary FROM meeting_briefs WHERE meeting_id = ?", arguments: [mid])
            #expect(briefSummary != "Stale synthetic fixture summary")
        }

        let search = SearchService(store: store)
        let oldSearch = try search.call(
            .search, ["query": .string("token_old"), "sources": .array([.string("audio")])])
        let oldItems = oldSearch["items"]?.array ?? []
        #expect(oldItems.isEmpty)
        let newSearch = try search.call(.search, ["query": .string("תקנית"), "sources": .array([.string("audio")])])
        let newItems = newSearch["items"]?.array ?? []
        #expect(newItems.count == 1)

        // Idempotency: seg1 repaired exactly once (1 initial auto + 1 repair he = 2 calls).
        let calls = await speech.recordedCalls()
        #expect(calls.filter { $0.path == "seg1.wav" }.count == 2)
    }

    @Test func repairRejectsPartialWhitespaceWrongLanguageAndInPlaceEditsAndHonorsBoundedBudget() async throws {
        let store = try captureStore()
        let base: Int64 = 1_774_700_000_000
        let mid = try seedMeeting(in: store, mode: "auto", nowMS: base)

        // segPartial has 2 original utterances; repair returns only 1 -> MUST reject partial and preserve both originals!
        let segPartial = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "seg_partial.wav",
            startMS: base, endMS: base + 60_000)
        // segEdited has an in-place speaker/text edit mid-repair -> MUST detect full-row drift and discard repair!
        let segEdited = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "seg_edited.wav",
            startMS: base + 60_000, endMS: base + 120_000)
        // segBlank returns whitespace-only text on repair -> MUST reject and preserve original!
        let segBlank = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "seg_blank.wav",
            startMS: base + 120_000, endMS: base + 180_000)
        // segBeyondCap is the 5th segment (outside earliest-4 cap) -> MUST NOT be repaired!
        let segBeyondCap = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "seg_cap5.wav",
            startMS: base + 240_000, endMS: base + 300_000)
        // Two confirmed Hebrew segments trigger the bounded one-time repair pass.
        _ = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "seg_he1.wav",
            startMS: base + 180_000, endMS: base + 240_000)
        _ = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "seg_he2.wav",
            startMS: base + 300_000, endMS: base + 360_000)

        let speech = ScriptedTranscriber { chunk, mode in
            switch chunk.path {
            case "seg_partial.wav":
                if mode == .he {
                    // Partial replacement: only 1 fragment instead of 2 originals -> must be rejected!
                    return [
                        TranscribedUtterance(
                            offsetMS: 100, durationMS: 3_000,
                            transcript: Transcript("חלקי בלבד", language: "he", speaker: "me"), confidence: nil)
                    ]
                }
                return [
                    TranscribedUtterance(
                        offsetMS: 100, durationMS: 3_000,
                        transcript: Transcript("Original utterance one", language: "en", speaker: "me"),
                        confidence: 0.40),
                    TranscribedUtterance(
                        offsetMS: 5_000, durationMS: 3_000,
                        transcript: Transcript("Original utterance two", language: "en", speaker: "me"),
                        confidence: 0.42),
                ]
            case "seg_edited.wav":
                if mode == .he {
                    // In-place text/speaker edit while repair is decoding (same ID and published_seq!).
                    try? await store.pool.write { db in
                        try db.execute(
                            sql:
                                "UPDATE transcript_chunks SET speaker_label = 'Renamed User' WHERE audio_segment_id = ?",
                            arguments: [segEdited])
                    }
                    return [
                        TranscribedUtterance(
                            offsetMS: 100, durationMS: 3_000,
                            transcript: Transcript("אסור לדרוס עריכה", language: "he", speaker: "me"), confidence: nil)
                    ]
                }
                return [
                    TranscribedUtterance(
                        offsetMS: 100, durationMS: 3_000,
                        transcript: Transcript("Edited in place text", language: "en", speaker: "me"),
                        confidence: 0.41)
                ]
            case "seg_blank.wav":
                if mode == .he {
                    return [
                        TranscribedUtterance(
                            offsetMS: 100, durationMS: 3_000,
                            transcript: Transcript("   \n  ", language: "he", speaker: "me"), confidence: nil)
                    ]
                }
                return [
                    TranscribedUtterance(
                        offsetMS: 100, durationMS: 3_000,
                        transcript: Transcript("Keep original on blank", language: "en", speaker: "me"),
                        confidence: 0.41)
                ]
            case "seg_cap5.wav":
                return [
                    TranscribedUtterance(
                        offsetMS: 100, durationMS: 3_000,
                        transcript: Transcript("Outside earliest four cap", language: "en", speaker: "me"),
                        confidence: 0.41)
                ]
            default:
                return [
                    TranscribedUtterance(
                        offsetMS: 100, durationMS: 5_000,
                        transcript: Transcript("טקסט סינתטי מאומת בעברית", language: "he", speaker: "me"),
                        confidence: mode == .auto ? 0.90 : nil)
                ]
            }
        }

        let indexer = ArchiveIndexer(store: store, frames: LiveFrameRing(), ocr: ReplayOCR(), speech: speech)
        await indexer.forceTranscribe(meetingID: mid)
        await indexer.waitUntilIdle()

        try await store.pool.read { db in
            // Partial replacement rejected: both originals preserved, confidence cleared to avoid restart retries.
            let partialRows = try Row.fetchAll(
                db, sql: "SELECT text, confidence FROM transcript_chunks WHERE audio_segment_id = ? ORDER BY id",
                arguments: [segPartial])
            #expect(partialRows.map { $0["text"] as String } == ["Original utterance one", "Original utterance two"])
            #expect(partialRows.allSatisfy { ($0["confidence"] as Double?) == nil })

            // In-place speaker rename caught inside atomic write: original text & renamed label preserved!
            let editedRow = try Row.fetchOne(
                db, sql: "SELECT speaker_label, text FROM transcript_chunks WHERE audio_segment_id = ?",
                arguments: [segEdited])
            #expect(editedRow?["speaker_label"] as String? == "Renamed User")
            #expect(editedRow?["text"] as String? == "Edited in place text")

            // Whitespace replacement rejected: original preserved!
            let blankText = try String.fetchOne(
                db, sql: "SELECT text FROM transcript_chunks WHERE audio_segment_id = ?", arguments: [segBlank])
            #expect(blankText == "Keep original on blank")

            // 5th chronological segment outside earliest-4 cap untouched!
            let capText = try String.fetchOne(
                db, sql: "SELECT text FROM transcript_chunks WHERE audio_segment_id = ?", arguments: [segBeyondCap])
            #expect(capText == "Outside earliest four cap")
        }
    }

    @Test func retentionNoOpDoesNotAdvanceAndManualModeBypassesAutoLogic() async throws {
        let store = try captureStore()
        let base: Int64 = 1_774_700_000_000
        let mid = try seedMeeting(in: store, mode: "auto", nowMS: base)

        let seg1 = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "r1.wav", startMS: base, endMS: base + 60_000)
        _ = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "r2.wav", startMS: base + 60_000, endMS: base + 120_000)
        _ = try seedAudioSegment(
            in: store, meetingID: mid, channel: "mic", name: "r3.wav", startMS: base + 120_000, endMS: base + 180_000)

        // Prune r1 mid-decode so publish no-ops: r2 + r3 only have 1 earlier committed segment for r3 -> still `.auto`!
        let speech = ScriptedTranscriber { chunk, mode in
            if chunk.path == "r1.wav" {
                try? await store.pool.write { db in
                    try db.execute(
                        sql: "UPDATE audio_segments SET status='pruned', asr_status='skipped' WHERE id=?",
                        arguments: [seg1])
                }
            }
            return [
                TranscribedUtterance(
                    offsetMS: 100, durationMS: 5_000,
                    transcript: Transcript("שורה סינתטית בעברית", language: "he", speaker: "me"),
                    confidence: mode == .auto ? 0.90 : nil)
            ]
        }

        let indexer = ArchiveIndexer(store: store, frames: LiveFrameRing(), ocr: ReplayOCR(), speech: speech)
        await indexer.forceTranscribe(meetingID: mid)
        await indexer.waitUntilIdle()

        let calls = await speech.recordedCalls()
        #expect(calls.map(\.path) == ["r1.wav", "r2.wav", "r3.wav"])
        #expect(calls.map(\.mode) == [.auto, .auto, .auto])

        // Manual `.en` mode always routes directly to `.en`.
        let midManual = try seedMeeting(in: store, mode: "en", nowMS: base + 500_000)
        _ = try seedAudioSegment(
            in: store, meetingID: midManual, channel: "mic", name: "man.wav",
            startMS: base + 500_000, endMS: base + 560_000)
        await indexer.setEnabled(true, pictures: false)
        await indexer.waitUntilIdle()
        await indexer.setEnabled(false)

        let manualCall = try #require(await speech.recordedCalls().first { $0.path == "man.wav" })
        #expect(manualCall.mode == .en)
    }

    @Test func sameUncertainRowsRepairIdenticallyInBothNewestFirstAndForcedOldestFirstOrdersAndValidateOffsets()
        async throws
    {
        // Repro case: chronological [uncertain EN 0.35, HE 0.91, HE 0.94] on one channel.
        // MUST repair seg1 identically in BOTH default newest-first drain AND forced oldest-first drain!
        for forcedOrder in [false, true] {
            let store = try captureStore()
            let base: Int64 = 1_774_800_000_000
            let mid = try seedMeeting(in: store, mode: "auto", nowMS: base)
            let seg1 = try seedAudioSegment(
                in: store, meetingID: mid, channel: "mic", name: "o1.wav", startMS: base, endMS: base + 60_000)
            _ = try seedAudioSegment(
                in: store, meetingID: mid, channel: "mic", name: "o2.wav",
                startMS: base + 60_000, endMS: base + 120_000)
            _ = try seedAudioSegment(
                in: store, meetingID: mid, channel: "mic", name: "o3.wav",
                startMS: base + 120_000, endMS: base + 180_000)

            let speech = ScriptedTranscriber { chunk, mode in
                if chunk.path == "o1.wav" {
                    if mode == .he {
                        return [
                            TranscribedUtterance(
                                offsetMS: 300, durationMS: 4_000,
                                transcript: Transcript("תיקון סינתטי זהה לשני הכיוונים", language: "he", speaker: "me"),
                                confidence: nil)
                        ]
                    }
                    return [
                        TranscribedUtterance(
                            offsetMS: 300, durationMS: 4_000,
                            transcript: Transcript("Uncertain synthetic lead phrase", language: "en", speaker: "me"),
                            confidence: 0.35)
                    ]
                }
                let conf: Float = chunk.path == "o2.wav" ? 0.91 : 0.94
                return [
                    TranscribedUtterance(
                        offsetMS: 300, durationMS: 5_000,
                        transcript: Transcript("קטע סינתטי מאומת בעברית", language: "he", speaker: "me"),
                        confidence: mode == .auto ? conf : nil)
                ]
            }

            let indexer = ArchiveIndexer(store: store, frames: LiveFrameRing(), ocr: ReplayOCR(), speech: speech)
            if forcedOrder {
                await indexer.forceTranscribe(meetingID: mid)
            } else {
                await indexer.setEnabled(true, pictures: false)
            }
            await indexer.waitUntilIdle()
            await indexer.setEnabled(false)

            let seg1Lang = try await store.pool.read { db in
                try String.fetchOne(
                    db, sql: "SELECT language FROM transcript_chunks WHERE audio_segment_id = ?", arguments: [seg1])
            }
            #expect(seg1Lang == "he", "forcedOrder=\(forcedOrder)")
        }

        // Offset-mismatch & non-"he" replacement must be rejected (preserving originals intact!).
        let store2 = try captureStore()
        let base2: Int64 = 1_774_900_000_000
        let mid2 = try seedMeeting(in: store2, mode: "auto", nowMS: base2)
        let segOffset = try seedAudioSegment(
            in: store2, meetingID: mid2, channel: "mic", name: "off1.wav", startMS: base2, endMS: base2 + 60_000)
        let segWrongLang = try seedAudioSegment(
            in: store2, meetingID: mid2, channel: "mic", name: "wl1.wav",
            startMS: base2 + 60_000, endMS: base2 + 120_000)
        _ = try seedAudioSegment(
            in: store2, meetingID: mid2, channel: "mic", name: "ok2.wav",
            startMS: base2 + 120_000, endMS: base2 + 180_000)
        _ = try seedAudioSegment(
            in: store2, meetingID: mid2, channel: "mic", name: "ok3.wav",
            startMS: base2 + 180_000, endMS: base2 + 240_000)

        let speech2 = ScriptedTranscriber { chunk, mode in
            switch chunk.path {
            case "off1.wav":
                if mode == .he {
                    // Wrong offset (9999 instead of 400) -> must be rejected!
                    return [
                        TranscribedUtterance(
                            offsetMS: 9_999, durationMS: 4_000,
                            transcript: Transcript("היסט שגוי אסור לדרוס", language: "he", speaker: "me"),
                            confidence: nil)
                    ]
                }
                return [
                    TranscribedUtterance(
                        offsetMS: 400, durationMS: 4_000,
                        transcript: Transcript("Original offset preserved", language: "en", speaker: "me"),
                        confidence: 0.35)
                ]
            case "wl1.wav":
                if mode == .he {
                    // Non-"he" language code ("he-en") -> must be rejected!
                    return [
                        TranscribedUtterance(
                            offsetMS: 400, durationMS: 4_000,
                            transcript: Transcript("קוד שפה לא תקין", language: "he-en", speaker: "me"),
                            confidence: nil)
                    ]
                }
                return [
                    TranscribedUtterance(
                        offsetMS: 400, durationMS: 4_000,
                        transcript: Transcript("Original language preserved", language: "en", speaker: "me"),
                        confidence: 0.35)
                ]
            default:
                return [
                    TranscribedUtterance(
                        offsetMS: 400, durationMS: 5_000,
                        transcript: Transcript("שורה סינתטית תקינה בעברית", language: "he", speaker: "me"),
                        confidence: mode == .auto ? 0.92 : nil)
                ]
            }
        }

        let indexer2 = ArchiveIndexer(store: store2, frames: LiveFrameRing(), ocr: ReplayOCR(), speech: speech2)
        await indexer2.forceTranscribe(meetingID: mid2)
        await indexer2.waitUntilIdle()

        try await store2.pool.read { db in
            let offsetText = try String.fetchOne(
                db, sql: "SELECT text FROM transcript_chunks WHERE audio_segment_id = ?", arguments: [segOffset])
            #expect(offsetText == "Original offset preserved")
            let wrongLangText = try String.fetchOne(
                db, sql: "SELECT text FROM transcript_chunks WHERE audio_segment_id = ?", arguments: [segWrongLang])
            #expect(wrongLangText == "Original language preserved")
        }
    }

    @Test func cancellationMidRepairRetainsInterruptedAndRemainingDirtyChannelsForResume() async throws {
        let store = try captureStore()
        let base: Int64 = 1_775_000_000_000
        let mid1 = try seedMeeting(in: store, mode: "auto", nowMS: base)
        let mid2 = try seedMeeting(in: store, mode: "auto", nowMS: base + 500_000)

        // Two meetings, each with [uncertain EN, HE, HE] on mic so both become dirty on drain.
        let m1Seg1 = try seedAudioSegment(
            in: store, meetingID: mid1, channel: "mic", name: "c1_1.wav", startMS: base, endMS: base + 60_000)
        _ = try seedAudioSegment(
            in: store, meetingID: mid1, channel: "mic", name: "c1_2.wav",
            startMS: base + 60_000, endMS: base + 120_000)
        _ = try seedAudioSegment(
            in: store, meetingID: mid1, channel: "mic", name: "c1_3.wav",
            startMS: base + 120_000, endMS: base + 180_000)

        let m2Seg1 = try seedAudioSegment(
            in: store, meetingID: mid2, channel: "mic", name: "c2_1.wav",
            startMS: base + 500_000, endMS: base + 560_000)
        _ = try seedAudioSegment(
            in: store, meetingID: mid2, channel: "mic", name: "c2_2.wav",
            startMS: base + 560_000, endMS: base + 620_000)
        _ = try seedAudioSegment(
            in: store, meetingID: mid2, channel: "mic", name: "c2_3.wav",
            startMS: base + 620_000, endMS: base + 680_000)

        let firstRepairCancelled = Mutex(false)
        let speech = ScriptedTranscriber { chunk, mode in
            if chunk.path == "c1_1.wav" || chunk.path == "c2_1.wav" {
                if mode == .he {
                    // Cancel on the VERY FIRST repair attempt (interrupting mid1 while mid2 is still unprocessed).
                    let shouldCancel = firstRepairCancelled.withLock { already -> Bool in
                        if !already {
                            already = true
                            return true
                        }
                        return false
                    }
                    if shouldCancel { throw CancellationError() }
                    return [
                        TranscribedUtterance(
                            offsetMS: 200, durationMS: 4_000,
                            transcript: Transcript("תיקון מלא לאחר ביטול והמשך", language: "he", speaker: "me"),
                            confidence: nil)
                    ]
                }
                return [
                    TranscribedUtterance(
                        offsetMS: 200, durationMS: 4_000,
                        transcript: Transcript("Uncertain synthetic opening phrase", language: "en", speaker: "me"),
                        confidence: 0.35)
                ]
            }
            return [
                TranscribedUtterance(
                    offsetMS: 200, durationMS: 5_000,
                    transcript: Transcript("שורה סינתטית מאומתת בעברית", language: "he", speaker: "me"),
                    confidence: mode == .auto ? 0.92 : nil)
            ]
        }

        let indexer = ArchiveIndexer(store: store, frames: LiveFrameRing(), ocr: ReplayOCR(), speech: speech)
        await indexer.setEnabled(true, pictures: false)
        await indexer.waitUntilIdle()

        // First drain was cancelled mid-repair on mid1 -> BOTH mid1 and mid2 remain untouched in DB so far.
        try await store.pool.read { db in
            let before1 = try String.fetchOne(
                db, sql: "SELECT language FROM transcript_chunks WHERE audio_segment_id = ?", arguments: [m1Seg1])
            let before2 = try String.fetchOne(
                db, sql: "SELECT language FROM transcript_chunks WHERE audio_segment_id = ?", arguments: [m2Seg1])
            #expect(before1 == "en")
            #expect(before2 == "en")
        }

        // Resuming audio drain MUST retry BOTH the interrupted mid1 target AND the remaining mid2 target!
        await indexer.scheduleAudio()
        await indexer.waitUntilIdle()
        await indexer.setEnabled(false)

        try await store.pool.read { db in
            let l1 = try String.fetchOne(
                db, sql: "SELECT language FROM transcript_chunks WHERE audio_segment_id = ?", arguments: [m1Seg1])
            let l2 = try String.fetchOne(
                db, sql: "SELECT language FROM transcript_chunks WHERE audio_segment_id = ?", arguments: [m2Seg1])
            #expect(l1 == "he")
            #expect(l2 == "he")
        }
    }
}
