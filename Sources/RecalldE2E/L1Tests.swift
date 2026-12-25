import AppKit
import Foundation

/// Tier L1: the real bundle, the real menu bar, no screen or audio permission needed.
@MainActor
enum L1 {
    static let tests = [
        TestCase(name: "l1_app_launch_and_popover_live_update", tier: "l1", needsDesktop: true, body: launchAndPopover),
        TestCase(name: "l1_hotkey_collision_and_hud_focus", tier: "l1", needsDesktop: true, body: hotKeysAndHUD),
        TestCase(name: "l1_live_mcp_ro_and_zero_network", tier: "l1", body: liveMCP),
        TestCase(name: "l1_sandbox_zero_network_and_spotlight", tier: "l1", body: sandboxAndSpotlight),
    ]

    static let checking = "Checking the archive…"
    /// The two sentences the menu may settle on before capture was ever started. Which one
    /// depends on whether macOS already allows this build to record the screen.
    static let settled = [
        "Nothing is being recorded.": "Paused",
        "Allow Screen Recording in Setup, then relaunch.": "Permission Required",
    ]

    /// Setup must stay closed in tests that are about something else.
    static func dismissOnboarding(_ scratch: Scratch) throws {
        _ = try scratch.write("settings.json", #"{"onboardingDismissed":true,"captureEnabled":false}"#)
    }

    // MARK: 1. Launch, popover, windows

    /// Would have caught the popover that stayed on "Checking the archive…" for ever.
    static func launchAndPopover(_ context: Context, _ record: Recorder) async throws {
        if let blocker = Desktop.inspect().blocker { throw SkipTest(blocker) }
        try await withApp(context.bundle) { app, scratch in
            let item = try record.require(
                await app.statusItem(), "the menu bar item appears", "no recalld.status-item in AXExtrasMenuBar")
            record.observe("status_item", item.label)
            try record.require(
                await app.openPopover(), "a press opens the popover",
                "recalld.menu.detail never appeared\n" + (app.element.extrasMenuBar?.outline() ?? "no menu bar"))

            // The sentence under the state name, each time it changes.
            var seen: [String] = []
            let sentence = await eventually(20) { () -> String? in
                let now = app.control("recalld.menu.detail")?.text.first ?? ""
                if seen.last != now { seen.append(now) }
                return settled[now] == nil ? nil : now
            }
            record.observe("detail_sequence", seen.joined(separator: " → "))
            guard let sentence else {
                record.fail(
                    "the popover leaves \"\(checking)\"", "it still reads \"\(seen.last ?? "")\" after 20 seconds")
                throw Abort("the popover leaves \"\(checking)\"")
            }
            record.pass("the popover leaves \"\(checking)\"", sentence)
            let state = app.control("recalld.menu.state")?.text.first ?? ""
            record.expect(
                state == settled[sentence], "the state name matches the sentence",
                "state \"\(state)\" beside \"\(sentence)\"")

            let toggle = try record.require(
                app.control("recalld.menu.toggle-capture"), "the capture button exists",
                "no recalld.menu.toggle-capture")
            record.expect(
                toggle.text.contains("Start Capture"), "the capture button says Start Capture",
                toggle.text.joined(separator: " | "))
            // Busy is what "stuck" looked like: a button that never became pressable.
            record.expect(
                await eventually(10) { app.control("recalld.menu.toggle-capture")?.isEnabled == true },
                "the capture button is enabled", "AXEnabled never became true")

            try await onboarding(app, scratch, record)
            for (row, title) in [
                ("recalld.menu.setup", "Setup & Permissions"), ("recalld.menu.settings", "Recalld Settings"),
                ("recalld.menu.audit", "MCP Access Audit"),
            ] { await openAndClose(app, row: row, title: title, record) }
            record.expect(app.isRunning, "Recalld is still running after every window closed")
        }
    }

    /// A first launch opens Setup by itself.
    private static func onboarding(_ app: AppSession, _ scratch: Scratch, _ record: Recorder) async throws {
        let title = "Setup & Permissions"
        let setup = try record.require(
            await eventually(10) { app.window(title) }, "Setup opens on a first launch", "no \"\(title)\" window")
        record.expect(
            await eventually(5) { setup.text.contains("Welcome to Recalld") }, "Setup shows the Welcome page",
            setup.outline())
        let stages = ["welcome", "permissions", "models", "ready"].filter {
            setup.first("recalld.setup.stage.\($0)") != nil
        }
        record.expect(stages.count == 4, "the progress bar has its four stages", "found \(stages)")
        record.expect(
            setup.first("recalld.setup.primary")?.text.contains("Get Started") == true,
            "the main button says Get Started")
        record.expect(setup.first("recalld.setup.back") == nil, "the first page has no Back button")
        // Launched as an app bundle, so the note about a bare binary must stay away.
        record.expect(
            setup.first("recalld.setup.bare-binary") == nil, "the bare-binary note is hidden for the bundled app")

        // The model installer. Nothing here presses Install: that would start a real download.
        if let models = setup.first("recalld.setup.stage.models"), models.press() {
            let packs = ["rivok", "hebrew_speech", "english_speech"]
            let shown = await eventually(5) { packs.allSatisfy { setup.first("recalld.models.\($0).install") != nil } }
            record.expect(shown, "the Models page offers its three packs", setup.outline(depth: 12, limit: 200))
            let words = setup.text
            let titles = [
                "Hebrew & Mixed Screen Text", "Hebrew & Mixed Meeting Speech", "English Speech & Auto-Detect",
            ]
            record.expect(
                titles.allSatisfy { title in words.contains { $0.contains(title) } },
                "each pack is named for what it does", words.joined(separator: " | "))
            record.expect(
                !words.contains { $0.localizedCaseInsensitiveContains("tokenizer") },
                "the tokenizer is not shown as a pack of its own")
            record.expect(setup.first("recalld.models.install-all") != nil, "Install All is offered")
        } else {
            record.fail("the Models stage can be opened", "recalld.setup.stage.models could not be pressed")
        }

        record.expect(setup.close(), "Setup has a close button")
        record.expect(await eventually(5) { app.window(title) == nil }, "Setup closes")
        // Closing is remembered in the archive's own settings, so the next launch stays quiet.
        let saved = await eventually(5) { () -> Bool in
            guard let data = try? Data(contentsOf: scratch.home.appending(path: "settings.json")),
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return false }
            return json["onboardingDismissed"] as? Bool == true
        }
        record.expect(saved, "closing Setup is saved to settings.json")
    }

