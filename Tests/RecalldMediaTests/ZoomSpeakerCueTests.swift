import CoreGraphics
import CoreText
import Foundation
import GRDB
import RecalldCore
import RecalldReplay
import RecalldTestKit
import Synchronization
import Testing

@testable import RecalldMedia

// Interactive tests deliberately exercise the shared single-popover Vision slot.
@Suite(.serialized)
struct ZoomSpeakerCueTests {
    static func gallery(
        tiles: [CGRect] = [CGRect(x: 40, y: 200, width: 480, height: 270)],
        solid: Bool = false, text: String? = nil, faint: Bool = false
    ) throws -> CGImage {
        let c = try StillStore.canvas(width: 960, height: 600)
        c.setFillColor(gray: 0.13, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: 960, height: 600))
        for tile in tiles {
            if faint {
                c.setFillColor(red: 0.44, green: 0.62, blue: 0.45, alpha: 1)
            } else {
                c.setFillColor(red: 0.31, green: 0.88, blue: 0.4, alpha: 1)
            }
            c.fill(tile)
            if !solid {
                c.setFillColor(gray: 0.17, alpha: 1)
                c.fill(tile.insetBy(dx: faint ? 2 : 5, dy: faint ? 2 : 5))
            }
        }
        if let text {
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(
                    string: text,
                    attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(
                            "Helvetica" as CFString, 22, nil),
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
                    ]))
            c.textPosition = CGPoint(x: 54, y: 215)
            CTLineDraw(line, c)
        }
        return try #require(c.makeImage())
    }

    @Test func requireBorderAndLowerLeftBadge() throws {
        #expect(try ZoomTile.badge(in: Self.gallery(faint: true)) != nil)
        let pixels = try Self.gallery()
        let badge = try #require(try ZoomTile.badge(in: pixels))
        #expect(badge.contains(CGPoint(x: 0.12, y: 0.625)))
        #expect(!badge.contains(CGPoint(x: 0.12, y: 0.375)))
        let names = ["Dana Quinn", "Alex Cohen"]
        let o = Observation.lines(
            [
                ("Dana Quinn", CGRect(x: 0.06, y: 0.61, width: 0.14, height: 0.04)),
                ("Alex Cohen", CGRect(x: 0.58, y: 0.61, width: 0.14, height: 0.04)),
            ], source: .visionOCR)
        #expect(ZoomTile.name(in: o.text, lines: o.lines, badge: badge, roster: names) == "Dana Quinn")
        #expect(ZoomTile.name(in: o.text, lines: o.lines, badge: badge, roster: ["Alex Cohen"]) == nil)
        #expect(ZoomTile.name(in: o.text, lines: o.lines, badge: badge, roster: names + ["DANA QUINN"]) == nil)
        #expect(ZoomTile.name(in: "x", lines: o.lines, badge: badge, roster: names) == nil)
        #expect(try ZoomTile.badge(in: Self.gallery(tiles: [])) == nil)
        #expect(try ZoomTile.badge(in: Self.gallery(solid: true)) == nil)
        #expect(try ZoomTile.badge(in: Self.gallery(tiles: [CGRect(x: 60, y: 80, width: 260, height: 260)])) == nil)
        #expect(
            try ZoomTile.badge(
                in: Self.gallery(tiles: [
                    CGRect(x: 40, y: 200, width: 320, height: 180), CGRect(x: 400, y: 100, width: 320, height: 180),
                ])) == nil)
    }

    @Test func handlesGalleryReorderingAndHebrew() throws {
        let tile = CGRect(x: 540, y: 50, width: 400, height: 225)
        let badge = try #require(try ZoomTile.badge(in: Self.gallery(tiles: [tile])))
        let observation = Observation.lines(
            [
                ("Other User", CGRect(x: 0.06, y: 0.61, width: 0.12, height: 0.04)),
                ("דנה לוי", CGRect(x: 0.58, y: 0.86, width: 0.13, height: 0.04)),
            ], source: .visionOCR)
        #expect(
            ZoomTile.name(
                in: observation.text, lines: observation.lines, badge: badge,
                roster: ["Other User", "דנה לוי"]) == "דנה לוי")
    }

    @Test func visualVotesAreScopedToDistinctIntervalsAndNeverEnroll() {
        let participants = ["Alex Rivera", "Dana Quinn"].map {
            RosterParticipantInput(displayName: $0, email: nil, invited: false, inCall: true)
        }
        let chunks = (1...5).map { i in
            SpeakerChunkInput(
                index: i - 1, id: Int64(i), startMS: Int64(i * 10000), endMS: Int64(i * 10000 + 10000),
                channel: "system", speakerLabel: "Speaker 1", text: "A fictional line of speech.")
        }
        func vote(_ ms: Int64, _ n: String = "Dana Quinn") -> SpeakerHint {
            SpeakerHint(observedAtMS: ms, speakerName: n, source: ZoomSpeakerCues.source)
        }
        func sheet(_ hints: [SpeakerHint]) -> SpeakerSuggestionSheet {
            SpeakerSuggestionEngine.build(
                selectedLabel: "Speaker 1", chunks: chunks,
                meetingCentroids: ["Speaker 1": [1, 0]], participants: participants, hints: hints, savedVoiceprints: [])
        }
        let repeated = [vote(10200), vote(10500), vote(11000), vote(19800)]
        #expect(sheet(repeated).suggested.isEmpty)
        #expect(sheet(repeated + [vote(23_000, "Unlisted User")]).suggested.isEmpty)
        let hints =
            repeated + [vote(20100), vote(38000), vote(44000, "Alex Rivera"), vote(54000), vote(57000, "Alex Rivera")]
        let result = sheet(hints)
        #expect(result.suggested.first?.name == "Dana Quinn")
        #expect(result.suggested.first?.source == .zoomTile)
        #expect(result.suggested.first?.detail.contains("3 segments") == true)
        #expect(result.suggested.first?.requiresConfirmation == true)
        #expect(result.suggestions(forTurn: 4).first?.name == "Alex Rivera")
        #expect(result.suggestions(forTurn: 4).first?.requiresConfirmation == true)
        #expect(result.suggestions(forTurn: 5).isEmpty)
        #expect(result.zoomTurns[5] == .conflicting)
        #expect(result.suggestions(forTurn: nil).first?.name == "Dana Quinn")
        #expect(sheet(repeated).suggestions(forTurn: 1).first?.name == "Dana Quinn")
        #expect(!result.defaultLearnVoice)

        // A successful nameplate read cannot cover an unreadable portion of this
        // same turn. Suppress it even when a different turn has a matching name.
        func partial(_ observations: [SpeakerHint]) -> SpeakerSuggestionSheet {
            SpeakerSuggestionEngine.build(
                selectedLabel: "Speaker 1", chunks: chunks, meetingCentroids: ["Speaker 1": [1, 0]],
                participants: participants, hints: observations, savedVoiceprints: [], incompleteZoomTurn: 1)
        }
        let missing = partial(repeated + [vote(21_000)])
        #expect(missing.zoomTurns[1] == .incomplete)
        #expect(missing.suggestions(forTurn: 1).isEmpty && missing.suggested.isEmpty)
        #expect(missing.suggestions(forTurn: 2).first?.name == "Dana Quinn")
        #expect(!missing.defaultLearnVoice)
        #expect(partial([]).zoomTurns[1] == .incomplete)
        #expect(partial(repeated + [vote(16_000, "Alex Rivera")]).zoomTurns[1] == .conflicting)
        let plan = SpeakerAttribution.resolve(
            turns: [SpeakerTurn(speakerID: 0, startMS: 10000, endMS: 60000)],
            centroids: [0: [1, 0]], hints: hints, voiceprints: [],
            chunks: [TranscriptSpan(id: 1, startMS: 10000, endMS: 25000)])
        #expect(plan.chunkLabels[1] == "Speaker 1")
        #expect(plan.voiceprintUpdates.isEmpty)
    }

    @Test func theClickedTimeGetsPriorityWithinTheExistingSampleBudget() {
        let frames = (1...100).map { ZoomSpeakerCues.FrameRef(id: Int64($0), time: Int64($0 * 1000), relative: "") }
        let hits = ZoomSpeakerCues.select(frames, near: 62_000, limit: 12)
        #expect(hits.first?.id == 62)
        #expect(Set(hits.map(\.id)).count == 12)
        #expect(hits.contains { $0.id == 1 } && hits.contains { $0.id == 100 })
        #expect(ZoomSpeakerCues.select(frames, near: 100_500, limit: 12).first?.id == 100)
        #expect(ZoomSpeakerCues.select(frames, near: nil, limit: 48).count == 48)
        let focused = ZoomSpeakerCues.select(frames, near: 62_000, limit: 12, interval: 50_000..<75_000)
        #expect(focused.first?.id == 62)
        #expect(Set(focused.map(\.id)).count == 12)
        #expect(focused.prefix(6).contains { $0.id == 50 })
        #expect(focused.prefix(6).contains { $0.id == 74 })
        #expect(focused.contains { $0.id == 1 } && focused.contains { $0.id == 100 })
    }

    @Test func readOnlyCueIsBoundToMeetingAndExcludesOtherWindows() async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        let store = try DatabaseStore(paths, readOnly: false)
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(id,started_at_ms,ended_at_ms,source_bundle_id,transcript_revision,transcript_state,end_reason)
                    VALUES(1,1000,21000,'us.zoom.xos',1,'ready','closed');
                    INSERT INTO meeting_participants(meeting_id,display_name,invited,in_call) VALUES
                        (1,'Dana Quinn',0,1),(1,'Invite Only',1,0),(1,'Fireflies Notetaker',0,1);
                    INSERT INTO transcript_chunks(meeting_id,started_at_ms,ended_at_ms,published_seq,channel,speaker_label,language,engine,text)
                    VALUES(1,1000,11000,1,'system','Speaker 1','he','whisperkit_ivrit_turbo','שיחת בדיקה'),
                          (1,11000,20000,2,'mic','me','he','whisperkit_ivrit_turbo','שיחת בדיקה');
                    """)
        }
        let writer = HEVCChunkWriter(store: store)
        let gallery = try Self.gallery()
        for (index, time) in [500, 1500, 2100, 3000, 4500, 4800, 13000, 23000].enumerated() {
            let frame = Frame(
                timeMS: Int64(time), monotonicNS: Int64(time) * 1000000,
                display: Display(uuid: "call_window-42", width: 960, height: 600, scale: 2),
                bundle: index == 2 ? "example.other" : "us.zoom.xos", app: "Fixture", window: 42)
            let written = try await writer.appendBackgroundStill(
                frame: frame, image: gallery,
                kind: index == 3 ? "watched_window" : "call_window")
            let name = index == 4 ? "Invite Only" : index == 5 ? "Fireflies Notetaker" : "Dana Quinn"
            let o = Observation.lines([(name, CGRect(x: 0.06, y: 0.61, width: 0.12, height: 0.04))], source: .visionOCR)
            try ReplayDriver(store: store).publish(frameID: written.id, o)
        }
        let reader = try DatabaseStore(paths)
        let hints = try await ZoomSpeakerCues.collect(
            store: reader, meetingID: 1, revision: 1, scope: Scope(), label: "Speaker 1")
        #expect(hints == [SpeakerHint(observedAtMS: 1500, speakerName: "Dana Quinn", source: ZoomSpeakerCues.source)])
        #expect(
            try await ZoomSpeakerCues.collect(
                store: reader, meetingID: 1, revision: 1, scope: Scope(), label: "Speaker 2"
            ).isEmpty)
        await #expect(throws: ArchiveError.denied) {
            try await ZoomSpeakerCues.collect(
                store: reader, meetingID: 1, revision: 1, scope: Scope(apps: ["us.zoom.xos"]))
        }
        await #expect(throws: ArchiveError.denied) {
            try await ZoomSpeakerCues.collect(store: reader, meetingID: 1, revision: 1, scope: Scope(since: 1001))
        }
        await #expect(throws: ArchiveError.revisionChanged) {
            try await ZoomSpeakerCues.collect(store: reader, meetingID: 1, revision: 2, scope: Scope())
        }
        try await store.pool.write { db in
            try db.execute(sql: "INSERT INTO meetings(id,started_at_ms) VALUES(2,50000)")
        }
        #expect(try await ZoomSpeakerCues.collect(store: reader, meetingID: 1, revision: 1, scope: Scope()).isEmpty)
    }
    @Test(.enabled(if: OCRTests.supportsVisionCompiler, "Vision compiler unavailable on this host"))
    func aMissedNameplateCannotHideASpeakerChangeWithinOneTurn() async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        let store = try DatabaseStore(paths, readOnly: false)
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(id,started_at_ms,ended_at_ms,source_bundle_id,transcript_revision,transcript_state,end_reason)
                    VALUES(1,1000,45000,'us.zoom.xos',2,'ready','closed');
                    INSERT INTO meeting_participants(meeting_id,display_name,invited,in_call) VALUES
                        (1,'Dana Quinn',0,1),(1,'Alex Rivera',0,1);
                    INSERT INTO transcript_chunks(id,meeting_id,started_at_ms,ended_at_ms,published_seq,channel,speaker_label,language,engine,text)
                    VALUES(7,1,1000,26000,1,'system','Speaker 1','en','whisperkit_en_turbo','Testing a handoff.'),
                          (8,1,26000,44000,2,'system','Speaker 1','en','whisperkit_en_turbo','Next turn.');
                    """)
        }
        let writer = HEVCChunkWriter(store: store)
        for (i, time) in [17_000, 23_500, 33_000].enumerated() {
            let frame = Frame(
                timeMS: Int64(time), monotonicNS: Int64(time) * 1_000_000,
                display: Display(uuid: "call_window-76", width: 960, height: 600, scale: 2),
                bundle: "us.zoom.xos", app: "Fixture", window: 76)
            let written = try await writer.appendBackgroundStill(
                frame: frame, image: Self.gallery(text: i == 1 ? "Alex Rivera" : "Dana Quinn"))
            // Only the second frame has an indexed name. A nonempty OCR body on the first
            // frame does not mean the nameplate was indexed successfully.
            let cached = Observation.lines(
                [(i == 1 ? "Alex Rivera" : "Meeting controls", CGRect(x: 0.06, y: 0.61, width: 0.12, height: 0.04))],
                source: .visionOCR)
            try ReplayDriver(store: store).publish(frameID: written.id, cached)
        }
        let reader = try DatabaseStore(paths)
        await VisionOCREngine().warmUp()
        // Check the interactive deadline and fail-closed behavior independently
        // of machine load. A late nameplate must leave this turn unresolved.
        let now = ContinuousClock.now
        let allowance = Mutex<Duration?>(nil)
        let expired = try await ZoomSpeakerCues.review(
            store: reader, meetingID: 1, revision: 2, scope: Scope(), label: "Speaker 1", near: 17_000,
            budget: nil, now: { now },
            readCrop: { _, deadline in
                allowance.withLock { $0 = now.duration(to: deadline) }
                return .timedOut
            })
        #expect(allowance.withLock { $0 } == .milliseconds(1100))
        #expect(expired.incompleteTurnID == 7 && !expired.scanComplete)
        #expect(!expired.hints.contains { $0.observedAtMS == 17_000 })

        // Real Vision still has to recover both names. Instrumented builds can
        // spend most of a 1.1 s UI budget decoding the fixture alone.
        for instant: Int64 in [17_000, 23_500] {
            let review = try await ZoomSpeakerCues.review(
                store: reader, meetingID: 1, revision: 2, scope: Scope(), label: "Speaker 1", near: instant,
                budget: .seconds(8), now: { ContinuousClock.now }, readCrop: nil)
            #expect(review.incompleteTurnID == nil)
            let hints = review.hints
            #expect(Set(hints.map(\.speakerName)) == ["Dana Quinn", "Alex Rivera"])
            #expect(Set(hints.map(\.observedAtMS)) == [17_000, 23_500])
        }
        let untouched = try await reader.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM text_observations")
        }
        #expect(untouched == 3)
    }

    @Test(.enabled(if: OCRTests.supportsVisionCompiler, "Vision compiler unavailable on this host"))
    func pendingOCRReadsOnlyThePrintedBadgeAndDoesNotPersistAnything() async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        let store = try DatabaseStore(paths, readOnly: false)
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(id,started_at_ms,ended_at_ms,source_bundle_id,transcript_revision,transcript_state,end_reason)
                    VALUES(1,1000,31000,'us.zoom.xos',5,'ready','closed');
                    INSERT INTO meeting_participants(meeting_id,display_name,invited,in_call) VALUES
                        (1,'Dana Quinn',0,1),(1,'Another Person',0,1),(1,'Other User',1,0);
                    INSERT INTO transcript_chunks(meeting_id,started_at_ms,ended_at_ms,published_seq,channel,speaker_label,language,engine,text)
                    VALUES(1,1000,29000,1,'system','Speaker 1','he','whisperkit_ivrit_turbo','תוכן לבדיקה');
                    """)
        }
        let writer = HEVCChunkWriter(store: store)
        for (i, name) in ["Dana Quinn", "Other User", "Dana Quinn"].enumerated() {
            let frame = Frame(
                timeMS: Int64(2000 + i * 7000), monotonicNS: Int64(2000 + i * 7000) * 1000000,
                display: Display(uuid: "call_window-77", width: 960, height: 600, scale: 2),
                bundle: "us.zoom.xos", app: "Fixture", window: 77)
            _ = try await writer.appendBackgroundStill(frame: frame, image: Self.gallery(text: name))
        }
        let reader = try DatabaseStore(paths)
        let cues = try await ZoomSpeakerCues.collect(store: reader, meetingID: 1, revision: 5, scope: Scope())
        #expect(cues.map(\.observedAtMS) == [2000, 16000])
        #expect(cues.map(\.speakerName) == ["Dana Quinn", "Dana Quinn"])
        let selected = try await ZoomSpeakerCues.review(
            store: reader, meetingID: 1, revision: 5, scope: Scope(), label: "Speaker 1", near: 9000)
        #expect(selected.incompleteTurnID != nil)
        #expect(!selected.hints.contains { $0.speakerName == "Other User" })
        let unchanged = try await reader.pool.read { db in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT (SELECT count(*) FROM text_observations)
                         +(SELECT count(*) FROM speakers)
                         +(SELECT count(*) FROM meeting_speaker_hints)
                         +(SELECT count(*) FROM transcript_chunks WHERE speaker_label<>'Speaker 1')
                         +(SELECT count(*) FROM meetings WHERE transcript_revision<>5)
                    """)
        }
        #expect(unchanged == 0)
    }

    @Test func spreadOrderSpansTheWholeCallBeforeFillingFinerGaps() {
        #expect(ZoomSpeakerCues.spreadOrder(0).isEmpty)
        #expect(ZoomSpeakerCues.spreadOrder(1) == [0])
        #expect(ZoomSpeakerCues.spreadOrder(2) == [0, 1])
        #expect(ZoomSpeakerCues.spreadOrder(3) == [0, 2, 1])
        let full = ZoomSpeakerCues.spreadOrder(48)
        #expect(full.count == 48)
        #expect(Set(full) == Set(0..<48))
        #expect(Array(full.prefix(5)) == [0, 47, 23, 11, 35])
    }

    @Test func previewPrioritizesDistinctInteriorTurnsAndNeverCallsATruncatedSampleComplete() async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        let writer = try DatabaseStore(paths, readOnly: false)
        try await writer.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(id,started_at_ms,ended_at_ms,source_bundle_id,transcript_revision,transcript_state,end_reason)
                    VALUES(1,1000,81000,'us.zoom.xos',3,'ready','closed');
                    INSERT INTO meeting_participants(meeting_id,display_name,invited,in_call)
                    VALUES(1,'Dana Quinn',0,1),(1,'Alex Rivera',0,1);
                    """)
            for i in 0..<8 {
                let start = 1000 + i * 10000
                try db.execute(
                    sql: """
                        INSERT INTO transcript_chunks(meeting_id,started_at_ms,ended_at_ms,published_seq,channel,speaker_label,language,engine,text)
                        VALUES(1,?,?,?,'system',?,'en','whisperkit_en_turbo','A synthetic phrase.')
                        """, arguments: [start, start + 10000, i + 1, i < 7 ? "Speaker 1" : "Already Named"])
            }
        }
        let stills = HEVCChunkWriter(store: writer)
        let gallery = try Self.gallery()
        for i in 0..<8 {
            for offset in [120, 2500, 5000, 9700] {
                let time = Int64(1000 + i * 10000 + offset)
                let frame = Frame(
                    timeMS: time, monotonicNS: time * 1_000_000,
                    display: Display(uuid: "call_window-88", width: 960, height: 600, scale: 2),
                    bundle: "us.zoom.xos", app: "Fixture", window: 88)
                let written = try await stills.appendBackgroundStill(frame: frame, image: gallery, kind: "call_window")
                let name = i % 2 == 0 ? "Dana Quinn" : "Alex Rivera"
                let o = Observation.lines(
                    [(name, CGRect(x: 0.06, y: 0.61, width: 0.14, height: 0.04))], source: .visionOCR)
                try ReplayDriver(store: writer).publish(frameID: written.id, o)
            }
        }
        let clock = ContinuousClock.now
        let scan = try await ZoomSpeakerCues.review(
            store: DatabaseStore(paths), meetingID: 1, revision: 3, scope: Scope(), label: nil, near: nil,
            budget: .seconds(2), now: { clock }, readCrop: { _, _ in .unavailable }, preview: true)
        #expect(!scan.scanComplete)
        #expect(scan.framesPlanned == 7)
        #expect(scan.framesExamined == 7)
        #expect(scan.hints.map(\.observedAtMS) == [6000, 16000, 26000, 36000, 46000, 56000, 66000])
        #expect(Set(scan.hints.map(\.speakerName)) == ["Dana Quinn", "Alex Rivera"])
        let linked = try await writer.pool.read { db -> ZoomSpeakerCues.SamplePlan in
            let call = try #require(try ZoomSpeakerCues.meeting(db, id: 1, revision: 3, scope: Scope()))
            return try ZoomSpeakerCues.samples(db, meeting: call, meetingID: 1, label: nil, near: 36_001, preview: true)
        }
        #expect(linked.frames.first?.time == 36000)
        #expect(linked.omittedEvidence)
    }

    @Test func partialScanCoversWholeCallInTimeOrderAndReportsAccurateCoverage() async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        let store = try DatabaseStore(paths, readOnly: false)
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(id,started_at_ms,ended_at_ms,source_bundle_id,transcript_revision,transcript_state,end_reason)
                    VALUES(1,1000,61000,'us.zoom.xos',3,'ready','closed');
                    INSERT INTO meeting_participants(meeting_id,display_name,invited,in_call) VALUES
                        (1,'Dana Quinn',0,1),(1,'Alex Rivera',0,1);
                    INSERT INTO transcript_chunks(meeting_id,started_at_ms,ended_at_ms,published_seq,channel,speaker_label,language,engine,text)
                    VALUES(1,1000,60000,1,'system','Speaker 1','en','whisperkit_en_turbo','A synthetic call line.');
                    """)
        }
        let writer = HEVCChunkWriter(store: store)
        let gallery = try Self.gallery()
        let schedule: [(Int64, String)] = [
            (5_000, "Dana Quinn"), (12_000, "Alex Rivera"), (19_000, "Alex Rivera"), (26_000, "Dana Quinn"),
            (33_000, "Alex Rivera"), (40_000, "Alex Rivera"), (47_000, "Dana Quinn"), (54_000, "Alex Rivera"),
        ]
        for (time, name) in schedule {
            let frame = Frame(
                timeMS: time, monotonicNS: time * 1_000_000,
                display: Display(uuid: "call_window-88", width: 960, height: 600, scale: 2),
                bundle: "us.zoom.xos", app: "Fixture", window: 88)
            let written = try await writer.appendBackgroundStill(frame: frame, image: gallery, kind: "call_window")
            let o = Observation.lines([(name, CGRect(x: 0.06, y: 0.61, width: 0.14, height: 0.04))], source: .visionOCR)
            try ReplayDriver(store: store).publish(frameID: written.id, o)
        }
        let reader = try DatabaseStore(paths)
        let complete = try await ZoomSpeakerCues.review(
            store: reader, meetingID: 1, revision: 3, scope: Scope(), label: nil, near: nil)
        #expect(complete.scanComplete)
        #expect(complete.framesPlanned == 8)
        #expect(complete.framesExamined == 8)
        #expect(complete.hints.map(\.observedAtMS) == schedule.map(\.0))

        // Advance the synthetic clock so only the first three widely spaced stills fit in the budget.
        let base = ContinuousClock.now
        let step = Mutex(0)
        let partial = try await ZoomSpeakerCues.review(
            store: reader, meetingID: 1, revision: 3, scope: Scope(), label: nil, near: nil,
            budget: .seconds(8),
            now: {
                let n = step.withLock { current -> Int in
                    let value = current
                    current += 1
                    return value
                }
                return n <= 3 ? base.advanced(by: .seconds(n)) : base.advanced(by: .seconds(9))
            },
            readCrop: nil)
        #expect(!partial.scanComplete)
        #expect(partial.framesPlanned == 8)
        #expect(partial.framesExamined == 3)
        // spreadOrder(8) visits indices 0 (5s), 7 (54s), and 3 (26s), then outputs them in time order.
        #expect(partial.hints.map(\.observedAtMS) == [5_000, 26_000, 54_000])
        #expect(partial.hints.map(\.speakerName) == ["Dana Quinn", "Dana Quinn", "Alex Rivera"])

        // Mid-frame OCR timeout must not count the unfinished frame as examined.
        try await store.pool.write { db in
            try db.execute(sql: "DELETE FROM text_observations")
        }
        let cropCalls = Mutex(0)
        let midTimeout = try await ZoomSpeakerCues.review(
            store: reader, meetingID: 1, revision: 3, scope: Scope(), label: nil, near: nil,
            budget: .seconds(8),
            now: { base },
            readCrop: { _, _ in
                let call = cropCalls.withLock { current -> Int in
                    current += 1
                    return current
                }
                if call == 1 {
                    return .completed(
                        Observation.lines(
                            [("Dana Quinn", CGRect(x: 0.06, y: 0.4, width: 0.2, height: 0.2))], source: .visionOCR))
                }
                return .timedOut
            })
        #expect(!midTimeout.scanComplete)
        #expect(midTimeout.framesPlanned == 8)
        #expect(midTimeout.framesExamined == 1)
        #expect(midTimeout.hints.map(\.observedAtMS) == [5_000])

        let unreadable = try await ZoomSpeakerCues.review(
            store: reader, meetingID: 1, revision: 3, scope: Scope(), label: nil, near: nil,
            budget: .seconds(8), now: { base }, readCrop: { _, _ in .unavailable })
        #expect(!unreadable.scanComplete && unreadable.framesPlanned == 8)
        #expect(unreadable.framesExamined == 0 && unreadable.hints.isEmpty)
    }

    @Test func blockedAndEmptyCallsReportIncompleteZeroCoverage() async throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        let store = try DatabaseStore(paths, readOnly: false)
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(id,started_at_ms,ended_at_ms,source_bundle_id,transcript_revision,transcript_state,end_reason)
                    VALUES(1,1000,21000,'us.zoom.xos',1,'ready','closed'),
                          (2,30000,50000,'com.apple.FaceTime',1,'ready','closed'),
                          (3,60000,80000,'us.zoom.xos',1,'partial','closed');
                    INSERT INTO meeting_participants(meeting_id,display_name,invited,in_call) VALUES
                        (1,'Dana Quinn',0,1),(2,'Dana Quinn',0,1),(3,'Dana Quinn',0,1);
                    INSERT INTO transcript_chunks(meeting_id,started_at_ms,ended_at_ms,published_seq,channel,speaker_label,language,engine,text)
                    VALUES(1,1000,20000,1,'system','Speaker 1','en','whisperkit_en_turbo','No stills saved.'),
                          (2,30000,49000,2,'system','Speaker 1','en','whisperkit_en_turbo','Non-Zoom call.'),
                          (3,60000,79000,3,'system','Speaker 1','en','whisperkit_en_turbo','Partial transcript.');
                    """)
        }
        let reader = try DatabaseStore(paths)
        // Eligible Zoom meeting with zero stills.
        let empty = try await ZoomSpeakerCues.review(
            store: reader, meetingID: 1, revision: 1, scope: Scope(), label: nil, near: nil)
        #expect(!empty.scanComplete && empty.framesPlanned == 0 && empty.framesExamined == 0 && empty.hints.isEmpty)

        // Blocked by non-Zoom app or non-ready transcript state.
        for blockedID: Int64 in [2, 3] {
            let review = try await ZoomSpeakerCues.review(
                store: reader, meetingID: blockedID, revision: 1, scope: Scope(), label: nil, near: nil)
            #expect(
                !review.scanComplete && review.framesPlanned == 0 && review.framesExamined == 0 && review.hints.isEmpty)
        }

        // Add a valid still to meeting 1, then block it with an active call.
        let writer = HEVCChunkWriter(store: store)
        let frame = Frame(
            timeMS: 5_000, monotonicNS: 5_000_000_000,
            display: Display(uuid: "call_window-89", width: 960, height: 600, scale: 2),
            bundle: "us.zoom.xos", app: "Fixture", window: 89)
        let written = try await writer.appendBackgroundStill(frame: frame, image: try Self.gallery())
        try ReplayDriver(store: store).publish(
            frameID: written.id,
            Observation.lines([("Dana Quinn", CGRect(x: 0.06, y: 0.61, width: 0.14, height: 0.04))], source: .visionOCR)
        )
        let unblocked = try await ZoomSpeakerCues.review(
            store: reader, meetingID: 1, revision: 1, scope: Scope(), label: nil, near: nil)
        #expect(unblocked.scanComplete && unblocked.framesPlanned == 1 && unblocked.framesExamined == 1)

        try await store.pool.write { db in
            try db.execute(sql: "INSERT INTO meetings(id,started_at_ms) VALUES(4,90000)")
        }
        let blockedByOpenCall = try await ZoomSpeakerCues.review(
            store: reader, meetingID: 1, revision: 1, scope: Scope(), label: nil, near: nil)
        #expect(
            !blockedByOpenCall.scanComplete && blockedByOpenCall.framesPlanned == 0
                && blockedByOpenCall.framesExamined == 0 && blockedByOpenCall.hints.isEmpty)
    }

}
