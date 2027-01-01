import AppKit
import Carbon.HIToolbox
import Foundation
import GRDB
import RecalldMedia
import RecalldReplay
import RecalldTestKit
import Testing

@testable import RecalldCore
@testable import RecalldUI

private func mode(_ url: URL) throws -> Int? {
    try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
}

private func names(in folder: URL) throws -> Set<String> {
    Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
}

private func scratchFolder(_ name: String) throws -> URL {
    let folder = RecalldPaths.testScratch("\(UUID().uuidString)/\(name)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

// MARK: Settings

@MainActor
struct SettingsStoreTests {
    @Test func everyChoiceSurvivesARelaunchInAPrivateFile() throws {
        let database = try scratchStore()
        let store = SettingsStore(paths: database.paths, database: database)
        #expect(store.settings == AppSettings())
        #expect(!store.settings.captureEnabled)
        #expect(store.settings.indexWhilePaused)
        #expect(store.settings.autoTranscribeDuringCalls)
        #expect(store.settings.excludePrivateBrowsing)
        #expect(!store.settings.auditLogRawQueries && store.settings.auditRetentionDays == 30)
        #expect(store.settings.hotKey == .standard && store.settings.backupDestinationPath == nil)
        // Reading defaults writes nothing.
        #expect(!FileManager.default.fileExists(atPath: database.paths.settings.path))

        store.update {
            $0.hotKey = .init(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(cmdKey | controlKey))
            $0.mediaBudgetGB = 20
            $0.meetingLanguage = .he
            $0.alwaysBilingualOCR = true
            $0.captureEnabled = true
            $0.indexWhilePaused = false
            $0.autoTranscribeDuringCalls = false
            $0.excludePrivateBrowsing = false
            $0.hebrewAppBundles = ["com.example.chat", "com.example.chat"]
            $0.auditLogRawQueries = true
            $0.auditRetentionDays = 7
            $0.backupDestinationPath = "/Volumes/גיבוי Backup"
            $0.onboardingDismissed = true
            $0.onboardingStep = .systemAudio
        }
        #expect(store.problem == nil)
        #expect(store.settings.hebrewAppBundles == ["com.example.chat"])
        let next = SettingsStore(paths: database.paths, database: database)
        #expect(next.settings == store.settings)
        #expect(next.settings.captureEnabled)
        #expect(!next.settings.indexWhilePaused)
        #expect(!next.settings.excludePrivateBrowsing)
        #expect(next.settings.meetingLanguage == .he && next.settings.backupDestinationPath == "/Volumes/גיבוי Backup")
        #expect(try mode(database.paths.settings) == 0o600)

        // A second save replaces the file, keeps its mode and leaves no temporary behind.
        next.update { $0.meetingLanguage = .en }
        #expect(try mode(database.paths.settings) == 0o600)
        #expect(try names(in: database.paths.home).allSatisfy { !$0.hasSuffix(".partial") })
    }

    @Test func archivesDoNotShareSettings() throws {
        let production = try scratchStore()
        let development = try scratchStore()
        SettingsStore(paths: production.paths, database: production).update {
            $0.meetingLanguage = .he
            $0.mediaBudgetGB = 80
        }
        #expect(SettingsStore(paths: development.paths, database: development).settings == AppSettings())
        #expect(try production.mediaBudget() == 80 * RetentionWorker.gib)
        #expect(try development.mediaBudget() == 40 * RetentionWorker.gib)
        #expect(!FileManager.default.fileExists(atPath: development.paths.settings.path))
    }

    @Test func theMediaBudgetReachesTheRetentionPolicy() throws {
        let database = try scratchStore()
        let store = SettingsStore(paths: database.paths, database: database)
        for budget in AppSettings.budgets {
            store.update { $0.mediaBudgetGB = budget }
            #expect(try database.mediaBudget() == Int64(budget) * RetentionWorker.gib)
        }
        // Text and transcripts stay unlimited.
        let others = try database.pool.read {
            try Int.fetchOne(
                $0, sql: "SELECT count(*) FROM retention_policies WHERE tier!='media' AND max_bytes IS NULL")
        }
        #expect(others == 2)
        // The saved choice is applied again at launch.
        store.update { $0.mediaBudgetGB = 10 }
        try database.setMediaBudget(40 * RetentionWorker.gib)
        _ = SettingsStore(paths: database.paths, database: database)
        #expect(try database.mediaBudget() == 10 * RetentionWorker.gib)
    }

    /// Falling back to 40 GB over an 80 GB archive would delete half of it.
    @Test(arguments: [nil, "not json", #"{"meetingLanguage":"he"}"#, #"{"mediaBudgetGB":41}"#])
    func aLostOrDamagedFileNeverShrinksTheBudget(contents: String?) throws {
        let database = try scratchStore()
        try database.setMediaBudget(80 * RetentionWorker.gib)
        if let contents { try Data(contents.utf8).write(to: database.paths.settings) }
        let store = SettingsStore(paths: database.paths, database: database)
        #expect(try database.mediaBudget() == 80 * RetentionWorker.gib)
        #expect(store.settings.mediaBudgetGB == 80)
        store.update { $0.alwaysBilingualOCR = true }
        #expect(try database.mediaBudget() == 80 * RetentionWorker.gib)
        #expect(SettingsStore(paths: database.paths, database: database).settings.mediaBudgetGB == 80)
    }

    @Test func oneBadFieldCostsOnlyThatFieldAndABrokenFileIsKept() throws {
        let database = try scratchStore()
        try Data(
            #"{"meetingLanguage":"fr","auditRetentionDays":0,"alwaysBilingualOCR":true,"hotKey":{"keyCode":8,"modifiers":256}}"#
                .utf8
        )
        .write(to: database.paths.settings)
        let partly = SettingsStore(paths: database.paths, database: database)
        #expect(partly.settings.meetingLanguage == .auto && partly.settings.auditRetentionDays == 30)
        #expect(partly.settings.alwaysBilingualOCR)
        // A bare ⌘C would take copying away from every app.
        #expect(partly.settings.hotKey == .standard)

        try Data("{ broken".utf8).write(to: database.paths.settings)
        let broken = SettingsStore(paths: database.paths, database: database)
        #expect(broken.problem != nil && broken.settings == AppSettings())
        broken.update { $0.meetingLanguage = .en }
        #expect(broken.problem == nil)
        let kept = database.paths.settings.path + ".unreadable"
        #expect(try String(contentsOfFile: kept, encoding: .utf8) == "{ broken")
    }

    @Test func changesAreReportedOnceWithBothValues() throws {
        let database = try scratchStore()
        let store = SettingsStore(paths: database.paths, database: database)
        var seen: [(MeetingLanguageMode, MeetingLanguageMode)] = []
        store.onChange = { seen.append(($0.meetingLanguage, $1.meetingLanguage)) }
        store.update { $0.meetingLanguage = .he }
        store.update { $0.meetingLanguage = .he }
        #expect(seen.count == 1 && seen[0] == (.auto, .he))
    }

    @Test func aFailedSaveIsReportedAndTheChoiceStillApplies() throws {
        // A file where the archive folder should be makes every write fail.
        let blocked = try scratchFolder("blocked").appending(path: "file")
        try Data().write(to: blocked)
        let store = SettingsStore(paths: RecalldPaths(home: blocked))
        store.update { $0.meetingLanguage = .he }
        #expect(store.problem != nil && store.settings.meetingLanguage == .he)
    }

    @Test func theHelperObeysTheAuditChoicesImmediately() throws {
        let database = try scratchStore()
        let paths = database.paths
        #expect(HelperSettings.load(paths).audit == AuditPolicy(logQueries: false, retentionDays: 30))
        let audit = try AuditStore(paths) { HelperSettings.load(paths).audit }
        func call(_ query: String) throws {
            try audit.record(
                client: "test", tool: "search_memory", scope: "{}", query: query, ids: [], count: 0, bytes: 1,
                outcome: "ok")
        }
        let store = SettingsStore(paths: paths, database: database)
        try call("before")
        store.update {
            $0.auditLogRawQueries = true
            $0.auditRetentionDays = 7
        }
        #expect(HelperSettings.load(paths).audit == AuditPolicy(logQueries: true, retentionDays: 7))
        try call("שלום opted in")
        store.update { $0.auditLogRawQueries = false }
        try call("after")
        // A damaged file must not log anything either.
        try Data("{".utf8).write(to: paths.settings)
        try call("damaged")
        #expect(try AuditStore.recent(paths).map(\.query) == [nil, nil, "שלום opted in", nil])
    }

    @Test func launchAtLoginIsReadOnlyWithoutASignedApp() throws {
        let database = try scratchStore()
        let store = SettingsStore(paths: database.paths, database: database)
        #expect(store.loginItem.unavailable != nil)
        store.setLaunchAtLogin(true)
        #expect(!store.settings.launchAtLogin && store.problem == nil)
        // A scratch archive never registers, even inside a signed app.
        #expect(SystemLoginItem(environment: ["RECALLD_HOME": "/tmp/x"]).unavailable != nil)
        // The test runner is not Recalld.app.
        #expect(SystemLoginItem(environment: [:]).unavailable != nil)

        final class Item: LoginItemControlling {
            let unavailable: String? = nil
            var isEnabled = false
            var needsApproval = false
            var refuses = false
            func set(_ enabled: Bool) throws {
                if refuses { throw TestError.unavailable }
                isEnabled = enabled
            }
        }
        let item = Item()
        let app = SettingsStore(paths: database.paths, database: database, loginItem: item)
        app.setLaunchAtLogin(true)
        #expect(app.settings.launchAtLogin && item.isEnabled)
        item.refuses = true
        app.setLaunchAtLogin(false)
        #expect(app.settings.launchAtLogin && app.problem != nil)
        // The user can also switch it off in System Settings. That answer wins at launch.
        item.isEnabled = false
        #expect(!SettingsStore(paths: database.paths, database: database, loginItem: item).settings.launchAtLogin)
    }
}

// MARK: Hotkey

@MainActor
struct HotKeyTests {
    /// Stands in for the window server.
    @MainActor final class System {
        var taken: Set<GlobalHotKey.Combo> = []
        var tried: [GlobalHotKey.Combo] = []
        func register(_ combo: GlobalHotKey.Combo, _ action: @escaping () -> Void) -> (
            key: GlobalHotKey, status: OSStatus
        ) {
            tried.append(combo)
            return (GlobalHotKey(combo, action: action), taken.contains(combo) ? OSStatus(eventHotKeyExistsErr) : noErr)
        }
    }

    static let other = GlobalHotKey.Combo(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(cmdKey | controlKey))

    @Test func combinationsAreNamedAndChecked() throws {
        #expect(GlobalHotKey.Combo.standard.title == "⌥⇧Space")
        #expect(GlobalHotKey.Combo(keyCode: UInt32(kVK_F5), modifiers: 0).title == "F5")
        #expect(
            GlobalHotKey.Combo(keyCode: UInt16(kVK_LeftArrow), flags: [.command, .option, .capsLock]).title == "⌥⌘←")
        func usable(_ key: Int, _ modifiers: Int) -> Bool {
            GlobalHotKey.Combo(keyCode: UInt32(key), modifiers: UInt32(modifiers)).isUsable
        }
        #expect(usable(kVK_Space, optionKey) && usable(kVK_F13, 0) && usable(kVK_ANSI_R, cmdKey | shiftKey))
        #expect(!usable(kVK_ANSI_C, cmdKey) && !usable(kVK_ANSI_A, 0) && !usable(kVK_Space, 0))
        #expect(!usable(kVK_ANSI_E, optionKey | shiftKey) && !usable(kVK_Space, shiftKey))
        let saved = try JSONEncoder().encode(Self.other)
        #expect(try JSONDecoder().decode(GlobalHotKey.Combo.self, from: saved) == Self.other)
    }

    @Test func aConflictKeepsTheWorkingShortcut() {
        let system = System()
        system.taken = [Self.other]
        let keys = HotKeyController(
            action: {}, registrar: system.register,
            systemShortcuts: { [.init(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey))] })
        #expect(keys.apply(.standard) && keys.active == .standard && keys.conflict == nil && keys.notice == nil)
        #expect(!keys.apply(Self.other))
        #expect(keys.active == .standard)
        #expect(keys.conflict?.contains(Self.other.title) == true && keys.conflict?.contains("⌥⇧Space") == true)
        // Never offered to the system at all.
        #expect(!keys.apply(.init(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey))))
        #expect(system.tried == [.standard, Self.other])

        system.taken = []
        #expect(keys.apply(Self.other) && keys.active == Self.other && keys.conflict == nil)
        // macOS lists this one too. It is registered, with a warning.
        #expect(keys.apply(.init(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey))))
        #expect(keys.conflict == nil && keys.notice != nil)
    }

    @Test func startupFallbackSkipsSystemReservedShortcut() {
        let system = System()
        let siri = GlobalHotKey.Combo(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey | shiftKey))
        let keys = HotKeyController(
            action: {}, registrar: system.register, systemShortcuts: { [siri] })
        #expect(keys.applyInitial(siri, fallbacks: [.standard, Self.other]))
        #expect(keys.active == .standard)
        #expect(keys.conflict == nil)
        #expect(keys.notice?.contains("⌘⇧Space") == true && keys.notice?.contains("⌥⇧Space") == true)
    }

    @Test func recordingReleasesTheShortcutAndGivesItBack() {
        let system = System()
        let keys = HotKeyController(action: {}, registrar: system.register, systemShortcuts: { [] })
        keys.resume()
        #expect(system.tried.isEmpty)
        keys.apply(.standard)
        keys.apply(.standard)
        #expect(system.tried.count == 1)
        keys.suspend()
        keys.resume()
        #expect(system.tried.count == 2 && keys.active == .standard)
        // Another app took it meanwhile.
        keys.suspend()
        system.taken = [.standard]
        keys.resume()
        #expect(keys.active == nil && keys.conflict != nil)
    }

    @Test func theRecorderHandsOverOneCombinationAndEscCancels() throws {
        let recorder = HotKeyRecorder()
        var log: [String] = []
        recorder.began = { log.append("began") }
        recorder.ended = { log.append("ended") }
        recorder.recorded = { log.append($0.title) }
        func press(_ key: Int, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                    characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: UInt16(key)))
        }
        #expect(recorder.title == "⌥⇧Space")
        #expect(!recorder.performKeyEquivalent(with: try press(kVK_Space, [.command, .control])))
        recorder.toggle()
        #expect(recorder.isRecording)
        #expect(recorder.performKeyEquivalent(with: try press(kVK_Space, [.command, .control])))
        #expect(!recorder.isRecording)
        recorder.toggle()
        recorder.keyDown(with: try press(kVK_Escape, []))
        // The old shortcut is back before the new one is tried.
        #expect(log == ["began", "ended", "⌃⌘Space", "began", "ended"])
    }
}

