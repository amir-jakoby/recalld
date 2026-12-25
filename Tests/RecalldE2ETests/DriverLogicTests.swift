import Foundation
import Testing

@testable import RecalldE2E

/// The parts of the live driver that decide what a run means. None of them needs a screen.
/// One at a time: the ledger of started processes is shared by the whole run.
@Suite(.serialized) struct DriverLogicTests {
    private func check(_ status: Status) -> Check { Check(name: "check", status: status, detail: "") }

    @Test func aTestPassesOnlyOnSomethingItChecked() {
        #expect(TestReport.status(of: []) == .skip)
        #expect(TestReport.status(of: [check(.skip), check(.skip)]) == .skip)
        #expect(TestReport.status(of: [check(.pass), check(.skip)]) == .pass)
        #expect(TestReport.status(of: [check(.pass), check(.skip), check(.fail)]) == .fail)
    }

    @Test func aPartlySkippedPassAndALeakAreBothVisible() {
        func report(_ checks: [Check], leaks: [String] = []) -> RunReport {
            let test = TestReport(
                name: "t", tier: "l1", status: TestReport.status(of: checks), seconds: 0, checks: checks,
                observations: [:])
            return RunReport(app: "a", tier: "l1", system: "s", tests: [test], leaks: leaks)
        }
        let partial = report([check(.pass), check(.skip)])
        #expect(!partial.failed)
        #expect(partial.table.contains("PASS*"))
        #expect(partial.table.contains("1 passed (1 with skipped checks"))
        #expect(!report([check(.pass)]).table.contains("PASS*"))
        // Nothing failed, and the run is still red: something was left behind.
        #expect(report([check(.pass)], leaks: ["process 1 was still running"]).failed)
    }

    /// Runs one invented test through the real runner.
    @MainActor private func outcome(_ body: @escaping @MainActor (Context, Recorder) async throws -> Void) async
        -> TestReport
    {
        let context = Context(bundle: Bundled(app: URL(filePath: "/nonexistent/Recalld.app")), driver: "/nonexistent")
        let report = await Suite.run([TestCase(name: "invented", tier: "l1", body: body)], context: context, tier: "l1")
        #expect(report.leaks.isEmpty)
        return report.tests[0]
    }

    /// A test that stops half way must never be left with only the checks that passed before it
    /// stopped. A helper that does not answer stops a test exactly like this.
    @MainActor @Test func aTestThatStopsHalfWayFails() async {
        struct Unexpected: Error {}
        let stopped = await outcome { _, record in
            record.pass("an early step")
            throw Abort("no reply to initialize")
        }
        #expect(stopped.status == .fail)
        #expect(stopped.checks.contains { $0.status == .fail && $0.detail.contains("no reply to initialize") })

        let required = await outcome { _, record in try record.require(false, "a needed step", "why") }
        #expect(required.status == .fail)
        // The step that failed is reported once, not once more as a stop.
        #expect(required.checks.count { $0.status == .fail } == 1)

        #expect(await outcome { _, _ in throw Unexpected() }.status == .fail)
        let skipped = await outcome { _, _ in throw SkipTest("the screen is locked") }
        #expect(skipped.status == .skip && skipped.checks.first?.detail == "the screen is locked")
        // Skipping after a check passed keeps the pass and shows the skip.
        let partly = await outcome { _, record in
            record.pass("an early step")
            throw SkipTest("no keys")
        }
        #expect(partly.status == .pass && partly.skipped == 1)
    }

