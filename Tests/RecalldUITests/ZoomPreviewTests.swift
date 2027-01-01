import AppKit
import Foundation
import GRDB
import RecalldCore
import RecalldMedia
import Testing

@testable import RecalldUI

@MainActor
struct ZoomPreviewTests {
    private func finishedCall() async throws -> DatabaseStore {
        let store = try scratchStore()
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(id,started_at_ms,ended_at_ms,source_bundle_id,transcript_revision,transcript_state,end_reason)
                    VALUES(1,1000,31000,'us.zoom.xos',1,'ready','closed');
                    INSERT INTO meeting_participants(meeting_id,display_name,invited,in_call)
                    VALUES (1,'Lee Avery',0,1),(1,'Ari Ellis',0,1),(1,'Invited Person',1,0);
                    INSERT INTO transcript_chunks(id,meeting_id,started_at_ms,ended_at_ms,published_seq,channel,speaker_label,language,engine,text)
                    VALUES(1,1,1000,9000,1,'system','Speaker 1','en','speech_analyzer','one'),
                          (2,1,9000,16000,2,'system','Speaker 1','he','whisperkit_ivrit_turbo','שתיים'),
                          (3,1,16000,22000,3,'system','Speaker 1','en','speech_analyzer','three'),
                          (4,1,22000,30000,4,'mic','me','en','speech_analyzer','mine');
                    INSERT INTO meeting_speaker_hints(meeting_id,observed_at_ms,speaker_name,source)
                    VALUES(1,3000,'Lee Avery','zoom_ax'),(1,11500,'Lee Avery','zoom_ax'),
                          (1,19000,'Invited Person','calendar'),(1,24500,'Ari Ellis','zoom_ax');
                    """)
        }
        return store
    }

    @Test func mixedNumberedVoicesCanOnlyDisplayTheirOwnZoomMoments() async throws {
        let archive = HUDArchive(store: try await finishedCall())
        let call = try #require(try await archive.meeting(id: 1))
        let people = ["Lee Avery", "Ari Ellis"]
        func tile(_ time: Int64, _ name: String) -> SpeakerHint {
            SpeakerHint(observedAtMS: time, speakerName: name, source: ZoomSpeakerCues.source)
        }
        func preview(_ hints: [SpeakerHint], complete: Bool = true) -> [Int64: ZoomSpeakerPreview] {
            ZoomSpeakerPreview.resolve(chunks: call.chunks, names: people, hints: hints, complete: complete)
        }
        let same = [tile(3000, people[0]), tile(11_500, people[0])]
        let mixed = [tile(3000, people[0]), tile(11_500, people[1])]
        #expect(preview(mixed) == [1: .highlighted(people[0]), 2: .highlighted(people[1])])
        #expect(preview(same, complete: false) == [1: .highlighted(people[0]), 2: .highlighted(people[0])])
        #expect(preview(same + [tile(9500, people[1])]) == [1: .highlighted(people[0])])
        #expect(preview([tile(3000, people[0]), tile(8100, people[0])]) == [1: .highlighted(people[0])])
        #expect(preview([tile(8100, people[0]), tile(10_500, people[0])])[3] == nil)
        #expect(preview([tile(1500, people[1]), tile(9000, people[1]), tile(26_000, people[1])]).isEmpty)
        #expect(preview([tile(3400, "Invited Person")]).isEmpty)
        #expect(preview([SpeakerHint(observedAtMS: 3400, speakerName: people[0], source: "calendar")]).isEmpty)
        let dual = ZoomSpeakerPreview.resolve(
            chunks: call.chunks, names: [people[0], people[0].lowercased()], hints: same, complete: true)
        #expect(dual.isEmpty)
        let focused = SpeakerSuggestionSheet(
            selectedLabel: "Speaker 1", hasCentroid: true, defaultLearnVoice: true,
            zoomTurns: [1: .highlighted(people[1]), 2: .incomplete])
        let result = focused.reviewing(preview(mixed), in: call)
        #expect(result.zoomTurns == [1: .conflicting, 2: .incomplete])
        #expect(!result.defaultLearnVoice)
        #expect(result.suggestions(forTurn: 1).isEmpty && result.suggestions(forTurn: 2).isEmpty)
    }

    @Test func noNameCanOverrideAConfirmedLabelOrIdentifyTwoClusters() {
        func chunk(_ id: Int64, _ label: String) -> TranscriptChunk {
            TranscriptChunk(
                id: id, audioSegmentID: nil, startMS: id * 9000, endMS: id * 9000 + 8000, channel: "system",
                speaker: label, language: "en", text: "Example")
        }
        let name = "Lee Avery"
        let hints = [1, 2, 3, 4].map {
            SpeakerHint(observedAtMS: Int64($0) * 9000 + 3000, speakerName: name, source: ZoomSpeakerCues.source)
        }
        let first = [chunk(1, "Speaker 1"), chunk(2, "Speaker 1")]
        let second = [chunk(3, "Speaker 2"), chunk(4, "Speaker 2")]
        let views = ZoomSpeakerPreview.resolve(chunks: first + second, names: [name], hints: hints, complete: true)
        #expect(views.count == 4 && views.values.allSatisfy { $0 == .highlighted(name) })
        let opposite = ["Lee Avery", "Ari Ellis", "Ari Ellis", "Lee Avery"]
        let alternating = hints.enumerated().map { i, hint in
            SpeakerHint(observedAtMS: hint.observedAtMS, speakerName: opposite[i], source: hint.source)
        }
        let mixed = ZoomSpeakerPreview.resolve(
            chunks: first + second, names: ["Lee Avery", "Ari Ellis"], hints: alternating, complete: true)
        #expect((1...4).compactMap { mixed[Int64($0)] } == opposite.map(ZoomSpeakerPreview.highlighted))
        let named = ZoomSpeakerPreview.resolve(
            chunks: first + [chunk(3, name)], names: [name], hints: Array(hints.prefix(2)), complete: true)
        #expect(named == [1: .highlighted(name), 2: .highlighted(name)])
        let overlap = ZoomSpeakerPreview.resolve(
            chunks: first + [chunk(1, "Speaker 2")], names: [name], hints: hints, complete: true)
        #expect(overlap == [2: .highlighted(name)])
    }

    @Test func aRevisedMeetingOrAnotherActiveCallInvalidatesThePreview() async throws {
        let store = try await finishedCall()
        let archive = HUDArchive(store: try DatabaseStore(store.paths))
        let old = try #require(try await archive.meeting(id: 1))
        try await store.pool.write { db in
            try db.execute(sql: "UPDATE meetings SET transcript_revision=2")
        }
        #expect(await archive.speakerPreviews(for: old).isEmpty)
        let updated = try #require(try await archive.meeting(id: 1))
        #expect(await archive.speakerPreviews(for: updated).count == 3)
        try await store.pool.write { db in
            try db.execute(sql: "INSERT INTO meetings(started_at_ms,source_bundle_id) VALUES(90000,'us.zoom.xos')")
        }
        #expect(await archive.speakerPreviews(for: updated).isEmpty)
    }

    @Test func openingFinishedZoomShowsTheLikelyNameWithoutEditingTheTranscriptOrTeachingAVoice() async throws {
        let store = try await finishedCall()
        try await store.pool.write { db in
            try db.execute(
                sql: "INSERT INTO meeting_speakers(meeting_id,speaker_label,embedding_blob) VALUES(1,'Speaker 1',?)",
                arguments: [VoiceprintCodec.pack([1, 0])])
        }
        try await withModel(HUDArchive(store: DatabaseStore(store.paths))) { model in
            let hud = HUDContentView(model: model)
            model.openDeepLink(.meeting(id: 1, offsetMS: 10_501, chunkID: nil, isoTimeMS: nil))
            try await eventually { model.meeting?.id == 1 && model.playback != nil }
            try await eventually { hud.player.transcript.text.string.contains("Likely Lee Avery") }
            let layout = hud.player.transcript
            let labels = hud.meetingBar.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
            let attendance = try #require(labels.first { $0.contains("3 people") })
            #expect(attendance.contains("Lee Avery") && attendance.contains("Ari Ellis"))
            #expect(!attendance.contains("Invited Person"))
            #expect(layout.text.string.components(separatedBy: "Likely Lee Avery").count == 2)
            #expect(layout.text.string.components(separatedBy: "Zoom highlighted Lee Avery").count == 3)
            #expect(!layout.text.string.contains("Ari Ellis"))
            #expect(layout.remoteSpeakerLabel(at: 1) == "Speaker 1")
            #expect(layout.remoteSpeakerLabel(at: 3) == nil)
            #expect(layout.hit(utf16: layout.ranges[1].location)?.chunk == 1)
            #expect(model.meeting?.chunks.map(\.speaker) == ["Speaker 1", "Speaker 1", "Speaker 1", "me"])
            #expect(model.playheadMS == 11_501)
            #expect(model.playback?.isPlaying == false)
            let review = await model.speakerSuggestions(for: "Speaker 1", chunkID: 2)
            #expect(review.hasCentroid)
            #expect(review.zoomTurns[2] == .highlighted("Lee Avery"))
            #expect(!review.defaultLearnVoice)
            #expect(RenameSpeakerScope.recommended(for: review, currentLabel: "Speaker 1") == .thisSegment)
            #expect(model.selectedChunk == 1)
            model.copyTranscript()
            let copied = try #require(model.pasteboard.string(forType: .string))
            #expect(copied.contains("Speaker 1") && copied.contains("שתיים"))
            #expect(!copied.contains("Lee Avery") && !copied.contains("Likely"))
            model.closeMeeting()
            #expect(model.speakerPreviews.isEmpty)
            #expect(hud.player.transcript.text.string.isEmpty)
        }
        try await store.pool.read { db throws -> Void in
            #expect(try Int.fetchOne(db, sql: "SELECT transcript_revision FROM meetings") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM speakers") == 0)
            #expect(
                try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_chunks WHERE speaker_label='Speaker 1'") == 3
            )
        }
    }
}
