import AppKit
import Foundation
import RecalldMedia
import RecalldReplay
import Synchronization
import Testing

@testable import RecalldCore
@testable import RecalldUI

@MainActor
struct OnboardingTests {
    struct Fixed: PermissionInspecting {
        let states: [Permission: PermissionState]
        func report() async -> PermissionReport { PermissionReport(states) }
    }

    /// macOS as the test wants it. Answers change while Setup is open.
    final class Mac: PermissionInspecting {
        let states: Mutex<[Permission: PermissionState]>
        init(_ states: [Permission: PermissionState] = [:]) { self.states = Mutex(states) }
        func set(_ permission: Permission, _ state: PermissionState) { states.withLock { $0[permission] = state } }
        func report() async -> PermissionReport { PermissionReport(states.withLock { $0 }) }
    }

    /// What the buttons did, in order.
    @MainActor final class Log {
        var entries: [String] = []
        var actions: PermissionActions {
            PermissionActions(
                request: { self.entries.append("ask \($0.rawValue)") },
                openSettings: { self.entries.append("open \($0.rawValue)") },
                relaunch: { self.entries.append("relaunch") })
        }
    }

    /// Any button press in a test would be a mistake, so the actions fail it.
    static let forbidden = PermissionActions(
        request: { _ in Issue.record("asked for a permission") },
        openSettings: { _ in Issue.record("opened settings") },
        relaunch: { Issue.record("relaunched") })

    private static let app = URL(filePath: "/Applications/Recalld.app")

    private func model(
        _ store: DatabaseStore, _ inspector: any PermissionInspecting = Fixed(states: [:]),
        actions: PermissionActions = OnboardingTests.forbidden, step: OnboardingStep? = nil, vault: String? = nil,
        bundle: URL = OnboardingTests.app, hold: @escaping () async -> Void = {},
        demo: @escaping () async throws -> Void = {}
    ) -> OnboardingModel {
        OnboardingModel(
            settings: SettingsStore(paths: store.paths, database: store), inspector: inspector,
            installer: ModelInstaller(paths: store.paths, runner: FakeRunner()), step: step, actions: actions,
            bundle: bundle, probe: { _, _ in vault }, hold: hold, openDemo: demo)
    }

    private func saved(_ store: DatabaseStore) -> AppSettings {
        SettingsStore(paths: store.paths, database: store).settings
    }

    // MARK: Steps

    @Test func setupWalksThroughEveryStepAndBack() async throws {
        let store = try scratchStore()
        let setup = model(store)
        #expect(!setup.started)
        await setup.refresh()
        #expect(setup.started && setup.step == .welcome && setup.primary == .advance && !setup.canSkip)
        setup.performPrimary()
        #expect(setup.step == .screenRecording && setup.primary == .grant)
        // The required permission offers no way around it on its own page.
        #expect(!setup.canSkip)
        setup.skip()
        #expect(setup.step == .screenRecording)
        setup.back()
        #expect(setup.step == .welcome)
        setup.back()
        #expect(setup.step == .welcome)

        // The progress bar leads anywhere, so nobody is stuck behind a permission they cannot grant.
        setup.move(to: .accessibility)
        for step in [OnboardingStep.accessibility, .systemAudio, .microphone, .calendar, .models] {
            #expect(setup.step == step && setup.canSkip)
            #expect(saved(store).onboardingStep == step)
            setup.skip()
        }
        #expect(setup.step == .ready && !setup.canSkip && setup.primary == .advance)
        setup.back()
        #expect(setup.step == .models)
        setup.skip()
        setup.performPrimary()
        #expect(saved(store).onboardingStep == nil && saved(store).onboardingDismissed)
    }

