import AppKit
import RecalldCapture
import RecalldCore
import RecalldMedia
import SwiftUI

/// What the menu bar icon says. Derived from plain values, so every state is testable.
public enum MenuHealthState: Equatable, Sendable {
    case recording
    case paused
    case permissionRequired
    case backlogged
    case storageTight
    case degraded(String)

    public var symbol: String {
        switch self {
        case .recording: "record.circle.fill"
        case .paused: "pause.circle"
        case .permissionRequired: "lock.circle"
        case .backlogged: "hourglass.circle"
        case .storageTight: "externaldrive.badge.exclamationmark"
        case .degraded: "exclamationmark.triangle"
        }
    }

    public var title: String {
        switch self {
        case .recording: "Recording"
        case .paused: "Paused"
        case .permissionRequired: "Permission Required"
        case .backlogged: "Indexing Is Behind"
        case .storageTight: "Storage Tight"
        case .degraded: "Needs Attention"
        }
    }

    /// Emerald while recording, amber while paused, coral when something needs the user.
    @MainActor var tint: Color {
        switch self {
        case .recording: Ink.success
        case .paused: Ink.warning
        case .permissionRequired, .backlogged, .storageTight, .degraded: Ink.danger
        }
    }
}

public struct MenuBanner: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable { case silentAudio, missingModels, hotKey, storage }
    public let kind: Kind
    public let text: String
    public var id: Kind { kind }
    /// The page of Setup that helps.
    var step: OnboardingStep? {
        switch kind {
        case .silentAudio: .systemAudio
        case .missingModels: .models
        case .hotKey, .storage: nil
        }
    }
    var symbol: String {
        switch kind {
        case .silentAudio: "speaker.slash"
        case .missingModels: "shippingbox"
        case .hotKey: "keyboard"
        case .storage: "externaldrive"
        }
    }
}

/// Everything the menu knows about capture. Holds codes, counts and sizes, never captured content.
public struct MenuHealth: Equatable, Sendable {
    public enum Archive: String, Sendable { case checking, ready, unavailable }

    /// Two minutes of a constantly changing screen at the default half frame per second.
    public static let pictureBacklog = 60
    public static let audioBacklog = 4

    public var archive = Archive.checking
    /// nil while capture runs.
    public var pausedReason: String? = "user_paused"
    public var permissions = PermissionReport()
    public var backlog = DatabaseStore.Backlog()
    public var freeBytes: Int64?
    public var audioSilent = false
    public var hardwareHEVC: Bool?
    public var lastError: String?
    public var recordingMeeting = false
    public var meetingBundle: String?
    public var meetingTitle: String?
    public var meetingStartedAtMS: Int64?
    public var activeSpeaker: String?
    public var userIdle = false
    public var indexingDeferred = false
    public var indexingActive = false
    public var missingModels: [ModelPack] = []
    public var hotKeyConflict: String?

    public init() {}

    public mutating func apply(_ status: CaptureStatus) {
        pausedReason = status.pausedReason
        audioSilent = status.audioSilent
        hardwareHEVC = status.hardwareHEVC
        lastError = status.lastError
        recordingMeeting = status.meetingID != nil
        meetingBundle = status.meetingBundle
        meetingTitle = status.meetingTitle
        meetingStartedAtMS = status.meetingStartedAtMS
        activeSpeaker = status.activeSpeaker
        userIdle = status.userIdle
        indexingDeferred = status.profile == .saver
        indexingActive = status.indexingActive
    }

    /// The first match wins: what stops capture, then what damages it, then what delays it.
    public var state: MenuHealthState {
        if archive == .unavailable { return .degraded("The archive could not be opened.") }
        if archive == .checking { return .paused }
        // A pause below 5 GiB is about storage. The user cannot resume by pressing Start.
        if pausedReason == "low_disk" { return .storageTight }
        if permissions[.screenRecording] != .granted { return .permissionRequired }
        if pausedReason != nil { return .paused }
        if let lastError, !Self.provisioning.contains(lastError) { return .degraded(Self.explain(lastError)) }
        if audioSilent && !recordingMeeting { return .degraded("System audio is silent.") }
        if hardwareHEVC == false { return .degraded("The video encoder is unavailable. Recalld saves still images.") }
        if let freeBytes, RetentionWorker.policy(freeBytes: freeBytes) != .normal { return .storageTight }
        if !recordingMeeting && (backlog.pictures >= Self.pictureBacklog || backlog.audio >= Self.audioBacklog) {
            return .backlogged
        }
        return .recording
    }

