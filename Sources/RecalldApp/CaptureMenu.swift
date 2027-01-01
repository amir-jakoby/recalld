import AppKit
import RecalldCapture
import RecalldCore
import RecalldMedia
import RecalldUI
import SwiftUI

/// Bridges AppKit lifecycle callbacks to the single `CaptureMenu.shared` instance so
/// `@NSApplicationDelegateAdaptor` can never split state from `RecalldApp.init()`.
@MainActor
final class RecalldAppDelegate: NSObject, NSApplicationDelegate {
    private var statusBar: StatusBarController?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // A bare binary has no Info.plist to say so.
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusBar = StatusBarController(menu: CaptureMenu.shared, hud: HUDLauncher.shared)
        CaptureMenu.shared.applicationDidFinishLaunching(notification)
    }

    /// Recalld lives in the menu bar. Closing Settings must not end capture.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        CaptureMenu.shared.applicationShouldTerminate(sender)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.last else { return }
        HUDLauncher.shared.open(url: url)
    }
}

/// Capture controls and health for the menu bar. Startup performs recovery only. Explicit
/// Start Capture is the boundary for live permission requests.
@MainActor
final class CaptureMenu: NSObject, ObservableObject {
    static let shared = CaptureMenu()
    @Published private(set) var requested = false
    @Published private(set) var busy = true
    @Published private(set) var manual = false
    @Published private(set) var indexWhilePaused = true
    @Published private(set) var autoTranscribeDuringCalls = true
    @Published private(set) var health = MenuHealth()
    @Published private(set) var statistics: DatabaseStore.Statistics?
    @Published private(set) var watchedWindows: [WatchedWindowRecord] = []
    @Published private(set) var availableWindows: [AvailableWindowInfo] = []
    @Published private(set) var indexingRateFPS: Double?
    private var lastIndexSample: (processed: Int, uptime: TimeInterval)?
    /// The HUD's language switch writes this too, so every choice is saved here.
    @Published var mode = MeetingLanguageMode.auto {
        didSet { settings?.update { $0.meetingLanguage = mode } }
    }
    private(set) var capture: CaptureCoordinator?
    @Published private(set) var recordingCallAudio = false
    private var callIndicator: Task<Void, Never>?
    private(set) var settings: SettingsStore?
    private(set) var store: DatabaseStore?
    private(set) var permissions: (any PermissionInspecting)?
    private(set) var installer: ModelInstaller?
    private var update: Task<Void, Never>?
    private var languageChange: Task<Void, Never>?
    private var indexWhilePausedChange: Task<Void, Never>?
    private var autoTranscribeDuringCallsChange: Task<Void, Never>?

