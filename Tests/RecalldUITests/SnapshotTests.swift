import AppKit
import Foundation
import RecalldCore
import RecalldMedia
import SwiftUI
import Testing

@testable import RecalldUI

/// A development aid, off unless `RECALLD_HUD_SNAPSHOT` names a directory. It renders the HUD
/// over the demo archive into PNG files without ever putting the panel on screen, so layout
/// can be reviewed with no window, no permission and no capture. Dark files carry the plain
/// name, light ones end in `-light`. Glass needs the window server, so offscreen it shows as a
/// flat fill.
@MainActor
struct SnapshotTests {
    nonisolated static let directory = ProcessInfo.processInfo.environment["RECALLD_HUD_SNAPSHOT"]
    nonisolated static let liveDirectory = ProcessInfo.processInfo.environment["RECALLD_LIVE_SNAPSHOT"]

    @Test(.enabled(if: directory != nil))
    func renderZoomNames() throws {
        let folder = URL(filePath: try #require(Self.directory), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let start: Int64 = 1_700_000_000_000
        let turns = [
            ("Speaker 1", "en", "Can we send the new build to the design team today?"),
            ("me", "en", "Yes. I’ll send it over after lunch."),
            ("Speaker 1", "he", "אבדוק שהחיפוש עובד גם בעברית וגם באנגלית."),
            ("Speaker 2", "en", "Let’s include the new keyboard shortcuts in the release notes."),
            ("Speaker 1", "en", "Could we add a short example too?"),
        ]
        let chunks = turns.enumerated().map { i, row in
            let time = start + Int64(i) * 9000
            return TranscriptChunk(
                id: Int64(i + 1), audioSegmentID: nil, startMS: time, endMS: time + 8500,
                channel: row.0 == "me" ? "mic" : "system", speaker: row.0, language: row.1, text: row.2)
        }
        let call = MeetingDetail(
            id: 1, title: "Design review", startMS: start, endMS: start + 45000,
            sourceBundleID: "us.zoom.xos", chunks: chunks, participants: ["Ari Ellis", "Lee Avery"],
            transcriptRevision: 1)
        let hints = [
            SpeakerHint(observedAtMS: start + 3000, speakerName: "Lee Avery", source: ZoomSpeakerCues.source),
            SpeakerHint(observedAtMS: start + 21500, speakerName: "Ari Ellis", source: ZoomSpeakerCues.source),
        ]
        let previews = ZoomSpeakerPreview.resolve(
            chunks: chunks, names: call.participants, hints: hints, complete: false)
        for dark in [false, true] {
            let bounds = NSRect(x: 0, y: 0, width: 804, height: 452)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = HUDTheme.appearance(dark: dark, highContrast: false)
            let card = NSBox(frame: bounds)
            card.boxType = .custom
            card.titlePosition = .noTitle
            card.borderWidth = 0
            card.fillColor = HUDTheme.pane
            window.contentView = card
            let h = MeetingBarView.preferredHeight
            let header = MeetingBarView(frame: NSRect(x: 0, y: bounds.height - h, width: bounds.width, height: h))
            let player = MeetingPlayerView(frame: NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - h))
            card.addSubview(header)
            card.addSubview(player)
            header.show(call)
            header.setLayoutMode(.transcript)
            header.update(positionMS: start, playing: false, rate: 1, hasAudio: true)
            player.show(call)
            player.setSpeakerPreviews(previews, activeWord: nil)
            card.layoutSubtreeIfNeeded()
            let image = try #require(card.bitmapImageRepForCachingDisplay(in: card.bounds))
            card.cacheDisplay(in: card.bounds, to: image)
            let png = try #require(image.representation(using: .png, properties: [:]))
            try png.write(to: folder.appending(path: dark ? "zoom-speakers.png" : "zoom-speakers-light.png"))
        }
    }