    /// One plain sentence below the state's name.
    public var detail: String {
        switch state {
        case .degraded(let reason): return reason
        case .permissionRequired: return "Allow Screen Recording in Setup, then relaunch."
        case .storageTight:
            return pausedReason == nil
                ? "Less than 20 GB is free. The oldest recordings are being removed."
                : "Less than 5 GB is free. Capture resumes when space is available."
        case .backlogged:
            let waiting = "\(backlog.pictures) pictures and \(backlog.audio) audio files are waiting."
            return missingModels.isEmpty ? waiting : waiting + " Some need models that are missing."
        case .paused:
            if archive == .checking { return "Checking the archive…" }
            if pausedReason == "user_paused", indexingActive, backlog.pictures > 0 || backlog.audio > 0 {
                let parts = [
                    backlog.pictures > 0
                        ? "\(backlog.pictures) \(backlog.pictures == 1 ? "picture" : "pictures")" : nil,
                    backlog.audio > 0
                        ? "\(backlog.audio) \(backlog.audio == 1 ? "audio chunk" : "audio chunks")" : nil,
                ].compactMap { $0 }
                return "Recording is paused. Indexing \(parts.joined(separator: " and "))…"
            }
            return Self.pauses[pausedReason ?? ""] ?? "Capture is paused."
        case .recording:
            if recordingMeeting { return activeMeetingDetail }
            if indexingDeferred { return "Saving power. Text is indexed later." }
            return userIdle ? "Waiting for activity." : "Screen and system audio are being saved."
        }
    }

    private var activeMeetingDetail: String {
        let label: String =
            if let title = meetingTitle, !title.isEmpty {
                "In \(title)"
            } else if let bundle = meetingBundle, !bundle.isEmpty {
                switch KnownApps.meetingDisplayName(for: bundle) {
                case "Slack": "In Slack Huddle"
                case "Meeting": "Recording a meeting"
                case let name: "In \(name) call"
                }
            } else {
                "Recording a meeting"
            }
        var parts = [label]
        if let started = meetingStartedAtMS {
            let mins = max(0, Int((Timestamp.now - started) / 60_000))
            if mins >= 1 { parts.append("\(mins)m") }
        }
        if let speaker = activeSpeaker, !speaker.isEmpty {
            parts.append("Speaking: \(speaker)")
        }
        if backlog.pictures >= Self.pictureBacklog || backlog.audio >= Self.audioBacklog {
            parts.append("Indexing behind")
        }
        return parts.joined(separator: " · ") + "."
    }

    public var banners: [MenuBanner] {
        var list: [MenuBanner] = []
        if let hotKeyConflict { list.append(.init(kind: .hotKey, text: hotKeyConflict)) }
        if audioSilent {
            list.append(
                .init(
                    kind: .silentAudio,
                    text: "System audio is silent. If something is playing, check System Audio Recording in Setup."))
        }
        if !missingModels.isEmpty {
            let count = missingModels.count
            list.append(
                .init(
                    kind: .missingModels,
                    text:
                        "\(count) of \(ModelPack.allCases.count) model packs \(count == 1 ? "is" : "are") missing. Hebrew text and transcripts wait for them."
                ))
        }
        if state != .storageTight, let freeBytes, RetentionWorker.policy(freeBytes: freeBytes) != .normal {
            list.append(.init(kind: .storage, text: "Disk space is low. Capture removes the oldest recordings first."))
        }
        return list
    }

    /// Waiting for a download the user has not made is not a fault. The models banner covers it.
    private static let provisioning: Set = ["rivok_not_provisioned", "whisper_not_provisioned"]
    private static let pauses = [
        "user_paused": "Nothing is being recorded.", "locked": "The screen is locked.",
        "sleep": "The display is asleep.",
        "thermal_critical": "This Mac is too hot.", "low_battery": "The battery is at 10% or less.",
    ]
    private static let explanations = [
        "screen_unavailable": "The screen cannot be recorded. Check Screen Recording in Setup.",
        "system_unavailable": "System audio cannot be recorded. Check System Audio Recording in Setup.",
        "mic_unavailable": "The microphone cannot be recorded. Check Microphone in Setup.",
        "frame_write_failed": "Pictures cannot be saved.", "audio_write_failed": "Audio cannot be saved.",
    ]
    /// Error codes are opaque identifiers. An unknown one is shown as words.
    static func explain(_ code: String) -> String {
        explanations[code] ?? "Problem: " + code.replacingOccurrences(of: "_", with: " ") + "."
    }

