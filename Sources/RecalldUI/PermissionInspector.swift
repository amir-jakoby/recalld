import AVFoundation
import AppKit
import ApplicationServices
import CoreGraphics
import EventKit
import GRDB
import RecalldCapture
import RecalldCore
import SwiftUI

public enum Permission: String, Sendable, CaseIterable, Identifiable {
    case screenRecording, accessibility, systemAudio, microphone, calendar
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility"
        case .systemAudio: "System Audio Recording Only"
        case .microphone: "Microphone"
        case .calendar: "Calendar"
        }
    }

    /// The name on the button in Setup.
    var shortTitle: String { self == .systemAudio ? "System Audio" : title }

    /// Recalld can do nothing without pictures. Everything else adds to them.
    public var isRequired: Bool { self == .screenRecording }

    /// Whether the matching System Settings pane accepts dragging an `.app` directly onto its list.
    public var supportsDragDrop: Bool {
        switch self {
        case .screenRecording, .accessibility, .systemAudio: true
        case .microphone, .calendar: false
        }
    }

    /// Short title shown on the miniature System Settings preview in Setup.
    var settingsPaneName: String {
        switch self {
        case .screenRecording: "Screen & System Audio"
        case .accessibility: "Device Control & Data Access"
        case .systemAudio: "Screen & System Audio"
        case .microphone: "Microphone"
        case .calendar: "Calendars"
        }
    }

    /// The `tccutil` service name used to detect a stale code-signing entry when System Settings
    /// shows Recalld enabled while the live API still reports missing.
    public var tccService: String? {
        switch self {
        case .screenRecording: "ScreenCapture"
        case .accessibility: "Accessibility"
        case .systemAudio, .microphone, .calendar: nil
        }
    }

    public var purpose: String {
        switch self {
        case .screenRecording: "Saves pictures of the active display, so you can search what you have seen."
        case .accessibility: "Reads the visible text of the focused field. Recalld never controls other apps."
        case .systemAudio: "Records what you hear in meetings, as its own track."
        case .microphone: "Records your voice during meetings, or while you hold the mic open."
        case .calendar:
            "Reads local meeting titles and 1-on-1 attendee names automatically. Read-only — never edits or sends anything."
        }
    }

    var symbol: String {
        switch self {
        case .screenRecording: "rectangle.dashed.badge.record"
        case .accessibility: "accessibility"
        case .systemAudio: "speaker.wave.2.fill"
        case .microphone: "mic.fill"
        case .calendar: "calendar"
        }
    }

    @MainActor var tint: Color {
        switch self {
        case .screenRecording: Ink.accent
        case .accessibility: Ink.indigo
        case .systemAudio: Ink.teal
        case .microphone: Color(nsColor: HUDTheme.color(.conversation))
        case .calendar: Ink.warning
        }
    }

    /// The pane in System Settings, Privacy & Security.
    public var settingsURL: URL {
        let pane =
            switch self {
            case .screenRecording: "Privacy_ScreenCapture"
            case .accessibility: "Privacy_Accessibility"
            case .systemAudio: "Privacy_AudioCapture"
            case .microphone: "Privacy_Microphone"
            case .calendar: "Privacy_Calendars"
            }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
    }
}

public enum PermissionState: String, Sendable {
    case granted
    /// Off, and macOS does not say whether the user was ever asked.
    case missing
    case denied
    /// macOS has not asked yet, or offers no way to check without asking.
    case unknown
}

public struct PermissionReport: Sendable, Equatable {
    public var states: [Permission: PermissionState]
    public init(_ states: [Permission: PermissionState] = [:]) { self.states = states }
    public subscript(_ permission: Permission) -> PermissionState { states[permission] ?? .unknown }
}

/// Status checks that never show a prompt. Tests supply a fixed report.
public protocol PermissionInspecting: Sendable {
    func report() async -> PermissionReport
    /// Lightweight check used while the menu popover is closed: refreshes only Screen Recording
    /// (the sole permission reflected by the menu bar icon) without querying EventKit or audio TCC.
    func closedMenuReport(preserving previous: PermissionReport) async -> PermissionReport
}

extension PermissionInspecting {
    public func closedMenuReport(preserving previous: PermissionReport) async -> PermissionReport {
        await report()
    }
}

public struct SystemPermissionInspector: PermissionInspecting {
    private let store: DatabaseStore
    public init(store: DatabaseStore) { self.store = store }

