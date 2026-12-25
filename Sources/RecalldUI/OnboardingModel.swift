import AppKit
import RecalldCore
import RecalldMedia

/// Copies text for this Mac only, never to Universal Clipboard.
@MainActor
func copyLocally(_ text: String, to pasteboard: NSPasteboard) {
    pasteboard.prepareForNewContents(with: [.currentHostOnly])
    pasteboard.setString(text, forType: .string)
}

/// An invented bilingual archive in its own folder, with its own database. Trying the HUD
/// therefore never mixes demo content into real history.
public enum DemoArchive {
    public static func paths(in paths: RecalldPaths) -> RecalldPaths {
        RecalldPaths(home: paths.home.appending(path: "demo.noindex", directoryHint: .isDirectory))
    }

    /// Built fresh, because the demo morning ends "now".
    public static func build(in paths: RecalldPaths, nowMS: Int64 = Timestamp.now) async throws -> DatabaseStore {
        remove(from: paths)
        let store = try DatabaseStore(Self.paths(in: paths), readOnly: false)
        try await HUDFixture.installDemo(into: store, nowMS: nowMS)
        return store
    }

    public static func remove(from paths: RecalldPaths) {
        try? FileManager.default.removeItem(at: Self.paths(in: paths).home)
    }
}

/// The pages of Setup, in order. The raw value is what `settings.json` keeps.
public enum OnboardingStep: String, Codable, Sendable, CaseIterable {
    case welcome, screenRecording, accessibility, systemAudio, microphone, calendar, models, ready

    /// The four marks of the progress bar.
    public enum Stage: Int, Sendable, CaseIterable {
        case welcome, permissions, models, ready
        var title: String {
            switch self {
            case .welcome: "Welcome"
            case .permissions: "Permissions"
            case .models: "Models"
            case .ready: "Ready"
            }
        }
        var steps: [OnboardingStep] { OnboardingStep.allCases.filter { $0.stage == self } }
    }

    public var permission: Permission? { Permission(rawValue: rawValue) }
    public var stage: Stage {
        switch self {
        case .welcome: .welcome
        case .screenRecording, .accessibility, .systemAudio, .microphone, .calendar: .permissions
        case .models: .models
        case .ready: .ready
        }
    }
    var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    var next: OnboardingStep { Self.allCases[min(index + 1, Self.allCases.count - 1)] }
    var previous: OnboardingStep { Self.allCases[max(index - 1, 0)] }
}

/// Where Setup stands and what its one main button does. Nothing here asks macOS for anything
/// until that button is pressed.
@MainActor
public final class OnboardingModel: ObservableObject {
    public enum Demo: Equatable { case idle, preparing, failed }
    /// What the main button of a step does.
    public enum Primary: Equatable { case advance, grant, relaunch }

    @Published public private(set) var step = OnboardingStep.welcome
    /// False until the first status check, so a resumed Setup never flashes the wrong page.
    @Published public private(set) var started = false
    @Published public private(set) var permissions = PermissionReport()
    /// What was asked for since launch.
    @Published public private(set) var asked: Set<Permission> = []
    /// Permissions where macOS TCC still holds a granted row from an older build whose signature
    /// no longer matches this running app.
    @Published public private(set) var staleEntries: Set<Permission> = []
    @Published public private(set) var resettingStale = false
    /// macOS has just said yes. The checkmark shows for a moment, then the next step follows.
    @Published public private(set) var justGranted = false
    /// nil while checking, or when macOS did not answer.
    @Published public private(set) var fileVault: Bool?
    @Published public private(set) var demo = Demo.idle
    public let installer: ModelInstaller
    /// The app bundle dragged into System Settings panes that accept `.app` drops.
    public let bundleURL: URL
    /// A bare binary has no name of its own in System Settings. macOS lists the terminal instead.
    public let isBareBinary: Bool
    /// Runs before System Settings opens, so the window can step aside for it.
    public var makeRoom: () -> Void = {}
    private let settings: SettingsStore
    private let inspector: any PermissionInspecting
    private let actions: PermissionActions
    private let bundleID: String
    private let probe: SystemProbe.Run
    private let hold: () async -> Void
    private let openDemo: () async throws -> Void
    private var target: OnboardingStep?
    private var advancing: Task<Void, Never>?
    private var lastStaleProbe: [Permission: ContinuousClock.Instant] = [:]

    /// `step` opens one page, for example from a banner in the menu.
    public init(
        settings: SettingsStore, inspector: any PermissionInspecting, installer: ModelInstaller,
        step: OnboardingStep? = nil, actions: PermissionActions = .system, bundle: URL = Bundle.main.bundleURL,
        bundleID: String = Bundle.main.bundleIdentifier ?? "",
        probe: @escaping SystemProbe.Run = { SystemProbe.run($0, $1) },
        hold: @escaping () async -> Void = { try? await Task.sleep(for: .milliseconds(1100)) },
        openDemo: @escaping () async throws -> Void
    ) {
        self.settings = settings
        self.inspector = inspector
        self.installer = installer
        self.actions = actions
        self.bundleID = bundleID
        self.probe = probe
        self.hold = hold
        self.openDemo = openDemo
        target = step
        bundleURL = bundle
        isBareBinary = bundle.pathExtension != "app"
    }