    @Test func theProgressBarHasFourStages() {
        #expect(OnboardingStep.Stage.allCases.map(\.title) == ["Welcome", "Permissions", "Models", "Ready"])
        #expect(OnboardingStep.Stage.permissions.steps.compactMap(\.permission) == Permission.allCases)
        #expect(OnboardingStep.allCases.filter { $0.permission == nil } == [.welcome, .models, .ready])
        #expect(Permission.allCases.filter(\.isRequired) == [.screenRecording])
        #expect(Permission.allCases.filter(\.supportsDragDrop) == [.screenRecording, .accessibility, .systemAudio])
        let dragItem = AppDragNSView.draggingItem(for: Self.app, at: NSPoint(x: 20, y: 20))
        #expect((dragItem.item as? URL) == Self.app)
        #expect(dragItem.draggingFrame.width == 56 && dragItem.draggingFrame.height == 56)
        for permission in Permission.allCases {
            #expect(NSImage(systemSymbolName: permission.symbol, accessibilityDescription: nil) != nil)
        }
        for pack in ModelPack.allCases {
            #expect(NSImage(systemSymbolName: pack.symbol, accessibilityDescription: nil) != nil)
        }
    }

    @Test func oneButtonAsksOpensThePaneAndMovesOnWhenGranted() async throws {
        let store = try scratchStore()
        let mac = Mac([.screenRecording: .granted, .accessibility: .missing])
        let log = Log()
        let setup = model(store, mac, actions: log.actions)
        setup.makeRoom = { log.entries.append("aside") }
        await setup.refresh()
        // Screen Recording is already on, so its page is passed over.
        setup.advance()
        #expect(setup.step == .accessibility && log.entries.isEmpty)
        setup.performPrimary()
        #expect(log.entries == ["aside", "ask accessibility", "open accessibility"])
        #expect(setup.primary == .grant && setup.asked == [.accessibility])
        await setup.refresh()
        #expect(setup.step == .accessibility && !setup.justGranted)

        mac.set(.accessibility, .granted)
        await setup.refresh()
        try await eventually { setup.step == .systemAudio }
        #expect(!setup.justGranted && saved(store).onboardingStep == .systemAudio)
        // Going back shows the granted page and stays there.
        setup.back()
        await setup.refresh()
        await setup.refresh()
        #expect(setup.step == .accessibility && setup.primary == .advance && !setup.justGranted && !setup.canSkip)
        setup.performPrimary()
        #expect(setup.step == .systemAudio)
    }

    @Test func theCheckmarkShowsBeforeTheNextStep() async throws {
        let mac = Mac([.screenRecording: .granted, .accessibility: .granted, .microphone: .unknown])
        let gate = AsyncStream<Void>.makeStream()
        let setup = model(try scratchStore(), mac, step: .microphone) {
            for await _ in gate.stream { break }
        }
        await setup.refresh()
        #expect(setup.step == .microphone && !setup.justGranted)
        mac.set(.microphone, .granted)
        await setup.refresh()
        #expect(setup.justGranted && setup.step == .microphone)
        // Further polls do not start it again.
        await setup.refresh()
        #expect(setup.justGranted && setup.step == .microphone)
        // Leaving during the checkmark wins over the automatic step.
        setup.back()
        gate.continuation.yield()
        gate.continuation.finish()
        for _ in 0..<20 { await Task.yield() }
        #expect(setup.step == .systemAudio && !setup.justGranted)
    }

    /// macOS cannot say whether a tap is allowed. Waiting for that answer would trap the user.
    @Test func systemAudioMovesOnWithoutAnAnswer() async throws {
        let log = Log()
        let setup = model(try scratchStore(), actions: log.actions, step: .systemAudio)
        await setup.refresh()
        #expect(setup.primary == .grant && setup.canSkip)
        setup.performPrimary()
        #expect(log.entries == ["ask systemAudio", "open systemAudio"])
        #expect(setup.step == .systemAudio && setup.primary == .advance && !setup.canSkip)
        setup.openSettingsAgain()
        #expect(log.entries.last == "open systemAudio")
        setup.performPrimary()
        #expect(setup.step == .microphone)
    }