    private static func openAndClose(_ app: AppSession, row: String, title: String, _ record: Recorder) async {
        guard await app.openPopover(), let button = app.control(row) else {
            return record.fail("\(title) opens from the menu", "no \(row) in the popover")
        }
        button.press()
        guard let window = await eventually(5, { app.window(title) }) else {
            return record.fail("\(title) opens from the menu", "no window with that title")
        }
        record.pass("\(title) opens from the menu")
        // The popover would cover the window it just opened.
        record.expect(
            await eventually(3) { app.control("recalld.menu.detail") == nil },
            "the popover steps aside for \(title)")
        let closed = window.close()
        let gone = await eventually(5) { app.window(title) == nil }
        record.expect(closed && gone, "\(title) closes", "close pressed: \(closed), window gone: \(gone)")
    }

    // MARK: 2. Hotkeys and the HUD

    /// The shortcut the running app says it uses, read from the key cap in its menu.
    private static func activeHotKey(_ app: AppSession, among candidates: [Combo]) -> Combo? {
        let words = app.control("recalld.menu.open-hud")?.text ?? []
        // A key cap may be one piece of text or one per glyph, so both readings are tried.
        let readings = words + [words.joined(), words.joined(separator: " ")]
        return candidates.first { combo in
            combo.title.map { title in readings.contains { $0.contains(title) } } ?? false
        }
    }

    private static func banner(_ app: AppSession) -> String {
        app.control("recalld.menu.banner.hotKey")?.text.joined(separator: " ") ?? ""
    }

