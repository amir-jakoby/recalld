import AppKit
import Foundation
import RecalldCapture
import RecalldMedia
import Synchronization
import Testing

@testable import RecalldUI

@MainActor
struct MeetingTests {
    static let text = "שלום ה-deploy ready"

    static func pack(_ records: [[UInt32]]) -> Data {
        var data = Data()
        for value in records.joined() { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }

    @Test func wordTimingBlobDecodesPackedLittleEndianRecords() {
        // [utf8_start, utf8_len, start_ms, end_ms]. Hebrew letters are two bytes each.
        let blob = Self.pack([[0, 8, 0, 400], [9, 9, 450, 1200], [19, 5, 1300, 1800]])
        #expect(blob.count == 48)
        #expect(Array(blob[0..<16]) == [0, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0x90, 0x01, 0, 0])
        let words = MeetingPlaybackController.decodeWordTimings(blob, text: Self.text)
        #expect(
            words == [
                WordTiming(utf8Start: 0, utf8Length: 8, startMS: 0, endMS: 400),
                WordTiming(utf8Start: 9, utf8Length: 9, startMS: 450, endMS: 1200),
                WordTiming(utf8Start: 19, utf8Length: 5, startMS: 1300, endMS: 1800),
            ])
        #expect(words.map { Self.text.utf8Slice($0.utf8Range) } == ["שלום", "ה-deploy", "ready"])
        #expect(MeetingPlaybackController.encodeWordTimings(words) == blob)
    }

    @Test func damagedWordTimingRecordsAreDropped() {
        let blob =
            Self.pack([
                [1, 4, 0, 100],  // starts inside a two-byte scalar
                [19, 50, 0, 100],  // runs past the text
                [9, 0, 0, 100],  // empty
                [9, 9, 500, 400],  // ends before it starts
                [19, 5, 1300, 1800],
            ]) + Data([1, 2, 3, 4, 5])  // a trailing partial record
        let words = MeetingPlaybackController.decodeWordTimings(blob, text: Self.text)
        #expect(words == [WordTiming(utf8Start: 19, utf8Length: 5, startMS: 1300, endMS: 1800)])
        #expect(MeetingPlaybackController.decodeWordTimings(Data(), text: Self.text).isEmpty)
        #expect(MeetingPlaybackController.decodeWordTimings(Data([1, 2, 3]), text: Self.text).isEmpty)
    }

    static func chunk(
        _ id: Int64, segment: Int64?, offset: Int64, start: Int64, channel: String, language: String, text: String
    )
        -> TranscriptChunk
    {
        TranscriptChunk(
            id: id, audioSegmentID: segment, audioOffsetMS: offset, startMS: start, endMS: start + 4000,
            channel: channel, language: language,
            engine: language == "en" ? "whisperkit_en_turbo" : "whisperkit_ivrit_turbo", text: text,
            words: HUDFixture.spread(text, durationMS: 4000))
    }

    static let meeting = MeetingDetail(
        id: 1, title: "Release sync", startMS: 1_000_000, endMS: 1_060_000,
        tracks: [
            AudioTrack(
                id: 1, channel: "mic", file: URL(filePath: "/fixture/mic.m4a"), startMS: 1_000_000, endMS: 1_060_000),
            AudioTrack(
                id: 2, channel: "system", file: URL(filePath: "/fixture/system.m4a"), startMS: 1_005_000,
                endMS: 1_060_000),
            // Pruned by retention: it keeps its lane but cannot play.
            AudioTrack(id: 3, channel: "system", file: nil, startMS: 1_000_000, endMS: 1_005_000),
        ],
        chunks: [
            chunk(
                1, segment: 2, offset: 5000, start: 1_010_000, channel: "system", language: "en",
                text: "Let's deploy the compiler"),
            chunk(2, segment: 1, offset: 20_000, start: 1_020_000, channel: "mic", language: "he", text: "שלום לכולם"),
            chunk(
                3, segment: 2, offset: 25_000, start: 1_030_000, channel: "system", language: "he-en",
                text: "מעדכנים את ה-deploy 🚀"),
        ])

    @Test func aWordResolvesToItsFileOffsetAndWallClockInstant() {
        let chunk = Self.meeting.chunks[2]
        let word = chunk.words[2]
        #expect(chunk.text.utf8Slice(word.utf8Range) == "ה-deploy")
        let target = MeetingPlaybackController.syncTarget(chunk: chunk, word: word)
        // File clock: audio_offset_ms + start_ms. Wall clock: chunk start + start_ms.
        #expect(target.audioSegmentID == 2)
        #expect(target.fileOffsetMS == 25_000 + word.startMS)
        #expect(target.wallMS == 1_030_000 + word.startMS)
        #expect(word.startMS > 0)
    }