    /// For a bug report. Built from codes and counts, so it cannot contain captured content.
    public func diagnostics(
        version: String, bundle: String, statistics: DatabaseStore.Statistics?, models: [LocalModels.Folder]
    ) -> String {
        var report: Object = [
            "app_version": .string(version), "bundle_id": .string(bundle), "state": .string(state.title),
            "archive": .string(archive.rawValue), "paused_reason": pausedReason.map(JSON.string) ?? .null,
            "last_error": lastError.map(JSON.string) ?? .null, "audio_silent": .bool(audioSilent),
            "hardware_hevc": hardwareHEVC.map(JSON.bool) ?? .null, "free_bytes": freeBytes.map(JSON.int) ?? .null,
            "ocr_backlog": .int(Int64(backlog.pictures)), "audio_backlog": .int(Int64(backlog.audio)),
            "indexing_active": .bool(indexingActive), "hotkey_registered": .bool(hotKeyConflict == nil),
        ]
        report["permissions"] = .object(
            Permission.allCases.reduce(into: Object()) { $0[$1.rawValue] = .string(permissions[$1].rawValue) })
        report["models"] = .object(models.reduce(into: Object()) { $0[$1.name] = .bool($1.ready) })
        if let statistics {
            report["frames"] = .int(Int64(statistics.frames))
            report["segments"] = .int(Int64(statistics.segments))
            report["media_bytes"] = .int(statistics.mediaBytes)
            report["media_budget_bytes"] = statistics.budgetBytes.map(JSON.int) ?? .null
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(report)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

/// The item in the menu bar: a symbol, and "Dev" next to it in a development build. The menu bar
/// draws the symbol in its own color, so the build is spelled out.
public struct StatusItemFace: Equatable, Sendable {
    public static let identifier = "recalld.status-item"
    public let symbol, label, title: String
    private let badge: RecalldBrandMark.BadgeKind
    private let recordingCallAudio: Bool

    public init(health: MenuHealth, fixture: String?, production: Bool, recordingCallAudio: Bool = false) {
        self.recordingCallAudio = recordingCallAudio
        symbol = fixture == nil ? health.state.symbol : "theatermasks"
        let status = fixture == nil ? health.state.title : "Demo Archive"
        if recordingCallAudio {
            title = production ? "● REC" : "● REC Dev"
            label =
                "Recalld, Recording call audio" + (fixture == nil && health.state == .recording ? "" : ", " + status)
        } else {
            label = "Recalld, " + status
            title = production ? "" : "Dev"
        }
        badge = RecalldBrandMark.badge(for: fixture == nil ? health.state : nil, demo: fixture != nil)
    }

    @MainActor public func apply(to button: NSButton) {
        button.image = RecalldBrandMark.menuBarImage(for: badge)
        if recordingCallAudio {
            // A steady red record dot and a short text cue keep the template
            // health badge legible in either appearance and without color.
            let caption = NSMutableAttributedString(
                string: title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: NSColor.labelColor,
                ])
            caption.addAttribute(.foregroundColor, value: NSColor.systemRed, range: NSRange(location: 0, length: 1))
            button.attributedTitle = caption
        } else {
            button.title = title
        }
        button.toolTip = label
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        button.setAccessibilityLabel(label)
        button.setAccessibilityIdentifier(Self.identifier)
    }
}

/// The values the popover draws. The app fills it, tests and snapshots invent it.
public struct MenuPopoverContent {
    public var health = MenuHealth()
    public var statistics: DatabaseStore.Statistics?
    /// Set in `--hud-fixture` mode, where capture controls do not exist.
    public var fixture: String?
    public var production = false
    public var hotKey: String?
    public var requested = false
    public var busy = false
    public var manual = false
    public var indexWhilePaused = true
    public var autoTranscribeDuringCalls = true
    public var mode = MeetingLanguageMode.auto
    public var watchedWindows: [WatchedWindowRecord] = []
    public var availableWindows: [AvailableWindowInfo] = []
    /// Smoothed live indexing rate (frames per second), nil while idle or measuring.
    public var indexingRateFPS: Double?
    public init() {}
}

@MainActor
public struct MenuPopoverActions {
    public var openHUD, toggleCapture, openAudit, openSettings, copyDiagnostics, quit: () -> Void
    /// With the page that helps, or nil for wherever Setup stands.
    public var openSetup: (OnboardingStep?) -> Void
    public var holdMicrophone: @MainActor (Bool) -> Void
    public var setIndexWhilePaused: @MainActor (Bool) -> Void
    public var setAutoTranscribeDuringCalls: @MainActor (Bool) -> Void
    public var setLanguage: @MainActor (MeetingLanguageMode) -> Void
    public var pinWatchedWindow: @MainActor (AvailableWindowInfo) -> Void
    public var unpinWatchedWindow: @MainActor (Int64) -> Void
    public var instantRewind: () -> Void
    public var openHUDSource: @MainActor (SourceFilter) -> Void
    public var indexNow: @MainActor () -> Void
    public var openStorageSettings: () -> Void
    /// Repeats while the popover is open, so counting rows costs nothing the rest of the time.
    public var refresh: () async -> Void
    public init(
        openHUD: @escaping () -> Void, toggleCapture: @escaping () -> Void, openAudit: @escaping () -> Void,
        openSettings: @escaping () -> Void, openSetup: @escaping (OnboardingStep?) -> Void,
        copyDiagnostics: @escaping () -> Void,
        quit: @escaping () -> Void, holdMicrophone: @escaping @MainActor (Bool) -> Void,
        setIndexWhilePaused: @escaping @MainActor (Bool) -> Void = { _ in },
        setAutoTranscribeDuringCalls: @escaping @MainActor (Bool) -> Void = { _ in },
        setLanguage: @escaping @MainActor (MeetingLanguageMode) -> Void,
        pinWatchedWindow: @escaping @MainActor (AvailableWindowInfo) -> Void = { _ in },
        unpinWatchedWindow: @escaping @MainActor (Int64) -> Void = { _ in },
        instantRewind: @escaping () -> Void = {},
        openHUDSource: @escaping @MainActor (SourceFilter) -> Void = { _ in },
        indexNow: @escaping @MainActor () -> Void = {},
        openStorageSettings: @escaping () -> Void = {},
        refresh: @escaping () async -> Void
    ) {
        self.openHUD = openHUD
        self.toggleCapture = toggleCapture
        self.openAudit = openAudit
        self.openSettings = openSettings
        self.openSetup = openSetup
        self.copyDiagnostics = copyDiagnostics
        self.quit = quit
        self.holdMicrophone = holdMicrophone
        self.setIndexWhilePaused = setIndexWhilePaused
        self.setAutoTranscribeDuringCalls = setAutoTranscribeDuringCalls
        self.setLanguage = setLanguage
        self.pinWatchedWindow = pinWatchedWindow
        self.unpinWatchedWindow = unpinWatchedWindow
        self.instantRewind = instantRewind
        self.openHUDSource = openHUDSource
        self.indexNow = indexNow
        self.openStorageSettings = openStorageSettings
        self.refresh = refresh
    }
}

public struct MenuPopoverView: View {
    let content: MenuPopoverContent
    let actions: MenuPopoverActions
    @State private var copied = false

    public init(_ content: MenuPopoverContent, actions: MenuPopoverActions) {
        self.content = content
        self.actions = actions
    }

    public var body: some View {
        // One container, so neighboring glass shares its light instead of stacking.
        GlassEffectContainer(spacing: 6) {
            VStack(alignment: .leading, spacing: 10) {
                header
                if !content.health.banners.isEmpty { banners }
                if content.fixture == nil, content.health.backlog.pictures > 0 || content.health.backlog.audio > 0 {
                    IndexingProgressCard(
                        backlog: content.health.backlog,
                        active: content.health.indexingActive && !content.health.recordingMeeting,
                        inCall: content.health.recordingMeeting,
                        deferred: content.health.indexingDeferred,
                        rateFPS: content.indexingRateFPS)
                }
                Button(action: actions.openHUD) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                        Text("Open Recall HUD")
                        Spacer(minLength: 8)
                        if let hotKey = content.hotKey { Keycap(key: hotKey, onAccent: true) }
                    }
                }
                .buttonStyle(FaceButtonStyle(primary: true, height: 38))
                .accessibilityIdentifier("recalld.menu.open-hud")
                if content.fixture == nil { capture }
                if let statistics = content.statistics {
                    StatisticsCard(
                        statistics: statistics, backlog: content.health.backlog,
                        deferred: content.health.indexingDeferred,
                        onOpenFrames: { actions.openHUDSource(.screen) },
                        onOpenSegments: { actions.openHUDSource(.all) },
                        onIndexNow: actions.indexNow,
                        onOpenStorage: actions.openStorageSettings)
                }
                Rectangle().fill(Ink.hairline).frame(height: 1).padding(.top, 2)
                VStack(alignment: .leading, spacing: 1) {
                    MenuRow("MCP Access Audit…", "list.bullet.rectangle", actions.openAudit)
                        .accessibilityIdentifier("recalld.menu.audit")
                    MenuRow("Settings…", "gearshape", actions.openSettings)
                        .accessibilityIdentifier("recalld.menu.settings")
                    MenuRow("Setup & Permissions…", "checklist") { actions.openSetup(nil) }
                        .accessibilityIdentifier("recalld.menu.setup")
                    MenuRow(
                        copied ? "Diagnostics Copied" : "Copy Diagnostics", copied ? "checkmark" : "doc.on.clipboard"
                    ) {
                        actions.copyDiagnostics()
                        copied = true
                    }
                    .accessibilityIdentifier("recalld.menu.diagnostics")
                    MenuRow("Quit Recalld", "power", actions.quit).accessibilityIdentifier("recalld.menu.quit")
                }
            }
        }
        .padding(14)
        .frame(width: 340)
        .shellWash()
        .task {
            copied = false
            while !Task.isCancelled {
                await actions.refresh()
                let hasBacklog = content.health.backlog.pictures > 0 || content.health.backlog.audio > 0
                try? await Task.sleep(for: hasBacklog ? .milliseconds(1500) : .seconds(5))
            }
        }
    }