    /// The user may have a Recalld of their own open while the driver runs. The driver signals
    /// only what it started, and what a test forgets is stopped, named and removed.
    @MainActor @Test func theLedgerStopsOnlyWhatThisRunStarted() async throws {
        func sleeper() throws -> Process {
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sleep")
            process.arguments = ["30"]
            try process.run()
            return process
        }
        let foreign = try sleeper()
        defer { foreign.terminate() }
        await Ledger.stop(foreign.processIdentifier, grace: 0.2)
        #expect(await Ledger.sweep().isEmpty)
        #expect(isAlive(foreign.processIdentifier))

        let own = try sleeper()
        Ledger.started(own.processIdentifier)
        await Ledger.stop(own.processIdentifier)
        #expect(!isAlive(own.processIdentifier))
        #expect(await Ledger.sweep().isEmpty)

        let forgotten = try sleeper()
        Ledger.started(forgotten.processIdentifier)
        let scratch = try Scratch()
        #expect(scratch.home.lastPathComponent == "recalld.noindex")
        #expect(scratch.environment["RECALLD_HOME"] == scratch.home.path)
        let leaks = await Ledger.sweep()
        #expect(leaks.count == 2)
        #expect(leaks.contains { $0.contains("process \(forgotten.processIdentifier)") })
        #expect(leaks.contains { $0.contains(scratch.root.path) })
        #expect(!isAlive(forgotten.processIdentifier))
        #expect(!FileManager.default.fileExists(atPath: scratch.root.path))
        #expect(await Ledger.sweep().isEmpty)
        #expect(isAlive(foreign.processIdentifier))
    }

    /// Seen live: the driver waited for ever on a child that was already gone. A child that runs
    /// past its limit is killed and the call returns, and many short ones in a row all return.
    @Test(.timeLimit(.minutes(1))) func everyChildProcessCallReturns() async throws {
        let began = Date.now
        let slow = try await Shell.run("/bin/sleep", ["20"], timeout: 0.3)
        #expect(slow.timedOut && !slow.succeeded)
        #expect(Date.now.timeIntervalSince(began) < 5)

        let quick = try await Shell.run("/bin/echo", ["hello"])
        #expect(quick.succeeded && quick.text == "hello\n" && !quick.timedOut)
        let failed = try await Shell.run("/usr/bin/false")
        #expect(!failed.succeeded && failed.status == 1 && !failed.signaled)
        // More than a pipe holds, to both streams at once.
        let loud = try await Shell.run("/bin/sh", ["-c", "head -c 300000 /dev/zero; head -c 300000 /dev/zero >&2"])
        #expect(loud.succeeded && loud.stdout.count == 300_000 && loud.stderr.count == 300_000)
        for _ in 0..<300 { #expect(try await Shell.run("/usr/bin/true").succeeded) }

        // The child is killed, and what it started still holds both pipes open.
        let late = Date.now
        let orphan = try await Shell.run("/bin/sh", ["-c", "/bin/sleep 6 & echo started; wait"], timeout: 0.3)
        #expect(orphan.timedOut && orphan.text == "started\n")
        #expect(Date.now.timeIntervalSince(late) < 5)
    }

    /// A box: four bytes of length, four of name, then the rest.
    private func box(_ name: String, _ payload: Int, declared: Int? = nil) -> Data {
        var length = UInt32(declared ?? payload + 8).bigEndian
        return Data(bytes: &length, count: 4) + Data(name.utf8) + Data(count: payload)
    }

    @MainActor @Test func fragmentsAreCountedInAMovieThatIsStillBeingWritten() throws {
        let folder = URL.temporaryDirectory.appending(path: "recalld-e2e-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func count(_ bytes: Data) throws -> Int {
            let file = folder.appending(path: UUID().uuidString)
            try bytes.write(to: file)
            return L2.fragments(file)
        }
        let start = box("ftyp", 8) + box("moov", 0)
        #expect(try count(start) == 0)
        #expect(try count(start + box("moof", 8) + box("mdat", 16)) == 1)
        // The last box says 100 bytes and has 20: the app was still writing it.
        let cut = start + box("moof", 8) + box("mdat", 16) + box("moof", 8) + box("mdat", 12, declared: 100)
        #expect(try count(cut) == 2)
        // A fragment header that is itself cut off is not a fragment yet.
        #expect(try count(start + box("moof", 8) + box("mdat", 16) + box("moof", 4, declared: 64)) == 1)
        // The four letters inside picture data are not a box.
        var decoy = box("mdat", 16)
        decoy.replaceSubrange(12..<16, with: Data("moof".utf8))
        #expect(try count(start + decoy) == 0)
        // A length of 1 means the real length follows in eight bytes.
        var one = UInt32(1).bigEndian
        var long = UInt64(24).bigEndian
        let wide = Data(bytes: &one, count: 4) + Data("mdat".utf8) + Data(bytes: &long, count: 8) + Data(count: 8)
        #expect(try count(start + wide + box("moof", 8)) == 1)
        #expect(try count(Data([1, 2, 3])) == 0)
        #expect(L2.fragments(folder.appending(path: "missing")) == 0)
    }

    @Test func theToneIsAWaveFileTheLevelAndPitchChecksRecognise() throws {
        let file = URL.temporaryDirectory.appending(path: "recalld-e2e-tests-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        try Tone.write(to: file, seconds: 2)
        let bytes = try Data(contentsOf: file)
        func number(_ at: Int, _ size: Int) -> Int {
            (0..<size).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) }
        }
        #expect(String(decoding: bytes[0..<4], as: UTF8.self) == "RIFF")
        #expect(String(decoding: bytes[8..<16], as: UTF8.self) == "WAVEfmt ")
        #expect(number(4, 4) == bytes.count - 8)
        #expect(number(20, 2) == 1 && number(22, 2) == 1)  // PCM, one channel
        #expect(number(24, 4) == 48_000 && number(34, 2) == 16)
        #expect(number(40, 4) == 48_000 * 2 * 2 && bytes.count == 44 + number(40, 4))

        let samples = stride(from: 44, to: bytes.count, by: 2).map {
            Float(Int16(truncatingIfNeeded: number($0, 2))) / 32768
        }
        let tone = Recording(samples: samples, rate: 48_000)
        // A sine at a quarter of full scale: 20 log10(0.25 / √2).
        #expect(abs(tone.decibels - (-15.05)) < 0.05)
        #expect(abs(tone.pitch - 440) < 1)
        // What macOS returns without the permission: zeros, which must never clear -50 dBFS.
        let silence = Recording(samples: [Float](repeating: 0, count: 96_000), rate: 48_000)
        #expect(silence.decibels == -.infinity && !(silence.decibels > -50))
        #expect(Recording(samples: [], rate: 48_000).decibels == -.infinity)
        // Almost silent is still silent: -60 dBFS.
        #expect(!(Recording(samples: [Float](repeating: 0.001, count: 4800), rate: 48_000).decibels > -50))
    }