    // MARK: Relaunch

    @Test func setupContinuesAfterTheRelaunchForScreenRecording() async throws {
        let store = try scratchStore()
        let log = Log()
        let before = model(store, Mac([.screenRecording: .missing]), actions: log.actions)
        await before.refresh()
        before.performPrimary()
        #expect(before.primary == .grant)
        before.performPrimary()
        // This process never learns about the change, so the button now offers the relaunch.
        await before.refresh()
        #expect(before.primary == .relaunch && before.step == .screenRecording)
        before.performPrimary()
        #expect(log.entries == ["ask screenRecording", "open screenRecording", "relaunch"])
        #expect(saved(store).onboardingStep == .screenRecording && !saved(store).onboardingDismissed)

        // The next process, with the permission and Accessibility from earlier.
        let after = model(store, Mac([.screenRecording: .granted, .accessibility: .granted]))
        await after.refresh()
        #expect(after.step == .systemAudio && !after.justGranted)
        // Relaunched without turning it on: the same page, ready to ask again.
        let refused = model(store, Mac([.screenRecording: .missing]), step: .screenRecording)
        await refused.refresh()
        #expect(refused.step == .screenRecording && refused.primary == .grant)
    }

    @Test func openingSetupAgainShowsWhatIsMissing() async throws {
        let store = try scratchStore()
        SettingsStore(paths: store.paths, database: store).update { $0.onboardingDismissed = true }
        func opened(_ states: [Permission: PermissionState], step: OnboardingStep? = nil) async -> OnboardingStep {
            let setup = model(store, Fixed(states: states), step: step)
            await setup.refresh()
            let shown = setup.step
            setup.finish()
            return shown
        }
        #expect(await opened([:]) == .screenRecording)
        // Optional permissions were skipped on purpose. They do not nag.
        #expect(await opened([.screenRecording: .granted]) == .models)
        // A banner in the menu names its page.
        #expect(await opened([.screenRecording: .granted], step: .systemAudio) == .systemAudio)
        for pack in ModelPack.allCases { try provision(pack, in: store.paths) }
        #expect(await opened([.screenRecording: .granted]) == .ready)
    }