    private var banners: some View {
        VStack(spacing: 6) {
            ForEach(content.health.banners) { banner in
                // Nothing in the app frees disk space, so that banner only informs.
                if banner.kind == .storage {
                    BannerLabel(banner: banner, opens: false)
                } else {
                    Button {
                        banner.kind == .hotKey ? actions.openSettings() : actions.openSetup(banner.step)
                    } label: {
                        BannerLabel(banner: banner, opens: true)
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("recalld.menu.banner.\(banner.kind.rawValue)")
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            if content.fixture == nil {
                StatusOrb(
                    symbol: content.health.state.symbol, tint: content.health.state.tint,
                    live: content.health.state == .recording)
            } else {
                StatusOrb(symbol: "theatermasks", tint: Ink.indigo, live: false)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(content.fixture == nil ? content.health.state.title : "Demo Archive")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(Ink.primary)
                        .accessibilityIdentifier("recalld.menu.state")
                    Spacer(minLength: 0)
                    ChannelBadge(production: content.production)
                }
                Text(verbatim: content.fixture.map { "Fixture: \($0). Capture is off." } ?? content.health.detail)
                    .font(.system(size: 12)).foregroundStyle(Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("recalld.menu.detail")
            }
        }
    }

    private var capture: some View {
        VStack(alignment: .leading, spacing: 11) {
            Button(action: actions.toggleCapture) {
                HStack(spacing: 7) {
                    Image(systemName: content.requested ? "pause.fill" : "record.circle")
                        .foregroundStyle(content.requested ? Ink.warning : Ink.success)
                    Text(content.requested ? "Pause Capture" : "Start Capture")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(FaceButtonStyle()).disabled(content.busy)
            .accessibilityIdentifier("recalld.menu.toggle-capture")
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Record Meeting Now").font(.system(size: 12.5, weight: .medium)).foregroundStyle(Ink.primary)
                    Text(
                        content.manual
                            ? "Recording mic & system audio until turned off."
                            : "Calls auto-record. Turn on for in-person or missed calls."
                    )
                    .font(.system(size: 11)).foregroundStyle(Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Toggle("Record Meeting Now", isOn: Binding(get: { content.manual }, set: actions.holdMicrophone))
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
                    .disabled(content.busy || !content.requested)
                    .accessibilityIdentifier("recalld.menu.microphone")
            }
            .help(
                "Manually start and keep recording a meeting (mic and system audio) even when no call app is detected.")
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Index While Paused").font(.system(size: 12.5, weight: .medium)).foregroundStyle(Ink.primary)
                    Text(
                        content.indexWhilePaused
                            ? "OCR and call transcription keep running while paused."
                            : "Indexing pauses whenever recording is paused."
                    )
                    .font(.system(size: 11)).foregroundStyle(Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Toggle(
                    "Index While Paused",
                    isOn: Binding(get: { content.indexWhilePaused }, set: actions.setIndexWhilePaused)
                )
                .toggleStyle(.switch).controlSize(.small).labelsHidden()
                .disabled(content.busy)
                .accessibilityIdentifier("recalld.menu.index-while-paused")
            }
            .help(
                "Keep extracting text from captured frames and transcribing recorded meetings even when capture is paused."
            )
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-Transcribe During Calls")
                        .font(.system(size: 12.5, weight: .medium)).foregroundStyle(Ink.primary)
                    Text(
                        content.autoTranscribeDuringCalls
                            ? "Transcribes each minute on ANE during calls (OCR waits)."
                            : "Defers call transcription until the call ends."
                    )
                    .font(.system(size: 11)).foregroundStyle(Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Toggle(
                    "Auto-Transcribe During Calls",
                    isOn: Binding(
                        get: { content.autoTranscribeDuringCalls }, set: actions.setAutoTranscribeDuringCalls)
                )
                .toggleStyle(.switch).controlSize(.small).labelsHidden()
                .disabled(content.busy)
                .accessibilityIdentifier("recalld.menu.auto-transcribe-during-calls")
            }
            .help(
                "Transcribe completed audio segments on Apple Neural Engine while a call is live. Turn off to wait until the call ends."
            )
            VStack(alignment: .leading, spacing: 5) {
                Text("Meeting Language").font(.system(size: 11, weight: .medium)).foregroundStyle(Ink.secondary)
                LanguagePicker(mode: Binding(get: { content.mode }, set: actions.setLanguage))
                    .accessibilityIdentifier("recalld.menu.language")
            }
            if !content.watchedWindows.isEmpty || !content.availableWindows.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Watch Windows (Off-Screen)")
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(Ink.secondary)
                        Spacer(minLength: 4)
                        Menu {
                            if content.availableWindows.isEmpty {
                                Text("No eligible windows")
                            } else {
                                ForEach(content.availableWindows.prefix(20)) { win in
                                    Button("\(win.appName) — \(String(win.title.prefix(42)))") {
                                        actions.pinWatchedWindow(win)
                                    }
                                }
                            }
                        } label: {
                            Label("Pin…", systemImage: "pin")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .accessibilityIdentifier("recalld.menu.pin-window")
                    }
                    ForEach(content.watchedWindows) { pinned in
                        HStack(spacing: 6) {
                            Image(systemName: "eye.fill")
                                .font(.system(size: 10)).foregroundStyle(Ink.accent)
                            Text(
                                pinned.windowTitle.isEmpty
                                    ? pinned.appName : "\(pinned.appName) · \(pinned.windowTitle)"
                            )
                            .font(.system(size: 11)).foregroundStyle(Ink.primary).lineLimit(1)
                            Spacer(minLength: 4)
                            Button {
                                actions.unpinWatchedWindow(pinned.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11)).foregroundStyle(Ink.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Stop watching this window in the background")
                        }
                    }
                }
            }
            if content.health.recordingMeeting || content.manual {
                Button(action: actions.instantRewind) {
                    HStack(spacing: 7) {
                        Image(systemName: "gobackward.45")
                            .foregroundStyle(Ink.accent)
                        Text("What Did They Just Say? (45s)")
                        Spacer(minLength: 4)
                        Keycap(key: "⌥⇧R", onAccent: false)
                    }
                }
                .buttonStyle(FaceButtonStyle(height: 30))
                .accessibilityIdentifier("recalld.menu.instant-rewind")
            }
        }
        .padding(12).card()
    }
}

/// High-precision live indexing progress card with smooth gradient progress bar,
/// completed/remaining counts, throughput (frames/s), and ETA.
private struct IndexingProgressCard: View {
    let backlog: DatabaseStore.Backlog
    let active: Bool
    let inCall: Bool
    let deferred: Bool
    let rateFPS: Double?

    private var fraction: Double { backlog.fractionComplete }
    private var percentText: String {
        let pct = fraction * 100
        return pct >= 99.9 && (backlog.pictures > 0 || backlog.audio > 0)
            ? "99.9%" : String(format: "%.1f%%", pct)
    }

    private var statusTitle: String {
        if inCall { return "Indexing Paused · Live Call" }
        if deferred { return "Indexing Deferred · Power Saver" }
        return active ? "Indexing Archive" : "Indexing Paused"
    }

    private var accentColor: Color {
        if inCall || deferred || !active { return Ink.warning }
        return Ink.accent
    }

    private var etaText: String {
        if inCall { return "Resumes after call" }
        if deferred { return "Resumes on AC" }
        guard active else { return "Turn on Index While Paused" }
        guard let rate = rateFPS, rate >= 0.05 else { return "Measuring speed…" }
        let remaining = Double(backlog.pictures + backlog.audio)
        let seconds = Int((remaining / rate).rounded())
        let speedStr = rate >= 10 ? String(format: "%.0f/s", rate) : String(format: "%.1f/s", rate)
        let eta: String
        if seconds < 10 {
            eta = "<10s left"
        } else if seconds < 60 {
            eta = "~\(seconds)s left"
        } else if seconds < 3600 {
            let mins = max(1, (seconds + 30) / 60)
            eta = "~\(mins)m left"
        } else {
            let hrs = seconds / 3600
            let mins = (seconds % 3600) / 60
            eta = "~\(hrs)h \(mins)m left"
        }
        return "\(speedStr) · \(eta)"
    }

    private var countsText: String {
        let done = backlog.picturesProcessed
        let total = max(backlog.picturesTotal, done + backlog.pictures)
        var base = "\(done.formatted()) / \(total.formatted()) · \(backlog.pictures.formatted()) left"
        if backlog.audio > 0 {
            base += " + \(backlog.audio) audio"
        }
        return base
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Circle()
                    .fill(accentColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: accentColor.opacity(active ? 0.7 : 0), radius: 3)
                Text(statusTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Ink.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(percentText)
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(accentColor)
            }

            GeometryReader { proxy in
                let width = max(0, proxy.size.width)
                let fillW = max(width > 0 && fraction > 0 ? 6 : 0, width * fraction)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.10))
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: active && !inCall && !deferred
                                    ? [Ink.accent, Ink.indigo]
                                    : [Ink.warning.opacity(0.85), Ink.warning],
                                startPoint: .leading, endPoint: .trailing)
                        )
                        .frame(width: fillW)
                        .animation(.easeOut(duration: 0.35), value: fraction)
                }
            }
            .frame(height: 6)