    /// Would have caught ⌘⇧Space going to Siri on macOS 27.
    static func hotKeysAndHUD(_ context: Context, _ record: Recorder) async throws {
        let desktop = Desktop.inspect()
        if let blocker = desktop.blocker { throw SkipTest(blocker) }
        let known = [Combo.standard] + Combo.fallbacks + [Combo.commandShiftSpace]
        try await systemShortcutCollision(context, record, known)
        try await exclusiveCollision(context, record, known)
        try await hudFocus(context, record, known, desktop)
    }

    /// A shortcut that macOS itself has switched on is saved as Recalld's. Recalld must not keep it.
    private static func systemShortcutCollision(_ context: Context, _ record: Recorder, _ known: [Combo]) async throws {
        let reserved = HotKeys.enabledSystemShortcuts()
        record.observe("enabled_system_shortcuts", "\(reserved.count)")
        // ⌘⇧Space when macOS lists it, else any other listed shortcut on Space that has a name here.
        let usable = reserved.filter { $0.isUsableOnSpace && $0.title != nil }
        let seed =
            usable.contains(.commandShiftSpace)
            ? Combo.commandShiftSpace : usable.min { $0.modifiers < $1.modifiers }
        guard let seed, let seedTitle = seed.title else {
            return record.skip(
                "a macOS shortcut is not kept as the HUD shortcut",
                "CopySymbolicHotKeys lists no enabled shortcut on Space on this Mac, so there is nothing to collide with"
            )
        }
        record.observe("seeded_system_shortcut", seedTitle)
        try await withApp(
            context.bundle,
            prepare: {
                _ = try $0.write(
                    "settings.json",
                    #"{"onboardingDismissed":true,"hotKey":{"keyCode":\#(seed.keyCode),"modifiers":\#(seed.modifiers)}}"#
                )
            }
        ) { app, _ in
            try record.require(await app.openPopover(), "the popover opens with a reserved shortcut saved")
            let active = await eventually(5) { activeHotKey(app, among: known + [seed]) }
            let name = active?.title ?? "none"
            record.observe("active_after_system_collision", name)
            guard let active else {
                return record.fail(
                    "a macOS shortcut is not kept as the HUD shortcut",
                    "the menu names no shortcut: " + (app.control("recalld.menu.open-hud")?.text.description ?? "-"))
            }
            record.expect(
                active != seed && !reserved.contains(active), "a macOS shortcut is not kept as the HUD shortcut",
                "\(seedTitle) is an enabled macOS shortcut and Recalld is using \(name)")
            let notice = banner(app)
            record.expect(
                notice.contains(seedTitle) && notice.contains(name), "the menu says which shortcut replaced it",
                "banner: \"\(notice)\"")
        }
    }

    /// Another app owns ⌥⇧Space. Recalld must notice and take the next free one.
    private static func exclusiveCollision(_ context: Context, _ record: Recorder, _ known: [Combo]) async throws {
        let reserved = HotKeys.enabledSystemShortcuts()
        guard let standard = Combo.standard.title, !reserved.contains(.standard) else {
            return record.skip(
                "a shortcut another app owns is replaced", "macOS itself lists ⌥⇧Space, which is the other collision")
        }
        let hold = HotKeys.Hold(.standard)
        defer { hold.release() }
        // Held here, or already held by some other app, such as a Recalld the user has open.
        // Either way it is taken, which is all this needs.
        guard hold.held || hold.taken else {
            return record.fail(
                "a shortcut another app owns is replaced", "RegisterEventHotKey answered \(hold.status) for \(standard)"
            )
        }
        record.observe("standard_shortcut_owner", hold.held ? "recalld-e2e" : "another app")
        // Measured before launch, so the expectation does not come from the app.
        let expected = Combo.fallbacks.first { !reserved.contains($0) && HotKeys.isFree($0) }
        guard let expected, let expectedTitle = expected.title else {
            return record.skip(
                "a shortcut another app owns is replaced", "every fallback shortcut is taken on this Mac as well")
        }
        try await withApp(context.bundle, prepare: dismissOnboarding) { app, _ in
            try record.require(await app.openPopover(), "the popover opens while \(standard) is taken")
            let active = await eventually(5) { activeHotKey(app, among: known) }
            record.observe("active_after_exclusive_collision", active?.title ?? "none")
            record.expect(
                active == expected, "a shortcut another app owns is replaced",
                "expected \(expectedTitle), the menu shows \(active?.title ?? "none")")
            let notice = banner(app)
            record.expect(
                notice.contains(standard) && notice.contains(expectedTitle),
                "the menu says the shortcut was taken", "banner: \"\(notice)\"")
        }
    }