    @Test func anUnknownSavedStepStartsOver() async throws {
        let store = try scratchStore()
        try Data(#"{"onboardingStep":"hologram","meetingLanguage":"he"}"#.utf8).write(to: store.paths.settings)
        #expect(saved(store).onboardingStep == nil && saved(store).meetingLanguage == .he)
        let setup = model(store)
        await setup.refresh()
        #expect(setup.step == .welcome)
    }

    // MARK: Welcome

    @Test func aBareBinaryIsRecognized() throws {
        let store = try scratchStore()
        #expect(!model(store).isBareBinary)
        #expect(model(store, bundle: URL(filePath: "/tmp/recalld/.build/debug/")).isBareBinary)
    }

    @Test func statusIsReadWithoutAskingForAnything() async throws {
        let store = try scratchStore()
        let setup = model(
            store, Fixed(states: [.screenRecording: .granted, .microphone: .denied]), vault: "FileVault is On.\n")
        #expect(setup.permissions[.screenRecording] == .unknown && setup.fileVault == nil)
        await setup.refresh()
        await setup.checkFileVault()
        #expect(setup.permissions[.screenRecording] == .granted && setup.permissions[.microphone] == .denied)
        #expect(setup.permissions[.systemAudio] == .unknown && setup.fileVault == true)
        let off = model(store, vault: "FileVault is Off.")
        await off.checkFileVault()
        #expect(off.fileVault == false)
        #expect(Set(Permission.allCases.map(\.settingsURL)).count == Permission.allCases.count)
    }

    @Test func theDemoArchiveIsSeparateAndDisposable() async throws {
        let store = try scratchStore()
        let demo = try await DemoArchive.build(in: store.paths)
        #expect(demo.paths.home.path.hasPrefix(store.paths.home.path + "/"))
        #expect(try await !HUDFixture.isEmpty(demo))
        #expect(try await HUDFixture.isEmpty(store))
        for query in ["error[E0382]", "שלום", "ה-deploy"] {
            let found = try SearchService(store: demo).call(.search, ["query": .string(query)])
            #expect(found["items"]?.array?.isEmpty == false, "\(query)")
        }
        DemoArchive.remove(from: store.paths)
        #expect(!FileManager.default.fileExists(atPath: demo.paths.home.path))
        #expect(FileManager.default.fileExists(atPath: store.paths.database.path))
    }

    @Test func aFailedDemoSaysSo() async throws {
        let setup = model(try scratchStore(), demo: { throw TestError.unavailable })
        await setup.tryDemo()
        #expect(setup.demo == .failed)
    }

    @Test func relaunchWaitsForTheOldProcessAndKeepsTheArchive() throws {
        let home = "/tmp/it's a home"
        let app = Relauncher.arguments(
            pid: 42, bundle: URL(filePath: "/Applications/Recalld.app"), executable: URL(filePath: "/x"),
            arguments: ["a"],
            environment: ["RECALLD_HOME": home])
        #expect(app.suffix(5) == ["42", "/usr/bin/open", "--env", "RECALLD_HOME=\(home)", "/Applications/Recalld.app"])

        // Run the script for real against a process that has already ended.
        let ended = Process()
        ended.executableURL = URL(filePath: "/usr/bin/true")
        try ended.run()
        ended.waitUntilExit()
        let folder = try scratchStore().paths.home.appending(path: "relaunch it's", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let marker = folder.appending(path: "new process")
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = Relauncher.arguments(
            pid: ended.processIdentifier, bundle: URL(filePath: "/usr/bin"),
            executable: URL(filePath: "/usr/bin/touch"),
            arguments: [marker.path], environment: [:])
        try shell.run()
        shell.waitUntilExit()
        #expect(shell.terminationStatus == 0 && FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func detectsAndClearsStaleSignatureEntry() async throws {
        let store = try scratchStore()
        let mac = Mac([.screenRecording: .granted, .accessibility: .missing])
        let log = Log()
        let tccGranted = Mutex(true)
        let actions = PermissionActions(
            request: { log.entries.append("ask \($0.rawValue)") },
            openSettings: { log.entries.append("open \($0.rawValue)") },
            relaunch: { log.entries.append("relaunch") },
            resetStale: { permission in
                log.entries.append("reset \(permission.rawValue)")
                tccGranted.withLock { $0 = false }
                return true
            })
        let setup = OnboardingModel(
            settings: SettingsStore(paths: store.paths, database: store), inspector: mac,
            installer: ModelInstaller(paths: store.paths, runner: FakeRunner()), step: .accessibility,
            actions: actions, bundle: Self.app, bundleID: "com.amirjakoby.recalld.dev",
            probe: { binary, args in
                if binary == "/usr/bin/tccutil",
                    args == ["list", "-s", "Accessibility", "-b", "com.amirjakoby.recalld.dev"]
                {
                    return tccGranted.withLock { $0 } ? "granted\n" : "denied\n"
                }
                return nil
            },
            hold: {}, openDemo: {})
        setup.makeRoom = { log.entries.append("aside") }

        await setup.refresh()
        #expect(setup.step == .accessibility)
        #expect(setup.staleEntries == [.accessibility])

        await setup.clearStaleEntry(for: .accessibility)
        #expect(setup.staleEntries.isEmpty)
        #expect(log.entries == ["reset accessibility", "aside", "ask accessibility", "open accessibility"])

        // Once the fresh build is allowed, stale stays empty even if probed again.
        mac.set(.accessibility, .granted)
        await setup.refresh()
        #expect(setup.staleEntries.isEmpty)
    }
}