// MARK: Exclusions

@MainActor
struct ExclusionTests {
    @Test func theListStartsEmptyAndRoundTrips() throws {
        let store = try scratchStore()
        let model = ExclusionsModel(store: store)
        #expect(model.rules.isEmpty)
        // Password managers and private windows are recorded unless the user says otherwise.
        let initial = try CaptureExclusions(store: store)
        #expect(!initial.excludes(bundle: "com.1password.1password", title: "Private Browsing"))

        #expect(model.add(.bundleID, "  com.example.bank\n"))
        #expect(model.add(.titleRegex, "(?i)private|פרטי"))
        #expect(model.rules.map(\.pattern) == ["com.example.bank", "(?i)private|פרטי"])
        #expect(model.rules.allSatisfy { $0.enabled })
        var active = try CaptureExclusions(store: store)
        #expect(active.excludes(bundle: "com.example.bank"))
        #expect(active.excludes(bundle: "com.example.browser", title: "חלון פרטי"))

        model.set(model.rules[0], enabled: false)
        #expect(!model.rules[0].enabled)
        active = try CaptureExclusions(store: store)
        #expect(!active.excludes(bundle: "com.example.bank") && active.excludes(bundle: "x", title: "Private"))

        model.remove(model.rules[0])
        #expect(ExclusionsModel(store: store).rules.map(\.kind) == [.titleRegex])
        model.remove(model.rules[0])
        #expect(try store.exclusionRules().isEmpty)
    }

