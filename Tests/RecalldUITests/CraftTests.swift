import AppKit
import RecalldCore
import SwiftUI
import Testing

@testable import RecalldUI

/// The visual rules that can be checked without a screen: contrast, fallbacks, the skimmer and
/// the shapes derived from data. None of these tests suspends while the theme is overridden.
@MainActor
struct CraftTests {
    private static let looks: [(dark: Bool, highContrast: Bool)] = [
        (true, false), (false, false), (true, true), (false, true),
    ]

    private func resolved(_ color: NSColor, dark: Bool, highContrast: Bool) throws -> NSColor {
        HUDTheme.overrides = .init(highContrast: highContrast)
        defer { HUDTheme.overrides = nil }
        var result: NSColor?
        try #require(HUDTheme.appearance(dark: dark, highContrast: highContrast)).performAsCurrentDrawingAppearance {
            result = NSColor(cgColor: color.cgColor)?.usingColorSpace(.sRGB)
        }
        return try #require(result)
    }

    /// WCAG contrast. `top` is laid over an opaque `bottom` first, since many tokens are translucent.
    private func contrast(_ top: NSColor, on bottom: NSColor) -> Double {
        func luminance(_ parts: [Double]) -> Double {
            let linear = parts.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        func parts(_ color: NSColor) -> [Double] {
            [color.redComponent, color.greenComponent, color.blueComponent].map(Double.init)
        }
        let alpha = Double(top.alphaComponent)
        let base = parts(bottom)
        let front = luminance(zip(parts(top), base).map { $0 * alpha + $1 * (1 - alpha) })
        let back = luminance(base)
        return (max(front, back) + 0.05) / (min(front, back) + 0.05)
    }

    // MARK: Theme

    @Test func textStaysLegibleInEveryAppearance() throws {
        for look in Self.looks {
            func token(_ color: NSColor) throws -> NSColor {
                try resolved(color, dark: look.dark, highContrast: look.highContrast)
            }
            for surface in [HUDTheme.shellSolid, HUDTheme.elevated, HUDTheme.canvas, HUDTheme.inset] {
                let base = try token(surface).withAlphaComponent(1)
                #expect(try contrast(token(HUDTheme.primaryText), on: base) >= 12, "primary, \(look)")
                #expect(try contrast(token(HUDTheme.secondaryText), on: base) >= 4.5, "secondary, \(look)")
                #expect(try contrast(token(HUDTheme.match), on: base) >= 4, "match, \(look)")
            }
            #expect(try contrast(HUDTheme.onAccent, on: token(HUDTheme.accentFill)) >= 4.5, "cobalt button, \(look)")
        }
    }

    @Test func increaseContrastStrengthensEdgesAndDropsTranslucency() throws {
        for dark in [true, false] {
            let usual = try resolved(HUDTheme.hairline, dark: dark, highContrast: false)
            let strong = try resolved(HUDTheme.hairline, dark: dark, highContrast: true)
            #expect(strong.alphaComponent >= 2 * usual.alphaComponent)
            for surface in [HUDTheme.canvas, HUDTheme.inset, HUDTheme.floating] {
                #expect(try resolved(surface, dark: dark, highContrast: false).alphaComponent < 1)
                #expect(try resolved(surface, dark: dark, highContrast: true).alphaComponent == 1)
            }
        }
    }

    @Test(arguments: [
        ("com.apple.Terminal", AppCategory.developer), ("com.microsoft.VSCode", .developer),
        ("com.apple.Safari", .browser), ("com.google.Chrome.canary", .browser), ("us.zoom.xos", .conversation),
        ("com.tinyspeck.slackmacgap", .conversation), ("com.apple.mail", .document), ("com.example.unknown", .other),
        ("", .other),
    ])
    func appsFallIntoColorCategories(bundle: String, category: AppCategory) {
        #expect(AppCategory(bundle: bundle) == category)
        #expect(HUDTheme.color(forBundle: bundle) == HUDTheme.color(category))
    }

    @Test func glassGivesWayToASolidCardAndComesBack() {
        defer { HUDTheme.overrides = nil }
        HUDTheme.overrides = .init()
        let card = GlassCard(radius: 22, wash: HUDTheme.shellWash, solid: HUDTheme.shellSolid)
        card.frame = CGRect(x: 0, y: 0, width: 300, height: 200)
        let content = NSView(frame: CGRect(x: 10, y: 10, width: 50, height: 20))
        card.stage.addSubview(content)
        func glassIsUp() -> Bool {
            card.subviews.contains { ($0 as? NSGlassEffectView).map { !$0.isHidden && $0.contentView != nil } ?? false }
        }
        #expect(!card.isSolid && glassIsUp() && !card.applyTheme())
        for options in [
            HUDTheme.DisplayOptions(reduceTransparency: true), HUDTheme.DisplayOptions(highContrast: true),
        ] {
            HUDTheme.overrides = options
            // True tells the owner to give the keyboard back to the field that moved.
            #expect(card.applyTheme() && card.isSolid && !glassIsUp())
            card.layoutSubtreeIfNeeded()
            #expect(
                card.stage.superview === card && card.stage.frame == card.bounds && content.superview === card.stage)
            HUDTheme.overrides = .init()
            #expect(card.applyTheme() && !card.isSolid && glassIsUp() && content.superview === card.stage)
        }
    }

    /// Counts how often it is asked to draw again.
    private final class Probe: NSView {
        var requests = 0
        override var needsDisplay: Bool {
            get { super.needsDisplay }
            set {
                requests += newValue ? 1 : 0
                super.needsDisplay = newValue
            }
        }
    }

    /// Only the setting changes here, not the name of the appearance the views draw in.
    @Test func turningOnIncreaseContrastRepaintsAnOpenHUD() throws {
        let controller = HUDPanelController(data: FakeData(), capture: DetachedCapture())
        controller.panel.setFrame(CGRect(x: 0, y: 0, width: 1280, height: 800), display: false)
        let probe = Probe(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        controller.content.timeline.addSubview(probe)
        let ghost = try #require(controller.content.timeline.subviews.first { $0 !== probe }?.layer)
        HUDTheme.overrides = .init()
        defer { HUDTheme.overrides = nil }
        controller.content.displayOptionsChanged()
        let usual = ghost.backgroundColor
        probe.requests = 0
        HUDTheme.overrides = .init(highContrast: true)
        controller.content.displayOptionsChanged()
        #expect(probe.requests > 0)
        #expect(usual != nil && ghost.backgroundColor != usual)
    }

    // MARK: Shortcut bar

    @Test func theShortcutBarShowsWholeHintsOnly() {
        let all = KeycapBar.placements(in: 2000)
        #expect(all.map(\.hint) == KeycapBar.hints)
        #expect(all.map(\.hint.key) == ["↑↓", "←→", "⇥", "⌘C", "⌘↩", "⌘K", "Space", "Esc"])
        #expect(all.allSatisfy { $0.cap.height == 20 && $0.cap.width >= 20 && $0.labelX > $0.cap.maxX })
        #expect(zip(all, all.dropFirst()).allSatisfy { $0.labelX < $1.cap.minX })
        let some = KeycapBar.placements(in: 300)
        #expect(
            !some.isEmpty && some.count < all.count && some.map(\.hint) == Array(all.map(\.hint).prefix(some.count)))
        #expect(KeycapBar.placements(in: 10).isEmpty)
    }

    // MARK: Timeline

    @Test(arguments: [0.02, 0.2, 1.5, 6, 60, 400, 3000])
    func minorTicksDivideTheMajorOnesEvenly(secondsPerPoint: Double) {
        let layout = TimelineLayout(centerMS: 1_700_000_000_000, secondsPerPoint: secondsPerPoint, width: 900)
        let major = layout.ticks(zoneOffsetSeconds: 7200)
        let minor = layout.minorTicks(zoneOffsetSeconds: 7200)
        #expect(minor.count >= major.count && minor.count <= 448)
        let times = Set(minor.map(\.timeMS))
        #expect(major.allSatisfy { times.contains($0.timeMS) })
        // Closer than this they would read as a smear.
        #expect(zip(minor, minor.dropFirst()).allSatisfy { $1.x - $0.x >= 10 })
    }

    private func mouse(_ type: NSEvent.EventType, x: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: CGPoint(x: x, y: 40), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    @Test func skimmingShowsAGhostAndLeavesThePlayheadAlone() throws {
        let view = TimelineScrubView(frame: NSRect(x: 0, y: 0, width: 800, height: 86))
        var committed = 0
        var skims: [Int64?] = []
        view.onScrub = { _, _ in committed += 1 }
        view.onJump = { _ in committed += 1 }
        view.onSkim = { skims.append($0?.timeMS) }
        // Nothing is loaded yet, so there is nothing to point at.
        view.mouseMoved(with: mouse(.mouseMoved, x: 500))
        #expect(view.skim == nil && skims.isEmpty)

        view.data = TimelineData(range: 0...4_000_000, bounds: 1_000_000...2_200_000)
        view.setVisibleSeconds(800)
        view.setCenter(2_000_000, animated: false)
        view.mouseMoved(with: mouse(.mouseMoved, x: 500))
        #expect(view.skim == .init(x: 500, timeMS: 2_100_000))
        #expect(view.layout.centerMS == 2_000_000 && committed == 0)
        // The ghost waits at the last captured instant, where a click would land.
        view.mouseMoved(with: mouse(.mouseMoved, x: 790))
        #expect(view.skim == .init(x: 600, timeMS: 2_200_000))
        // The strip moves under a resting pointer: the ghost follows the pointer, not its old stop.
        view.setCenter(1_700_000, animated: false)
        #expect(view.skim == .init(x: 790, timeMS: 2_090_000))
        view.mouseExited(with: mouse(.mouseMoved, x: 790))
        #expect(view.skim == nil && committed == 0)
        #expect(skims == [2_100_000, 2_200_000, 2_090_000, nil])

        // A click commits: the ghost is gone and the playhead stands where it was.
        view.mouseMoved(with: mouse(.mouseMoved, x: 500))
        view.mouseDown(with: mouse(.leftMouseDown, x: 500))
        view.mouseUp(with: mouse(.leftMouseUp, x: 500))
        #expect(view.skim == nil && view.layout.centerMS == 1_800_000 && committed == 1)
        // So does a scroll.
        view.mouseMoved(with: mouse(.mouseMoved, x: 300))
        let wheel = try #require(
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 40, wheel3: 0))
        view.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
        #expect(view.skim == nil && committed == 2)
    }

    @Test func theSkimCardNamesAMomentWithoutOpeningIt() async throws {
        let data = FakeData()
        func sync(_ frame: Int64) -> MediaRef {
            MediaRef(
                chunkID: 1, file: URL(filePath: "/dev/null"), isMovie: true, frameIndex: 0,
                sync: SyncRef(frameID: frame, index: 0, ptsNS: 0))
        }
        data.state.withLock {
            // 11 and 12 share a keyframe with 10. 12 belongs to another window.
            $0.moments = [
                Moment(id: 10, timeMS: 1000, segmentID: 1, media: sync(10)),
                Moment(id: 11, timeMS: 2000, segmentID: 1, media: sync(10)),
                Moment(id: 12, timeMS: 3000, segmentID: 2, media: sync(10)), Moment(id: 13, timeMS: 9000, segmentID: 2),
            ]
            for (id, app) in [(Int64(10), "Code"), (11, "Code"), (12, "Safari"), (13, "Safari")] {
                $0.contexts[id] = FrameContext(frameID: id, timeMS: 0, appName: app, title: "Title \(id)")
            }
            $0.thumbnails = [10: picture(width: 33)]
            $0.gaps = [TimelineGap(startMS: 5000, endMS: 6000, reason: "user_paused")]
        }
        try await withModel(data) { model in
            model.jump(toTime: 9000)
            // The strip asks for what it shows. Here the test stands in for it.
            model.timelineVisible(0...10_000)
            try await eventually {
                model.windowTask == nil && model.timelineTask == nil && model.context?.frameID == 13
                    && model.timeline != nil
            }
            let generation = model.generation
            @MainActor func skim(_ time: Int64) async -> SkimPreview? {
                model.skim(to: time)
                while let task = model.skimTask { await task.value }
                return model.skimPreview
            }
            let exact = try #require(await skim(1500))
            #expect(exact.momentID == 10 && exact.title == "Title 10" && exact.timeMS == 1500)
            #expect(exact.image?.width == 33 && !exact.approximate)
            let near = try #require(await skim(2500))
            #expect(near.momentID == 11 && near.image?.width == 33 && near.approximate)
            // A keyframe of another window would show the wrong app, so there is no picture.
            let other = try #require(await skim(3500))
            #expect(other.momentID == 12 && other.appName == "Safari" && other.image == nil)
            let gap = try #require(await skim(5500))
            #expect(gap.captureOff && gap.title == "user paused" && gap.image == nil)

            #expect(model.generation == generation && model.currentMoment?.id == 13 && model.context?.frameID == 13)
            model.skim(to: 1500)
            model.skim(to: nil)
            #expect(model.skimPreview == nil && model.skimTask == nil)
            model.skim(to: 1500)
            model.deactivate()
            #expect(model.skimPreview == nil)
        }
    }

    // MARK: Screenshot stage

    @Test func matchesLightUpAndTheRestDims() {
        let view = HistoricalFrameView(frame: NSRect(x: 0, y: 0, width: 812, height: 512))
        let lines = (0..<3).map { row in
            LineBox(
                start: UInt32(row * 5), length: 5, minX: 0.1, minY: 0.1 + 0.2 * Double(row), maxX: 0.5,
                maxY: 0.2 + 0.2 * Double(row))
        }
        view.show(
            image: picture(width: 160, height: 100), pixelSize: CGSize(width: 1600, height: 1000), fidelity: .exact,
            note: nil)
        view.setOverlay(.init(lines: lines))
        #expect(view.visibleHighlights == 0 && !view.dimsUnmatched)
        view.setOverlay(.init(lines: lines, matched: [0, 2]))
        #expect(view.visibleHighlights == 2 && view.dimsUnmatched)
        view.setOverlay(.init(lines: lines, selected: 1))
        #expect(view.visibleHighlights == 1 && !view.dimsUnmatched)
        // Boxes of the exact frame never sit on the picture of another one.
        view.setOverlay(.init(lines: lines, matched: [0, 2]))
        view.show(
            image: picture(width: 160, height: 100), pixelSize: CGSize(width: 1600, height: 1000),
            fidelity: .approximate, note: nil)
        #expect(view.visibleHighlights == 0 && !view.dimsUnmatched)
    }

    // MARK: Meeting lanes

    @Test func theEnvelopeShowsWhoSpokeWhen() {
        func chunk(_ id: Int64, _ channel: String, _ from: Int64, _ to: Int64, words: [WordTiming] = [])
            -> TranscriptChunk
        {
            TranscriptChunk(
                id: id, audioSegmentID: nil, startMS: from, endMS: to, channel: channel, language: "en",
                text: "hello world", words: words)
        }
        let spoken = [
            WordTiming(utf8Start: 0, utf8Length: 5, startMS: 0, endMS: 400),
            WordTiming(utf8Start: 6, utf8Length: 5, startMS: 600, endMS: 1000),
        ]
        let chunks = [chunk(1, "mic", 1000, 2000, words: spoken), chunk(2, "system", 3000, 4000)]
        func levels(_ channel: String, _ count: Int = 50) -> [Float] {
            SpeechEnvelope.levels(chunks, channel: channel, startMS: 0, endMS: 5000, count: count)
        }
        let mic = levels("mic")
        #expect(mic.count == 50 && mic.allSatisfy { (0...1).contains($0) })
        // One slot is 100 ms: silence before and after, a dip between the two words.
        #expect(mic[..<10].allSatisfy { $0 == 0 } && mic[20...].allSatisfy { $0 == 0 })
        #expect(mic[10..<20].allSatisfy { $0 > 0 } && mic[14] < mic[12] && mic[15] < mic[17])
        // Without word timings the utterance is still there, as one even block.
        let system = levels("system")
        #expect(system[30..<40].allSatisfy { $0 == system[30] && $0 > 0 } && system[29] == 0 && system[40] == 0)
        #expect(levels("mic", 0).isEmpty)
        #expect(SpeechEnvelope.levels(chunks, channel: "mic", startMS: 10, endMS: 10, count: 5).isEmpty)
    }

    // MARK: Result list

    @Test func aSnippetStartsNearItsMatch() throws {
        let matcher = QueryMatcher("needle", mode: .substring)
        let long = String(repeating: "filler ", count: 40) + "the needle in here"
        let (snippet, emphasis) = HUDArchive.snippet(long, hit: nil, matcher: matcher)
        let range = try #require(emphasis.first)
        // About forty characters fit in a row. The match has to be among them, after whole words.
        #expect(snippet.hasPrefix("…") && range.lowerBound <= 14 && range.upperBound <= 40)
        #expect(snippet.dropFirst().split(separator: " ").first == "filler" || snippet.hasPrefix("…the"))
        // A match near the start leaves the line as it was captured.
        #expect(HUDArchive.snippet("a needle here", hit: nil, matcher: matcher).0 == "a needle here")
        let hebrew = "מעולה. מה הסטטוס של ה-deploy ל-staging?"
        let mixed = HUDArchive.snippet(hebrew, hit: nil, matcher: QueryMatcher("deploy", mode: .substring))
        #expect(mixed.0.hasSuffix("ה-deploy ל-staging?") && mixed.0.hasPrefix("…") && mixed.1.count == 1)
    }

    // MARK: Menu

    @Test func theMenuLightHasThreeMeanings() {
        #expect(MenuHealthState.recording.tint == Ink.success && MenuHealthState.paused.tint == Ink.warning)
        for state in [MenuHealthState.permissionRequired, .backlogged, .storageTight, .degraded("x")] {
            #expect(state.tint == Ink.danger)
        }
    }

    @Test func settingsPanesAndPermissionsHaveSymbols() {
        for pane in SettingsView.Pane.allCases {
            #expect(NSImage(systemSymbolName: pane.symbol, accessibilityDescription: nil) != nil)
        }
        #expect(Set(SettingsView.Pane.allCases.map(\.symbol)).count == SettingsView.Pane.allCases.count)
    }
}