    @Test func separateFilesFollowOneClock() {
        final class Bench {
            var clock = 100.0
            var players: [String: FakePlayer] = [:]
        }
        let bench = Bench()
        let controller = MeetingPlaybackController(
            meeting: Self.meeting,
            makePlayer: { url in
                let player = FakePlayer(duration: url.lastPathComponent == "mic.m4a" ? 60 : 55)
                bench.players[url.lastPathComponent] = player
                return player
            }, now: { bench.clock })
        defer { controller.stop() }
        var ticks: [Int64] = []
        controller.onTick = { ticks.append($0) }
        #expect(controller.hasAudio && !controller.isPlaying)

        controller.seek(toWallMS: 1_020_000)
        // Seeking while paused opens no audio file.
        #expect(bench.players.isEmpty && ticks == [1_020_000])
        controller.play()
        let mic = bench.players["mic.m4a"]!
        let system = bench.players["system.m4a"]!
        // Both files start on the same device tick, each at its own offset.
        #expect(mic.isPlaying && system.isPlaying)
        #expect(mic.currentTime == 20 && system.currentTime == 15)
        #expect(mic.delays == [0.03] && system.delays == [0.03])

        bench.clock += 2.03
        #expect(controller.positionMS == 1_022_000)
        // The fakes never advance on their own, so the tick finds them two seconds behind.
        controller.tick()
        #expect(mic.currentTime == 22 && system.currentTime == 17)
        #expect(ticks.last == 1_022_000)

        controller.setRate(1.5)
        #expect(mic.rate == 1.5 && system.rate == 1.5)
        bench.clock += 2
        #expect(controller.positionMS == 1_025_000)
        controller.setRate(3)
        #expect(controller.rate == 1.5)

        controller.skip(byMS: -MeetingPlaybackController.skipMS)
        #expect(controller.positionMS == 1_015_000)
        #expect(mic.currentTime == 15 && system.currentTime == 10)
        controller.skip(byMS: MeetingPlaybackController.skipMS)
        #expect(controller.positionMS == 1_025_000)

        // Before the system file begins only the mic plays.
        controller.seek(toWallMS: 1_002_000)
        #expect(mic.isPlaying && mic.currentTime == 2 && !system.isPlaying)
        controller.pause()
        #expect(!mic.isPlaying && !controller.isPlaying && controller.positionMS == 1_002_000)

        // Playback stops at the end, and play starts over from the beginning.
        controller.seek(toWallMS: 1_059_900)
        controller.play()
        bench.clock += 1
        controller.tick()
        #expect(!controller.isPlaying && controller.positionMS == 1_060_000)
        controller.play()
        #expect(controller.positionMS == 1_000_000 && mic.currentTime == 0)
        #expect(MeetingPlaybackController.rates == [1, 1.25, 1.5, 2])
    }

    @Test func theSpokenWordFollowsThePosition() {
        let controller = MeetingPlaybackController(meeting: Self.meeting, makePlayer: { _ in FakePlayer(duration: 60) })
        let words = Self.meeting.chunks[1].words
        let inside = 1_020_000 + words[1].startMS + 1
        #expect(controller.word(at: inside).map { [$0.chunk, $0.word] } == [1, 1])
        #expect(controller.word(at: 1_020_000).map { [$0.chunk, $0.word] } == [1, 0])
        #expect(controller.word(at: 1_015_000) == nil)
    }

