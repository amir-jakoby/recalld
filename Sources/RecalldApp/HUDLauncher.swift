import AppKit
import RecalldCapture
import RecalldCore
import RecalldMedia
import RecalldReplay
import RecalldUI

/// Owns the HUD panel and its global hotkey next to the menu bar item. Everything HUD lives
/// here, so `CaptureMenu` stays about capture.
@MainActor
final class HUDLauncher: ObservableObject {
    static let shared = HUDLauncher()

    /// Set in fixture mode: the name given to `--hud-fixture`.
    @Published private(set) var fixture: String?
    /// Settings changes the shortcut here. The menu item opens the HUD whatever happens to it.
    let hotKeys: HotKeyController
    private var rewindHotKey: GlobalHotKey?
    private let rewindPanel = InstantRewindPanelController()
    private var controller: HUDPanelController?
    private var pendingDeepLink: MeetingDeepLink.Destination?
    private var demo: (controller: HUDPanelController, paths: RecalldPaths)?
    private var observers: [any NSObjectProtocol] = []
    private weak var menu: CaptureMenu?

    private init() { hotKeys = HotKeyController { HUDLauncher.shared.toggle() } }

    /// Normal launch: the HUD reads the archive the capture coordinator writes.
    func attach(store: DatabaseStore, menu: CaptureMenu) {
        guard let capture = menu.capture else { return }
        self.menu = menu
        let combo = menu.settings?.settings.hotKey ?? .standard
        whenLaunched { [weak self, weak menu] in
            self?.start(store: store, capture: capture, hotKey: combo)
            self?.controller?.model.onMeetingLanguage = { menu?.mode = $0 }
        }
    }

    /// `--hud-fixture`: no capture coordinator exists, so nothing can ask for a permission.
    /// `events` is nil for the generated demo. An archive that already has content is reused.
    func attachFixture(
        _ name: String, events: [CaptureEvent]?, store: DatabaseStore, hotKey: GlobalHotKey.Combo = .standard
    ) {
        fixture = name
        whenLaunched { [weak self] in
            Task {
                do {
                    if try await HUDFixture.isEmpty(store) {
                        if let events {
                            try await HUDFixture.install(events, into: store)
                        } else {
                            try await HUDFixture.installDemo(
                                into: store, nowMS: Int64(Date.now.timeIntervalSince1970 * 1000))
                        }
                    }
                } catch {
                    FileHandle.standardError.write(Data("Recalld fixture failed\n".utf8))
                    exit(1)
                }
                self?.start(store: store, capture: DetachedCapture(), hotKey: hotKey)
                self?.controller?.show()
            }
        }
    }

    private func whenLaunched(_ body: @escaping @MainActor () -> Void) {
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated(body)
            })
        observers.append(
            center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { HUDLauncher.shared.shutDown() }
            })
    }

    /// Builds the panel once. From here on the hotkey only shows and hides it.
    private func start(store: DatabaseStore, capture: any HUDCaptureControlling, hotKey: GlobalHotKey.Combo) {
        controller = HUDPanelController(data: HUDArchive(store: store), capture: capture)
        hotKeys.applyInitial(hotKey)
        if menu?.capture != nil {
            let rk = GlobalHotKey(.instantRewind) { HUDLauncher.shared.triggerInstantRewind() }
            rk.register()
            rewindHotKey = rk
        }
        if let pending = pendingDeepLink {
            pendingDeepLink = nil
            open(destination: pending)
        }
    }

    /// The invented archive from Setup, in a second panel. The hotkey keeps opening real history.
    func showDemo(in paths: RecalldPaths) async throws {
        if demo == nil {
            let store = try await DemoArchive.build(in: paths)
            demo = (HUDPanelController(data: HUDArchive(store: store), capture: DetachedCapture()), paths)
        }
        demo?.controller.show()
    }

    private func shutDown() {
        hotKeys.unregister()
        rewindHotKey?.unregister()
        rewindHotKey = nil
        rewindPanel.dismiss()
        if let demo { DemoArchive.remove(from: demo.paths) }
    }

    func triggerInstantRewind() {
        guard let capture = menu?.capture else { return }
        rewindPanel.trigger { try await capture.instantRewind(seconds: 45) }
    }

    func toggle() {
        guard let controller else { return }
        if let menu, !controller.isVisible { controller.model.meetingLanguage = menu.mode }
        controller.toggle()
    }

    func open(source: SourceFilter) {
        guard let controller else { return }
        if let menu { controller.model.meetingLanguage = menu.mode }
        controller.show()
        controller.model.setSource(source)
    }

    /// Routes `recalld://` / `recalld-dev://` URLs into the HUD, queuing cold-start URLs until
    /// `start(...)` constructs the panel controller.
    func open(url: URL) {
        guard let destination = MeetingDeepLink.parse(url) else { return }
        guard controller != nil else {
            pendingDeepLink = destination
            return
        }
        open(destination: destination)
    }

    private func open(destination: MeetingDeepLink.Destination) {
        guard let controller else { return }
        if let menu { controller.model.meetingLanguage = menu.mode }
        controller.show()
        controller.model.openDeepLink(destination)
    }
}