            HStack(spacing: 6) {
                Text(countsText)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(Ink.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(etaText)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(active && !inCall && !deferred ? Ink.primary : Ink.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .card()
        .accessibilityIdentifier("recalld.menu.indexing-progress")
    }
}

/// The B3b Space-Black Time-Slice Prism emblem tinted with the live capture state, paired with a
/// crisp corner badge so status reads cleanly even without color.
private struct StatusOrb: View {
    let symbol: String
    let tint: Color
    let live: Bool

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            PrismEmblemView(size: 36, beamTint: tint, ambientTint: tint, livePulse: live)
            ZStack {
                Circle()
                    .fill(Color(red: 0.08, green: 0.09, blue: 0.12))
                    .frame(width: 15, height: 15)
                Circle()
                    .fill(tint.opacity(0.22))
                    .frame(width: 13.5, height: 13.5)
                Circle()
                    .stroke(tint.opacity(0.75), lineWidth: 0.9)
                    .frame(width: 13.5, height: 13.5)
                if live {
                    Circle().fill(tint).frame(width: 5.5, height: 5.5)
                } else {
                    Image(systemName: compactBadgeSymbol)
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(tint)
                }
            }
            .offset(x: 3, y: 3)
        }
        .frame(width: 38, height: 38)
        .accessibilityHidden(true)
    }