    @Test func rulesThatWouldNeverMatchAreRefused() throws {
        let store = try scratchStore()
        let model = ExclusionsModel(store: store)
        #expect(!model.add(.titleRegex, "(unclosed") && model.problem != nil)
        #expect(!model.add(.bundleID, "Safari Browser") && !model.add(.bundleID, " ") && !model.add(.titleRegex, ""))
        #expect(model.add(.bundleID, "com.example.a") && model.problem == nil)
        #expect(!model.add(.bundleID, "com.example.a") && model.problem != nil)
        #expect(model.rules.count == 1)
    }
}

// MARK: Menu health

@MainActor
struct MenuHealthTests {
    /// Capture running with nothing wrong.
    static func healthy() -> MenuHealth {
        var health = MenuHealth()
        health.archive = .ready
        health.pausedReason = nil
        health.permissions = PermissionReport([.screenRecording: .granted])
        health.hardwareHEVC = true
        health.freeBytes = 500 * RetentionWorker.gib
        return health
    }

    @Test func everyStateIsDerived() {
        func state(_ change: (inout MenuHealth) -> Void) -> MenuHealthState {
            var health = Self.healthy()
            change(&health)
            #expect(!health.detail.isEmpty)
            return health.state
        }
        #expect(state { _ in } == .recording)
        #expect(state { $0.pausedReason = "user_paused" } == .paused)
        #expect(state { $0.pausedReason = "locked" } == .paused)
        var pausedIndexing = Self.healthy()
        pausedIndexing.pausedReason = "user_paused"
        pausedIndexing.indexingActive = true
        pausedIndexing.backlog = .init(pictures: 12, audio: 3)
        #expect(pausedIndexing.state == .paused)
        #expect(pausedIndexing.detail == "Recording is paused. Indexing 12 pictures and 3 audio chunks…")
        pausedIndexing.backlog = .init()
        #expect(pausedIndexing.detail == "Nothing is being recorded.")
        #expect(state { $0.archive = .checking } == .paused)
        #expect(state { $0.permissions = PermissionReport() } == .permissionRequired)
        #expect(state { $0.permissions = PermissionReport([.screenRecording: .missing]) } == .permissionRequired)
        #expect(state { $0.backlog = .init(pictures: MenuHealth.pictureBacklog) } == .backlogged)
        #expect(state { $0.backlog = .init(audio: MenuHealth.audioBacklog) } == .backlogged)
        #expect(state { $0.backlog = .init(pictures: MenuHealth.pictureBacklog - 1, audio: 1) } == .recording)
        #expect(state { $0.freeBytes = 19 * RetentionWorker.gib } == .storageTight)
        #expect(state { $0.freeBytes = 20 * RetentionWorker.gib } == .recording)
        #expect(state { $0.pausedReason = "low_disk" } == .storageTight)
        #expect(state { $0.audioSilent = true } == .degraded("System audio is silent."))
        // During a live call, temporary pauses between remote speakers must not hide the live call status.
        var inCall = Self.healthy()
        inCall.recordingMeeting = true
        inCall.meetingBundle = "us.zoom.xos"
        inCall.activeSpeaker = "Daniel"
        inCall.audioSilent = true
        inCall.backlog = .init(pictures: 500)
        #expect(inCall.state == .recording)
        #expect(inCall.detail == "In Zoom call · Speaking: Daniel · Indexing behind.")
        #expect(state { $0.lastError = "frame_write_failed" } == .degraded("Pictures cannot be saved."))
        #expect(state { $0.lastError = "something_new" } == .degraded("Problem: something new."))
        guard case .degraded = state({ $0.hardwareHEVC = false }) else { return #expect(Bool(false)) }
        guard case .degraded = state({ $0.archive = .unavailable }) else { return #expect(Bool(false)) }
    }

    @Test func theMostUrgentStateWins() {
        var health = Self.healthy()
        health.backlog = .init(pictures: 500)
        health.freeBytes = 19 * RetentionWorker.gib
        #expect(health.state == .storageTight)
        health.lastError = "audio_write_failed"
        #expect(health.state == .degraded("Audio cannot be saved."))
        health.pausedReason = "user_paused"
        #expect(health.state == .paused)
        // While paused the low disk is still mentioned.
        #expect(health.banners.map(\.kind) == [.storage])
        health.permissions = PermissionReport([.screenRecording: .missing])
        #expect(health.state == .permissionRequired)
        health.pausedReason = "low_disk"
        #expect(health.state == .storageTight)
    }

    @Test func missingModelsAreABannerAndNotAFault() {
        var health = Self.healthy()
        health.missingModels = [.rivok]
        health.lastError = "rivok_not_provisioned"
        #expect(health.state == .recording)
        #expect(health.banners.map(\.kind) == [.missingModels])
        #expect(health.banners[0].text.hasPrefix("1 of 4 model packs is missing."))
        health.audioSilent = true
        health.hotKeyConflict = "⌘⇧Space is in use by another app."
        #expect(health.banners.map(\.kind) == [.hotKey, .silentAudio, .missingModels])
        #expect(health.banners[0].text.contains("⌘⇧Space"))
        // Each banner leads to the page that helps. The shortcut is in Settings.
        #expect(health.banners.map(\.step) == [nil, .systemAudio, .models])
    }

    @Test func everyStateHasItsOwnIconAndName() {
        let states: [MenuHealthState] = [
            .recording, .paused, .permissionRequired, .backlogged, .storageTight, .degraded("x"),
        ]
        #expect(Set(states.map(\.symbol)).count == 6 && Set(states.map(\.title)).count == 6)
        for state in states { #expect(NSImage(systemSymbolName: state.symbol, accessibilityDescription: nil) != nil) }
    }

    /// The status item is an AppKit button. It has to follow every state, and keep its identifier.
    @Test func theStatusItemShowsTheState() {
        let button = NSButton()
        func face(_ health: MenuHealth, fixture: String? = nil, production: Bool = true) -> StatusItemFace {
            let face = StatusItemFace(health: health, fixture: fixture, production: production)
            face.apply(to: button)
            #expect(button.image != nil && button.accessibilityIdentifier() == "recalld.status-item")
            return face
        }
        var health = MenuHealth()
        #expect(face(health).symbol == "pause.circle" && button.accessibilityLabel() == "Recalld, Paused")
        #expect(button.title.isEmpty && button.imagePosition == .imageOnly)
        health = Self.healthy()
        #expect(face(health).symbol == "record.circle.fill" && button.accessibilityLabel() == "Recalld, Recording")
        health.archive = .unavailable
        #expect(face(health, production: false).label == "Recalld, Needs Attention")
        #expect(button.title == "Dev" && button.imagePosition == .imageLeading)
        #expect(face(health, fixture: "demo").symbol == "theatermasks")
        #expect(button.accessibilityLabel() == "Recalld, Demo Archive")
        // Counters change all the time. The face stays equal, so the menu bar is not redrawn.
        let before = face(Self.healthy())
        health = Self.healthy()
        health.backlog = .init(pictures: 3)
        #expect(face(health) == before)
    }

    @Test func callIndicatorFollowsWriterAndPreservesHealthAndPrivacy() throws {
        let button = NSButton()
        var health = Self.healthy()
        health.recordingMeeting = true
        health.meetingTitle = "Private fixture"
        health.activeSpeaker = "Private speaker"
        let waiting = StatusItemFace(health: health, fixture: nil, production: true)
        waiting.apply(to: button)
        #expect(button.title.isEmpty)
        let active = StatusItemFace(health: health, fixture: nil, production: true, recordingCallAudio: true)
        active.apply(to: button)
        #expect(button.title == "● REC" && button.imagePosition == .imageLeading)
        #expect(button.toolTip == "Recalld, Recording call audio")
        #expect(
            button.attributedTitle.attribute(.foregroundColor, at: 2, effectiveRange: nil) as? NSColor == .labelColor)
        #expect(button.accessibilityLabel() == button.toolTip)
        #expect(
            button.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .systemRed)
        health.lastError = "mic_unavailable"
        let warning = StatusItemFace(health: health, fixture: nil, production: false, recordingCallAudio: true)
        warning.apply(to: button)
        #expect(warning.symbol == "exclamationmark.triangle")
        #expect(button.title == "● REC Dev" && button.image != nil)
        #expect(button.accessibilityLabel() == "Recalld, Recording call audio, Needs Attention")
        waiting.apply(to: button)
        #expect(button.title.isEmpty && button.imagePosition == .imageOnly)
        #expect(button.accessibilityLabel() == "Recalld, Recording")
        #expect(button.toolTip == "Recalld, Recording")
    }

    @Test func diagnosticsCarryCodesAndCountsOnly() async throws {
        let store = try scratchStore()
        try ReplayDriver(store: store).ingest(Fixtures.load("hebrew-english-terminal"))
        let statistics = try await store.statistics()
        #expect(statistics.frames > 0 && statistics.segments > 0 && statistics.budgetBytes == 40 * RetentionWorker.gib)
        var health = Self.healthy()
        health.backlog = try await store.backlog()
        health.lastError = "ocr_incomplete"
        let text = health.diagnostics(
            version: "1", bundle: "dev.test", statistics: statistics,
            models: LocalModels(paths: store.paths).folders)
        let report = try JSONDecoder().decode(Object.self, from: Data(text.utf8))
        #expect(report["frames"] == .int(Int64(statistics.frames)) && report["last_error"] == .string("ocr_incomplete"))
        #expect(report["models"]?.object?.count == 5 && report["permissions"]?.object?.count == 5)
        // No captured text (the fixture is part Hebrew) and no path that names the user.
        #expect(text.utf8.allSatisfy { $0 < 128 } && !text.contains("token_claim") && !text.contains("/Users"))
    }

    @Test func theTapStateComesFromThisProcessOnly() async throws {
        let store = try scratchStore()
        let inspector = SystemPermissionInspector(store: store)
        #expect(await inspector.systemAudio() == .unknown)
        func heartbeat(_ pid: Int32, _ audio: String) throws {
            try store.pool.write { db in
                try db.execute(
                    sql: """
                        INSERT OR REPLACE INTO runtime_status(singleton_id,app_pid,app_version,bundle_id,started_at_ms,
                          heartbeat_at_ms,power_profile,perm_screen_recording,perm_accessibility,perm_system_audio,
                          perm_microphone,hw_hevc_available)
                        VALUES(1,?,'dev','dev.test',1,1,'performance','granted','granted',?,'not_configured',1)
                        """, arguments: [pid, audio])
            }
        }
        try heartbeat(1, "granted")
        #expect(await inspector.systemAudio() == .unknown)
        let own = ProcessInfo.processInfo.processIdentifier
        try heartbeat(own, "granted")
        #expect(await inspector.systemAudio() == .granted)
        try heartbeat(own, "not_configured")
        #expect(await inspector.systemAudio() == .unknown)
    }
}

// MARK: Backup

@MainActor
struct BackupTests {
    static let encrypted: SystemProbe.Run = { _, _ in
        #"<plist version="1.0"><dict><key>FileVault</key><true/></dict></plist>"#
    }

