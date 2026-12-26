import AppKit
import Foundation
import RecalldCore
import RecalldReplay
import RecalldTestKit
import Testing
import UniformTypeIdentifiers

@testable import RecalldUI

@MainActor
struct ViewModelTests {
    static func screen(_ frame: Int64, _ app: String = "Terminal") -> HUDResult {
        HUDResult(id: "o\(frame)", kind: .screen(frameID: frame), appName: app, timeMS: 1_000_000 + (frame - 1) * 2000)
    }

    // MARK: Search as you type

    @Test(arguments: [("error[E0382]", "Terminal"), ("שלום", "Terminal"), ("ה-deploy", "Slack")])
    func typingFindsEnglishHebrewAndHebrish(query: String, app: String) async throws {
        let store = try scratchStore()
        let replay = ReplayDriver(store: store)
        for name in ["terminal-compiler-error", "hebrew-english-terminal", "hebrish-slack-ocr"] {
            try replay.ingest(Fixtures.load(name))
        }
        try await withModel(HUDArchive(store: store)) { model in
            // One character at a time, as a person types. Every keystroke is a new generation.
            var typed = ""
            var generations: [UInt64] = []
            for character in query {
                typed.append(character)
                model.setQuery(typed)
                generations.append(model.generation)
            }
            #expect(generations == generations.sorted() && Set(generations).count == query.count)
            await model.searchTask?.value
            let result = try #require(model.results.first)
            #expect(result.appName == app && model.selectedResult == 0 && model.mode == .substring)
            // The snippet marks the literal match, in UTF-16 units the list can draw.
            let snippet = result.snippet as NSString
            #expect(
                result.emphasis.contains {
                    snippet.substring(with: NSRange(location: $0.lowerBound, length: $0.count)) == query
                })
            guard case .screen(let frame) = result.kind else {
                Issue.record("expected a screen result")
                return
            }
            try await eventually { model.context?.frameID == frame && model.currentMoment?.id == frame }
            // ⌘C copies the verbatim line holding the match.
            #expect(model.handle(.copy))
            #expect(model.pasteboard.string(forType: .string)?.contains(query) == true)
            #expect(model.lastCopy?.kind == .match)
        }
    }

    @Test func tabSwitchesBetweenSubstringAndWords() async throws {
        let store = try scratchStore()
        try ReplayDriver(store: store).ingest(Fixtures.load("terminal-compiler-error"))
        try await withModel(HUDArchive(store: store)) { model in
            // "rrow" is inside "borrow": a substring, never a word.
            model.setQuery("rrow")
            await model.searchTask?.value
            #expect(model.results.count == 1)
            #expect(model.handle(.tab))
            #expect(model.mode == .words)
            await model.searchTask?.value
            #expect(model.results.isEmpty && model.selectedResult == nil)
            #expect(model.handle(.tab))
            await model.searchTask?.value
            #expect(model.mode == .substring && model.results.count == 1)
            // Filters search again as well.
            model.setSource(.meetings)
            await model.searchTask?.value
            #expect(model.results.isEmpty)
            #expect(model.handle(.source(.screen)))
            await model.searchTask?.value
            #expect(model.source == .screen && model.results.count == 1)
            for expected in [LanguageFilter.he, .en, .all] {
                #expect(model.handle(.cycleLanguage))
                #expect(model.language == expected)
            }
            // Whitespace is the empty query: recent history, not an error.
            model.setQuery("   ")
            await model.searchTask?.value
            #expect(!model.searchFailed && model.results.first?.appName == "Terminal")
        }
    }

    @Test func emptyQueryShowsRecentHistoryAndPagesLoadOnDemand() async throws {
        let data = FakeData()
        data.state.withLock {
            $0.moments = movieMoments(40)
            $0.recents = [Self.screen(40, "Slack"), Self.screen(10)]
            $0.pages["q"] = SearchPage(results: (1...10).map { Self.screen($0) }, nextCursor: "next")
            $0.more["next"] = SearchPage(results: (10...20).map { Self.screen($0) })
        }
        try await withModel(data) { model in
            model.activate()
            await model.searchTask?.value
            #expect(model.results.map(\.appName) == ["Slack", "Terminal"] && model.selectedResult == 0)
            try await eventually { model.currentMoment?.id == 40 }

            model.setQuery("q")
            await model.searchTask?.value
            #expect(model.results.count == 10)
            // Nearing the end of the list fetches the next page under the same query.
            for _ in 0..<3 { #expect(model.handle(.down)) }
            await model.moreTask?.value
            #expect(model.results.map(\.id) == (1...20).map { "o\($0)" })
            #expect(model.selectedResult == 3)
        }
    }

    // MARK: Generations

    @Test func aSlowOlderSearchCannotReplaceANewerOne() async throws {
        let data = FakeData()
        data.hold("e")
        data.hold("er")
        data.state.withLock { $0.moments = movieMoments(12) }
        try await withModel(data) { model in
            model.setQuery("e")
            let first = model.searchTask
            let older = model.generation
            model.setQuery("er")
            let second = model.searchTask
            #expect(model.generation > older)
            try await eventually { data.isWaiting("e") && data.isWaiting("er") }
            #expect(model.isSearching)

            // The newer query answers first.
            data.release("er", SearchPage(results: [Self.screen(5)]))
            await second?.value
            #expect(model.results.map(\.id) == ["o5"] && !model.isSearching)
            try await eventually { model.currentMoment?.id == 5 }
            // Then the stale one arrives and is dropped.
            data.release("e", SearchPage(results: [Self.screen(2), Self.screen(3)]))
            await first?.value
            #expect(model.results.map(\.id) == ["o5"] && model.selectedResult == 0)
            try await Task.sleep(for: .milliseconds(30))
            #expect(model.currentMoment?.id == 5)
        }
    }

    @Test func aSearchAnswerCannotMoveAViewerTheUserScrubbedSince() async throws {
        let data = FakeData()
        data.hold("x")
        let moments = movieMoments(12)
        data.state.withLock { $0.moments = moments }
        try await withModel(data) { model in
            model.setQuery("x")
            let search = model.searchTask
            try await eventually { data.isWaiting("x") }
            let typed = model.generation
            // The scrub is newer than the keystroke.
            model.scrub(to: moments[7].timeMS + 500, direction: 1)
            #expect(model.generation > typed)
            try await eventually { model.currentMoment?.id == 8 }

            data.release("x", SearchPage(results: [Self.screen(2)]))
            await search?.value
            // The list fills in. The viewer stays where the user put it.
            #expect(model.results.map(\.id) == ["o2"] && model.selectedResult == nil)
            try await Task.sleep(for: .milliseconds(30))
            #expect(model.currentMoment?.id == 8 && model.playheadMS == moments[7].timeMS + 500)
            // Choosing the result is again newer, and wins.
            #expect(model.handle(.down))
            try await eventually { model.currentMoment?.id == 2 }
        }
    }

    @Test func aStaleDecodeCannotReplaceANewerSelection() async throws {
        let data = FakeData()
        let decoder = FakeDecoder()
        decoder.hold(2)
        data.state.withLock {
            $0.moments = movieMoments(12)
            $0.pages["q"] = SearchPage(results: [Self.screen(3), Self.screen(6)])
        }
        try await withModel(data, decoder: decoder) { model in
            var painted: [Int64] = []
            model.onChange = { [unowned model] change in
                if change.contains(.frame), let shown = model.display, shown.image != nil {
                    painted.append(shown.frameID)
                }
            }
            model.setQuery("q")
            await model.searchTask?.value
            try await eventually { decoder.calls.contains(.init(index: 2, full: false)) }
            #expect(model.currentMoment?.id == 3 && model.display?.image == nil)

            #expect(model.handle(.down))
            try await eventually { model.display?.frameID == 6 && model.display?.fidelity == .exact }
            // Frame 3 finishes decoding only now, after the selection moved on.
            decoder.release(2)
            try await Task.sleep(for: .milliseconds(60))
            #expect(model.display?.frameID == 6 && model.currentMoment?.id == 6)
            #expect(!painted.isEmpty && painted.allSatisfy { $0 == 6 })
        }
    }

    @Test func scrubbingInsideTheLoadedWindowReadsNoDatabase() async throws {
        let data = FakeData()
        let moments = movieMoments(300)
        data.state.withLock { $0.moments = moments }
        try await withModel(data) { model in
            model.jump(toTime: moments[150].timeMS)
            try await eventually { model.currentMoment?.id == 151 && model.windowTask == nil }
            let reads = data.state.withLock { $0.windowReads }
            let before = model.generation
            // Sixty display refreshes of scrubbing, a few frames in each direction.
            for tick in 0..<60 {
                let index = 150 + (tick < 30 ? tick : 60 - tick)
                model.scrub(to: moments[index].timeMS + 700, direction: tick < 30 ? 1 : -1)
                #expect(model.currentMoment?.id == Int64(index + 1))
            }
            #expect(data.state.withLock { $0.windowReads } == reads)
            #expect(model.generation >= before + 60)
            // The loop ended on moments[151]. ←/→ step one captured frame at a time and land on its instant.
            #expect(model.currentMoment?.id == 152)
            model.step(1)
            #expect(model.currentMoment?.id == 153 && model.playheadMS == moments[152].timeMS)
            model.step(-1)
            model.step(-1)
            #expect(model.currentMoment?.id == 151 && model.playheadMS == moments[150].timeMS)
            // Far outside the window one read replaces it.
            model.scrub(to: moments[10].timeMS, direction: -1)
            try await eventually { model.currentMoment?.id == 11 }
        }
    }

    @Test func aMomentThatIsStillLoadingOffersNothingOfThePreviousOne() async throws {
        let data = FakeData()
        data.state.withLock {
            $0.moments = movieMoments(400)
            $0.contexts[1] = FrameContext(
                frameID: 1, timeMS: 1_000_000, url: "https://example.test/first",
                texts: [FrameText(source: .axLite, body: "first")])
            $0.contexts[300] = FrameContext(
                frameID: 300, timeMS: 1_598_000, texts: [FrameText(source: .axLite, body: "second")])
            $0.pages["q"] = SearchPage(results: [Self.screen(1), Self.screen(300), Self.screen(302)])
        }
        try await withModel(data) { model in
            var opened: [URL] = []
            model.open = {
                opened.append($0)
                return true
            }
            model.setQuery("q")
            await model.searchTask?.value
            try await eventually { model.context?.frameID == 1 && model.display?.fidelity == .exact }

            // Frame 300 is outside the loaded window, and its read is slow.
            data.holdWindows()
            #expect(model.handle(.down))
            // Frame 1 is still drawn, but it is not the selection: nothing of it can be copied or reopened.
            #expect(model.selectedResult == 1 && model.currentMoment == nil && model.context == nil)
            #expect(model.display?.frameID == 1)
            #expect(model.handle(.copy) && model.handle(.open))
            model.perform(.copyImage)
            #expect(model.pasteboard.string(forType: .string) == nil && model.pasteboard.data(forType: .png) == nil)
            #expect(opened.isEmpty && model.lastCopy == nil)
            // Past a short grace the picture itself says that it is a stand-in.
            try await eventually { model.display?.fidelity == .approximate }
            #expect(model.display?.note == .seeking && model.frameNote == "Seeking exact frame…")

            data.releaseWindows()
            try await eventually { model.context?.frameID == 300 && model.display?.fidelity == .exact }
            #expect(model.handle(.copy))
            #expect(model.pasteboard.string(forType: .string) == "second")
            // A result inside the loaded window is shown at once, with no read at all.
            let reads = data.state.withLock { $0.windowReads }
            #expect(model.handle(.down))
            #expect(model.currentMoment?.id == 302 && data.state.withLock { $0.windowReads } == reads)
        }
    }

    @Test func aQueuedWindowReadCannotUndoANewerStep() async throws {
        let data = FakeData()
        let moments = movieMoments(600)
        data.state.withLock { $0.moments = moments }
        try await withModel(data) { model in
            model.jump(toTime: moments[300].timeMS)
            try await eventually { model.currentMoment?.id == 301 && model.windowTask == nil }
            let reads = data.state.withLock { $0.windowReads }
            // Two far scrubs: the first read is in flight, the second waits behind it.
            data.holdWindows()
            model.scrub(to: moments[20].timeMS, direction: -1)
            model.scrub(to: moments[580].timeMS, direction: 1)
            #expect(model.currentMoment == nil)
            // Then the user steps inside the window that is still loaded. That is the newest wish.
            model.step(1)
            #expect(model.currentMoment?.id == 302)
            data.releaseWindows()
            try await eventually { model.windowTask == nil }
            try await Task.sleep(for: .milliseconds(30))
            #expect(model.currentMoment?.id == 302 && model.playheadMS == moments[301].timeMS)
            // The waiting read was void and never ran.
            #expect(data.state.withLock { $0.windowReads } == reads + 1)
        }
    }

    @Test func aRecordedGapShowsNothingRatherThanTheLastFrame() async throws {
        let data = FakeData()
        let moments =
            movieMoments(5)
            + movieMoments(5, startMS: 1_100_000).map {
                Moment(id: $0.id + 5, timeMS: $0.timeMS, segmentID: 2, media: $0.media)
            }
        data.state.withLock {
            $0.moments = moments
            $0.gaps = [TimelineGap(startMS: 1_020_000, endMS: 1_090_000, reason: "user_paused")]
        }
        try await withModel(data) { model in
            // The scrub can land before the timeline, and with it the gap, has loaded.
            model.jump(toTime: 1_050_000)
            try await eventually { model.currentMoment?.id == 5 && model.display?.fidelity == .exact }
            #expect(model.captureOff == nil)
            model.timelineVisible(900_000...1_200_000)
            await model.timelineTask?.value
            #expect(model.timeline?.gaps.count == 1)
            // Once the gap is known, the frame that was never on screen then comes down.
            #expect(model.captureOff == "user paused" && model.currentMoment == nil && model.display == nil)
            model.jump(toTime: 1_008_500)
            try await eventually { model.currentMoment?.id == 5 && model.display?.fidelity == .exact }

            // Still screen, no recorded gap: the last frame really was on screen.
            model.scrub(to: 1_015_000, direction: 1)
            #expect(model.currentMoment?.id == 5 && model.captureOff == nil)
            // Capture was paused here. Showing frame 5 would claim something that is not known.
            model.scrub(to: 1_050_000, direction: 1)
            #expect(model.captureOff == "user paused" && model.currentMoment == nil && model.display == nil)
            #expect(model.frameNote == "Capture was off · user paused")
            #expect(model.overlay.lines.isEmpty)
            // ← returns to the last frame before the gap, → goes to the first one after it.
            model.step(-1)
            #expect(model.currentMoment?.id == 5 && model.captureOff == nil)
            model.scrub(to: 1_050_000, direction: 1)
            model.step(1)
            #expect(model.currentMoment?.id == 6 && model.captureOff == nil)
        }
    }

    // MARK: Copy

    static let ax = "$ cargo build\nerror[E0382]: borrow of moved value: `claim`\nlet claim = TokenClaim::parse(raw)?;"
    /// What OCR typically makes of the same window: letters right, punctuation drifted.
    static let ocr =
        "$ cargo build\nerror[E0382]: borrow of moved value: 'claim'\nlet claim = TokenClaim: :parse(raw)?;"

    static func boxes(_ text: String) -> [LineBox] {
        var offset = 0
        return text.split(separator: "\n").enumerated().map { index, line in
            defer { offset += line.utf8.count + 1 }
            return LineBox(
                start: UInt32(offset), length: UInt32(line.utf8.count), minX: 0.05, minY: 0.1 + 0.05 * Double(index),
                maxX: 0.8, maxY: 0.14 + 0.05 * Double(index))
        }
    }

    @Test func copyPrefersVerbatimAXTextOfTheSelectedFrame() async throws {
        let data = FakeData()
        data.state.withLock {
            $0.moments = movieMoments(6)
            $0.contexts[2] = FrameContext(
                frameID: 2, timeMS: 1_002_000, appName: "Terminal", pixelWidth: 1600, pixelHeight: 1000,
                texts: [
                    FrameText(source: .visionOCR, body: Self.ocr, lines: Self.boxes(Self.ocr)),
                    FrameText(source: .axLite, body: Self.ax),
                ])
            // No AX for this frame: the Hebrew engine comes before Vision.
            $0.contexts[4] = FrameContext(
                frameID: 4, timeMS: 1_006_000, appName: "Slack",
                texts: [
                    FrameText(source: .visionOCR, body: "deploy"),
                    FrameText(
                        source: .paddleOCRHe, body: "האם ה-deploy מוכן? 🚀", lines: Self.boxes("האם ה-deploy מוכן? 🚀")),
                ])
            $0.pages["claim"] = SearchPage(results: [Self.screen(2)])
            $0.pages["deploy"] = SearchPage(results: [Self.screen(4, "Slack")])
        }
        let general = NSPasteboard.general.changeCount
        try await withModel(data) { model in
            @MainActor func copied() -> String? { model.pasteboard.string(forType: .string) }
            model.setQuery("claim")
            await model.searchTask?.value
            try await eventually { model.context?.frameID == 2 && model.display?.fidelity == .exact }
            // Boxes come from OCR geometry, and the match is marked on its lines.
            #expect(model.overlay.lines.count == 3 && model.overlay.matched == [1, 2])
            #expect(model.framePixelSize == CGSize(width: 1600, height: 1000))

            // ⌘C: the line holding the first match, from AX, backticks intact.
            #expect(model.handle(.copy))
            #expect(copied() == "error[E0382]: borrow of moved value: `claim`")
            #expect(model.lastCopy == CopyOutcome(text: copied() ?? "", source: .axLite, kind: .match))
            #expect(model.toast == "Copied match · AX")

            // A click on an OCR box copies the AX line with the same letters and digits.
            model.selectLine(2)
            #expect(model.selectedLine == 2 && model.overlay.selected == 2)
            #expect(copied() == "let claim = TokenClaim::parse(raw)?;")
            #expect(model.lastCopy?.source == .axLite && model.lastCopy?.kind == .line)
            // Dragging across multiple lines copies all selected lines in reading order.
            model.selectLines([0, 2])
            #expect(model.selectedLines == [0, 2] && model.overlay.selectedLines == [0, 2])
            #expect(copied() == "$ cargo build\nlet claim = TokenClaim::parse(raw)?;")
            model.clearLineSelection()
            #expect(model.selectedLines.isEmpty && model.selectedLine == nil)
            // ⌘C now means the clicked line.
            model.selectLine(0)
            #expect(model.handle(.copy))
            #expect(copied() == "$ cargo build")
            // A double click copies the whole frame, again from AX.
            model.copyFrameText()
            #expect(copied() == Self.ax && model.lastCopy?.kind == .frame)
            // A selection inside the search field belongs to the field.
            #expect(!model.handle(.copy, fieldHasSelection: true))
            #expect(copied() == Self.ax)

            // The explicit actions pick one source each.
            #expect(model.handle(.actions))
            #expect(
                model.actions?.map(\.title) == [
                    "Copy AX Text", "Copy OCR Text", "Copy Frame Image", "Open URL or File",
                    "Jump to Surrounding Timeline",
                ])
            #expect(model.actions?.map(\.enabled) == [true, true, true, false, true])
            #expect(model.selectedAction == 0)
            #expect(model.handle(.down))
            #expect(model.handle(.enter))
            #expect(model.actions == nil && copied() == Self.ocr && model.lastCopy?.source == .visionOCR)
            model.perform(.copyImage)
            await model.copyTask?.value
            #expect(model.pasteboard.data(forType: .png).map { NSBitmapImageRep(data: $0)?.pixelsWide } == 101)
            #expect(model.toast == "Copied frame image")

            model.setQuery("deploy")
            await model.searchTask?.value
            try await eventually { model.context?.frameID == 4 }
            #expect(model.handle(.copy))
            #expect(copied() == "האם ה-deploy מוכן? 🚀" && model.lastCopy?.source == .paddleOCRHe)
            model.perform(.copyAX)
            #expect(model.toast == "No AX text for this moment" && copied() == "האם ה-deploy מוכן? 🚀")
        }
        // Nothing ever reached the general pasteboard.
        #expect(NSPasteboard.general.changeCount == general)
    }

    @Test func copyResolverFallsBackInOrder() {
        let ocrOnly = FrameContext(
            frameID: 1, timeMS: 0,
            texts: [FrameText(source: .visionOCR, body: "vision"), FrameText(source: .paddleOCRHe, body: "paddle")])
        #expect(CopyResolver.frameText(ocrOnly)?.source == .paddleOCRHe)
        let vision = FrameContext(frameID: 1, timeMS: 0, texts: [FrameText(source: .visionOCR, body: "vision")])
        #expect(CopyResolver.frameText(vision)?.text == "vision")
        #expect(CopyResolver.frameText(FrameContext(frameID: 1, timeMS: 0)) == nil)
        // Two AX lines with the same letters: the clicked OCR line is ambiguous, so OCR text is kept.
        let geometry = FrameText(source: .visionOCR, body: "a.b", lines: Self.boxes("a.b"))
        let twins = FrameContext(
            frameID: 1, timeMS: 0, texts: [geometry, FrameText(source: .axLite, body: "a-b\na_b")])
        #expect(CopyResolver.line(geometry.lines[0], of: geometry, in: twins)?.source == .visionOCR)
        let same = FrameContext(
            frameID: 1, timeMS: 0, texts: [geometry, FrameText(source: .axLite, body: "a_b\nx\na_b")])
        #expect(CopyResolver.line(geometry.lines[0], of: geometry, in: same)?.text == "a_b")
        // Smart case, and NFC against NFD, as the search service matches.
        #expect(QueryMatcher("claim").ranges(in: "Claim claim") == [0..<5, 6..<11])
        #expect(QueryMatcher("Claim").ranges(in: "Claim claim") == [0..<5])
        #expect(QueryMatcher("café").ranges(in: "cafe\u{301}").count == 1)
        #expect(QueryMatcher("  ").isEmpty)
    }

    // MARK: Keys, actions, open

    @Test func keysGoToTheViewerOnlyWhenTheUserIsBrowsing() async throws {
        let data = FakeData()
        data.state.withLock {
            $0.moments = movieMoments(20)
            $0.recents = [Self.screen(20), Self.screen(8)]
            $0.pages["abc"] = SearchPage(results: [Self.screen(5), Self.screen(9)])
        }
        try await withModel(data) { model in
            var dismissed: [Bool] = []
            model.onDismiss = { dismissed.append($0) }
            model.activate()
            await model.searchTask?.value
            try await eventually { model.currentMoment?.id == 20 && model.windowTask == nil }
            // Empty query: arrows step moments at once.
            #expect(model.handle(.left))
            #expect(model.currentMoment?.id == 19)
            #expect(model.handle(.right))
            #expect(model.currentMoment?.id == 20)
            // No meeting is open, so Space is still a character.
            #expect(!model.handle(.space))

            model.setQuery("abc")
            await model.searchTask?.value
            try await eventually { model.currentMoment?.id == 5 }
            // While typing, ←/→ move the caret.
            #expect(!model.handle(.left) && !model.handle(.right))
            #expect(model.currentMoment?.id == 5)
            // ↓ moves to the next result and hands the arrows to the viewer.
            #expect(model.handle(.down))
            #expect(model.selectedResult == 1 && model.browsing)
            try await eventually { model.currentMoment?.id == 9 && model.windowTask == nil }
            #expect(model.handle(.down) && model.selectedResult == 1)
            #expect(model.handle(.left))
            #expect(model.currentMoment?.id == 8)
            #expect(model.handle(.up))
            #expect(model.selectedResult == 0)
            // The next edit gives them back to the field.
            model.setQuery("abcd")
            #expect(!model.browsing && !model.handle(.left))

            // Esc closes the action list first, then the HUD, restoring the previous app.
            #expect(model.handle(.enter))
            #expect(model.actions != nil)
            #expect(model.handle(.escape))
            #expect(model.actions == nil && dismissed.isEmpty)
            #expect(model.handle(.escape))
            #expect(dismissed == [true])
        }
    }

    @Test func screenPlaybackStepsForwardAndStopsOnManualInteraction() async throws {
        let data = FakeData()
        data.state.withLock {
            $0.moments = movieMoments(6)
            $0.recents = [Self.screen(1)]
        }
        try await withModel(data) { model in
            model.activate()
            await model.searchTask?.value
            try await eventually { model.currentMoment?.id == 1 && model.windowTask == nil }
            model.setScreenPlaybackRate(8.0)
            model.toggleScreenPlayback()
            #expect(model.isScreenPlaying)
            try await eventually { (model.currentMoment?.id ?? 0) >= 2 }
            // Space pauses active screen playback.
            #expect(model.handle(.space))
            #expect(!model.isScreenPlaying)
            // Rate cycles 1 -> 2 -> 4 -> 1 cleanly.
            model.setScreenPlaybackRate(1.0)
            model.cycleScreenPlaybackRate()
            #expect(model.screenPlaybackRate == 2.0)
            model.cycleScreenPlaybackRate()
            #expect(model.screenPlaybackRate == 4.0)
            model.cycleScreenPlaybackRate()
            #expect(model.screenPlaybackRate == 1.0)
        }
    }

    @Test func pressingPlayInsideRecordedCallSpanAutoAttachesMeetingAudio() async throws {
        let data = FakeData()
        let audioFile = URL(filePath: "/tmp/fake-zoom-call.m4a")
        let meeting = MeetingDetail(
            id: 42, title: "Zoom Standup", startMS: 1_000_000, endMS: 1_060_000,
            tracks: [AudioTrack(id: 1, channel: "system", file: audioFile, startMS: 1_000_000, endMS: 1_060_000)],
            chunks: [])
        data.state.withLock {
            $0.moments = movieMoments(6)
            $0.recents = [Self.screen(2)]
            $0.meetings[42] = meeting
            $0.timelineMeetings = [
                TimelineMeeting(id: 42, startMS: 1_000_000, endMS: 1_060_000, title: "Zoom Standup")
            ]
        }
        try await withModel(data) { model in
            var createdPlayers: [FakePlayer] = []
            model.makePlayer = { _ in
                let p = FakePlayer(duration: 60)
                createdPlayers.append(p)
                return p
            }
            model.activate()
            await model.searchTask?.value
            model.timelineVisible(995_000...1_065_000)
            await model.timelineTask?.value
            try await eventually { model.currentMoment?.id == 2 && model.timeline?.meetings.count == 1 }
            // Pressing the screen Play button while inside a Recorded Call auto-opens the meeting & plays audio!
            model.toggleScreenPlayback()
            await model.meetingTask?.value
            #expect(model.meeting?.id == 42)
            #expect(model.playback?.isPlaying == true)
            #expect(createdPlayers.count == 1 && createdPlayers[0].isPlaying)
        }
    }

    @Test func switchingSourceFiltersPreservesChosenTimePoint() async throws {
        let data = FakeData()
        let meeting = MeetingDetail(
            id: 42, title: "Zoom Standup", startMS: 1_000_000, endMS: 1_060_000,
            tracks: [], chunks: [])
        data.state.withLock {
            $0.moments = movieMoments(30)
            $0.recents = [
                Self.screen(30, "Code"),
                HUDResult(
                    id: "m42", kind: .meeting(meetingID: 42, chunkID: nil), appName: "Zoom",
                    bundleID: "us.zoom.xos", title: "Zoom Standup", timeMS: 1_000_000,
                    snippet: "Zoom Standup", durationMS: 60_000),
                Self.screen(5, "Slack"),
            ]
            $0.meetings[42] = meeting
            $0.timelineMeetings = [
                TimelineMeeting(id: 42, startMS: 1_000_000, endMS: 1_060_000, title: "Zoom Standup")
            ]
        }
        try await withModel(data) { model in
            model.activate()
            await model.searchTask?.value
            model.timelineVisible(995_000...1_070_000)
            await model.timelineTask?.value
            try await eventually { model.currentMoment?.id == 30 }

            // User chooses an earlier time point (moment 5 at 1_010_000 ms, inside the call).
            let chosenMS = movieMoments(30)[4].timeMS
            model.jump(toTime: chosenMS)
            await model.meetingTask?.value
            try await eventually { model.currentMoment?.id == 5 && model.playheadMS == chosenMS }

            // Switching All -> Screen keeps the exact same time point & frame, closing the meeting pane.
            model.setSource(.screen)
            await model.searchTask?.value
            #expect(model.playheadMS == chosenMS)
            #expect(model.currentMoment?.id == 5)
            #expect(model.meeting == nil)

            // Switching Screen -> Meetings keeps the exact same time point and re-attaches the meeting at chosenMS.
            model.setSource(.meetings)
            await model.searchTask?.value
            await model.meetingTask?.value
            #expect(model.playheadMS == chosenMS)
            #expect(model.currentMoment?.id == 5)
            #expect(model.meeting?.id == 42)
            #expect(model.playback?.positionMS == chosenMS)

            // Switching Meetings -> All keeps the exact same time point.
            model.setSource(.all)
            await model.searchTask?.value
            #expect(model.playheadMS == chosenMS)
            #expect(model.currentMoment?.id == 5)
        }
    }

    @Test func jumpToSurroundingTimelineKeepsTheMomentAndClearsTheQuery() async throws {
        let data = FakeData()
        data.state.withLock {
            $0.moments = movieMoments(20)
            $0.recents = [Self.screen(20)]
            $0.pages["abc"] = SearchPage(results: [Self.screen(5)])
        }
        try await withModel(data) { model in
            model.setQuery("abc")
            await model.searchTask?.value
            try await eventually { model.currentMoment?.id == 5 }
            model.perform(.timeline)
            #expect(model.query.isEmpty && model.timelineSpan == 600 && model.browsing)
            await model.searchTask?.value
            // Recent history fills the list, but the viewer stays on the moment.
            #expect(model.results.map(\.id) == ["o20"] && model.selectedResult == nil)
            try await Task.sleep(for: .milliseconds(30))
            #expect(model.currentMoment?.id == 5)
            #expect(model.handle(.right))
            #expect(model.currentMoment?.id == 6)
        }
    }

    @Test func dynamicScriptTypeStillRevealsAnUnfamiliarExtension() throws {
        let file = RecalldPaths.testScratch().appending(path: "tool.recalld-unregistered-script")
        let type = try #require(UTType(filenameExtension: file.pathExtension, conformingTo: .shellScript))
        #expect(type.conforms(to: .shellScript))
        #expect(HUDViewModel.runs(file, contentType: type))
    }

    @Test func missingContentTypeStillRevealsScriptsAndExecutables() throws {
        let folder = RecalldPaths.testScratch()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let binary = folder.appending(path: "tool")
        try Data().write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        #expect(HUDViewModel.runs(binary, contentType: nil))
        #expect(!HUDViewModel.runs(folder, contentType: nil))
        for name in ["run.COMMAND", "App.app", "run.sh"] {
            #expect(HUDViewModel.runs(folder.appending(path: name), contentType: nil))
        }
        #expect(!HUDViewModel.runs(folder.appending(path: "notes.txt"), contentType: nil))
    }

    @Test func openReopensWebAndDocumentsButNeverRunsAnything() async throws {
        let folder = RecalldPaths.testScratch()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let notes = folder.appending(path: "notes.txt")
        let script = folder.appending(path: "run.command")
        try Data("notes".utf8).write(to: notes)
        try Data("#!/bin/sh\n".utf8).write(to: script)
        let data = FakeData()
        data.state.withLock {
            $0.moments = movieMoments(8)
            let contexts = [
                FrameContext(frameID: 1, timeMS: 0, url: "https://example.test/repo/issues/42"),
                FrameContext(frameID: 2, timeMS: 0, url: "javascript:alert(1)"),
                FrameContext(frameID: 3, timeMS: 0, url: "x-custom://run"),
                FrameContext(frameID: 4, timeMS: 0, filePath: notes.path),
                FrameContext(frameID: 5, timeMS: 0, filePath: script.path),
                FrameContext(frameID: 6, timeMS: 0, filePath: folder.appending(path: "gone.txt").path),
                FrameContext(frameID: 7, timeMS: 0, filePath: "relative/path.txt"),
            ]
            for context in contexts { $0.contexts[context.frameID] = context }
            $0.pages["q"] = SearchPage(results: (1...7).map { Self.screen($0) })
        }
        try await withModel(data) { model in
            var opened: [URL] = []
            var revealed: [URL] = []
            var dismissed: [Bool] = []
            model.open = {
                opened.append($0)
                return true
            }
            model.reveal = { revealed.append($0) }
            model.onDismiss = { dismissed.append($0) }
            model.setQuery("q")
            await model.searchTask?.value
            @MainActor func openFrame(_ frame: Int64) async throws {
                try await eventually { model.context?.frameID == frame }
                #expect(model.handle(.open))
            }
            try await openFrame(1)
            #expect(opened.map(\.absoluteString) == ["https://example.test/repo/issues/42"])
            // The opened app comes forward. Focus is not handed back to the previous one.
            #expect(dismissed == [false])
            for _ in 2...3 {
                #expect(model.handle(.down))
                try await eventually { model.context?.frameID == model.currentMoment?.id && model.context != nil }
                #expect(model.handle(.open))
                #expect(opened.count == 1 && model.toast == "Nothing to reopen for this moment")
            }
            #expect(model.handle(.down))
            try await openFrame(4)
            #expect(opened.last == notes && revealed.isEmpty)
            #expect(model.handle(.down))
            try await openFrame(5)
            // A script is shown in Finder, never launched.
            #expect(opened.count == 2 && revealed == [script])
            #expect(model.handle(.down))
            try await openFrame(6)
            #expect(model.toast == "File no longer exists")
            #expect(model.handle(.down))
            try await openFrame(7)
            #expect(model.toast == "Nothing to reopen for this moment" && opened.count == 2)
            #expect(dismissed == [false, false, false])
        }
    }

    // MARK: Time range narrowing & specific time jump

    @Test func timeRangeFilterResolvesPresetsCustomBoundsAndShortLabels() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        // 2026-12-25 15:30:00 UTC
        let nowDate = try #require(
            cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 15, minute: 30, second: 0)))
        let nowMS = Int64((nowDate.timeIntervalSince1970 * 1000).rounded())

        #expect(TimeRangeFilter.any.resolvedBounds(nowMS: nowMS, calendar: cal) == nil)
        #expect(TimeRangeFilter.last5Minutes.resolvedBounds(nowMS: nowMS, calendar: cal) == (nowMS - 300_000)...nowMS)
        #expect(TimeRangeFilter.last15Minutes.resolvedBounds(nowMS: nowMS, calendar: cal) == (nowMS - 900_000)...nowMS)
        #expect(
            TimeRangeFilter.last30Minutes.resolvedBounds(nowMS: nowMS, calendar: cal) == (nowMS - 1_800_000)...nowMS)
        #expect(TimeRangeFilter.lastHour.resolvedBounds(nowMS: nowMS, calendar: cal) == (nowMS - 3_600_000)...nowMS)
        #expect(
            TimeRangeFilter.last3Hours.resolvedBounds(nowMS: nowMS, calendar: cal) == (nowMS - 10_800_000)...nowMS)
        #expect(
            TimeRangeFilter.last6Hours.resolvedBounds(nowMS: nowMS, calendar: cal) == (nowMS - 21_600_000)...nowMS)
        #expect(
            TimeRangeFilter.last12Hours.resolvedBounds(nowMS: nowMS, calendar: cal) == (nowMS - 43_200_000)...nowMS)
        #expect(
            TimeRangeFilter.last24Hours.resolvedBounds(nowMS: nowMS, calendar: cal) == (nowMS - 86_400_000)...nowMS)

        // Window stepping (‹ / ›) and 2× zoom-out clamp cleanly at nowMS.
        let steppedBack = TimeRangeFilter.last30Minutes.shifted(byWindows: -1, nowMS: nowMS, calendar: cal)
        #expect(steppedBack.resolvedBounds(nowMS: nowMS, calendar: cal) == (nowMS - 3_600_000)...(nowMS - 1_800_000))
        let steppedFwd = steppedBack.shifted(byWindows: 1, nowMS: nowMS, calendar: cal)
        #expect(steppedFwd.resolvedBounds(nowMS: nowMS, calendar: cal) == (nowMS - 1_800_000)...nowMS)
        let zoomed = TimeRangeFilter.last30Minutes.zoomedOut(nowMS: nowMS, calendar: cal)
        #expect(zoomed.resolvedBounds(nowMS: nowMS, calendar: cal) == (nowMS - 3_600_000)...nowMS)

        // Universal industrial command parser handles durations, Grafana syntax, clock ranges, and instants.
        #expect(TimeInputParser.parseCommand("30m", nowMS: nowMS, calendar: cal) == .range(.last30Minutes))
        #expect(
            TimeInputParser.parseCommand("last 30 minutes", nowMS: nowMS, calendar: cal) == .range(.last30Minutes))
        #expect(TimeInputParser.parseCommand("all", nowMS: nowMS, calendar: cal) == .range(.any))
        #expect(
            TimeInputParser.parseCommand("now-30m to now", nowMS: nowMS, calendar: cal)
                == .range(.custom(startMS: nowMS - 1_800_000, endMS: nowMS)))
        let h1400 = Int64(
            (try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 14, minute: 0)))
                .timeIntervalSince1970 * 1000).rounded())
        let h1430 = h1400 + 1_800_000
        #expect(
            TimeInputParser.parseCommand("14:00 - 14:30", nowMS: nowMS, calendar: cal)
                == .range(.custom(startMS: h1400, endMS: h1430)))
        #expect(TimeInputParser.parseCommand("14:30", nowMS: nowMS, calendar: cal) == .instant(h1430))

        let todayStart = try #require(
            cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 0, minute: 0, second: 0)))
        let todayStartMS = Int64((todayStart.timeIntervalSince1970 * 1000).rounded())
        #expect(TimeRangeFilter.today.resolvedBounds(nowMS: nowMS, calendar: cal) == todayStartMS...nowMS)

        let ydayStart = try #require(
            cal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 0, minute: 0, second: 0)))
        let ydayStartMS = Int64((ydayStart.timeIntervalSince1970 * 1000).rounded())
        #expect(
            TimeRangeFilter.yesterday.resolvedBounds(nowMS: nowMS, calendar: cal)
                == ydayStartMS...(todayStartMS - 1))

        // Reversed custom endpoints normalize cleanly and format concisely for same-day ranges.
        let s = nowMS - 3_600_000  // 14:30
        let e = nowMS - 1_800_000  // 15:00
        let reversed = TimeRangeFilter.custom(startMS: e, endMS: s)
        #expect(reversed.resolvedBounds(nowMS: nowMS, calendar: cal) == s...e)
        #expect(reversed.shortLabel(nowMS: nowMS, calendar: cal) == "14:30–15:00")
    }

    @Test func timeInputParserHandlesNaturalRelativeAndExplicitTimes() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        // 2026-12-25 15:30:00 UTC
        let nowDate = try #require(
            cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 15, minute: 30, second: 0)))
        let nowMS = Int64((nowDate.timeIntervalSince1970 * 1000).rounded())

        #expect(TimeInputParser.parse("now", nowMS: nowMS, calendar: cal) == nowMS)
        #expect(TimeInputParser.parse("-30m", nowMS: nowMS, calendar: cal) == nowMS - 1_800_000)
        #expect(TimeInputParser.parse("2h ago", nowMS: nowMS, calendar: cal) == nowMS - 7_200_000)

        let expected1415 = Int64(
            (try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 14, minute: 15)))
                .timeIntervalSince1970 * 1000).rounded())
        #expect(TimeInputParser.parse("14:15", nowMS: nowMS, calendar: cal) == expected1415)
        #expect(TimeInputParser.parse("2:15pm", nowMS: nowMS, calendar: cal) == expected1415)

        // Future bare clock time (22:00 when it is 15:30) rolls back to yesterday 22:00.
        let expectedYday2200 = Int64(
            (try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 22, minute: 0)))
                .timeIntervalSince1970 * 1000).rounded())
        #expect(TimeInputParser.parse("22:00", nowMS: nowMS, calendar: cal) == expectedYday2200)
        #expect(TimeInputParser.parse("yesterday 22:00", nowMS: nowMS, calendar: cal) == expectedYday2200)

        let expectedISO = Int64(
            (try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 9, minute: 45)))
                .timeIntervalSince1970 * 1000).rounded())
        #expect(TimeInputParser.parse("2026-12-20 09:45", nowMS: nowMS, calendar: cal) == expectedISO)

        // Plain numbers or gibberish do not parse as accidental times.
        #expect(TimeInputParser.parse("42", nowMS: nowMS, calendar: cal) == nil)
        #expect(TimeInputParser.parse("not a time", nowMS: nowMS, calendar: cal) == nil)
    }

    @Test func narrowingTimeRangeFiltersRecentsSearchAndTimelineInViewModel() async throws {
        let data = FakeData()
        let rEarly = HUDResult(id: "o1", kind: .screen(frameID: 1), appName: "Terminal", timeMS: 1_000_000)
        let rMid = HUDResult(id: "o5", kind: .screen(frameID: 5), appName: "Slack", timeMS: 1_008_000)
        let rLate = HUDResult(id: "o10", kind: .screen(frameID: 10), appName: "Xcode", timeMS: 1_018_000)
        data.state.withLock {
            $0.moments = movieMoments(12)
            $0.recents = [rLate, rMid, rEarly]
            $0.pages["deploy"] = SearchPage(results: [rLate, rMid, rEarly])
        }
        try await withModel(data) { model in
            model.now = { 1_020_000 }
            model.activate()
            await model.searchTask?.value
            #expect(model.results.map(\.id) == ["o10", "o5", "o1"])

            // Narrowing to [1_005_000, 1_012_000] filters recent history, sets timelineSpan, and selects rMid.
            model.setTimeRange(.custom(startMS: 1_005_000, endMS: 1_012_000))
            await model.searchTask?.value
            #expect(model.results.map(\.id) == ["o5"])
            #expect(model.selectedResult == 0)
            #expect(model.timelineSpan != nil)
            try await eventually { model.currentMoment?.id == 5 }

            // Typing a search query preserves the active narrowed range.
            model.setQuery("deploy")
            await model.searchTask?.value
            #expect(model.results.map(\.id) == ["o5"])
            let sentRequest = data.state.withLock { $0.searchRequests.last }
            #expect(sentRequest?.timeRange == 1_005_000...1_012_000)

            // Clearing back to .any restores all matches.
            model.setTimeRange(.any)
            await model.searchTask?.value
            #expect(model.results.map(\.id) == ["o10", "o5", "o1"])
            #expect(model.timelineSpan == nil)
        }
    }

    @Test func jumpToSpecificTimeNavigatesViewerAndLiftsIncompatibleRange() async throws {
        let data = FakeData()
        let moments = movieMoments(15)
        let targetMoment = moments[3]  // id 4, timeMS 1_006_000
        data.state.withLock {
            $0.moments = moments
            $0.recents = [Self.screen(15, "Xcode"), Self.screen(4, "Terminal")]
        }
        try await withModel(data) { model in
            model.now = { 1_030_000 }
            model.activate()
            await model.searchTask?.value
            // Narrow to a late range that excludes frame 4.
            model.setTimeRange(.custom(startMS: 1_020_000, endMS: 1_030_000))
            await model.searchTask?.value
            #expect(model.timeRange.isActive)

            // Explicitly jumping to frame 4's timestamp moves the playhead there and lifts the conflicting range.
            model.jumpToSpecificTime(targetMoment.timeMS)
            await model.searchTask?.value
            try await eventually { model.currentMoment?.id == targetMoment.id }
            #expect(model.playheadMS == targetMoment.timeMS)
            #expect(model.timeRange == .any)
            #expect(model.browsing)
            #expect(model.toast?.hasPrefix("Jumped to ") == true)
        }
    }

    @Test func timePanelShortcutsToggleAndEscapeClosesPanelWithoutDismissingHUD() async throws {
        #expect(HUDPanelController.key(keyCode: 0, modifiers: .command, commandCharacter: "t") == .openTimeRange)
        #expect(HUDPanelController.key(keyCode: 0, modifiers: .command, commandCharacter: "g") == .openGoToTime)

        let data = FakeData()
        try await withModel(data) { model in
            var dismissed = false
            model.onDismiss = { _ in dismissed = true }

            #expect(model.timePanelMode == nil)
            #expect(model.handle(.openTimeRange))
            #expect(model.timePanelMode == .range)
            #expect(model.handle(.openGoToTime))
            #expect(model.timePanelMode == .jump)

            // First Esc closes the time panel, NOT the HUD.
            #expect(model.handle(.escape))
            #expect(model.timePanelMode == nil)
            #expect(!dismissed)

            // Second Esc dismisses the HUD normally.
            #expect(model.handle(.escape))
            #expect(dismissed)
        }
    }

    @Test func archiveRecentAndSearchRespectTimeRangeOnRealSQLiteStore() async throws {
        let store = try scratchStore()
        let replay = ReplayDriver(store: store)
        let first = try Fixtures.load("terminal-compiler-error")
        let second = try Fixtures.load("hebrish-slack-ocr")
        try replay.ingest(first)
        try replay.ingest(second)

        let archive = HUDArchive(store: store)
        let allRecents = try await archive.recent(source: .all, timeRange: nil, limit: 20)
        #expect(allRecents.count >= 2)
        let times = allRecents.map(\.timeMS).sorted()
        let earliest = try #require(times.first)
        let latest = try #require(times.last)
        guard earliest < latest else { return }

        // Narrowing strictly around the earliest item excludes the later item in both recent() and search().
        let narrow = earliest...(earliest + 1000)
        let narrowedRecents = try await archive.recent(source: .all, timeRange: narrow, limit: 20)
        #expect(!narrowedRecents.isEmpty)
        #expect(narrowedRecents.allSatisfy { narrow.contains($0.timeMS) })

        let summary = try await archive.rangeSummary(narrow)
        #expect(summary.frameCount > 0 && summary.segmentCount > 0)

        let slackOutOfWindow = try await archive.search(
            SearchRequest(query: "ה-deploy", mode: .substring, source: .all, language: .all, timeRange: narrow),
            cursor: nil)
        #expect(slackOutOfWindow.results.allSatisfy { narrow.contains($0.timeMS) })
    }

    @Test func industrialLast30MinutesStepsBackwardForwardZoomsOutAndFramesTimeline() async throws {
        let data = FakeData()
        let baseNow: Int64 = 10_000_000
        let in30m = HUDResult(id: "o2", kind: .screen(frameID: 2), appName: "Herdr", timeMS: baseNow - 600_000)
        let prev30m = HUDResult(id: "o1", kind: .screen(frameID: 1), appName: "Xcode", timeMS: baseNow - 2_400_000)
        data.state.withLock {
            $0.moments = [
                Moment(id: 1, timeMS: baseNow - 2_400_000),
                Moment(id: 2, timeMS: baseNow - 600_000),
            ]
            $0.recents = [in30m, prev30m]
        }
        try await withModel(data) { model in
            model.now = { baseNow }
            model.activate()
            await model.searchTask?.value
            #expect(model.results.map(\.id) == ["o2", "o1"])

            // Selecting Last 30m filters strictly to [now - 30m, now] and frames >= 2× duration on timeline.
            model.setTimeRange(.last30Minutes)
            await model.searchTask?.value
            #expect(model.results.map(\.id) == ["o2"])
            #expect(model.resolvedTimeRange == (baseNow - 1_800_000)...baseNow)
            #expect(!model.canStepTimeRangeForward)
            #expect((model.timelineSpan ?? 0) >= 3600)

            // Stepping backward 1 window shifts to [now - 60m, now - 30m] and exposes o1 cleanly!
            model.stepTimeRange(-1)
            await model.searchTask?.value
            #expect(model.results.map(\.id) == ["o1"])
            #expect(model.canStepTimeRangeForward)
            try await eventually { model.currentMoment?.id == 1 }

            // Stepping forward returns to [now - 30m, now] and exposes o2.
            model.stepTimeRange(1)
            await model.searchTask?.value
            #expect(model.results.map(\.id) == ["o2"])

            // Zooming out 2× from [now - 30m, now] widens to [now - 60m, now] and captures BOTH o2 and o1.
            model.zoomOutTimeRange()
            await model.searchTask?.value
            #expect(model.results.map(\.id) == ["o2", "o1"])
        }
    }

    @Test func recentAllReservesSlotsForYesterdayMeetingsBehindNewerScreenSegments() async throws {
        let store = try scratchStore()
        let now: Int64 = 1_766_600_000_000
        let yesterday: Int64 = now - 20 * 3_600_000
        try await store.pool.write { db in
            try db.execute(
                sql: "INSERT INTO apps(bundle_id,name,last_seen_ms) VALUES('com.apple.Terminal','Terminal',?)",
                arguments: [now])
            let appID = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO displays(display_uuid,cg_display_id,pixel_width,pixel_height,scale_factor,last_seen_ms)
                    VALUES('d1',1,1280,800,2,?)
                    """, arguments: [now])
            let dispID = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO media_chunks(display_id,kind,codec,timescale,quality,gop_length,pixel_width,pixel_height,
                        file_rel_path,started_at_ms,ended_at_ms,frame_count,byte_size,status)
                    VALUES(?,'heic_still','heic',1000000,0.78,1,1280,800,'m.heic',?,?,50,1024,'finalized')
                    """, arguments: [dispID, yesterday, now])
            let chunkID = db.lastInsertedRowID
            // 3 meetings from yesterday
            for i in 0..<3 {
                let start = yesterday + Int64(i) * 3_600_000
                try db.execute(
                    sql: """
                        INSERT INTO meetings(started_at_ms,ended_at_ms,title,source_bundle_id)
                        VALUES(?,?,?,'us.zoom.xos')
                        """, arguments: [start, start + 1_200_000, "Yesterday Sync \(i + 1)"])
            }
            // 50 newer screen segments from today (exceeding the default limit=40)
            for i in 0..<50 {
                let ts = now - Int64(50 - i) * 60_000
                try db.execute(
                    sql:
                        "INSERT INTO segments(app_id,window_title,url,started_at_ms,ended_at_ms) VALUES(?,'sh','',?,?)",
                    arguments: [appID, ts, ts + 30_000])
                let segID = db.lastInsertedRowID
                try db.execute(
                    sql: """
                        INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,
                            frame_index,pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor,ocr_status)
                        VALUES(?,?,?,?,?,?,?,1,?,1280,800,2,'done')
                        """,
                    arguments: [ts + 10_000, Int64(i + 1) * 1_000_000, segID, dispID, chunkID, i, i * 1000, i])
            }
        }
        let archive = HUDArchive(store: store)
        let results = try await archive.recent(source: .all, timeRange: nil, limit: 40)
        #expect(results.count == 40)
        let meetings = results.filter { if case .meeting = $0.kind { true } else { false } }
        #expect(meetings.count == 3)
        #expect(meetings.map(\.title) == ["Yesterday Sync 3", "Yesterday Sync 2", "Yesterday Sync 1"])
    }
}