    private var compactBadgeSymbol: String {
        switch symbol {
        case "pause.circle": "pause.fill"
        case "lock.circle": "lock.fill"
        case "hourglass.circle": "hourglass"
        case "externaldrive.badge.exclamationmark": "externaldrive.fill"
        case "exclamationmark.triangle": "exclamationmark"
        default: symbol
        }
    }
}

private struct BannerLabel: View {
    let banner: MenuBanner
    let opens: Bool
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: banner.symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.warning)
                .frame(width: 18)
            Text(verbatim: banner.text).font(.system(size: 12)).foregroundStyle(Ink.primary)
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if opens {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(Ink.secondary)
            }
        }
        .padding(.vertical, 8).padding(.horizontal, 10)
        .background(Ink.warning.opacity(opens && hovering ? 0.20 : 0.12), in: shape)
        .overlay { Rim(radius: 10).stroke(Ink.warning.opacity(0.30)) }
        .contentShape(shape)
        .onHover { hovering = $0 }
    }
}

/// `Auto EN/HE`, `Hebrew`, `English`. The menu and Settings show the same control.
struct LanguagePicker: View {
    @Binding var mode: MeetingLanguageMode
    var body: some View {
        Picker("Meeting Language", selection: $mode) {
            Text("Auto EN/HE").tag(MeetingLanguageMode.auto)
            Text("Hebrew").tag(MeetingLanguageMode.he)
            Text("English").tag(MeetingLanguageMode.en)
        }
        .pickerStyle(.segmented).labelsHidden().buttonSizing(.flexible)
    }
}