    /// The pid of the app that has the keyboard, asked from the system each time. It does not
    /// depend on a run loop the way `NSWorkspace` notifications do.
    private static func focusedPID() -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        for name in [kAXFocusedUIElementAttribute, kAXFocusedApplicationAttribute] {
            var value: AnyObject?
            var pid: pid_t = 0
            if AXUIElementCopyAttributeValue(system, name as CFString, &value) == .success, let value,
                CFGetTypeID(value) == AXUIElementGetTypeID(),
                AXUIElementGetPid(unsafeDowncast(value, to: AXUIElement.self), &pid) == .success
            {
                return pid
            }
        }
        return nil
    }

    /// Whether this program can see Recalld become the app in front. A Recalld of its own is put
    /// there for real, the way an assistive app does it, and `NSWorkspace` is asked. Without
    /// this, "the app in front stayed in front" could never fail and would mean nothing.
    private static func seesRecalldInFront(_ context: Context) async throws -> Bool {
        try await withApp(context.bundle, prepare: dismissOnboarding) { app, _ in
            guard await app.statusItem() != nil else { return false }
            AXUIElementSetAttributeValue(app.element.raw, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            return await eventually(3) { NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid }
        }
    }

    /// The HUD takes the keyboard without becoming the app in front.
    private static func hudFocus(_ context: Context, _ record: Recorder, _ known: [Combo], _ desktop: Desktop)
        async throws
    {
        let canSee = try await seesRecalldInFront(context)
        record.observe("sees_recalld_in_front_when_activated", "\(canSee)")
        /// A check that the app in front did not change. It counts only when a change could be seen.
        let stays = { (held: Bool, name: String, detail: String) in
            if held, !canSee {
                record.skip(
                    name,
                    "NSWorkspace did not name Recalld as the app in front even after it was activated, so this "
                        + "check could not have failed")
            } else {
                record.expect(held, name, detail)
            }
        }
        // The Recalld that was just in front is gone. macOS hands the front back to the app before it.
        _ = await eventually(3) { NSWorkspace.shared.frontmostApplication?.isTerminated == false }
        let before = NSWorkspace.shared.frontmostApplication?.processIdentifier
        try await withApp(context.bundle, arguments: ["--hud-fixture", "demo"]) { app, _ in
            let visible = { app.window("Recalld") != nil }
            let front = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
            try record.require(
                await eventually(15) { visible() }, "the HUD panel appears",
                "no window titled Recalld\n" + app.element.outline(depth: 2))
            // Watched for a second: an activation arrives a little after the window does.
            let stolen = await eventually(1) { front() != before }
            // Recalld's own AXFrontmost is written down and not judged. Measured on macOS 27.0: it
            // is true for any app whose non-activating panel has the keyboard, while the app in
            // front, and the menu bar, stay as they were.
            let claims = app.element.attribute(kAXFrontmostAttribute) as? Bool
            record.observe("recalld_ax_frontmost_with_hud", claims.map { "\($0)" } ?? "unknown")
            stays(
                !stolen && front() != app.pid, "the HUD appears without becoming the frontmost app",
                "frontmost went from \(before.map(String.init) ?? "nil") to \(front().map(String.init) ?? "nil")")

            let keys = "real key presses open and close the HUD"
            if let blocker = desktop.keyBlocker { return record.skip(keys, "skipped (\(blocker))") }
            // Opening the menu takes the keyboard from the HUD, which hides it.
            guard await app.openPopover(), let active = await eventually(5, { activeHotKey(app, among: known) }) else {
                return record.fail(keys, "the menu names no shortcut to press")
            }
            await app.closePopover()
            record.observe("hud_shortcut", active.title ?? "")
            guard await eventually(3, { !visible() }) else { return record.fail(keys, "the HUD stayed over the menu") }

            HotKeys.press(active)
            guard await eventually(5, { visible() }) else {
                return record.fail(keys, "\(active.title ?? "the shortcut") did not open the HUD")
            }
            stays(front() == before, "the shortcut opens the HUD and the frontmost app stays", "\(front() ?? 0)")
            // Esc goes to whoever has the keyboard. It is only sent when that is the HUD.
            guard await eventually(3, { focusedPID() == app.pid }) else {
                return record.fail(keys, "the HUD is open but does not have the keyboard, so Esc was not sent")
            }
            HotKeys.press(keyCode: 53)
            record.expect(await eventually(5) { !visible() }, "Esc closes the HUD")
            stays(
                await eventually(3) { front() == before }, "focus is back where it was after Esc",
                "frontmost is \(front() ?? 0), was \(before ?? 0)")
            HotKeys.press(active)
            let reopened = await eventually(5) { visible() }
            if reopened { HotKeys.press(active) }
            record.expect(reopened, keys, "the shortcut did not open the HUD a second time")
            record.expect(await eventually(5) { !visible() }, "the shortcut also closes the HUD")
        }
    }

    // MARK: 3. Live MCP, read-only, no sockets

    /// The tools this test calls, and expects in the audit log afterwards.
    static let called = ["get_status", "search_memory", "get_timeline", "list_meetings"]

    static func liveMCP(_ context: Context, _ record: Recorder) async throws {
        let bundle = context.bundle
        try await withSeededApp(bundle, record) { app, scratch in
            try await MCPClient.with(helper: bundle.helper, environment: scratch.environment) { client in
                try await converse(client, app, scratch, record)
            }
            await audit(in: scratch, expecting: called, record)
        }
    }

    private static func converse(_ client: MCPClient, _ app: AppSession, _ scratch: Scratch, _ record: Recorder)
        async throws
    {
        let hello = try client.hello()
        let server = (hello["result"] as? [String: Any])?["serverInfo"] as? [String: Any]
        record.expect(server?["name"] as? String == "recalld", "initialize answers as recalld", "\(hello)")

        let listed = try client.request("tools/list")
        let tools = (listed["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        let names = Set(tools.compactMap { $0["name"] as? String })
        record.expect(names.isSuperset(of: called), "tools/list offers the tools", "\(names.sorted())")
        record.expect(
            !tools.isEmpty
                && tools.allSatisfy {
                    $0["inputSchema"] != nil && $0["outputSchema"] != nil
                        && ($0["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == true
                }, "every tool has both schemas and is marked read-only")

        // The helper reads the heartbeat of the app that is running right now.
        let alive = try await eventually(20, every: 0.5) {
            try client.call("get_status")["daemon_running"] as? Bool == true
        }
        record.expect(alive, "get_status sees the running app", "daemon_running never became true")
        let range = ["start_iso": SmokeFixture.start, "end_iso": SmokeFixture.end]
        let calls: [(String, [String: Any])] = [
            ("search_memory", ["query": SmokeFixture.english]), ("search_memory", ["query": SmokeFixture.hebrew]),
            ("get_timeline", range), ("list_meetings", [:]),
        ]
        for (tool, arguments) in calls {
            let label = "\(tool) \(arguments["query"] as? String ?? "")".trimmingCharacters(in: .whitespaces)
            do {
                let result = try client.call(tool, arguments)
                let items = result["items"] as? [Any] ?? []
                record.expect(
                    result["schema_version"] as? Int == 1 && result["untrusted_evidence"] as? Bool == true
                        && result["coverage"] != nil && !items.isEmpty,
                    "\(label) answers with evidence", "items: \(items.count), keys: \(result.keys.sorted())")
            } catch let abort as Abort {
                record.fail("\(label) answers with evidence", abort.reason)
            }
        }

        // While the helper still has the archive open.
        await openFiles(of: client.pid, in: scratch, record)
        await sockets(of: [app.pid, client.pid], record)

        let status = await client.close()
        record.expect(
            status == 0, "the helper exits cleanly at end of input", "status \(status.map(String.init) ?? "killed")"
        )
        record.expect(
            client.impure.isEmpty, "standard output held only JSON-RPC (\(client.lines.count) lines)",
            "\(client.impure.count) other lines, first: \(client.impure.first?.prefix(120) ?? "")")
    }

    /// An archive with the smoke fixture in it, then the real app on top of it.
    private static func withSeededApp(
        _ bundle: Bundled, _ record: Recorder, _ body: (AppSession, Scratch) async throws -> Void
    ) async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let fixture = try SmokeFixture.write(to: scratch.root)
        let seeded = try await Shell.run(
            bundle.executable, ["--source", "fixture:" + fixture.path], environment: scratch.environment)
        try record.require(seeded.succeeded, "the fixture is written into the scratch archive", seeded.errors)
        try dismissOnboarding(scratch)
        let app = try await AppSession.launch(bundle, home: scratch.home)
        do {
            try await body(app, scratch)
            await app.stop()
        } catch {
            await app.stop()
            throw error
        }
    }

    /// `lsof -F` prints one field per line: f is the descriptor, a its access mode, n its name.
    private static func openFiles(of pid: pid_t, in scratch: Scratch, _ record: Recorder) async {
        guard let listing = try? await Shell.run(Shell.lsof, ["-p", "\(pid)", "-Fan"]) else {
            return record.fail("recalld.db is open read-only in the helper", "lsof could not run")
        }
        var modes: [String: [String]] = [:]
        var mode = ""
        for line in listing.lines {
            guard let field = line.first else { continue }
            if field == "f" { mode = "" }
            if field == "a" { mode = String(line.dropFirst()) }
            if field == "n", line.contains(scratch.root.lastPathComponent) {
                modes[URL(filePath: String(line.dropFirst())).lastPathComponent, default: []].append(mode)
            }
        }
        for (name, list) in modes.sorted(by: { $0.key < $1.key }) { record.observe("lsof_\(name)", list.joined()) }
        let database = modes["recalld.db"] ?? []
        record.expect(
            !database.isEmpty && database.allSatisfy { $0 == "r" }, "recalld.db is open read-only in the helper",
            database.isEmpty
                ? "the helper holds no descriptor for recalld.db" : "access modes \(database), expected only r")
        record.expect(modes["audit.db"] != nil, "the helper keeps its own audit.db open")
    }

    /// No TCP or UDP socket in either process. First this program opens one itself and looks
    /// for it, so an `lsof` that cannot see sockets is not mistaken for an app that has none.
    private static func sockets(of pids: [pid_t], _ record: Recorder) async {
        let name = "the app and the helper hold no TCP or UDP socket"
        func internet(_ list: [pid_t]) async -> [String]? {
            // lsof exits 1 when it has nothing to list, so its status says nothing. One that
            // was stopped for taking too long has not answered.
            guard
                let found = try? await Shell.run(
                    Shell.lsof, ["-nP", "-i", "-a", "-p", list.map(String.init).joined(separator: ",")]),
                !found.timedOut, !found.signaled
            else { return nil }
            return found.lines.filter { $0.contains("TCP") || $0.contains("UDP") }
        }
        let own = socket(AF_INET, SOCK_DGRAM, 0)
        defer { if own >= 0 { close(own) } }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(own, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard own >= 0, bound == 0, await internet([getpid()])?.isEmpty == false else {
            return record.skip(
                name, "lsof does not show a socket this program opened itself, so it proves nothing here")
        }
        guard let found = await internet(pids) else { return record.fail(name, "lsof gave no answer") }
        record.expect(found.isEmpty, name, found.joined(separator: "\n"))
    }

    private static func audit(in scratch: Scratch, expecting tools: [String], _ record: Recorder) async {
        let query = "SELECT tool_name||'|'||outcome||'|'||(query_text IS NULL) FROM mcp_audit ORDER BY id"
        guard
            let rows = try? await Shell.run(
                Shell.sqlite, ["-readonly", scratch.home.appending(path: "audit.db").path, query]), rows.succeeded
        else { return record.fail("audit.db recorded the calls", "audit.db could not be read") }
        let recorded = rows.lines.map { $0.split(separator: "|").map(String.init) }
        record.expect(
            tools.allSatisfy { tool in recorded.contains { $0.first == tool && $0.dropFirst().first == "ok" } },
            "audit.db recorded the calls", rows.text)
        // The words a client searched for stay out of the log unless the user opts in.
        record.expect(recorded.allSatisfy { $0.last == "1" }, "audit.db did not keep the search text")
    }

    // MARK: 4. Kernel sandbox and Spotlight

    /// Everything IP is denied by the kernel. Unix sockets stay, because macOS services use them.
    static let profile =
        "(version 1)(allow default)(deny network*)(allow network* (remote unix-socket))(allow network* (local unix-socket))"

    static func sandboxAndSpotlight(_ context: Context, _ record: Recorder) async throws {
        let bundle = context.bundle
        // An indexed folder, when the operator names one. The temporary folder never is.
        let indexed = ProcessInfo.processInfo.environment["RECALLD_E2E_INDEXED_SCRATCH"]
        var isFolder: ObjCBool = false
        if let indexed, !FileManager.default.fileExists(atPath: indexed, isDirectory: &isFolder) || !isFolder.boolValue
        {
            // Never made here: a mistyped path would leave a folder behind that nobody asked for.
            throw Abort("RECALLD_E2E_INDEXED_SCRATCH is not an existing folder: \(indexed)")
        }
        let scratch = try indexed.map { try Scratch(in: URL(filePath: $0, directoryHint: .isDirectory)) } ?? Scratch()
        defer { scratch.remove() }
        let jail = { (command: [String]) in
            try await Shell.run(Shell.sandbox, ["-p", profile] + command, environment: scratch.environment)
        }

        // The sandbox must be seen to refuse a connection, or "it ran fine" would mean nothing.
        let open = try await Shell.run(context.driver, ["--probe-socket"])
        let denied = try await jail([context.driver, "--probe-socket"])
        try record.require(
            open.succeeded && !denied.succeeded && denied.text.contains("errno=\(EPERM)"),
            "the sandbox refuses a UDP connect that works outside it",
            "outside: \(open.text.trimmingCharacters(in: .newlines)), inside: \(denied.text.trimmingCharacters(in: .newlines))"
        )

        let fixture = try SmokeFixture.write(to: scratch.root)
        let replay = try await jail([bundle.executable, "--source", "fixture:" + fixture.path])
        let counts = (try? JSONSerialization.jsonObject(with: replay.stdout)) as? [String: Any]
        record.expect(
            replay.succeeded && replay.lines.count == 1 && counts?["frames"] as? Int == 2,
            "the app replays a fixture with all IP traffic denied",
            "status \(replay.status), output: \(replay.text.prefix(200)) \(replay.errors.prefix(200))")

        let doctor = try await jail([bundle.helper, "doctor", "--json", "--verify"])
        let report = (try? JSONSerialization.jsonObject(with: doctor.stdout)) as? [String: Any]
        let integrity = report?["integrity"] as? [String: Any]
        let healthy = report?["healthy"] as? Bool
        record.observe("doctor_exit", "\(doctor.status)")
        record.observe("doctor_healthy", healthy.map { "\($0)" } ?? "missing")
        // Doctor exits 1 for an archive that is not healthy, and a scratch archive beside an
        // unsigned build never is. What must hold: one JSON report, and a status that matches it.
        record.expect(
            !doctor.signaled && !doctor.timedOut && doctor.lines.count == 1 && report != nil && report?["error"] == nil
                && healthy != nil && doctor.status == (healthy == true ? 0 : 1),
            "doctor --verify prints one clean report with all IP traffic denied",
            "status \(doctor.status), signaled \(doctor.signaled), output: \(doctor.text.prefix(300))")
        record.expect(
            integrity?["ok"] as? Bool == true && integrity?["fts5_failed"] as? Int == 0
                && (integrity?["fts5_checked"] as? Int ?? 0) >= 1,
            "the database, foreign keys and every FTS5 index verify", "\(integrity ?? [:])")

        await spotlight(scratch, doctor: report?["diagnostics"] as? [String: Any], indexed: indexed != nil, record)
    }

    /// Paths that Spotlight's own index returns for `query`. Without `-onlyin` the answer can
    /// only come from the index. Nil when Spotlight gave no answer, which is never "not found".
    private static func index(_ query: String, under root: URL) async -> [String]? {
        guard let found = try? await Shell.run(Shell.mdfind, [query]), found.succeeded else { return nil }
        return found.lines.filter { $0.contains(root.lastPathComponent) }
    }

    private static func spotlight(_ scratch: Scratch, doctor: [String: Any]?, indexed: Bool, _ record: Recorder) async {
        let token = "rcldprobe" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let file = token + ".txt"
        let control = scratch.root.appending(path: "control", directoryHint: .isDirectory)
        do {
            _ = try scratch.write(file, "spotlight probe \(token)\n")
            try FileManager.default.createDirectory(at: control, withIntermediateDirectories: true)
            try Data("spotlight probe \(token)\n".utf8).write(to: control.appending(path: file))
        } catch {
            return record.fail("the archive is absent from the Spotlight index", "the marker could not be written")
        }
        // The same file in a plain folder beside the archive shows whether Spotlight indexes
        // this place at all. Only then does "not found" say something about the archive.
        let name = "kMDItemFSName == '\(file)'"
        let absent = "the archive is absent from the Spotlight index"
        let beside = "Spotlight indexed the folder beside the archive and still not the archive"
        var inArchive: [String] = []
        var controlSeen = false
        var answered = false
        /// By name and by content. False when Spotlight answered neither question.
        func look() async -> Bool {
            let byName = await index(name, under: scratch.root)
            let byContent = await index(token, under: scratch.root)
            guard let byName, let byContent else { return false }
            let hits = byName + byContent
            inArchive = hits.filter { $0.contains("/recalld.noindex/") }
            controlSeen = controlSeen || hits.contains { $0.contains("/control/") }
            return true
        }
        _ = await eventually(indexed ? 45 : 8, every: 1) {
            answered = await look()
            return !inArchive.isEmpty || controlSeen
        }
        if controlSeen {
            // Give the archive's copy the same time the control's copy needed, and more.
            _ = await eventually(5, every: 1) {
                answered = await look()
                return !inArchive.isEmpty
            }
        }
        guard answered else {
            let reason = "mdfind gave no answer, so nothing is known about the index"
            record.skip(absent, reason)
            return record.skip(beside, reason)
        }
        record.expect(inArchive.isEmpty, absent, inArchive.joined(separator: "\n"))
        if controlSeen {
            record.expect(inArchive.isEmpty, beside, inArchive.joined(separator: "\n"))
        } else {
            record.skip(
                beside,
                "Spotlight indexes nothing under \(scratch.root.deletingLastPathComponent().path), so this run cannot "
                    + "show that the .noindex folder is what keeps it out. Set RECALLD_E2E_INDEXED_SCRATCH to a folder "
                    + "Spotlight does index.")
        }

        // A search limited to the folder is answered for a file the index does not hold. That is
        // measured and reported, and it is why it is not what the checks above ask.
        let scoped = try? await Shell.run(Shell.mdfind, ["-onlyin", scratch.home.path, name], timeout: 10)
        let scopedHits = scoped.map { $0.succeeded ? "\($0.lines.count)" : "no answer" } ?? "no answer"
        record.observe("mdfind_onlyin_name_hits", scopedHits)
        record.observe("mdfind_index_hits", "\(inArchive.count)")

        // Doctor must agree with the index about its own sentinel.
        let agrees = "doctor agrees with the Spotlight index about the archive"
        let claims = doctor?["spotlight_sentinel_indexed"] as? Bool
        record.observe("doctor_spotlight_sentinel_indexed", claims.map { "\($0)" } ?? "null")
        guard let sentinel = await index("kMDItemFSName == 'recalld-spotlight-sentinel.txt'", under: scratch.root)
        else { return record.skip(agrees, "mdfind gave no answer, so nothing is known about the index") }
        record.expect(
            claims == !sentinel.isEmpty, agrees,
            "doctor says spotlight_sentinel_indexed=\(claims.map { "\($0)" } ?? "null") and spotlight_isolated="
                + "\(doctor?["spotlight_isolated"] ?? "null"), but the index holds \(sentinel.count) entries for the "
                + "sentinel. A search with -onlyin finds \(scopedHits).")
    }
}
