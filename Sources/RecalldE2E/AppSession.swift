import AppKit
import Foundation

/// Everything this run started or created. What is still there at the end is a leak, and a leak
/// fails the run.
@MainActor
enum Ledger {
    private static var processes: Set<pid_t> = []
    private static var folders: Set<URL> = []

    static func started(_ pid: pid_t) { processes.insert(pid) }
    static func created(_ folder: URL) { folders.insert(folder) }

    /// Only ever signals a process this run launched itself. A Recalld the user has open is
    /// never in the ledger.
    static func stop(_ pid: pid_t, grace: Double = 5) async {
        guard processes.contains(pid) else { return }
        if isAlive(pid) {
            kill(pid, SIGTERM)
            if await !eventually(grace, every: 0.05, { !isAlive(pid) }) {
                kill(pid, SIGKILL)
                _ = await eventually(2, every: 0.05) { !isAlive(pid) }
            }
        }
        if !isAlive(pid) { processes.remove(pid) }
    }

    static func remove(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder)
        if !FileManager.default.fileExists(atPath: folder.path) { folders.remove(folder) }
    }

    /// For an interrupted run: no waiting, nothing left running.
    static func abandon() {
        for pid in processes where isAlive(pid) { kill(pid, SIGKILL) }
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
    }

    /// Stops whatever a test forgot, then names it.
    static func sweep() async -> [String] {
        var leaks: [String] = []
        for pid in processes.sorted() {
            if isAlive(pid) { leaks.append("process \(pid) was still running") }
            await stop(pid, grace: 2)
        }
        for folder in folders.sorted(by: { $0.path < $1.path }) {
            if FileManager.default.fileExists(atPath: folder.path) { leaks.append("folder \(folder.path) was left") }
            remove(folder)
        }
        return leaks
    }
}

/// A fresh archive folder for one test, in its own temporary folder. Never the user's archive.
@MainActor
struct Scratch {
    let root: URL
    /// `RECALLD_HOME`. The suffix matters: it is what keeps Spotlight out.
    let home: URL

    init(in parent: URL = URL.temporaryDirectory) throws {
        root = parent.appending(path: "recalld-e2e-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = root.appending(path: "recalld.noindex", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        Ledger.created(root)
    }

    var environment: [String: String] {
        var values = ProcessInfo.processInfo.environment
        values["RECALLD_HOME"] = home.path
        return values
    }

    func write(_ name: String, _ text: String) throws -> URL {
        try FileManager.default.createDirectory(
            at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = home.appending(path: name)
        try Data(text.utf8).write(to: file)
        return file
    }

    func remove() { Ledger.remove(root) }
}

/// The bundle under test.
struct Bundled: Sendable {
    let app: URL
    var executable: String { app.appending(path: "Contents/MacOS/Recalld").path }
    var helper: String { app.appending(path: "Contents/Helpers/recalld").path }

    /// nil when the bundle is whole, else what is missing.
    var problem: String? {
        [executable, helper].first { !FileManager.default.isExecutableFile(atPath: $0) }.map { "missing \($0)" }
    }
}

/// One running Recalld.app, started the way Finder starts it. Launch Services makes the app its
/// own responsible process, so macOS asks Recalld for permissions and not the terminal.
@MainActor
final class AppSession {
    let pid: pid_t
    let element: Element

    private init(pid: pid_t) {
        self.pid = pid
        element = Element.application(pid)
    }

    static func launch(_ bundle: Bundled, home: URL, arguments: [String] = []) async throws -> AppSession {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.environment = ["RECALLD_HOME": home.path]
        configuration.arguments = arguments
        // The user may have a Recalld of their own open. This is always a second, separate one.
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.addsToRecentItems = false
        let pid = try await NSWorkspace.shared.openApplication(at: bundle.app, configuration: configuration)
            .processIdentifier
        Ledger.started(pid)
        return AppSession(pid: pid)
    }

    var isRunning: Bool { isAlive(pid) }

    func stop() async { await Ledger.stop(pid) }

    // MARK: Menu bar item

    /// The item appears a moment after launch.
    func statusItem(within seconds: Double = 10) async -> Element? {
        await eventually(seconds) { element.extrasMenuBar?.first("recalld.status-item") }
    }

    /// A control of the open popover. On a crowded menu bar macOS puts the popover next to the
    /// item instead of below it, so the whole menu bar is searched, and the windows after it.
    func control(_ identifier: String) -> Element? {
        if let found = element.extrasMenuBar?.first(identifier) { return found }
        for window in element.windows { if let found = window.first(identifier) { return found } }
        return nil
    }

    /// Presses the item until the popover is there. AppKit ignores a press in the first second
    /// after launch, while it still wires up the status bar.
    func openPopover(within seconds: Double = 10) async -> Bool {
        guard let item = await statusItem() else { return false }
        var polls = 0
        return await eventually(seconds) {
            if control("recalld.menu.detail") != nil { return true }
            // One press every half second. A second press on an open popover would close it.
            if polls % 5 == 0 { item.press() }
            polls += 1
            return false
        }
    }

    func closePopover() async {
        guard control("recalld.menu.detail") != nil, let item = await statusItem(within: 1) else { return }
        item.press()
        _ = await eventually(3) { control("recalld.menu.detail") == nil }
    }

    func window(_ title: String) -> Element? { element.windows.first { $0.title == title } }
}

/// Runs `body` against a fresh archive and a fresh app, and takes both away again whatever
/// happens: SIGTERM, a wait, then SIGKILL.
@MainActor
func withApp<T>(
    _ bundle: Bundled, arguments: [String] = [], prepare: (Scratch) throws -> Void = { _ in },
    _ body: (AppSession, Scratch) async throws -> T
) async throws -> T {
    let scratch = try Scratch()
    do {
        try prepare(scratch)
        let app = try await AppSession.launch(bundle, home: scratch.home, arguments: arguments)
        do {
            let result = try await body(app, scratch)
            await app.stop()
            scratch.remove()
            return result
        } catch {
            await app.stop()
            throw error
        }
    } catch {
        scratch.remove()
        throw error
    }
}
