import AVFAudio
import AppKit
import CoreGraphics
import Foundation
import GRDB
import RecalldCore
import RecalldMedia
import RecalldReplay
import RecalldTestKit
import Testing

@testable import RecalldUI

/// The fixture path end to end: synthetic pictures through the real chunk writer, the real
/// archive reads and the real decoder. Nothing here captures, prompts or plays sound.
@MainActor
struct FixtureTests {
    func withArchive<T>(
        _ store: DatabaseStore, _ body: @MainActor (HUDViewModel, HUDArchive) async throws -> T
    ) async throws -> T {
        let archive = HUDArchive(store: store)
        let model = HUDViewModel(data: archive, capture: DetachedCapture())
        let pasteboard = NSPasteboard.withUniqueName()
        model.pasteboard = pasteboard
        defer {
            model.deactivate()
            pasteboard.releaseGlobally()
        }
        return try await body(model, archive)
    }

    /// Types `query` and waits until the first result's own frame is on screen, exact, with its text.
    func find(_ query: String, in model: HUDViewModel) async throws -> HUDResult {
        model.setQuery(query)
        await model.searchTask?.value
        let result = try #require(model.results.first)
        guard case .screen(let frame) = result.kind else { return result }
        try await eventually {
            model.currentMoment?.id == frame && model.context?.frameID == frame && model.display?.frameID == frame
                && model.display?.fidelity == .exact
        }
        return result
    }

    @Test(arguments: [
        ("terminal-compiler-error", "error[E0382]"), ("hebrew-english-terminal", "שלום"),
        ("hebrish-slack-ocr", "ה-deploy"), ("dual-display-retina", "mixed DPI"),
    ])
    func aReplayFixtureBecomesFramesThatDecodeAtCaptureResolution(name: String, query: String) async throws {
        let store = try scratchStore()
        #expect(try await HUDFixture.isEmpty(store))
        let events = try Fixtures.load(name)
        try await HUDFixture.install(events, into: store)
        #expect(try await !HUDFixture.isEmpty(store))
        var sizes: [CGSize] = []
        for case .frame(let frame, _) in events {
            sizes.append(CGSize(width: frame.display.width, height: frame.display.height))
        }
        try await withArchive(store) { model, archive in
            let window = try await archive.moments(around: .latest, radius: 10)
            #expect(window.moments.count == sizes.count && window.reachedStart && window.reachedEnd)
            _ = try await find(query, in: model)
            // The picture is the frame itself, at the size it was captured.
            let image = try #require(model.display?.image)
            #expect(sizes.contains(CGSize(width: image.width, height: image.height)))
            // Boxes sit on the lines that hold the match.
            #expect(!model.overlay.lines.isEmpty && !model.overlay.matched.isEmpty)
            #expect(model.handle(.copy))
            #expect(model.pasteboard.string(forType: .string)?.contains(query) == true)
        }
    }

