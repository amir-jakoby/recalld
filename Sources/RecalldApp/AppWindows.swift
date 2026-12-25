import AppKit
import RecalldCore
import RecalldUI
import SwiftUI

/// Setup, Settings and the audit log. A menu bar app has no document windows, so these are
/// plain titled windows, built on first use and reused afterwards.
@MainActor
final class AppWindows: NSObject, NSWindowDelegate {
    static let shared = AppWindows()
    private enum Kind { case setup, settings, audit }
    private var windows: [Kind: NSWindow] = [:]
    private weak var menu: CaptureMenu?
    private weak var setup: OnboardingModel?
    private var hud: HUDLauncher { .shared }

    func attach(_ menu: CaptureMenu) { self.menu = menu }

    /// `step` opens one page. Without it Setup continues where it stopped.
    func showSetup(_ step: OnboardingStep? = nil) {
        if windows[.setup] != nil, let step { setup?.move(to: step) }
        // The title bar lies above the content.
        let size = CGSize(width: OnboardingView.size.width, height: OnboardingView.size.height + 32)
        show(.setup, title: "Setup & Permissions", size: size) {
            guard let settings = menu?.settings, let inspector = menu?.permissions, let installer = menu?.installer
            else { return nil }
            let model = OnboardingModel(
                settings: settings, inspector: inspector, installer: installer, step: step
            ) { [hud] in try await hud.showDemo(in: settings.paths) }
            model.makeRoom = { [weak self] in self?.stepAside() }
            setup = model
            return AnyView(
                OnboardingView(model: model, hotKeys: hud.hotKeys) { [weak self] in
                    self?.windows[.setup]?.close()
                })
        }
    }

    /// System Settings opens in the middle of the screen. Setup moves to the left edge, so both can
    /// be seen while the user turns a permission on.
    private func stepAside() {
        guard let window = windows[.setup], let screen = window.screen?.visibleFrame else { return }
        var frame = window.frame
        frame.origin.x = min(frame.origin.x, screen.minX + 24)
        window.setFrame(
            frame, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func showSettings(pane: SettingsView.Pane = .general) {
        if let existing = windows[.settings], pane != .general {
            // Rebuild when jumping straight to a specific pane (e.g. Storage from the media budget bar).
            existing.close()
        }
        show(.settings, title: "Recalld Settings", size: CGSize(width: 760, height: 572)) {
            guard let settings = menu?.settings, let installer = menu?.installer else { return nil }
            return AnyView(SettingsView(store: settings, hotKeys: hud.hotKeys, installer: installer, pane: pane))
        }
    }

    func showAudit() {
        show(.audit, title: "MCP Access Audit", size: CGSize(width: 920, height: 480)) {
            guard let settings = menu?.settings else { return nil }
            return AnyView(AuditLogView(model: AuditLogModel(paths: settings.paths), settings: settings))
        }
    }

    private func show(_ kind: Kind, title: String, size: CGSize, content: () -> AnyView?) {
        if windows[kind] == nil {
            guard let view = content() else { return }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = title
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            if kind != .settings { window.styleMask.insert(.miniaturizable) }
            if kind == .audit { window.styleMask.insert(.resizable) }
            // The content draws the whole window, so its color runs up behind the title.
            window.titlebarAppearsTransparent = true
            // The panes of Settings and the pages of Setup carry their own title.
            if kind != .audit { window.titleVisibility = .hidden }
            window.isReleasedWhenClosed = false
            window.delegate = self
            // SwiftUI sizes the window only after it is shown, too late for centering.
            window.setContentSize(size)
            window.center()
            windows[kind] = window
        }
        NSApplication.shared.activate()
        windows[kind]?.makeKeyAndOrderFront(nil)
        // Activation is a request. The window must appear even when another app keeps focus.
        windows[kind]?.orderFrontRegardless()
    }

    /// Closing drops the window, so its status polling ends and the next one starts fresh.
    /// Quitting closes nothing: after a relaunch for Screen Recording, Setup comes back.
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
            let kind = windows.first(where: { $0.value === window })?.key
        else { return }
        windows[kind] = nil
        if kind == .setup { menu?.settings?.update { $0.onboardingDismissed = true } }
    }
}