    @Test func transcriptLaysOutHebrewRightToLeftAndEnglishLeftToRight() throws {
        let layout = TranscriptLayout(Self.meeting.chunks)
        let directions = layout.ranges.map { range in
            (layout.text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle)?
                .baseWritingDirection
        }
        #expect(directions == [.leftToRight, .rightToLeft, .rightToLeft])
        let alignments = layout.ranges.map { range in
            (layout.text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle)?
                .alignment
        }
        #expect(alignments == [.left, .right, .right])
        let string = layout.text.string
        // English turns place the speaker flush left; Hebrew/Hebrish turns mirror the header to the right edge.
        let headerAlignments = layout.cards.map { range in
            (layout.text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle)?
                .alignment
        }
        #expect(headerAlignments == [.left, .right, .right])
        #expect(string.contains("System"))
        #expect(string.contains("Me"))
        #expect(Self.meeting.chunks.map(\.direction) == [.leftToRight, .rightToLeft, .rightToLeft])
        // Without a language tag the first strong character decides.
        #expect(
            Self.chunk(9, segment: nil, offset: 0, start: 0, channel: "mic", language: "", text: "שלום world").direction
                == .rightToLeft)
        #expect(
            Self.chunk(9, segment: nil, offset: 0, start: 0, channel: "mic", language: "", text: "world שלום").direction
                == .leftToRight)

        // A click on a character finds its utterance and word.
        let hebrish = layout.ranges[2]
        let deploy = try #require(layout.range(of: WordRef(chunk: 2, word: 2)))
        #expect((string as NSString).substring(with: deploy) == "ה-deploy")
        #expect(NSLocationInRange(deploy.location, hebrish))
        let hit = try #require(layout.hit(utf16: deploy.location + 3))
        #expect(hit.chunk == 2 && hit.word == 2)
        // The space after a word belongs to the word before it.
        #expect(layout.hit(utf16: NSMaxRange(deploy))?.word == 2)
        // Badge lines are not clickable words.
        #expect(layout.hit(utf16: 0) == nil)
        #expect(layout.range(of: WordRef(chunk: 5, word: 0)) == nil)
    }

    /// The flow behind a click on a transcript word: audio seeks on its file clock and the
    /// viewer shows the frame that was on screen at that instant.
    @Test func clickingAWordSeeksAudioAndJumpsToTheExactFrame() async throws {
        let data = FakeData()
        // One frame every two seconds from the start of the meeting.
        let moments = movieMoments(30, startMS: 1_000_000)
        data.state.withLock {
            $0.moments = moments
            $0.meetings[1] = Self.meeting
            $0.pages["deploy"] = SearchPage(results: [
                HUDResult(id: "t3", kind: .meeting(meetingID: 1, chunkID: 3), appName: "Meeting", timeMS: 1_030_000)
            ])
        }
        var players: [FakePlayer] = []
        try await withModel(data) { model in
            model.makePlayer = { _ in
                let player = FakePlayer(duration: 60)
                players.append(player)
                return player
            }
            model.setQuery("deploy")
            await model.searchTask?.value
            await model.meetingTask?.value
            try await eventually { model.currentMoment != nil && model.windowTask == nil }
            let playback = try #require(model.playback)
            #expect(model.meeting?.id == 1 && model.selectedChunk == 2)
            // Opening lands on the matched utterance: audio position and frame agree.
            #expect(playback.positionMS == 1_030_000)
            #expect(model.currentMoment?.timeMS == 1_030_000)

            let chunk = Self.meeting.chunks[1]
            let word = chunk.words[1]
            model.seekWord(chunk: 1, word: 1)
            let target = try #require(model.lastSync)
            #expect(target.audioSegmentID == 1)
            #expect(target.fileOffsetMS == chunk.audioOffsetMS + word.startMS)
            #expect(target.wallMS == chunk.startMS + word.startMS)
            #expect(playback.positionMS == target.wallMS)
            #expect(model.playheadMS == target.wallMS)
            // The frame on screen at that instant is the last one captured at or before it.
            let expected = try #require(moments.last { $0.timeMS <= target.wallMS })
            #expect(model.currentMoment?.id == expected.id)
            #expect(expected.timeMS <= target.wallMS && target.wallMS < expected.timeMS + 2000)
            #expect(model.activeWord == WordRef(chunk: 1, word: 1))

            // Space plays and pauses once the selection, not the caret, has focus.
            #expect(model.handle(.down))
            #expect(model.handle(.space))
            #expect(playback.isPlaying && players.count == 2)
            // The mic file plays from the word's offset on its own clock.
            #expect(players.contains { abs($0.currentTime - Double(target.fileOffsetMS) / 1000) < 0.001 })
            #expect(model.handle(.space))
            #expect(!playback.isPlaying)

            // Scrubbing the timeline inside the meeting moves the audio with it.
            model.scrub(to: 1_041_000, direction: 1)
            #expect(playback.positionMS == 1_041_000)
            #expect(model.currentMoment?.timeMS == 1_040_000)
            // Typing takes the keys back: Space is a character again.
            model.setQuery("deploy ")
            #expect(!model.handle(.space))
        }
    }

    @Test func languageSwitchReachesCapture() async throws {
        final class Recorder: HUDCaptureControlling {
            let liveFrames = LiveFrameRing()
            let modes = Mutex<[MeetingLanguageMode]>([])
            let fails = Mutex(false)
            func setMeetingLanguage(_ mode: MeetingLanguageMode) async throws {
                if fails.withLock({ $0 }) { throw TestError.unavailable }
                modes.withLock { $0.append(mode) }
            }
        }
        let capture = Recorder()
        let model = HUDViewModel(data: FakeData(), capture: capture)
        var reported: [MeetingLanguageMode] = []
        model.onMeetingLanguage = { reported.append($0) }
        #expect(model.meetingLanguage == .auto)
        model.setMeetingLanguage(.he)
        await model.languageTask?.value
        #expect(capture.modes.withLock { $0 } == [.he])
        #expect(model.meetingLanguage == .he && reported == [.he])
        #expect(model.toast == "Transcribing as Hebrew / Hebrish")
        // A refused switch leaves the shown mode unchanged.
        capture.fails.withLock { $0 = true }
        model.setMeetingLanguage(.en)
        await model.languageTask?.value
        #expect(model.meetingLanguage == .he && reported == [.he])
        #expect(model.toast == "Meeting language unavailable")
        model.deactivate()
        #expect(HUDViewModel.languageTitles == [.auto: "Auto EN/HE", .he: "Hebrew / Hebrish", .en: "English"])
    }

    @Test func layoutModesShortClipFilterAndTranscribeNowWork() async throws {
        final class Recorder: HUDCaptureControlling {
            let liveFrames = LiveFrameRing()
            let transcribed = Mutex<[Int64]>([])
            func setMeetingLanguage(_ mode: MeetingLanguageMode) async throws {}
            func transcribeMeetingNow(_ meetingID: Int64) async throws {
                transcribed.withLock { $0.append(meetingID) }
            }
        }
        let data = FakeData()
        let meeting = MeetingDetail(
            id: 42, title: "Daily", startMS: 1_000_000, endMS: 1_360_000,
            tracks: [
                AudioTrack(
                    id: 1, channel: "system", file: URL(filePath: "/fixture/sys.m4a"),
                    startMS: 1_000_000, endMS: 1_360_000)
            ],
            chunks: [],
            participants: ["Alex Rivera", "Sam Chen"],
            visualMoments: [
                MeetingVisualMoment(id: 101, timeMS: 1_010_000, appName: "Zoom", title: "Daily")
            ])
        data.state.withLock {
            $0.meetings[42] = meeting
            $0.moments = [Moment(id: 101, timeMS: 1_010_000, segmentID: 1)]
            $0.recents = [
                HUDResult(
                    id: "m1", kind: .meeting(meetingID: 1, chunkID: nil), appName: "Zoom",
                    title: "Quick Test", timeMS: 2_000_000, durationMS: 12_000),
                HUDResult(
                    id: "m42", kind: .meeting(meetingID: 42, chunkID: nil), appName: "Zoom",
                    title: "Daily", timeMS: 1_000_000, durationMS: 360_000, participantCount: 4),
            ]
        }
        let capture = Recorder()
        let model = HUDViewModel(data: data, capture: capture)
        defer { model.deactivate() }
        model.activate()
        await model.searchTask?.value
        // Short (<30s) meeting clip is hidden by default in recent view; auto-selection lands on Daily.
        #expect(model.hiddenShortClipCount == 1)
        #expect(model.visibleResultIndices == [1])
        #expect(model.selectedResult == 1)
        await model.meetingTask?.value
        #expect(model.meeting?.id == 42)
        #expect(model.meeting?.participants == ["Alex Rivera", "Sam Chen"])

        model.setHideShortClips(false)
        #expect(model.visibleResultIndices == [0, 1])

        model.setLayoutMode(.transcript)
        #expect(model.layoutMode == .transcript)
        #expect(model.handle(.toggleSidebar))
        #expect(model.sidebarCollapsed)

        var dismissed = 0
        model.onDismiss = { _ in dismissed += 1 }
        #expect(model.handle(.toggleFullScreen))
        #expect(model.isFullScreen)
        // First Escape exits full screen without dismissing the HUD; second dismisses.
        #expect(model.handle(.escape))
        #expect(!model.isFullScreen && dismissed == 0)
        #expect(model.handle(.escape))
        #expect(dismissed == 1)

        model.transcribeCurrentMeeting()
        try await eventually { capture.transcribed.withLock { $0 } == [42] }
        #expect(model.transcribingMeetingID == 42)
    }
}