    @Test(.enabled(if: directory != nil))
    func renderCallIndicator() throws {
        let folder = URL(filePath: try #require(Self.directory), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for dark in [false, true] {
            let bounds = NSRect(x: 0, y: 0, width: 204, height: 36)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = HUDTheme.appearance(dark: dark, highContrast: false)
            let bar = NSBox(frame: bounds)
            bar.boxType = .custom
            bar.titlePosition = .noTitle
            bar.borderWidth = 0
            bar.fillColor = .windowBackgroundColor
            window.contentView = bar
            for (x, active, warning) in [(0, false, false), (57, true, false), (130, true, true)] {
                var health = MenuHealthTests.healthy()
                if warning { health.lastError = "mic_unavailable" }
                let button = NSButton(frame: NSRect(x: x, y: 6, width: 68, height: 24))
                button.isBordered = false
                bar.addSubview(button)
                StatusItemFace(health: health, fixture: nil, production: true, recordingCallAudio: active)
                    .apply(to: button)
            }
            bar.layoutSubtreeIfNeeded()
            let image = try #require(bar.bitmapImageRepForCachingDisplay(in: bar.bounds))
            bar.cacheDisplay(in: bar.bounds, to: image)
            let png = try #require(image.representation(using: .png, properties: [:]))
            try png.write(to: folder.appending(path: dark ? "call-rec.png" : "call-rec-light.png"))
        }
    }