/// Keeps a development build from being mistaken for the real archive.
struct ChannelBadge: View {
    let production: Bool
    var body: some View {
        StatusPill(text: production ? "PROD" : "DEV", tone: production ? Ink.success : Ink.warning)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(production ? "Production archive" : "Development archive")
    }
}

/// Three interactive stat tiles and clickable media budget bar.
private struct StatisticsCard: View {
    let statistics: DatabaseStore.Statistics
    let backlog: DatabaseStore.Backlog
    let deferred: Bool
    let onOpenFrames: () -> Void
    let onOpenSegments: () -> Void
    let onIndexNow: () -> Void
    let onOpenStorage: () -> Void
    @State private var triggeredIndexNow = false
    @State private var hoveringBudget = false

    private var pendingCount: Int { backlog.pictures + backlog.audio }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                StatTileButton(
                    value: statistics.frames.formatted(), name: "frames",
                    symbol: "photo.on.rectangle", emphasize: false,
                    tip: "Browse captured frames in Recall HUD",
                    identifier: "recalld.menu.stat.frames",
                    action: onOpenFrames)
                StatTileButton(
                    value: statistics.segments.formatted(), name: "segments",
                    symbol: "square.stack", emphasize: false,
                    tip: "Browse captured app segments & calls in Recall HUD",
                    identifier: "recalld.menu.stat.segments",
                    action: onOpenSegments)
                StatTileButton(
                    value: pendingCount.formatted(),
                    name: triggeredIndexNow && pendingCount > 0 ? "indexing…" : "to read",
                    symbol: pendingCount > 0 ? "bolt.fill" : "checkmark.circle",
                    emphasize: pendingCount > 0,
                    tip: pendingCount > 0
                        ? (deferred
                            ? "Paused on battery saver / low power — click to index now"
                            : "Click to boost indexing now")
                        : "Everything indexed — click to open Recall HUD",
                    identifier: "recalld.menu.stat.to-read"
                ) {
                    if pendingCount > 0 {
                        triggeredIndexNow = true
                        onIndexNow()
                    } else {
                        onOpenSegments()
                    }
                }
            }
            if let budget = statistics.budgetBytes, budget > 0 {
                let share = min(1, Double(statistics.mediaBytes) / Double(budget))
                Button(action: onOpenStorage) {
                    VStack(spacing: 6) {
                        ShareCapsule(share: share)
                        HStack(spacing: 4) {
                            Text(verbatim: "\(bytes(statistics.mediaBytes)) of \(bytes(budget)) media budget")
                            Spacer()
                            Text(share, format: .percent.precision(.fractionLength(0))).fontWeight(.semibold)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(hoveringBudget ? Ink.accent : Ink.tertiary)
                        }
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(Ink.secondary)
                    }
                    .padding(.vertical, 4).padding(.horizontal, 5)
                    .background(
                        hoveringBudget ? Ink.accentWash : .clear,
                        in: .rect(cornerRadius: 7, style: .continuous)
                    )
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .onHover { hoveringBudget = $0 }
                .help("Open Storage & media budget settings")
                .accessibilityIdentifier("recalld.menu.stat.storage")
            }
        }
        .onChange(of: pendingCount) { _, next in
            if next == 0 { triggeredIndexNow = false }
        }
    }
}