    // MARK: Status

    /// Runs twice a second while the window is open. Checking never prompts.
    public func refresh() async {
        let report = await inspector.report()
        installer.refresh()
        let wasStarted = started
        let before = step.permission.map { permissions[$0] }
        if report != permissions { permissions = report }
        for permission in Permission.allCases where report[permission] == .granted {
            staleEntries.remove(permission)
        }
        if !wasStarted { start() }
        await checkStaleEntryIfNeeded(report: report)
        guard wasStarted, let permission = step.permission, before != .granted, report[permission] == .granted else {
            return
        }
        justGranted = true
        advancing = Task {
            await hold()
            if !Task.isCancelled { advance() }
        }
    }

    private func checkStaleEntryIfNeeded(report: PermissionReport) async {
        guard !isBareBinary, !bundleID.isEmpty, let permission = step.permission, let service = permission.tccService,
            report[permission] != .granted
        else { return }
        let now = ContinuousClock.now
        if let last = lastStaleProbe[permission], now - last < .seconds(2) { return }
        lastStaleProbe[permission] = now
        let id = bundleID
        let isStale = await Task.detached(priority: .utility) { [probe] in
            SystemProbe.tccGranted(service: service, bundleID: id, probe)
        }.value
        if isStale && permissions[permission] != .granted {
            staleEntries.insert(permission)
        } else {
            staleEntries.remove(permission)
        }
    }

    /// Clears a broken stale TCC row for Recalld's own bundle ID, then opens System Settings so
    /// the user can drag Recalld.app in fresh.
    public func clearStaleEntry(for permission: Permission) async {
        guard !resettingStale else { return }
        resettingStale = true
        defer { resettingStale = false }
        let cleared = await actions.resetStale(permission)
        lastStaleProbe[permission] = nil
        if cleared {
            staleEntries.remove(permission)
            makeRoom()
            actions.request(permission)
            actions.openSettings(permission)
        }
    }

    /// Continues where Setup stopped. A relaunch for Screen Recording therefore lands on the first
    /// step that is still open.
    private func start() {
        started = true
        if let target {
            move(to: target)
        } else if let saved = settings.settings.onboardingStep, saved != .ready {
            move(to: isDone(saved) ? next(after: saved) : saved)
        } else if settings.settings.onboardingStep == .ready || settings.settings.onboardingDismissed {
            // Opened again later. Show what still needs the user.
            move(to: [.screenRecording, .models].first { !isDone($0) } ?? .ready)
        }
    }

    public func checkFileVault() async {
        fileVault = await Task.detached { [probe] in SystemProbe.fileVault(probe) }.value
    }

    public func tryDemo() async {
        guard demo != .preparing else { return }
        demo = .preparing
        do {
            try await openDemo()
            demo = .idle
        } catch { demo = .failed }
    }

    // MARK: Steps

    private func isDone(_ step: OnboardingStep) -> Bool {
        if let permission = step.permission { return permissions[permission] == .granted }
        return step == .models && installer.allInstalled
    }

    /// Forward passes over what is already granted. Back visits every step.
    private func next(after step: OnboardingStep) -> OnboardingStep {
        var next = step.next
        while next.permission != nil, isDone(next) { next = next.next }
        return next
    }

    public func move(to next: OnboardingStep) {
        advancing?.cancel()
        advancing = nil
        justGranted = false
        step = next
        settings.update { $0.onboardingStep = next }
    }

    public func advance() { move(to: next(after: step)) }
    public func back() { move(to: step.previous) }

    /// Only Screen Recording is required. Models wait on disk, so they can come later too.
    public var canSkip: Bool {
        if let permission = step.permission { return !permission.isRequired && primary != .advance }
        return step == .models && !installer.allInstalled && !installer.isBusy
    }
    public func skip() { if canSkip { advance() } }

    /// Setup starts from the beginning the next time nothing is missing.
    public func finish() {
        advancing?.cancel()
        settings.update {
            $0.onboardingStep = nil
            $0.onboardingDismissed = true
        }
    }

    // MARK: The one button

    public var primary: Primary {
        guard let permission = step.permission, permissions[permission] != .granted else { return .advance }
        guard asked.contains(permission) else { return .grant }
        return switch permission {
        // macOS applies this one to a new process only.
        case .screenRecording: .relaunch
        // macOS never tells whether a tap is allowed, so waiting for an answer would not end.
        case .systemAudio: .advance
        case .accessibility, .microphone, .calendar: .grant
        }
    }

    public func performPrimary() {
        switch primary {
        case .advance: step == .ready ? finish() : advance()
        case .grant: grant()
        // The step is already saved, so the next process continues here.
        case .relaunch: actions.relaunch()
        }
    }

    /// Shows the prompt of macOS and opens the matching pane next to this window.
    private func grant() {
        guard let permission = step.permission else { return }
        asked.insert(permission)
        makeRoom()
        actions.request(permission)
        actions.openSettings(permission)
    }

    public func openSettingsAgain() { if let permission = step.permission { actions.openSettings(permission) } }
}