    @Test(.enabled(if: liveDirectory != nil))
    func renderLiveDualWindow() async throws {
        let directory = URL(filePath: try #require(Self.liveDirectory), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try DatabaseStore(RecalldPaths.resolve(), readOnly: true)
        let controller = HUDPanelController(data: HUDArchive(store: store), capture: DetachedCapture())
        let model = controller.model
        let pasteboard = NSPasteboard.withUniqueName()
        model.pasteboard = pasteboard
        defer {
            model.deactivate()
            pasteboard.releaseGlobally()
        }
        controller.panel.setFrame(CGRect(x: 0, y: 0, width: 1360, height: 840), display: false)
        model.activate()
        await model.searchTask?.value
        // Select a sealed recent segment (or wait for both primary + companion images to render).
        if model.results.count > 1 { model.selectResult(1) }
        try await eventually {
            model.windowTask == nil && model.display?.image != nil
                && model.companionDisplay?.image != nil && model.showsDualWindows
        }
        let view = controller.content
        controller.panel.appearance = HUDTheme.appearance(dark: true, highContrast: false)
        view.applyTheme()
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let png = try #require(image.representation(using: .png, properties: [:]))
        try png.write(to: directory.appending(path: "dual-live.png"))
    }

    @Test(.enabled(if: directory != nil))
    func renderTheDemoArchive() async throws {
        let directory = URL(filePath: try #require(Self.directory), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try scratchStore()
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        try await HUDFixture.installDemo(into: store, nowMS: now)
        let controller = HUDPanelController(data: HUDArchive(store: store), capture: DetachedCapture())
        let model = controller.model
        let pasteboard = NSPasteboard.withUniqueName()
        model.pasteboard = pasteboard
        defer {
            model.deactivate()
            pasteboard.releaseGlobally()
        }
        controller.panel.setFrame(CGRect(x: 0, y: 0, width: 1280, height: 800), display: false)

        func settle() async throws {
            await model.searchTask?.value
            try await eventually {
                model.windowTask == nil && model.timelineTask == nil
                    && (model.currentMoment == nil || model.display?.fidelity == .exact)
                    && model.context?.frameID == model.currentMoment?.id
            }
            // Let the timeline glide and any toast or highlight animation land.
            try await Task.sleep(for: .milliseconds(450))
        }
        /// Everything up to the end runs without a suspension, so no other test sees the override.
        func write(_ name: String, options: HUDTheme.DisplayOptions = .init()) throws {
            let view = controller.content
            HUDTheme.overrides = options
            defer { HUDTheme.overrides = nil }
            for dark in [true, false] {
                controller.panel.appearance = HUDTheme.appearance(dark: dark, highContrast: options.highContrast)
                view.applyTheme()
                view.needsLayout = true
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let png = try #require(image.representation(using: .png, properties: [:]))
                try png.write(to: directory.appending(path: "\(name)\(dark ? "" : "-light").png"))
            }
        }

        model.activate()
        try await settle()
        try write("1-recent")
        try write("1-recent-solid", options: .init(highContrast: true, reduceTransparency: true))

        model.setQuery("error[E0382]")
        try await settle()
        // The pointer rests on the strip: a ghost line and a card, while the playhead stays.
        let strip = controller.content.timeline
        let span = strip.layout.secondsPerPoint * strip.layout.width
        strip.setVisibleSeconds(4 * 3600)
        try await settle()
        strip.skim(toX: strip.layout.x(forTimeMS: now - 6_190_000))
        try await eventually { model.skimTask == nil && model.skimPreview?.image != nil }
        try write("2-english")
        strip.skim(toX: nil)
        strip.setVisibleSeconds(span)

        model.setQuery("ה-deploy")
        try await settle()
        _ = model.handle(.copy)
        try write("3-hebrish")
        _ = model.handle(.actions)
        try write("4-actions")
        _ = model.handle(.escape)

        model.setSource(.meetings)
        model.setQuery("סטטוס")
        try await settle()
        try await eventually { model.meeting != nil && model.playback != nil }
        if let meeting = model.meeting, let chunk = meeting.chunks.firstIndex(where: { $0.text.contains("הסטטוס") }) {
            model.seekWord(chunk: chunk, word: 3)
        }
        try await settle()
        try write("5-meeting")

        if let call = model.meeting {
            let start = call.startMS + 12_000
            model.setTimeRange(.custom(startMS: start, endMS: start + 23_999))
            try await settle()
            try write("5-selection")
            let range = start..<(start + 24_000)
            let choices = try await ClipArchive(store: store).choices(in: range, preferredMeeting: call.id)
            let review = ClipExportReview(choices: choices, selection: range, archiveHome: store.paths.home)
            review.alert.layout()
            let sheet = try #require(review.alert.window.contentView)
            sheet.layoutSubtreeIfNeeded()
            let image = try #require(sheet.bitmapImageRepForCachingDisplay(in: sheet.bounds))
            sheet.cacheDisplay(in: sheet.bounds, to: image)
            let png = try #require(image.representation(using: .png, properties: [:]))
            try png.write(to: directory.appending(path: "5-export.png"))
            model.setTimeRange(.any)
        }

        model.setSource(.all)
        model.setQuery("")
        try await settle()
        model.jump(toTime: now - 7_000_000)
        try await settle()
        try write("6-gap")

        model.setQuery("nothing like this was ever on screen")
        try await settle()
        try write("7-empty")

        model.setQuery("")
        model.setTimeRange(.last30Minutes)
        try await settle()
        model.openTimePanel(.range)
        try write("8-time-range")
        model.openTimePanel(.jump)
        try write("9-go-to-time")
        model.closeTimePanel()
    }

    /// The SwiftUI windows and the menu popover, in light and dark, drawn from invented values.
    @Test(.enabled(if: directory != nil))
    func renderTheMenuAndWindows() async throws {
        let store = try scratchStore()
        let settings = SettingsStore(paths: store.paths, database: store)
        settings.update { $0.backupDestinationPath = "/Volumes/Backup" }
        try store.addExclusion(.bundleID, "com.example.bank")
        try store.addExclusion(.titleRegex, "(?i)private browsing")
        let audit = try AuditStore(store.paths, logQueries: true)
        for (tool, outcome) in [("search_memory", "ok"), ("get_screenshot", "SCOPE_DENIED"), ("get_timeline", "ok")] {
            try audit.record(
                client: "claude-code", tool: tool, scope: "{}",
                query: tool == "search_memory" ? "שלום token_claim" : nil,
                ids: [], count: 3, bytes: 5120, outcome: outcome)
        }
        let keys = shortcut()

        let actions = MenuPopoverActions(
            openHUD: {}, toggleCapture: {}, openAudit: {}, openSettings: {}, openSetup: { _ in }, copyDiagnostics: {},
            quit: {},
            holdMicrophone: { _ in }, setLanguage: { _ in }, refresh: {})
        var content = MenuPopoverContent()
        content.health = MenuHealthTests.healthy()
        content.statistics = .init(frames: 48_213, segments: 1204, mediaBytes: 13 << 30, budgetBytes: 40 << 30)
        content.hotKey = "⌘⇧Space"
        content.requested = true
        try await write("menu-recording", MenuPopoverView(content, actions: actions))
        content.health.audioSilent = true
        content.health.hotKeyConflict = "⌘⇧Space is in use by another app."
        content.health.missingModels = [.rivok, .hebrewSpeech]
        content.health.freeBytes = 12 << 30
        content.hotKey = nil
        try await write("menu-degraded", MenuPopoverView(content, actions: actions))
        content.fixture = "demo"
        content.health = MenuHealth()
        try await write("menu-fixture", MenuPopoverView(content, actions: actions))

        let installer = ModelInstaller(paths: store.paths, runner: FakeRunner())
        for tab in SettingsView.Pane.allCases {
            try await write(
                "settings-\(tab)", SettingsView(store: settings, hotKeys: keys, installer: installer, pane: tab))
        }
        try await write(
            "audit", AuditLogView(model: AuditLogModel(paths: store.paths), settings: settings),
            CGSize(width: 920, height: 400))
    }

    /// Every page of Setup, with one installed pack, one halfway and one waiting.
    @Test(.enabled(if: directory != nil))
    func renderSetup() async throws {
        let store = try scratchStore()
        let settings = SettingsStore(paths: store.paths, database: store)
        let keys = shortcut()
        try provision(.rivok, in: store.paths)
        let runner = FakeRunner()
        let installer = ModelInstaller(paths: store.paths, runner: runner, freeBytes: { _ in .max })
        func setup(
            _ step: OnboardingStep, _ states: [Permission: PermissionState] = [:], installer: ModelInstaller,
            bundle: String = "/Applications/Recalld.app"
        ) async -> OnboardingModel {
            let model = OnboardingModel(
                settings: settings, inspector: OnboardingTests.Fixed(states: states), installer: installer, step: step,
                actions: OnboardingTests.Log().actions, bundle: URL(filePath: bundle),
                probe: { _, _ in "FileVault is On." }, openDemo: {})
            await model.refresh()
            await model.checkFileVault()
            return model
        }
        func view(_ model: OnboardingModel) -> OnboardingView { OnboardingView(model: model, hotKeys: keys, done: {}) }
        try await write("setup-1-welcome", view(await setup(.welcome, installer: installer)))
        try await write("setup-1-welcome-bare", view(await setup(.welcome, installer: installer, bundle: "/x/debug")))
        try await write(
            "setup-2-screen", view(await setup(.screenRecording, [.screenRecording: .missing], installer: installer)))
        let waiting = await setup(.screenRecording, [.screenRecording: .missing], installer: installer)
        waiting.performPrimary()
        try await write("setup-2-screen-relaunch", view(waiting))
        try await write("setup-3-accessibility", view(await setup(.accessibility, installer: installer)))
        try await write(
            "setup-3-granted", view(await setup(.accessibility, [.accessibility: .granted], installer: installer)))
        try await write("setup-6-models-idle", view(await setup(.models, installer: installer)))
        installer.installAll()
        runner.say(
            #"{"type":"progress","pack":"hebrew_speech","downloaded_bytes":812000000,"total_bytes":1636622464,"speed_bps":48200000,"file":"x"}"#
        )
        try await write("setup-6-models", view(await setup(.models, installer: installer)))
        let everything = Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, PermissionState.granted) })
        try await write("setup-7-ready", view(await setup(.ready, everything, installer: installer)))
        try await write("setup-7-missing", view(await setup(.ready, installer: installer)))
        installer.cancelAll()
        runner.end(143)
    }

    private func shortcut() -> HotKeyController {
        let keys = HotKeyController(
            action: {}, registrar: { (GlobalHotKey($0, action: $1), noErr) }, systemShortcuts: { [] })
        keys.apply(.standard)
        return keys
    }

    private func write(_ name: String, _ view: some View, _ size: CGSize? = nil) async throws {
        let directory = URL(filePath: try #require(Self.directory), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let host = NSHostingView(
                rootView: view.background(Color(nsColor: .windowBackgroundColor)).environment(\.appearsActive, true)
            )
            // Never ordered in. A window gives the controls their active look and an appearance.
            let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            window.setContentSize(size ?? host.fittingSize)
            try await Task.sleep(for: .milliseconds(400))
            window.setContentSize(size ?? host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let png = try #require(image.representation(using: .png, properties: [:]))
            let suffix = appearance == .aqua ? "light" : "dark"
            try png.write(to: directory.appending(path: "\(name)-\(suffix).png"))
        }
    }
}