    @Test func aSnapshotIsReadableAndHoldsNoMedia() throws {
        let store = try scratchStore()
        for fixture in ["terminal-compiler-error", "hebrew-english-terminal"] {
            try ReplayDriver(store: store).ingest(Fixtures.load(fixture))
        }
        let media = store.paths.media.appending(path: "secret-picture.heic")
        try Data("PIXELS".utf8).write(to: media)
        let folder = try scratchFolder("גיבוי & backup")
        let service = DatabaseBackupService(store: store, probe: Self.encrypted)
        let snapshot = try service.run(to: folder, nowMS: 1_700_000_000_000)
        #expect(snapshot.completedAtMS == 1_700_000_000_000 && snapshot.encryptedVolume == true)

        // One file, private, and nothing of media/.
        let name = store.paths.home.lastPathComponent + "-backup.db"
        #expect(try names(in: folder) == [name] && snapshot.file.lastPathComponent == name)
        #expect(try mode(snapshot.file) == 0o600)
        let raw = try Data(contentsOf: snapshot.file)
        #expect(Int64(raw.count) == snapshot.bytes && raw.range(of: Data("PIXELS".utf8)) == nil)

        // Restored as an archive of its own, the text is found and identical byte for byte.
        let restored = RecalldPaths(home: try scratchFolder("restored"))
        try FileManager.default.copyItem(at: snapshot.file, to: restored.database)
        let copy = try DatabaseStore(restored)
        #expect(try copy.quickCheck())
        for query in ["error[E0382]", "שלום"] {
            let found = try SearchService(store: copy).call(.search, ["query": .string(query)])
            #expect(found["items"]?.array?.isEmpty == false, "\(query)")
        }
        let bodies = "SELECT body FROM text_observations ORDER BY id"
        let original = try store.pool.read { try String.fetchAll($0, sql: bodies) }.map { Array($0.utf8) }
        #expect(try copy.pool.read { try String.fetchAll($0, sql: bodies) }.map { Array($0.utf8) } == original)
        #expect(!original.isEmpty)
    }