private struct StatTileButton: View {
    let value, name, symbol: String
    let emphasize: Bool
    let tip, identifier: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(verbatim: value).font(.system(size: 18, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Ink.primary).lineLimit(1).minimumScaleFactor(0.6)
                    Spacer(minLength: 0)
                    Image(systemName: symbol)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(hovering || emphasize ? Ink.accent : Ink.tertiary)
                        .opacity(hovering ? 1 : (emphasize ? 0.72 : 0))
                }
                Text(name).font(.system(size: 10.5))
                    .foregroundStyle(hovering ? Ink.primary : Ink.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8).padding(.horizontal, 10)
            .background(hovering ? Ink.accentWash : Ink.inset, in: shape)
            .overlay {
                Rim(radius: 9).stroke(hovering ? Ink.accent.opacity(0.45) : Ink.hairline)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(tip)
        .accessibilityIdentifier(identifier)
        .accessibilityElement(children: .combine)
    }
}

/// Binary units, so the 40 GiB budget reads as the "40 GB" the user picked.
func bytes(_ count: Int64) -> String { count.formatted(.byteCount(style: .memory, spellsOutZero: false)) }

private struct MenuRow: View {
    let title, symbol: String
    let action: () -> Void
    @State private var hovering = false
    init(_ title: String, _ symbol: String, _ action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(hovering ? Ink.accent : Ink.secondary).frame(width: 18)
                Text(title).font(.system(size: 13)).foregroundStyle(Ink.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).frame(height: 27)
            .background(hovering ? Ink.accentWash : .clear, in: .rect(cornerRadius: 7, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
    }
}
