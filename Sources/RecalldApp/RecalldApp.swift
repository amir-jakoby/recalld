import AppKit
import RecalldCapture
import RecalldCore
import RecalldMedia
import RecalldReplay
import RecalldTestKit
import RecalldUI
import SwiftUI

@main
struct RecalldApp: App {
    @NSApplicationDelegateAdaptor(RecalldAppDelegate.self) private var appDelegate

    init() {
        let args = Array(CommandLine.arguments.dropFirst())
        do {
            try MediaRuntime.prepare()
            let paths = try RecalldPaths.resolve()
            if args.first == "--source" || args.first == "--bench" {
                guard ProcessInfo.processInfo.environment["RECALLD_HOME"] != nil, args.count == 2
                else { throw ArchiveError.invalid }
                let result = try Self.headless(args, paths)
                FileHandle.standardOutput.write(try encoded(result) + Data([10]))
                exit(0)
            }
            if args.first == "--hud-fixture" {
                // Zero TCC: a scratch archive, synthetic content and no capture coordinator.
                guard ProcessInfo.processInfo.environment["RECALLD_HOME"] != nil, args.count == 2
                else { throw ArchiveError.invalid }
                let events = args[1] == "demo" ? nil : try Fixtures.load(args[1])
                let store = try DatabaseStore(paths, readOnly: false)
                let settings = SettingsStore(paths: paths, database: store)
                let menu = CaptureMenu.shared
                menu.configure(store, settings: settings, live: false)
                AppWindows.shared.attach(menu)
                HUDLauncher.shared.attachFixture(
                    args[1], events: events, store: store, hotKey: settings.settings.hotKey)
                return
            }
            let store = try DatabaseStore(paths, readOnly: false)
            let menu = CaptureMenu.shared
            menu.configure(
                store, settings: SettingsStore(paths: paths, database: store, loginItem: SystemLoginItem()))
            AppWindows.shared.attach(menu)
            HUDLauncher.shared.attach(store: store, menu: menu)
        } catch {
            FileHandle.standardError.write(Data("Recalld startup failed\n".utf8))
            exit(1)
        }
    }

    private static func headless(_ args: [String], _ paths: RecalldPaths) throws -> Object {
        if args == ["--bench", "live-digits"] {
            return try LiveOCRProbe.checkDigits()
        }
        if args == ["--bench", "live-ocr"] {
            return try LiveOCRProbe.run(models: LocalModels(paths: paths))
        }
        let store = try DatabaseStore(paths, readOnly: false)
        let driver = ReplayDriver(store: store)
        if args[0] == "--bench" {
            guard let count = Int(args[1]), (1...1_000_000).contains(count) else { throw ArchiveError.invalid }
            for start in stride(from: 0, to: count, by: 500) {
                var batch = [CaptureEvent]()
                for i in start..<min(count, start + 500) {
                    batch.append(Fixtures.sample("", at: Int64(i), window: i)[0])
                    batch.append(
                        .observation(frame: i - start, value: Observation(.axLite, "compiler error token_claim \(i)")))
                }
                try driver.ingest(batch)
            }
            let search = SearchService(store: store)
            let timings = try (0..<20).map { _ -> Int64 in
                let begin = DispatchTime.now().uptimeNanoseconds
                _ = try search.call(.search, ["query": .string("token_claim")])
                return Int64(DispatchTime.now().uptimeNanoseconds - begin)
            }.sorted()
            return ["docs": .int(Int64(count)), "search_p50_ns": .int(timings[9]), "search_p95_ns": .int(timings[18])]
        }
        guard args[1].hasPrefix("fixture:") else { throw ArchiveError.invalid }
        let events = try Fixtures.load(String(args[1].dropFirst(8)))
        let ids = try driver.ingest(events)
        return ["events": .int(Int64(events.count)), "frames": .int(Int64(ids.count))]
    }

    /// The menu bar item and the windows are AppKit, owned by the delegate. This scene only lets
    /// SwiftUI supply the standard menus, whose shortcuts work in every window: ⌘C, ⌘W, ⌘,.
    var body: some Scene {
        SwiftUI.Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { AppWindows.shared.showSettings() }.keyboardShortcut(",")
                }
            }
    }
}