    @Test func aFailureKeepsThePreviousBackup() throws {
        let store = try scratchStore()
        let folder = try scratchFolder("drive")
        let service = DatabaseBackupService(store: store, probe: { _, _ in nil })
        let first = try service.run(to: folder)
        #expect(first.encryptedVolume == nil)
        let before = try Data(contentsOf: first.file)
        try ReplayDriver(store: store).ingest(Fixtures.load("hebrew-english-terminal"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        #expect(throws: DatabaseBackupService.Failure.notWritable) { try service.run(to: folder) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        #expect(try Data(contentsOf: first.file) == before)
        _ = try service.run(to: folder)
        #expect(try Data(contentsOf: first.file) != before)
        #expect(try names(in: folder).count == 1)
    }

    @Test func anAbsentDriveIsNotCreatedAndTheArchiveIsNotADestination() throws {
        let store = try scratchStore()
        let service = DatabaseBackupService(store: store, probe: { _, _ in nil })
        let unplugged = try scratchFolder("volumes").appending(path: "Unplugged")
        #expect(throws: DatabaseBackupService.Failure.folderMissing) { try service.run(to: unplugged) }
        #expect(!FileManager.default.fileExists(atPath: unplugged.path))
        for inside in [store.paths.home, store.paths.media] {
            #expect(throws: DatabaseBackupService.Failure.insideArchive) { try service.run(to: inside) }
        }
        let shared = [RecalldPaths.development, RecalldPaths.production].compactMap {
            try? DatabaseBackupService.fileName(for: RecalldPaths.resolve(environment: [:], bundleID: $0))
        }
        #expect(shared == ["recalld-dev-backup.db", "recalld-backup.db"])
    }

    @Test func settingsRunTheBackupAndRememberIt() async throws {
        let database = try scratchStore()
        let store = SettingsStore(paths: database.paths, database: database)
        await store.backUpNow()
        guard case .failed = store.backup else { return #expect(Bool(false)) }
        #expect(store.settings.lastBackupAtMS == nil)
        let folder = try scratchFolder("drive")
        store.update { $0.backupDestinationPath = folder.path }
        await store.backUpNow()
        guard case .done(let snapshot) = store.backup else { return #expect(Bool(false)) }
        #expect(FileManager.default.fileExists(atPath: snapshot.file.path))
        #expect(HelperSettings.load(database.paths).lastBackupAtMS == snapshot.completedAtMS)
        store.update { $0.backupDestinationPath = folder.appending(path: "gone").path }
        await store.backUpNow()
        #expect(store.backup == .failed(SettingsStore.message(.folderMissing)))
        #expect(store.settings.lastBackupAtMS == snapshot.completedAtMS)
    }
}

// MARK: Audit log

@MainActor
struct AuditLogTests {
    @Test func aMissingLogIsEmptyAndStaysMissing() async throws {
        let paths = try scratchStore().paths
        let model = AuditLogModel(paths: paths)
        #expect(model.phase == .loading)
        await model.reload()
        #expect(model.phase == .ready && model.entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: paths.audit.path))
        // The helper creates the file before its table.
        try Data().write(to: paths.audit)
        await model.reload()
        #expect(model.phase == .ready && model.entries.isEmpty)
        try Data(repeating: 65, count: 4096).write(to: paths.audit)
        await model.reload()
        #expect(model.phase == .unavailable)
    }

    @Test func callsAreListedNewestFirstWithTheirOutcome() async throws {
        let paths = try scratchStore().paths
        let quiet = try AuditStore(paths)
        try quiet.record(
            client: "claude-code", tool: "search_memory", scope: "{}", query: "secret", ids: [1, 2], count: 2,
            bytes: 2048, outcome: "ok")
        try quiet.record(
            client: "codex", tool: "get_screenshot", scope: "{}", query: nil, ids: [], count: 0, bytes: 180,
            outcome: ArchiveError.denied.rawValue)
        let model = AuditLogModel(paths: paths)
        await model.reload()
        #expect(model.entries.map(\.tool) == ["get_screenshot", "search_memory"])
        #expect(model.entries.map(\.outcome) == ["SCOPE_DENIED", "ok"])
        #expect(model.entries[1].client == "claude-code" && model.entries[1].resultCount == 2)
        #expect(model.entries[1].payloadBytes == 2048 && model.entries[1].calledAtMS > 0)
        #expect(model.refused == 1 && !model.hasQueries && model.entries.allSatisfy { $0.query == nil })

        try AuditStore(paths, logQueries: true).record(
            client: "codex", tool: "search_memory", scope: "{}", query: "שלום error[E0382]", ids: [], count: 0,
            bytes: 9,
            outcome: "ok")
        await model.reload()
        #expect(model.hasQueries && model.entries[0].query == "שלום error[E0382]")
        #expect(try AuditStore.recent(paths, limit: 1).count == 1)
    }

    @Test func renamingASpeakerUpdatesTranscriptAndLearnsVoiceprint() async throws {
        let store = try scratchStore()
        let centroid: [Float] = [0.6, 0.8, 0.0, 0.0]
        try await store.pool.write { db in
            try db.execute(
                sql:
                    "INSERT INTO meetings(id, started_at_ms, ended_at_ms, title, source_bundle_id) VALUES(1, 1000, 9000, '', 'us.zoom.xos')"
            )
            try db.execute(
                sql: """
                    INSERT INTO transcript_chunks(meeting_id, audio_offset_ms, started_at_ms, ended_at_ms,
                        published_seq, channel, speaker_label, language, engine, text)
                    VALUES(1, 0, 1000, 4000, 1, 'system', 'Speaker 1', 'he', 'whisperkit_ivrit_turbo', 'שלום נועה'),
                          (1, 0, 5000, 8000, 2, 'mic', 'me', 'he', 'whisperkit_ivrit_turbo', 'היי דנה')
                    """)
            try db.execute(
                sql:
                    "INSERT INTO meeting_speakers(meeting_id, speaker_label, embedding_blob) VALUES(1, 'Speaker 1', ?)",
                arguments: [VoiceprintCodec.pack(centroid)])
        }

        let archive = HUDArchive(store: store)
        let learned = try await archive.renameSpeaker(meetingID: 1, from: "Speaker 1", to: "Daniel Cohen")
        #expect(learned)
        let known = await archive.knownSpeakers(forMeeting: 1)
        #expect(known == ["Daniel Cohen"])
        let meeting = try await archive.meeting(id: 1)
        #expect(meeting?.chunks.first(where: { $0.channel == "system" })?.speaker == "Daniel Cohen")
        #expect(meeting?.chunks.first(where: { $0.channel == "mic" })?.speaker == "me")

        let corrected = try await archive.renameSpeaker(meetingID: 1, from: "Daniel Cohen", to: "Daniel COHEN")
        #expect(corrected)
        let savedNames = try await store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT display_name FROM speakers")
        }
        #expect(savedNames == ["Daniel Cohen"])
    }

    @Test func speakerSuggestionsSeparateSectionsUsePriorCentroidsAndRespectLearnVoiceOptOut() async throws {
        let store = try scratchStore()
        let voiceA: [Float] = [1, 0, 0, 0]
        let voiceB: [Float] = [0, 1, 0, 0]
        try await store.pool.write { db in
            // Prior meeting #1: single unnamed Speaker 1 with sole clean in_call participant "Dana Levi".
            try db.execute(
                sql:
                    "INSERT INTO meetings(id, started_at_ms, ended_at_ms, title, source_bundle_id) VALUES(1, 1000, 60000, 'Sync 1', 'us.zoom.xos')"
            )
            try db.execute(
                sql:
                    "INSERT INTO meeting_participants(meeting_id, display_name, email, invited, in_call) VALUES(1, 'Dana Levi', 'dana@example.com', 1, 1)"
            )
            try db.execute(
                sql:
                    "INSERT INTO meeting_speakers(meeting_id, speaker_label, embedding_blob) VALUES(1, 'Speaker 1', ?)",
                arguments: [VoiceprintCodec.pack(voiceA)])

            // Current meeting #2: Dana + a bot with mixed Cyrillic/Latin Notetaker + invited-only email + two clusters.
            try db.execute(
                sql:
                    "INSERT INTO meetings(id, started_at_ms, ended_at_ms, title, source_bundle_id) VALUES(2, 100000, 400000, 'Sync 2', 'us.zoom.xos')"
            )
            try db.execute(
                sql: """
                    INSERT INTO meeting_participants(meeting_id, display_name, email, invited, in_call)
                    VALUES(2, 'Dana Levi', 'dana@example.com', 1, 1),
                          (2, 'noa@example.com', 'noa@example.com', 1, 0),
                          (2, '\u{041E}tt\u{0435}r Notetaker', NULL, 0, 1)
                    """)
            try db.execute(
                sql: """
                    INSERT INTO transcript_chunks(meeting_id, audio_offset_ms, started_at_ms, ended_at_ms,
                        published_seq, channel, speaker_label, language, engine, text)
                    VALUES(2, 0, 100000, 145000, 1, 'system', 'Speaker 1', 'he', 'whisperkit_ivrit_turbo', 'אנחנו עוברים על הממצאים של השבוע האחרון'),
                          (2, 50000, 150000, 162000, 2, 'system', 'Speaker 2', 'he', 'whisperkit_ivrit_turbo', 'כן תודה')
                    """)
            try db.execute(
                sql: """
                    INSERT INTO meeting_speakers(meeting_id, speaker_label, embedding_blob)
                    VALUES(2, 'Speaker 1', ?), (2, 'Speaker 2', ?)
                    """, arguments: [VoiceprintCodec.pack(voiceA), VoiceprintCodec.pack(voiceB)])
        }

        let archive = HUDArchive(store: store)
        let sheet1 = await archive.speakerSuggestions(forMeeting: 2, label: "Speaker 1")
        #expect(sheet1.suggested.first?.name == "Dana Levi")
        #expect(sheet1.suggested.first?.source == .priorMeetingVoice)
        #expect(sheet1.knownVoices.isEmpty)
        #expect(sheet1.invitedOnly.map(\.name) == ["noa@example.com"])
        #expect(sheet1.invitedOnly.first?.isEmailOnly == true)
        #expect(sheet1.filteredNonHumanCount == 1)

        // Transcript remains untouched until explicit confirmation!
        let before = try await archive.meeting(id: 2)
        #expect(before?.chunks.first?.speaker == "Speaker 1")

        // Confirming with learnVoice: false renames transcript & persists manual hint without adding to `speakers`.
        let learned = try await archive.renameSpeaker(
            meetingID: 2, from: "Speaker 1", to: "Dana Levi", learnVoice: false)
        #expect(!learned)
        let (speakerCount, manualHintCount) = try await store.pool.read { db in
            let s = try Int.fetchOne(db, sql: "SELECT count(*) FROM speakers") ?? -1
            let h =
                try Int.fetchOne(
                    db, sql: "SELECT count(*) FROM meeting_speaker_hints WHERE meeting_id=2 AND source='manual'") ?? -1
            return (s, h)
        }
        #expect(speakerCount == 0)
        #expect(manualHintCount >= 1)
        let after = try await archive.meeting(id: 2)
        #expect(after?.chunks.first?.speaker == "Dana Levi")

        // Verify opted-out Meeting #2 centroid was removed and does NOT leak into a future Meeting #3.
        try await store.pool.write { db in
            try db.execute(
                sql:
                    "INSERT INTO meetings(id, started_at_ms, ended_at_ms, title, source_bundle_id) VALUES(3, 500000, 700000, 'Sync 3', 'us.zoom.xos')"
            )
            try db.execute(
                sql:
                    "INSERT INTO meeting_participants(meeting_id, display_name, email, invited, in_call) VALUES(3, 'Dana Levi', 'dana@example.com', 1, 1), (3, 'Alex Rivera', 'alex@example.com', 1, 1)"
            )
            try db.execute(
                sql: """
                    INSERT INTO transcript_chunks(meeting_id, audio_offset_ms, started_at_ms, ended_at_ms,
                        published_seq, channel, speaker_label, language, engine, text)
                    VALUES(3, 0, 500000, 540000, 3, 'system', 'Speaker 1', 'he', 'whisperkit_ivrit_turbo', 'פגישה שלישית לבדיקת פרטיות')
                    """)
            try db.execute(
                sql:
                    "INSERT INTO meeting_speakers(meeting_id, speaker_label, embedding_blob) VALUES(3, 'Speaker 1', ?)",
                arguments: [VoiceprintCodec.pack(voiceA)])
        }
        // Only Meeting #1's un-opted-out centroid exists; remove Meeting #1 to isolate Meeting #2's opt-out.
        try await store.pool.write { db in
            try db.execute(sql: "DELETE FROM meeting_speakers WHERE meeting_id = 1")
        }
        let sheet3 = await archive.speakerSuggestions(forMeeting: 3, label: "Speaker 1")
        #expect(sheet3.suggested.isEmpty)

        // Updating a manual whole-label correction replaces stale manual hints rather than keeping both.
        _ = try await archive.renameSpeaker(meetingID: 2, from: "Dana Levi", to: "Noa Levi", learnVoice: false)
        let manualNames = try await store.pool.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT DISTINCT speaker_name FROM meeting_speaker_hints WHERE meeting_id=2 AND source='manual'")
        }
        #expect(manualNames == ["Noa Levi"])
    }

    @Test func singleSegmentRenameUpdatesOnlySelectedChunkWithStaleGuardsAndNoVoiceLearning() async throws {
        let store = try scratchStore()
        let centroid: [Float] = [1, 0, 0, 0]
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(id, started_at_ms, ended_at_ms, title, source_bundle_id,
                        brief_status, transcript_state, transcript_revision)
                    VALUES(10, 1000, 90000, 'Mixed Call', 'us.zoom.xos', 'done', 'ready', 1)
                    """)
            try db.execute(
                sql: """
                    INSERT INTO meeting_briefs(meeting_id, summary, engine, generated_at_ms, source_chunk_count)
                    VALUES(10, 'old summary', 'extractive_bilingual', 90000, 3)
                    """)
            try db.execute(
                sql: """
                    INSERT INTO transcript_chunks(id, meeting_id, audio_offset_ms, started_at_ms, ended_at_ms,
                        published_seq, channel, speaker_label, language, engine, text)
                    VALUES(101, 10, 0, 1000, 20000, 1, 'system', 'Speaker 2', 'he', 'whisperkit_ivrit_turbo', 'דובר ראשון בקבוצה'),
                          (102, 10, 25000, 25000, 45000, 2, 'system', 'Speaker 2', 'he', 'whisperkit_ivrit_turbo', 'דובר שני באותה קבוצה'),
                          (103, 10, 50000, 50000, 70000, 3, 'system', 'Speaker 2', 'he', 'whisperkit_ivrit_turbo', 'חזרה לדובר הראשון'),
                          (104, 10, 75000, 75000, 85000, 4, 'mic', 'me', 'en', 'whisperkit_en_turbo', 'Sounds good')
                    """)
            try db.execute(
                sql:
                    "INSERT INTO meeting_speakers(meeting_id, speaker_label, embedding_blob) VALUES(10, 'Speaker 2', ?)",
                arguments: [VoiceprintCodec.pack(centroid)])
        }

        // Verify scope recommendation favors single segment on mixed/uncertain sheets and all-with-label on clean dominant sheets.
        let mixedSheet = SpeakerSuggestionSheet(selectedLabel: "Speaker 2", hasCentroid: true, defaultLearnVoice: false)
        #expect(RenameSpeakerScope.recommended(for: mixedSheet, currentLabel: "Speaker 2") == .thisSegment)
        let cleanSheet = SpeakerSuggestionSheet(
            selectedLabel: "Speaker 1",
            metrics: SpeakerClusterMetrics(
                label: "Speaker 1", chunkCount: 25, spanMS: 270_000, spanShare: 0.93,
                shortChunkCount: 0, substantialChunkCount: 25, uniqueTextCount: 25,
                repeatRatio: 0, isTinyCluster: false, isMostlyFragmentNoise: false,
                representativeChunkIndex: 0, representativeChunkID: 1),
            hasCentroid: true, defaultLearnVoice: true, remoteLabelCount: 1, namedHumanCount: 1)
        #expect(RenameSpeakerScope.recommended(for: cleanSheet, currentLabel: "Speaker 1") == .allWithLabel)
        #expect(RenameSpeakerScope.thisSegment.playbackIndex(turnIndex: 9, representative: 3) == 9)
        #expect(RenameSpeakerScope.allWithLabel.playbackIndex(turnIndex: 9, representative: 3) == 3)

        let archive = HUDArchive(store: store)
        // Rename ONLY chunk 102 inside the mixed Speaker 2 group.
        let updated = try await archive.renameSpeakerChunk(
            meetingID: 10, chunkID: 102, expectedLabel: "Speaker 2", to: "Dana Levi")
        #expect(updated)

        let state = try await store.pool.read { db in
            let labels = try Row.fetchAll(
                db, sql: "SELECT id, speaker_label FROM transcript_chunks WHERE meeting_id=10 ORDER BY id"
            ).map { ($0["id"] as Int64, $0["speaker_label"] as String) }
            let vpCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM speakers") ?? -1
            let hintCount =
                try Int.fetchOne(db, sql: "SELECT count(*) FROM meeting_speaker_hints WHERE meeting_id=10") ?? -1
            let msLabels = try String.fetchAll(
                db, sql: "SELECT speaker_label FROM meeting_speakers WHERE meeting_id=10")
            let briefCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM meeting_briefs WHERE meeting_id=10") ?? -1
            let briefStatus = try String.fetchOne(db, sql: "SELECT brief_status FROM meetings WHERE id=10")
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_revision FROM meetings WHERE id=10") ?? -1
            return (labels, vpCount, hintCount, msLabels, briefCount, briefStatus, rev)
        }
        #expect(state.0.map(\.1) == ["Speaker 2", "Dana Levi", "Speaker 2", "me"])
        #expect(state.1 == 0)
        #expect(state.2 == 0)
        #expect(state.3.isEmpty)
        #expect(state.4 == 0)
        #expect(state.5 == "pending")
        #expect(state.6 == 2)

        // Stale selection guard: same chunk with old expectedLabel must refuse without mutating.
        let stale = try await archive.renameSpeakerChunk(
            meetingID: 10, chunkID: 102, expectedLabel: "Speaker 2", to: "Alex Rivera")
        #expect(!stale)
        // Mic chunk and missing chunk ID also fail closed.
        let micAttempt = try await archive.renameSpeakerChunk(
            meetingID: 10, chunkID: 104, expectedLabel: "me", to: "Alex Rivera")
        #expect(!micAttempt)
        let missingAttempt = try await archive.renameSpeakerChunk(
            meetingID: 10, chunkID: 9999, expectedLabel: "Speaker 2", to: "Alex Rivera")
        #expect(!missingAttempt)

        // A follow-up whole-label confirmation cannot enroll the original mixed voice.
        let learnedFromSplit = try await archive.renameSpeaker(
            meetingID: 10, from: "Speaker 2", to: "Alex Rivera", learnVoice: true)
        #expect(!learnedFromSplit)
        // An old popover may still refer to a cached voice with no remaining transcript rows.
        try await store.pool.write { db in
            try db.execute(
                sql:
                    "INSERT INTO meeting_speakers(meeting_id, speaker_label, embedding_blob) VALUES(10, 'Speaker 7', ?)",
                arguments: [VoiceprintCodec.pack(centroid)])
        }
        let learnedFromStale = try await archive.renameSpeaker(
            meetingID: 10, from: "Speaker 7", to: "Robin Dean", learnVoice: true)
        #expect(!learnedFromStale)
        try await store.pool.read { db in
            let after = try String.fetchAll(
                db, sql: "SELECT speaker_label FROM transcript_chunks WHERE meeting_id=10 ORDER BY id")
            #expect(after == ["Alex Rivera", "Dana Levi", "Alex Rivera", "me"])
            let voices = try Int.fetchOne(db, sql: "SELECT count(*) FROM speakers")
            #expect(voices == 0)
            let untouched = try String.fetchAll(
                db, sql: "SELECT speaker_label FROM meeting_speakers WHERE meeting_id=10")
            #expect(untouched == ["Speaker 7"])
        }
    }

    @Test func closedMenuPermissionReportPreservesNonIconPermissionsWithoutEventKit() async throws {
        let store = try scratchStore()
        let inspector = SystemPermissionInspector(store: store)
        let previous = PermissionReport([
            .screenRecording: .unknown,
            .accessibility: .granted,
            .systemAudio: .granted,
            .microphone: .denied,
            .calendar: .granted,
        ])
        let closed = await inspector.closedMenuReport(preserving: previous)
        // Only Screen Recording is refreshed; Calendar, Microphone, Accessibility, System Audio stay preserved.
        #expect(closed[.accessibility] == .granted)
        #expect(closed[.systemAudio] == .granted)
        #expect(closed[.microphone] == .denied)
        #expect(closed[.calendar] == .granted)
        #expect(closed[.screenRecording] == .granted || closed[.screenRecording] == .missing)
    }
}
