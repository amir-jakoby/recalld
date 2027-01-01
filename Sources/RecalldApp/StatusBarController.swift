import AppKit
import Combine
import RecalldCore
import RecalldUI
import SwiftUI

/// The menu bar item and its popover. Plain AppKit owns both, so the item lives as long as the
/// app does and its icon never waits for SwiftUI to notice a change.
@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let menu: CaptureMenu
    private let hud: HUDLauncher
    private var face: AnyCancellable?
    private var outsideClicks: Any?
    /// When a press on the item itself last dismissed the popover, in seconds since startup.
    private var dismissedAt: TimeInterval?

    init(menu: CaptureMenu, hud: HUDLauncher) {
        self.menu = menu
        self.hud = hud
        super.init()
        popover.behavior = .transient
        popover.hasFullSizeContent = true
        popover.delegate = self
        guard let button = item.button else { return }
        // Measured on macOS 27.0: an accessibility press never reaches the newer
        // `NSStatusItemExpandedInterfaceDelegate`. VoiceOver and the end-to-end tests need that press,
        // so this stays a plain action.
        //
        // The open popover is in the same menu bar as the item, as its child or, on a crowded menu bar,
        // next to it. So look for its controls by identifier in the whole menu bar.
        button.target = self
        button.action = #selector(toggle)
        let production = Bundle.main.bundleIdentifier == RecalldPaths.production
        // Use the writer event directly. A slow health refresh cannot overwrite it.
        face = menu.$health.combineLatest(hud.$fixture, menu.$recordingCallAudio)
            .map { StatusItemFace(health: $0, fixture: $1, production: production, recordingCallAudio: $2) }
            .removeDuplicates()
            .sink { [weak button] face in if let button { face.apply(to: button) } }
    }

    @objc private func toggle() {
        if popover.isShown { return popover.performClose(nil) }
        // Pressing the item dismisses a transient popover, and letting go arrives here. That one
        // click must not open it again.
        let dismissed = dismissedAt.map { ProcessInfo.processInfo.systemUptime - $0 < 1 } ?? false
        dismissedAt = nil
        if !dismissed { show() }
    }

    private func show() {
        guard let button = item.button else { return }
        // Built for each opening and dropped afterwards, so its refresh loop runs only while it shows.
        let content = NSHostingController(
            rootView: MenuBarPopoverHost(menu: menu, hud: hud, hotKeys: hud.hotKeys) { [weak self] in
                self?.popover.performClose(nil)
            })
        content.sizingOptions = .preferredContentSize
        popover.contentViewController = content
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // Key, but without activating Recalld. The app in front stays in front.
        content.view.window?.makeKey()
        // A click in another app sends nothing to this one, so transient alone would miss it.
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] _ in self?.popover.performClose(nil)
        }
    }

    func popoverWillClose(_ notification: Notification) {
        let item = item.button?.window?.frame ?? .zero
        let pressed = NSEvent.pressedMouseButtons & 1 == 1 && item.contains(NSEvent.mouseLocation)
        dismissedAt = pressed ? ProcessInfo.processInfo.systemUptime : nil
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
    }

    func popoverDidClose(_ notification: Notification) {
        // Opened again before the closing animation ended.
        if !popover.isShown { popover.contentViewController = nil }
    }
}

/// Observes everything the popover shows, so an open popover follows every change.
private struct MenuBarPopoverHost: View {
    @ObservedObject var menu: CaptureMenu
    @ObservedObject var hud: HUDLauncher
    @ObservedObject var hotKeys: HotKeyController
    let close: () -> Void

    private var content: MenuPopoverContent {
        var content = MenuPopoverContent()
        content.health = menu.health
        content.health.hotKeyConflict = hotKeys.conflict ?? hotKeys.notice
        content.statistics = menu.statistics
        content.fixture = hud.fixture
        content.production = Bundle.main.bundleIdentifier == RecalldPaths.production
        content.hotKey = hotKeys.active?.title
        content.requested = menu.requested
        content.busy = menu.busy
        content.manual = menu.manual
        content.indexWhilePaused = menu.indexWhilePaused
        content.autoTranscribeDuringCalls = menu.autoTranscribeDuringCalls
        content.mode = menu.mode
        content.watchedWindows = menu.watchedWindows
        content.availableWindows = menu.availableWindows
        content.indexingRateFPS = menu.indexingRateFPS
        return content
    }

    /// For everything that opens a window. The popover would cover it.
    private func leaving(_ action: @escaping () -> Void) -> () -> Void {
        {
            close()
            action()
        }
    }

    private var actions: MenuPopoverActions {
        MenuPopoverActions(
            openHUD: leaving { hud.toggle() }, toggleCapture: { menu.toggleCapture() },
            openAudit: leaving { AppWindows.shared.showAudit() },
            openSettings: leaving { AppWindows.shared.showSettings() },
            openSetup: { step in leaving { AppWindows.shared.showSetup(step) }() },
            copyDiagnostics: { menu.copyDiagnostics(hotKeyConflict: hotKeys.conflict ?? hotKeys.notice) },
            quit: { NSApplication.shared.terminate(nil) }, holdMicrophone: { menu.microphone($0) },
            setIndexWhilePaused: { menu.setIndexWhilePaused($0) },
            setAutoTranscribeDuringCalls: { menu.setAutoTranscribeDuringCalls($0) },
            setLanguage: { menu.language($0) },
            pinWatchedWindow: { menu.pinWatchedWindow($0) },
            unpinWatchedWindow: { menu.unpinWatchedWindow($0) },
            instantRewind: leaving { hud.triggerInstantRewind() },
            openHUDSource: { src in leaving { hud.open(source: src) }() },
            indexNow: { menu.indexNow() },
            openStorageSettings: leaving { AppWindows.shared.showSettings(pane: .storage) },
            refresh: { await menu.refreshStatistics() })
    }

    var body: some View { MenuPopoverView(content, actions: actions) }
}