    /// `live` is false in fixture mode. No coordinator exists there, so nothing can capture.
    func configure(_ store: DatabaseStore, settings: SettingsStore, live: Bool = true) {
        self.store = store
        self.settings = settings
        permissions = SystemPermissionInspector(store: store)
        mode = settings.settings.meetingLanguage
        indexWhilePaused = settings.settings.indexWhilePaused
        autoTranscribeDuringCalls = settings.settings.autoTranscribeDuringCalls
        settings.onChange = { [weak self] in self?.apply($0, $1) }
        if live { capture = CaptureCoordinator(store: store) }
        let installer = ModelInstaller(paths: store.paths)
        installer.onPackInstalled = { [weak self] _ in self?.modelsInstalled() }
        self.installer = installer
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let capture, let settings else { return }
        let saved = settings.settings
        if !saved.onboardingDismissed { AppWindows.shared.showSetup() }
        callIndicator = Task { [weak self] in
            for await active in await capture.meetingRecordingUpdates() {
                guard let self, !Task.isCancelled else { break }
                self.recordingCallAudio = active
            }
        }
        update = Task { [weak self] in
            do {
                // Saved choices are in place before the first frame or meeting can exist.
                await capture.setBilingual(
                    always: saved.alwaysBilingualOCR, appBundles: Set(saved.hebrewAppBundles))
                try await capture.setMeetingLanguage(saved.meetingLanguage)
                try await capture.setIndexWhilePaused(saved.indexWhilePaused)
                try await capture.setAutoTranscribeDuringCalls(saved.autoTranscribeDuringCalls)
                try await capture.setExcludePrivateBrowsing(saved.excludePrivateBrowsing)
                try await capture.setNeuralIndexingEnabled(saved.neuralEmbeddingsEnabled)
                try await capture.prepare()
                if saved.captureEnabled && saved.onboardingDismissed && CGPreflightScreenCaptureAccess() {
                    try await capture.start()
                    self?.requested = true
                }
            } catch {
                self?.health.archive = .unavailable
                return
            }
            self?.health.archive = .ready
            self?.busy = false
            await self?.refreshHealth(full: true)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { break }
                await self?.refreshHealth(full: false)
            }
        }
    }

    private func apply(_ old: AppSettings, _ new: AppSettings) {
        if new.meetingLanguage != mode { language(new.meetingLanguage) }
        if new.alwaysBilingualOCR != old.alwaysBilingualOCR || new.hebrewAppBundles != old.hebrewAppBundles {
            Task {
                await capture?.setBilingual(always: new.alwaysBilingualOCR, appBundles: Set(new.hebrewAppBundles))
            }
        }
        if new.neuralEmbeddingsEnabled != old.neuralEmbeddingsEnabled {
            Task { try? await capture?.setNeuralIndexingEnabled(new.neuralEmbeddingsEnabled) }
        }
        if new.indexWhilePaused != old.indexWhilePaused {
            indexWhilePaused = new.indexWhilePaused
            let previous = indexWhilePausedChange
            indexWhilePausedChange = Task {
                await previous?.value
                do {
                    try await capture?.setIndexWhilePaused(new.indexWhilePaused)
                    await refreshHealth()
                } catch { health.lastError = "indexing_toggle_failed" }
            }
        }
        if new.autoTranscribeDuringCalls != old.autoTranscribeDuringCalls {
            autoTranscribeDuringCalls = new.autoTranscribeDuringCalls
            let previous = autoTranscribeDuringCallsChange
            autoTranscribeDuringCallsChange = Task {
                await previous?.value
                do {
                    try await capture?.setAutoTranscribeDuringCalls(new.autoTranscribeDuringCalls)
                    await refreshHealth()
                } catch { health.lastError = "auto_transcribe_toggle_failed" }
            }
        }
        if new.excludePrivateBrowsing != old.excludePrivateBrowsing {
            Task {
                try? await capture?.setExcludePrivateBrowsing(new.excludePrivateBrowsing)
            }
        }
        if new.mediaBudgetGB != old.mediaBudgetGB { Task { await refreshStatistics() } }
    }

    private func refreshHealth(full: Bool = true) async {
        guard let capture, let store, let permissions else { return }
        let useClosedFastPath = !full && EnergySwitches.current.closedMenuOptimization
        let status = await capture.status()
        let report: PermissionReport
        if useClosedFastPath {
            EnergyCounters.shared.increment(\.closedMenuHealthRefreshes)
            report = await permissions.closedMenuReport(preserving: health.permissions)
        } else {
            EnergyCounters.shared.increment(\.openMenuHealthRefreshes)
            report = await permissions.report()
        }
        let backlog = try? await store.backlog()
        var next = health
        next.apply(status)
        next.permissions = report
        next.backlog = backlog ?? next.backlog
        updateIndexingRate(backlog: next.backlog, active: next.indexingActive && !next.recordingMeeting)
        let nowNS = Int64(DispatchTime.now().uptimeNanoseconds)
        if useClosedFastPath,
            let sharedFree = status.freeBytes,
            let updatedAtNS = status.freeBytesUpdatedAtNS,
            nowNS >= updatedAtNS,
            nowNS - updatedAtNS <= 5_000_000_000
        {
            next.freeBytes = sharedFree
            EnergyCounters.shared.increment(\.menuDiskReuses)
        } else {
            next.freeBytes = MacCaptureEnvironment.availableDiskBytes(at: store.paths.home)
            EnergyCounters.shared.increment(\.menuDiskReads)
        }
        next.missingModels = ModelPack.missing(in: LocalModels(paths: store.paths))
        if next != health { health = next }
    }

    /// Hebrew text and audio that waited for a model are read now, and the banner goes away.
    private func modelsInstalled() {
        Task {
            await capture?.modelsInstalled()
            await refreshHealth()
        }
    }

    /// Runs only while the popover is open.
    func refreshStatistics() async {
        let next = try? await store?.statistics()
        if next != statistics { statistics = next }
        if let capture {
            let watched = await capture.watchedWindows()
            if watched != watchedWindows { watchedWindows = watched }
            let avail = await capture.listAvailableWindows()
            if avail != availableWindows { availableWindows = avail }
        }
        await refreshHealth()
    }

    func pinWatchedWindow(_ info: AvailableWindowInfo) {
        guard let capture else { return }
        Task {
            _ = try? await capture.pinWatchedWindow(info)
            watchedWindows = await capture.watchedWindows()
        }
    }

    func unpinWatchedWindow(_ id: Int64) {
        guard let capture else { return }
        Task {
            try? await capture.unpinWatchedWindow(id: id)
            watchedWindows = await capture.watchedWindows()
        }
    }

    private func updateIndexingRate(backlog: DatabaseStore.Backlog, active: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let processed = backlog.completedWork
        guard active, backlog.pictures > 0 || backlog.audio > 0 else {
            lastIndexSample = nil
            if indexingRateFPS != nil { indexingRateFPS = nil }
            return
        }
        if let prev = lastIndexSample {
            let dt = now - prev.uptime
            let delta = processed - prev.processed
            if dt >= 0.8 && delta >= 0 {
                let instant = Double(delta) / dt
                if let current = indexingRateFPS {
                    let next = current * 0.65 + instant * 0.35
                    if next != current { indexingRateFPS = next }
                } else if instant > 0 {
                    indexingRateFPS = instant
                }
                lastIndexSample = (processed, now)
            }
        } else {
            lastIndexSample = (processed, now)
        }
    }

    func toggleCapture() {
        guard let capture, !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                if requested {
                    try await capture.setManualMicrophone(false)
                    manual = false
                    try await capture.pause()
                } else {
                    try await capture.start()
                }
                requested.toggle()
                let nextEnabled = requested
                settings?.update { $0.captureEnabled = nextEnabled }
                await refreshHealth()
            } catch { health.lastError = "capture_transition_failed" }
        }
    }

    func microphone(_ enabled: Bool) {
        guard let capture else { return }
        Task {
            do {
                try await capture.setManualMicrophone(enabled)
                manual = enabled
                await refreshHealth()
            } catch { health.lastError = "mic_unavailable" }
        }
    }

    func setIndexWhilePaused(_ enabled: Bool) {
        if let settings {
            settings.update { $0.indexWhilePaused = enabled }
        } else {
            indexWhilePaused = enabled
        }
    }

    func setAutoTranscribeDuringCalls(_ enabled: Bool) {
        if let settings {
            settings.update { $0.autoTranscribeDuringCalls = enabled }
        } else {
            autoTranscribeDuringCalls = enabled
        }
    }

    func indexNow() {
        guard let capture else { return }
        Task {
            await capture.indexNow()
            await refreshHealth()
            await refreshStatistics()
        }
    }

    /// Changes run one after another, so the last click wins in capture as well as on screen.
    func language(_ next: MeetingLanguageMode) {
        guard let capture else {
            mode = next
            return
        }
        let previous = languageChange
        languageChange = Task {
            await previous?.value
            do {
                try await capture.setMeetingLanguage(next)
                mode = next
            } catch {
                health.lastError = "meeting_language_unavailable"
                settings?.update { $0.meetingLanguage = mode }
            }
        }
    }

    func copyDiagnostics(hotKeyConflict: String?) {
        guard let store else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.refreshHealth(full: true)
            let stats = (try? await store.statistics()) ?? self.statistics
            var snapshot = self.health
            snapshot.hotKeyConflict = hotKeyConflict
            let text = snapshot.diagnostics(
                version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
                bundle: Bundle.main.bundleIdentifier ?? RecalldPaths.development, statistics: stats,
                models: LocalModels(paths: store.paths).folders)
            NSPasteboard.general.prepareForNewContents(with: [.currentHostOnly])
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A download must not outlive the app that shows it. What arrived stays on disk.
        installer?.cancelAll()
        guard let capture else { return .terminateNow }
        update?.cancel()
        callIndicator?.cancel()
        busy = true
        Task {
            try? await capture.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