    public func report() async -> PermissionReport {
        let microphone: PermissionState =
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: .granted
            case .notDetermined: .unknown
            default: .denied
            }
        let calendar: PermissionState =
            switch EKEventStore.authorizationStatus(for: .event) {
            case .fullAccess: .granted
            case .notDetermined: .unknown
            default: .denied
            }
        return PermissionReport([
            .screenRecording: CGPreflightScreenCaptureAccess() ? .granted : .missing,
            .accessibility: AXIsProcessTrusted() ? .granted : .missing,
            .systemAudio: await systemAudio(), .microphone: microphone, .calendar: calendar,
        ])
    }

    public func closedMenuReport(preserving previous: PermissionReport) async -> PermissionReport {
        var next = previous
        next.states[.screenRecording] = CGPreflightScreenCaptureAccess() ? .granted : .missing
        return next
    }

    /// macOS has no silent check for audio taps. The capture heartbeat of this very process
    /// knows once a tap has started, and an explicit probe during Setup verifies it immediately.
    func systemAudio() async -> PermissionState {
        let pid = ProcessInfo.processInfo.processIdentifier
        let saved = try? await store.pool.read { db in
            try String.fetchOne(
                db, sql: "SELECT perm_system_audio FROM runtime_status WHERE app_pid=?", arguments: [pid])
        }
        if let state = saved.flatMap(PermissionState.init(rawValue:)) { return state }
        return SystemAudioTapAdapter.accessVerified ? .granted : .unknown
    }
}

/// What the buttons in Setup do. Every one of these runs only on a click.
@MainActor
public struct PermissionActions {
    public var request: (Permission) -> Void
    public var openSettings: (Permission) -> Void
    public var relaunch: () -> Void
    public var resetStale: (Permission) async -> Bool
    public init(
        request: @escaping (Permission) -> Void, openSettings: @escaping (Permission) -> Void,
        relaunch: @escaping () -> Void,
        resetStale: @escaping (Permission) async -> Bool = { _ in false }
    ) {
        self.request = request
        self.openSettings = openSettings
        self.relaunch = relaunch
        self.resetStale = resetStale
    }

    /// Asking also puts the app on the list in System Settings, where the user can switch it on
    /// later.
    public static let system = PermissionActions(
        request: { permission in
            switch permission {
            case .screenRecording: _ = CGRequestScreenCaptureAccess()
            case .accessibility:
                // The value of kAXTrustedCheckOptionPrompt, a global C variable Swift 6 will not read.
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            case .microphone: AVCaptureDevice.requestAccess(for: .audio) { _ in }
            case .systemAudio: Task { await SystemAudioTapAdapter.requestAccess() }
            case .calendar: Task { _ = try? await EKEventStore().requestFullAccessToEvents() }
            }
        },
        openSettings: { NSWorkspace.shared.open($0.settingsURL) }, relaunch: { Relauncher.relaunch() },
        resetStale: { permission in
            guard let service = permission.tccService, let bundleID = Bundle.main.bundleIdentifier else {
                return false
            }
            return await Task.detached(priority: .utility) {
                SystemProbe.resetTCC(service: service, bundleID: bundleID)
            }.value
        })
}

/// Quits and starts again. A small shell waits for this process to end, because the archive
/// allows one writer and capture needs a moment to seal its files.
public enum Relauncher {
    private static let script = """
        pid=$1; shift
        for _ in $(seq 150); do kill -0 "$pid" 2>/dev/null || exec "$@"; sleep 0.2; done
        """

    /// Everything travels as separate arguments, so a path with spaces or quotes stays intact.
    static func arguments(
        pid: Int32, bundle: URL, executable: URL, arguments: [String], environment: [String: String]
    ) -> [String] {
        let command: [String]
        if bundle.pathExtension == "app" {
            // Launch Services starts apps without the caller's environment.
            let home = environment["RECALLD_HOME"].map { ["--env", "RECALLD_HOME=\($0)"] } ?? []
            command = ["/usr/bin/open"] + home + [bundle.path]
        } else {
            command = [executable.path] + arguments
        }
        return ["-c", script, "recalld-relaunch", String(pid)] + command
    }

    @MainActor public static func relaunch() {
        let info = ProcessInfo.processInfo
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = arguments(
            pid: info.processIdentifier, bundle: Bundle.main.bundleURL,
            executable: Bundle.main.executableURL ?? URL(filePath: info.arguments[0]),
            arguments: Array(info.arguments.dropFirst()), environment: info.environment)
        guard (try? process.run()) != nil else { return }
        NSApplication.shared.terminate(nil)
    }
}