    @Test func skippedDuplicateFrameInheritsOCRGeometryForLiveText() async throws {
        let store = try scratchStore()
        let events = try Fixtures.load("hebrew-english-terminal")
        try await HUDFixture.install(events, into: store)
        // Mark the first indexed frame `done` and insert a subsequent `skipped` visual duplicate
        // in the same segment with zero direct `text_observations`.
        let skippedID: Int64 = try await store.pool.write { db in
            let donor = try #require(
                try Row.fetchOne(
                    db,
                    sql: """
                        SELECT id, segment_id, display_id, media_chunk_id, captured_at_ms, monotonic_ns,
                               pixel_width, pixel_height, scale_factor
                        FROM frames ORDER BY id DESC LIMIT 1
                        """))
            let donorID: Int64 = donor["id"]
            try db.execute(sql: "UPDATE frames SET ocr_status='done' WHERE id=?", arguments: [donorID])
            try db.execute(
                sql: """
                    INSERT INTO frames(
                        segment_id, display_id, media_chunk_id, captured_at_ms, monotonic_ns,
                        pixel_width, pixel_height, scale_factor, ocr_status, capture_kind)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, 'skipped', 'display')
                    """,
                arguments: [
                    donor["segment_id"], donor["display_id"], donor["media_chunk_id"],
                    (donor["captured_at_ms"] as Int64) + 2_000,
                    (donor["monotonic_ns"] as Int64) + 2_000_000_000,
                    donor["pixel_width"], donor["pixel_height"], donor["scale_factor"],
                ])
            return db.lastInsertedRowID
        }
        let archive = HUDArchive(store: store)
        let ctx = try #require(try await archive.context(frameID: skippedID))
        let geom = try #require(ctx.geometry)
        #expect(!geom.lines.isEmpty)
        #expect(geom.body.contains("שלום"))
    }

    @Test func aFrameWithoutBoxesGetsTheLayoutItWasDrawnWith() throws {
        let display = Display(uuid: "d", width: 800, height: 500, scale: 2)
        let frame = Frame(timeMS: 0, monotonicNS: 0, display: display, bundle: "com.apple.Terminal", app: "Terminal")
        let text = "$ echo\nשלום עולם\n\nlast line"
        let screen = try FixtureScreen(frame: frame, heic: nil, observations: [Observation(.axLite, text)])
        #expect(screen.pixels.size.width == 800 && screen.pixels.size.height == 500)
        // AX text is kept, and a recognized copy with geometry joins it.
        #expect(screen.observations.map(\.source) == [.axLite, .paddleOCRHe])
        let lines = try #require(screen.observations.last?.lines)
        #expect(
            lines.map { text.utf8Slice(Int($0.start)..<Int($0.start + $0.length)) } == [
                "$ echo", "שלום עולם", "last line",
            ])
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let rects = lines.map { FrameGeometry.rect(for: $0, in: unit, flipped: true) }
        try #require(rects.count == 3)
        for rect in rects { #expect(unit.contains(rect) && rect.width > 0 && rect.height > 0) }
        // English hangs from the left margin, Hebrew from the right one.
        #expect(rects[0].minX < 0.1 && rects[1].maxX > 0.9 && rects[1].minX > 0.5)
        // The blank line still takes its row.
        #expect(rects[0].maxY <= rects[1].minY && rects[2].minY - rects[1].minY > 1.5 * (rects[1].minY - rects[0].minY))
    }

    @Test func spreadTimingsCoverEveryWordInOrder() {
        let text = "מעדכנים את ה-deploy 🚀"
        let words = HUDFixture.spread(text, durationMS: 12_000)
        #expect(
            words.compactMap { text.utf8Slice($0.utf8Start..<($0.utf8Start + $0.utf8Length)) } == [
                "מעדכנים", "את", "ה-deploy", "🚀",
            ])
        #expect(words.first?.startMS == 0 && (words.last?.endMS ?? 0) <= 12_000)
        for (word, next) in zip(words, words.dropFirst()) {
            #expect(word.startMS < word.endMS && word.endMS <= next.startMS)
        }
        #expect(HUDFixture.spread("  ", durationMS: 1000).isEmpty && HUDFixture.spread("a", durationMS: 0).isEmpty)
        // The blob round-trips through the archive's 16-byte records.
        let blob = MeetingPlaybackController.encodeWordTimings(words)
        #expect(blob.count == words.count * 16)
        #expect(MeetingPlaybackController.decodeWordTimings(blob, text: text) == words)
    }

    @Test func findEverywhereTreatsHandlesAndLinksAsTextAcrossScreensAndSpeech() async throws {
        let store = try scratchStore()
        let start = Timestamp.now - 180_000
        let link = "recalld://meeting/2?t=501"
        let frame = Frame(
            timeMS: start, monotonicNS: 1_000_000_000,
            display: Display(uuid: "demo", width: 1280, height: 720, scale: 1),
            bundle: "example.terminal", app: "Test", title: "Shell")
        try ReplayDriver(store: store).ingest([
            .frame(frame: frame), .observation(frame: 0, value: Observation(.visionOCR, "@raven \(link)")),
            .meeting(start: start, end: start + 30_000, title: "Test", bundle: "example.call"),
            .audio(chunk: AudioChunk(startMS: start, endMS: start + 1000, channel: "system", path: "one.m4a")),
            .transcript(value: Transcript("raven", language: "en", speaker: "Guest")),
            .audio(chunk: AudioChunk(startMS: start + 1000, endMS: start + 2000, channel: "mic", path: "two.m4a")),
            .transcript(value: Transcript("@raven \(link)", language: "en", speaker: "Local")),
            .audio(chunk: AudioChunk(startMS: start + 2000, endMS: start + 3000, channel: "mic", path: "three.m4a")),
            .transcript(value: Transcript("@raven \(link)", language: "en", speaker: "Local")),
        ])
        try await withArchive(store) { model, _ in
            for query in ["@raven", link] {
                #expect(model.findEverywhere(query))
                await model.searchTask?.value
                #expect(!model.isLinkQuery)
                #expect(model.results.map(\.id) == ["t3", "t2", "o4"])
            }
            model.setQuery("recalld://frame/3")
            #expect(model.isLinkQuery)
        }
    }

    @Test func aMeetingFixtureGetsAudioFilesAndWordTimings() async throws {
        let store = try scratchStore()
        try await HUDFixture.install(Fixtures.load("bilingual-meeting"), into: store)
        try await withArchive(store) { model, archive in
            model.setSource(.meetings)
            model.setQuery("שלום")
            await model.searchTask?.value
            let result = try #require(model.results.first)
            guard case .meeting(let id, _) = result.kind else {
                Issue.record("expected a meeting result")
                return
            }
            let meeting = try #require(try await archive.meeting(id: id))
            #expect(meeting.title == "Bilingual demo" && meeting.tracks.count == 3 && meeting.chunks.count == 3)
            #expect(meeting.tracks.map(\.channel) == ["system", "mic", "system"])
            for track in meeting.tracks {
                // Real AAC files of the declared length, readable without any permission.
                let audio = try AVAudioFile(forReading: try #require(track.file))
                let seconds = Double(audio.length) / audio.fileFormat.sampleRate
                #expect(abs(seconds - Double(track.endMS - track.startMS) / 1000) < 0.2)
            }
            #expect(meeting.chunks.map(\.direction) == [.leftToRight, .rightToLeft, .rightToLeft])
            #expect(meeting.chunks.map(\.words.count) == [4, 2, 4])
            // The model opened the player on the matching utterance.
            try await eventually { model.meeting?.id == id && model.playback != nil }
            #expect(model.selectedChunk == 1)
        }
    }

    @Test func theDemoArchiveIsABilingualMorningWithAMeetingAndAGap() async throws {
        let store = try scratchStore()
        let now: Int64 = 1_800_000_000_000
        try await HUDFixture.installDemo(into: store, nowMS: now)
        try await withArchive(store) { model, archive in
            model.now = { now }
            // The timeline carries app segments, the paused stretch and the meeting.
            let day = try await archive.timeline((now - 10_000_000)...now)
            #expect(day.gaps == [TimelineGap(startMS: now - 8_400_000, endMS: now - 6_600_000, reason: "user_paused")])
            #expect(day.meetings.map(\.title) == ["Release sync"])
            #expect(Set(day.segments.map(\.appName)) == ["Terminal", "Code", "Slack", "Safari", "zoom.us"])
            #expect(day.bounds?.lowerBound == now - 9_600_000)

            // Opening shows the newest moment, and the three flagship queries each land on a picture.
            model.activate()
            await model.searchTask?.value
            #expect(model.results.first?.appName == "Code")
            for (query, app) in [("error[E0382]", "Code"), ("שלום", "Terminal"), ("ה-deploy", "Code")] {
                // Newest first: each term also appears in older scenes.
                let result = try await find(query, in: model)
                #expect(result.appName == app && model.results.count > 1)
                let image = try #require(model.display?.image)
                #expect(image.width == 1600 && image.height == 1000)
                #expect(!model.overlay.matched.isEmpty)
                #expect(model.handle(.copy))
                #expect(model.lastCopy?.source == .axLite && model.lastCopy?.text.contains(query) == true)
            }

            // The address of the page is reopened, never guessed.
            #expect(try await find("Announce in", in: model).appName == "Safari")
            #expect(model.context?.url == "https://docs.example.test/deploy/checklist")
            var opened: [URL] = []
            model.open = {
                opened.append($0)
                return true
            }
            #expect(model.handle(.open))
            #expect(opened.map(\.absoluteString) == ["https://docs.example.test/deploy/checklist"])

            // Inside the paused stretch there is nothing to show.
            model.setQuery("")
            await model.searchTask?.value
            model.timelineVisible((now - 10_000_000)...now)
            await model.timelineTask?.value
            model.jump(toTime: now - 7_000_000)
            try await eventually { model.captureOff == "user paused" }
            #expect(model.display == nil)
        }
    }

    @Test func aWordInTheDemoMeetingSeeksBothLanesAndTheFrameOnScreen() async throws {
        let store = try scratchStore()
        let now: Int64 = 1_800_000_000_000
        try await HUDFixture.installDemo(into: store, nowMS: now)
        try await withArchive(store) { model, _ in
            var players: [URL: FakePlayer] = [:]
            model.makePlayer = { url in
                let player = FakePlayer(duration: 66)
                players[url] = player
                return player
            }
            model.setQuery("smoke checks passed")
            model.setSource(.meetings)
            await model.searchTask?.value
            #expect(model.results.count == 1 && model.results.first?.badge.isEmpty == false)
            try await eventually { model.meeting != nil && model.playback != nil }
            let meeting = try #require(model.meeting)
            let start = now - 3_600_000
            #expect(meeting.title == "Release sync" && meeting.startMS == start && meeting.endMS == start + 66_000)
            let sources = try await ClipArchive(store: store).choices(
                in: start..<(start + 30_000), preferredMeeting: meeting.id)
            #expect(sources.map(\.window) == [true, false])
            #expect(sources.first?.frameCount == 5)
            #expect(sources.allSatisfy { $0.frameCount > 0 && $0.hasTranscript && $0.channels == ["mic", "system"] })
            // Two overlapping lanes: the microphone, and system audio that began 300 ms later.
            #expect(meeting.tracks.map(\.channel) == ["mic", "system"])
            #expect(meeting.tracks.map(\.startMS) == [start, start + 300])
            #expect(meeting.chunks.count == 9 && meeting.chunks.allSatisfy { !$0.words.isEmpty })
            #expect(Set(meeting.chunks.map(\.direction)) == [.leftToRight, .rightToLeft])

            // "מה הסטטוס של ה-deploy ל-staging?" on the system lane: click "ה-deploy".
            let chunk = try #require(meeting.chunks.firstIndex { $0.text.contains("הסטטוס") })
            let spoken = meeting.chunks[chunk]
            let word = try #require(
                spoken.words.firstIndex {
                    spoken.text.utf8Slice($0.utf8Start..<($0.utf8Start + $0.utf8Length)) == "ה-deploy"
                })
            model.seekWord(chunk: chunk, word: word)
            let wall = start + 25_500 + spoken.words[word].startMS
            #expect(model.lastSync?.wallMS == wall && model.playheadMS == wall && model.selectedChunk == chunk)
            #expect(model.lastSync?.fileOffsetMS == wall - (start + 300))
            // Reading a transcript and seeking while paused open no audio file.
            #expect(players.isEmpty)
            // And the viewer shows what was on screen while that word was spoken.
            try await eventually {
                model.display?.fidelity == .exact && model.context?.frameID == model.currentMoment?.id
            }
            let moment = try #require(model.currentMoment)
            #expect(moment.timeMS <= wall && wall - moment.timeMS < 3000)
            #expect(model.context?.appName == "zoom.us")
            #expect(model.display?.image?.width == 1600)

            // Space plays once a meeting is open, even with a query in the field. Each file is
            // seated at the same instant on its own clock.
            #expect(model.handle(.space))
            for track in meeting.tracks {
                let file = try #require(track.file)
                let player = try #require(players[file])
                #expect(player.isPlaying && abs(player.currentTime - Double(wall - track.startMS) / 1000) < 0.001)
            }
            #expect(model.handle(.space))
            #expect(players.values.allSatisfy { !$0.isPlaying })
        }
    }

    @Test func backgroundCallWindowStillsStayIsolatedFromDisplayTimelineAndSwitchInMeetingView() async throws {
        let store = try scratchStore()
        let now: Int64 = 1_800_000_000_000
        // This test injects a single custom window with known geometry and timestamp.
        try await HUDFixture.installDemo(into: store, nowMS: now, includeCallWindow: false)
        let start = now - 3_600_000
        let writer = HEVCChunkWriter(store: store)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(
            CGContext(
                data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 320 * 4,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 0.12, green: 0.24, blue: 0.42, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        let image = try #require(ctx.makeImage())

        let callFrame = Frame(
            timeMS: start + 12_000, monotonicNS: 12_000_000_000,
            display: Display(uuid: "call-window-999", width: 320, height: 180, scale: 1),
            bundle: "us.zoom.xos", app: "Zoom", title: "Release sync — Shared Slides", window: 999)
        let written = try await writer.appendBackgroundStill(frame: callFrame, image: image, hebrewHint: false)
        try await writer.seal()

        let kind = try await store.pool.read { db in
            try String.fetchOne(db, sql: "SELECT capture_kind FROM frames WHERE id = ?", arguments: [written.id])
        }
        #expect(kind == "call_window")

        try await withArchive(store) { model, archive in
            // Normal display scrubbing and timeline do not include background call_window stills.
            let window = try await archive.moments(around: .time(start + 12_000), radius: 20)
            #expect(!window.moments.contains { $0.id == written.id })

            // Jumping directly to the call_window frame ID works and decodes its HEIC still.
            let direct = try await archive.moments(around: .frame(written.id), radius: 2)
            #expect(direct.moments.contains { $0.id == written.id })

            let meetings = try await store.pool.read { db in
                try Int64.fetchAll(db, sql: "SELECT id FROM meetings ORDER BY id")
            }
            let meetingID = try #require(meetings.first)
            let detail = try #require(try await archive.meeting(id: meetingID))
            #expect(detail.callWindowMoments.map(\.id) == [written.id])
            #expect(!detail.visualMoments.contains { $0.id == written.id })

            // Default visual source is Both: foreground display AND background call window load together.
            model.setSource(.meetings)
            await model.searchTask?.value
            try await eventually {
                model.meeting?.id == meetingID && model.companionMoment?.id == written.id
                    && model.companionDisplay?.image?.width == 320 && model.display?.image != nil
            }
            #expect(model.meetingVisualSource == .both)
            #expect(model.hasCompanionWindow)
            #expect(model.showsDualWindows)

            // HUDContentView renders BOTH windows visibly and non-overlapping when Both mode is active.
            let view = HUDContentView(model: model)
            view.frame = CGRect(x: 0, y: 0, width: 1280, height: 780)
            view.layoutSubtreeIfNeeded()
            #expect(!view.frameView.isHidden)
            #expect(!view.companionFrameView.isHidden)
            #expect(view.frameView.frame.width > 100 && view.frameView.frame.height > 100)
            #expect(view.companionFrameView.frame.width > 100 && view.companionFrameView.frame.height > 100)
            #expect(!view.frameView.frame.intersects(view.companionFrameView.frame))

            // Switching to My Screen hides the companion pane and reveals the clickable PiP switcher!
            model.setMeetingVisualSource(.myScreen)
            view.apply(.layout)
            view.layoutSubtreeIfNeeded()
            #expect(!model.showsDualWindows)
            #expect(view.companionFrameView.isHidden)
            #expect(!view.pipSwitcher.isHidden)
            #expect(model.otherPanePreview?.target == .callWindow)

            // Clicking the PiP switcher jumps to Call Window and updates PiP to point back to My Screen.
            view.pipSwitcher.onSwap?()
            try await eventually {
                model.currentMoment?.id == written.id && model.display?.frameID == written.id
                    && model.display?.image?.width == 320
            }
            view.apply(.layout)
            view.layoutSubtreeIfNeeded()
            #expect(!view.pipSwitcher.isHidden)
            #expect(model.otherPanePreview?.target == .myScreen)

            // Clicking `Both` on the PiP switcher returns cleanly to side-by-side dual windows.
            view.pipSwitcher.onShowBoth?()
            try await eventually { model.meetingVisualSource == .both && model.showsDualWindows }
            view.apply(.layout)
            view.layoutSubtreeIfNeeded()
            #expect(view.pipSwitcher.isHidden)
            #expect(!view.companionFrameView.isHidden)
        }
    }

    @Test func backgroundMeetingWindowShowsDualPaneInScreenViewWithoutAudioMeeting() async throws {
        let store = try scratchStore()
        let now: Int64 = 1_800_000_000_000
        try await HUDFixture.installDemo(into: store, nowMS: now)
        // Pick a screen frame timestamp well outside the demo meeting (which starts at now - 3_600_000).
        let latestDisplay: (Int64, Int64)? = try await store.pool.read { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql:
                        "SELECT id, captured_at_ms FROM frames WHERE capture_kind='display' ORDER BY captured_at_ms DESC LIMIT 1"
                )
            else { return nil }
            return (row["id"] as Int64, row["captured_at_ms"] as Int64)
        }
        let (displayID, displayTimeMS) = try #require(latestDisplay)

        let writer = HEVCChunkWriter(store: store)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(
            CGContext(
                data: nil, width: 400, height: 240, bitsPerComponent: 8, bytesPerRow: 400 * 4,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 0.16, green: 0.36, blue: 0.62, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 240))
        let image = try #require(ctx.makeImage())

        let bgFrame = Frame(
            timeMS: displayTimeMS - 2_000, monotonicNS: 99_000_000_000,
            display: Display(uuid: "call_window-777", width: 400, height: 240, scale: 1),
            bundle: "us.zoom.xos", app: "Zoom", title: "Zoom Meeting", window: 777)
        let written = try await writer.appendBackgroundStill(frame: bgFrame, image: image, hebrewHint: false)
        try await writer.seal()

        try await withArchive(store) { model, archive in
            let companion = try await archive.companionBackgroundMoment(at: displayTimeMS, maxAgeMS: 120_000)
            #expect(companion?.id == written.id)

            model.setSource(.screen)
            await model.searchTask?.value
            try await eventually {
                model.currentMoment?.id == displayID && model.companionMoment?.id == written.id
                    && model.companionDisplay?.image?.width == 400 && model.display?.image != nil
            }
            #expect(model.meeting == nil)
            #expect(model.hasCompanionWindow)
            #expect(model.showsDualWindows)

            // Side-by-side dual pane in normal Screen View.
            let view = HUDContentView(model: model)
            view.frame = CGRect(x: 0, y: 0, width: 1280, height: 780)
            view.layoutSubtreeIfNeeded()
            #expect(!view.frameView.isHidden)
            #expect(!view.companionFrameView.isHidden)
            #expect(view.frameView.frame.maxX < view.companionFrameView.frame.minX)
        }
    }
}