    @Test func shortcutsAreNamedAsTheMenuPrintsThem() {
        #expect(Combo.standard.title == "⌥⇧Space")
        #expect(Combo.fallbacks.map(\.title) == ["⌃⌥Space", "⌥⌘R"])
        #expect(Combo.commandShiftSpace.title == "⌘⇧Space")
        // The numbers CopySymbolicHotKeys reports for ⌘⇧Space on macOS 27.
        #expect(Combo.commandShiftSpace.keyCode == 49 && Combo.commandShiftSpace.modifiers == 768)
        #expect(Combo(keyCode: 0, modifiers: 256).title == nil)
        #expect(Combo.commandShiftSpace.isUsableOnSpace)
        #expect(!Combo(keyCode: 49, modifiers: 512).isUsableOnSpace)  // ⇧Space alone
        #expect(Combo.standard.flags == [.maskAlternate, .maskShift])
    }

    @Test func onlyJSONRPCCountsAsPureOutput() {
        #expect(MCPClient.isMessage(#"{"jsonrpc":"2.0","id":1,"result":{}}"#))
        #expect(MCPClient.isMessage(#"{"jsonrpc":"2.0","id":1,"error":{"code":-1,"message":"x"}}"#))
        #expect(MCPClient.isMessage(#"{"jsonrpc":"2.0","method":"notifications/message"}"#))
        #expect(!MCPClient.isMessage("Recalld startup failed"))
        #expect(!MCPClient.isMessage(""))
        #expect(!MCPClient.isMessage(#"{"id":1,"result":{}}"#))
        #expect(!MCPClient.isMessage(#"{"jsonrpc":"2.0","id":1}"#))
        #expect(!MCPClient.isMessage(#"[{"jsonrpc":"2.0","id":1,"result":{}}]"#))
    }

    @Test func theSmokeFixtureHoldsBothLanguages() throws {
        let folder = URL.temporaryDirectory.appending(path: "recalld-e2e-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try SmokeFixture.write(to: folder)
        #expect(file.lastPathComponent == "bilingual-smoke.json")
        let events = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        #expect(events.count { $0["frame"] != nil } == 2)
        #expect(events.count { $0["meeting"] != nil } == 1)
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        #expect(text.contains(SmokeFixture.english) && text.contains(SmokeFixture.hebrew))
    }
}
