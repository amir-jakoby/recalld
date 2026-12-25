import AppKit
import ApplicationServices
import Foundation

/// Tier L2: the real screen, real audio and a real SIGKILL. Runs only with RECALLD_LIVE_E2E=1,
/// on a Mac where the app under test may record the screen.
@MainActor
enum L2 {
    static let tests = [
        TestCase(name: "l2_live_screen_capture_ocr_search", tier: "l2", needsDesktop: true, body: screenCapture),
        TestCase(name: "l2_live_resource_budget", tier: "l2", needsDesktop: true, body: resourceBudget),
        TestCase(name: "l2_live_pid_audio_tap", tier: "l2", body: audioTap),
        TestCase(name: "l2_live_sigkill_mid_chunk_recovery", tier: "l2", needsDesktop: true, body: killRecovery),
    ]

    // MARK: Shared steps

    /// Another process of this same program, for the time `body` runs. It is gone before this
    /// returns, so the leak check after a test never meets one that is still on its way out.
    private static func withHelper(
        _ context: Context, _ arguments: [String], _ body: (Process) async throws -> Void
    ) async throws {
        let process = Process()
        process.executableURL = URL(filePath: context.driver)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let pid = process.processIdentifier
        Ledger.started(pid)
        do {
            try await body(process)
            await Ledger.stop(pid)
        } catch {
            await Ledger.stop(pid)
            throw error
        }
    }

    private static func movies(_ scratch: Scratch) -> [URL] {
        let media = scratch.home.appending(path: "media")
        let files = (try? FileManager.default.contentsOfDirectory(at: media, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "mov" }.sorted { $0.path < $1.path }
    }

    /// Presses Start Capture and waits until the app says it records. Without the permission
    /// nothing would ever arrive, so that is said at once instead of waited for.
    private static func startCapture(_ app: AppSession, _ record: Recorder) async throws {
        try record.require(await app.openPopover(), "the popover opens")
        let sentence = await eventually(20) { () -> String? in
            let now = app.control("recalld.menu.detail")?.text.first ?? ""
            return now.isEmpty || now == L1.checking ? nil : now
        }
        if app.control("recalld.menu.state")?.text.first == "Permission Required" {
            record.fail(
                "Screen Recording is granted to the app under test",
                "macOS does not allow this Recalld.app to record the screen. Turn on Recalld in System Settings, "
                    + "Privacy & Security, Screen & System Audio Recording. An unsigned build loses the grant with "
                    + "every rebuild: sign it with scripts/dev-sign-setup.sh and scripts/bundle.sh.")
            throw Abort("Screen Recording is granted to the app under test")
        }
        record.pass("Screen Recording is granted to the app under test", sentence ?? "")
        let toggle = try record.require(app.control("recalld.menu.toggle-capture"), "the capture button exists")
        try record.require(
            await eventually(10) { app.control("recalld.menu.toggle-capture")?.isEnabled == true },
            "the capture button is enabled")
        toggle.press()
        try record.require(
            await eventually(20) { app.control("recalld.menu.toggle-capture")?.text.contains("Pause Capture") == true },
            "capture starts",
            "the menu reads: \(app.control("recalld.menu.detail")?.text.first ?? "nothing")")
        await app.closePopover()
    }

    /// Quit from the menu, the way a user ends the app. Capture closes its files on that path.
    private static func quit(_ app: AppSession) async -> Bool {
        guard await app.openPopover(), let button = app.control("recalld.menu.quit") else { return false }
        button.press()
        return await eventually(20, every: 0.2) { !app.isRunning }
    }

    private static func count(_ sql: String, _ scratch: Scratch) async -> Int {
        let rows = try? await Shell.run(
            Shell.sqlite, ["-readonly", scratch.home.appending(path: "recalld.db").path, sql])
        return rows.flatMap { Int($0.text.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
    }

    /// `ffprobe` must call the file HEVC with at least one frame, and `ffmpeg` must decode all of
    /// it on the hardware decoder without a single error.
    private static func decode(_ movie: URL, _ record: Recorder) async {
        let name = "the recorded movie decodes on the hardware decoder"
        guard let ffprobe = Shell.locate("ffprobe"), let ffmpeg = Shell.locate("ffmpeg") else {
            return record.skip(name, "ffmpeg and ffprobe are not installed")
        }
        let probe = try? await Shell.run(
            ffprobe,
            [
                "-v", "error", "-select_streams", "v:0", "-count_frames", "-show_entries",
                "stream=codec_name,nb_read_frames", "-of", "json", movie.path,
            ], timeout: 120)
        let streams = (probe.flatMap { try? JSONSerialization.jsonObject(with: $0.stdout) } as? [String: Any])?[
            "streams"]
        let stream = (streams as? [[String: Any]])?.first
        let frames = (stream?["nb_read_frames"] as? String).flatMap(Int.init) ?? 0
        record.expect(
            probe?.succeeded == true && stream?["codec_name"] as? String == "hevc" && frames >= 1,
            "ffprobe reads \(movie.lastPathComponent) as HEVC",
            "codec \(stream?["codec_name"] ?? "none"), frames \(frames)")
        let decoded = try? await Shell.run(
            ffmpeg, ["-v", "error", "-xerror", "-hwaccel", "videotoolbox", "-i", movie.path, "-f", "null", "-"],
            timeout: 180)
        record.expect(
            decoded?.succeeded == true && decoded?.errors.isEmpty == true, name, decoded?.errors ?? "did not run")
    }

    /// The models are large and live in the archive folder. An operator who has them names the
    /// folder, and the scratch archive borrows it through a link.
    private static func borrowModels(_ scratch: Scratch) throws -> Bool {
        guard let folder = ProcessInfo.processInfo.environment["RECALLD_E2E_MODELS"] else { return false }
        try FileManager.default.createDirectory(
            at: scratch.home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(
            at: scratch.home.appending(path: "models"), withDestinationURL: URL(filePath: folder))
        return true
    }

    // MARK: 1. Screen to search

    static func screenCapture(_ context: Context, _ record: Recorder) async throws {
        if let blocker = Desktop.inspect().blocker { throw SkipTest(blocker) }
        let marker = "RECALLD_LIVE_" + UUID().uuidString.prefix(8).uppercased()
        try await withHelper(context, ["--helper-window", marker]) { _ in
            try await captureAndSearch(context, record, marker)
        }
    }

    private static func captureAndSearch(_ context: Context, _ record: Recorder, _ marker: String) async throws {
        var hasModels = false
        try await withApp(
            context.bundle,
            prepare: {
                hasModels = try borrowModels($0)
                try FileManager.default.createDirectory(
                    at: $0.home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let settings =
                    #"{"alwaysBilingualOCR":\#(hasModels ? "true" : "false"),"onboardingDismissed":true,"captureEnabled":false}"#
                try Data(settings.utf8).write(to: $0.home.appending(path: "settings.json"))
            }
        ) { app, scratch in
            try await startCapture(app, record)
            try record.require(
                await eventually(90, every: 1) { await count("SELECT count(*) FROM frames", scratch) >= 2 },
                "frames arrive in the archive", "no two frames after 90 seconds")
            let movie = try record.require(
                await eventually(30, every: 1) { movies(scratch).first }, "an HEVC movie chunk is written",
                "no .mov in media/")

            // Vision must have read the marker off the screen. The accessibility text of another
            // app's label does not count.
            func found(_ query: String, source: String) async -> Bool {
                let search = try? await Shell.run(
                    context.bundle.helper, ["search", query, "--json"], environment: scratch.environment)
                let items = (search.flatMap { try? JSONSerialization.jsonObject(with: $0.stdout) } as? [String: Any])?[
                    "items"]
                return (items as? [[String: Any]] ?? []).contains { $0["source"] as? String == source }
            }
            record.expect(
                await eventually(120, every: 2) { await found(marker, source: "vision_ocr") },
                "Vision OCR finds the marker that was on screen", "recalld search found no vision_ocr match")
            let hebrew = "the Hebrew reader finds \(SmokeFixture.hebrew)"
            if hasModels {
                record.expect(
                    await eventually(120, every: 2) { await found(SmokeFixture.hebrew, source: "paddleocr_he") },
                    hebrew,
                    "recalld search found no paddleocr_he match")
            } else {
                record.skip(hebrew, "no models in a scratch archive. Set RECALLD_E2E_MODELS to a folder that has them.")
            }

            try await MCPClient.with(helper: context.bundle.helper, environment: scratch.environment) { client in
                try client.hello()
                let items = try client.call("search_memory", ["query": marker])["items"] as? [Any] ?? []
                record.expect(!items.isEmpty, "MCP search_memory finds the live frame")
            }

            // Quitting closes the movie, so it is complete when it is decoded.
            record.expect(await quit(app), "Recalld quits from its menu while recording")
            await decode(movie, record)
        }
    }

    // MARK: 1b. Sustained live resource & byte_size budget

    static func resourceBudget(_ context: Context, _ record: Recorder) async throws {
        if let blocker = Desktop.inspect().blocker { throw SkipTest(blocker) }
        let marker = "RECALLD_BUDGET_" + UUID().uuidString.prefix(8).uppercased()
        try await withHelper(context, ["--helper-window", marker]) { helper in
            try await measureResourceBudget(context.bundle, helper: helper, record: record)
        }
    }

    private static func fileSize(_ file: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    private static func parseFootprintMB(_ text: String) -> (total: Double, graphics: Double) {
        func mb(_ value: Double, _ unit: String) -> Double {
            switch unit {
            case "GB": value * 1024
            case "MB": value
            case "KB": value / 1024
            case "B": value / 1_048_576
            default: 0
            }
        }
        var total = 0.0
        var graphics = 0.0
        for line in text.split(separator: "\n") {
            let s = String(line)
            if let range = s.range(of: "Footprint: ") {
                let parts = s[range.upperBound...].split(separator: " ")
                if parts.count >= 2, let n = Double(parts[0]) { total = mb(n, String(parts[1])) }
            } else if s.contains("IOSurface") || s.contains("(graphics)") {
                let parts = s.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2, let n = Double(parts[0]) { graphics += mb(n, String(parts[1])) }
            }
        }
        return (total, graphics)
    }

    nonisolated private static func pingAppLatencyMS(_ pid: pid_t) -> Double {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2.0)
        let begin = DispatchTime.now().uptimeNanoseconds
        var out: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &out)
        return Double(DispatchTime.now().uptimeNanoseconds - begin) / 1e6
    }

    private static func measureResourceBudget(_ bundle: Bundled, helper: Process, record: Recorder) async throws {
        var hasModels = false
        try await withApp(
            bundle,
            prepare: {
                hasModels = try borrowModels($0)
                try FileManager.default.createDirectory(
                    at: $0.home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let settings =
                    #"{"alwaysBilingualOCR":\#(hasModels ? "true" : "false"),"onboardingDismissed":true,"captureEnabled":false}"#
                try Data(settings.utf8).write(to: $0.home.appending(path: "settings.json"))
            }
        ) { app, scratch in
            // Monitor foreground helper app responsiveness while capture starts and runs so a
            // GPU/memory/CPU spike that freezes another app's main thread fails this gate.
            let helperPID = helper.processIdentifier
            let probeTask = Task.detached(priority: .userInitiated) { () -> [Double] in
                var samples: [Double] = []
                while !Task.isCancelled {
                    samples.append(Self.pingAppLatencyMS(helperPID))
                    try? await Task.sleep(for: .milliseconds(100))
                }
                return samples
            }
            defer { probeTask.cancel() }

            try await startCapture(app, record)
            // Wait past one-time Vision (+ optional Rivok) cold model load (at least 1 real OCR
            // text observation + 2 processed frames), then sample steady-state CPU and memory.
            _ = await eventually(45, every: 1) {
                let obs = await count("SELECT count(*) FROM text_observations", scratch)
                let processed = await count(
                    "SELECT count(*) FROM frames WHERE ocr_status IN ('done','skipped')", scratch)
                return obs >= 1 && processed >= 2
            }
            try await Task.sleep(for: .seconds(6))
            var cpus: [Double] = []
            var footprints: [Double] = []
            var graphicsList: [Double] = []
            for step in 0..<4 {
                if step.isMultiple(of: 2) {
                    NSRunningApplication(processIdentifier: helperPID)?.activate()
                }
                let ps = try await Shell.run("/bin/ps", ["-p", "\(app.pid)", "-o", "pcpu="])
                if let cpu = Double(ps.text.trimmingCharacters(in: .whitespacesAndNewlines)) { cpus.append(cpu) }
                if let fp = try? await Shell.run("/usr/bin/footprint", ["-p", "\(app.pid)"], timeout: 20), fp.succeeded
                {
                    let parsed = parseFootprintMB(fp.text)
                    footprints.append(parsed.total)
                    graphicsList.append(parsed.graphics)
                }
                if step < 3 { try await Task.sleep(for: .seconds(4)) }
            }
            probeTask.cancel()
            let latencies = await probeTask.value
            let maxLatency = latencies.max() ?? 0
            let freezes = latencies.filter { $0 > 250 }.count
            record.observe("fg_latency_max_ms", maxLatency.formatted(.number.precision(.fractionLength(1))))
            record.observe("fg_freezes_gt_250ms", "\(freezes)")
            record.expect(
                freezes == 0,
                "foreground app stays responsive with zero >250 ms stalls during capture",
                "max=\(maxLatency) ms freezes=\(freezes) samples=\(latencies.count)")

            let maxFootprint = footprints.max() ?? 0
            let maxGraphics = graphicsList.max() ?? 0
            let footprintDrift = (footprints.last ?? 0) - (footprints.first ?? 0)
            let graphicsDrift = (graphicsList.last ?? 0) - (graphicsList.first ?? 0)

            let sockets = try await Shell.run("/usr/sbin/lsof", ["-nP", "-i", "-a", "-p", "\(app.pid)"])
            record.expect(
                sockets.status == 1 && sockets.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "live capture opens zero network sockets", sockets.text)

            record.expect(await quit(app), "Recalld quits cleanly after resource soak")

            let frames = await count("SELECT count(*) FROM frames", scratch)
            record.observe("soak_frames", "\(frames)")
            record.expect(frames >= 3, "live soak recorded multiple Retina frames", "frames=\(frames)")

            let sortedCPU = cpus.sorted()
            let medianCPU = sortedCPU.isEmpty ? 999.0 : sortedCPU[sortedCPU.count / 2]
            let cpuBudget = hasModels ? 30.0 : 10.0
            let footprintBudget = hasModels ? 550.0 : 450.0
            record.observe("bilingual_soak", hasModels ? "true" : "false")
            record.observe("cpu_median_pct", medianCPU.formatted(.number.precision(.fractionLength(1))))
            record.observe("footprint_max_mb", maxFootprint.formatted(.number.precision(.fractionLength(1))))
            record.observe("graphics_max_mb", maxGraphics.formatted(.number.precision(.fractionLength(1))))
            record.observe("footprint_drift_mb", footprintDrift.formatted(.number.precision(.fractionLength(1))))
            record.observe("graphics_drift_mb", graphicsDrift.formatted(.number.precision(.fractionLength(1))))
            record.expect(
                medianCPU <= cpuBudget,
                "steady-state CPU stays <= \(Int(cpuBudget))%",
                "median=\(medianCPU)% samples=\(cpus)")
            // Apple Vision's loaded .accurate model accounts for ~171 MB of fixed graphics footprint.
            record.expect(
                maxFootprint > 0 && maxFootprint <= footprintBudget,
                "physical memory footprint stays <= \(Int(footprintBudget)) MB",
                "max=\(maxFootprint) MB samples=\(footprints)")
            record.expect(
                maxGraphics <= 280.0, "wired IOSurface + Vision graphics memory stays <= 280 MB",
                "max=\(maxGraphics) MB samples=\(graphicsList)")
            record.expect(
                footprintDrift <= 60.0, "physical memory stays flat without leaking across frames",
                "drift=\(footprintDrift) MB samples=\(footprints)")
            record.expect(
                graphicsDrift <= 40.0, "graphics memory stays flat without leaking IOSurfaces",
                "drift=\(graphicsDrift) MB samples=\(graphicsList)")

            // Verify media_chunks.byte_size matches actual file sizes on disk (> 0).
            let dbPath = scratch.home.appending(path: "recalld.db").path
            let rows = try await Shell.run(
                Shell.sqlite,
                [
                    "-readonly", "-separator", "|", dbPath,
                    "SELECT file_rel_path, byte_size FROM media_chunks WHERE status='finalized'",
                ])
            let entries = rows.lines.filter { !$0.isEmpty }
            record.expect(!entries.isEmpty, "at least one finalized movie chunk exists")
            for entry in entries {
                let parts = entry.split(separator: "|")
                guard parts.count == 2, let dbBytes = Int64(parts[1]) else {
                    record.fail("media_chunks row parsed cleanly", entry)
                    continue
                }
                let path = scratch.home.appending(path: "media").appending(path: String(parts[0]))
                let diskBytes = fileSize(path)
                record.observe("chunk_bytes", "\(dbBytes)")
                record.expect(
                    diskBytes > 0 && dbBytes == diskBytes,
                    "media_chunks.byte_size matches disk size for \(parts[0])",
                    "db=\(dbBytes) disk=\(diskBytes)")
            }
        }
    }

    // MARK: 2. One process, tapped

    static func audioTap(_ context: Context, _ record: Recorder) async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let wave = scratch.root.appending(path: "tone.wav")
        try Tone.write(to: wave)
        try await withHelper(context, ["--helper-audio", wave.path]) { player in
            try await tapAndMeasure(player, scratch, record)
        }
    }

    private static func tapAndMeasure(_ player: Process, _ scratch: Scratch, _ record: Recorder) async throws {
        let process = try record.require(
            await eventually(15) { ProcessTap.object(of: player.processIdentifier) },
            "Core Audio knows the helper process", "kAudioHardwarePropertyTranslatePIDToProcessObject found nothing")

        let recording: Recording
        do {
            // The player begins only now, with the tap already reading, so nothing reaches the speakers.
            recording = try await ProcessTap.record(process, seconds: 2) { kill(player.processIdentifier, SIGUSR1) }
        } catch {
            record.fail("the tap on the helper process records", "\(error)")
            throw Abort("the tap on the helper process records")
        }
        // A player that died would also give silence, for a reason that has nothing to do with macOS.
        try record.require(player.isRunning, "the helper player is still playing", "the helper exited")
        record.observe("tap_rate", "\(recording.rate)")
        record.observe("tap_dbfs", recording.decibels.formatted(.number.precision(.fractionLength(1))))
        record.observe("tap_pitch_hz", recording.pitch.formatted(.number.precision(.fractionLength(1))))
        record.expect(
            Double(recording.samples.count) >= recording.rate * 1.9, "the tap delivers two seconds of audio",
            "\(recording.samples.count) samples at \(recording.rate) Hz")
        record.expect(
            recording.decibels > -50, "the tapped audio is not silence (above -50 dBFS)",
            "The tap returned \(recording.decibels) dBFS. macOS hands out zeros when System Audio Recording is not "
                + "allowed: turn it on for the app that runs recalld-e2e, in System Settings, Privacy & Security, "
                + "Screen & System Audio Recording, System Audio Recording Only.")
        // Only the helper is in the tap, so what is heard must be its tone and nothing else.
        record.expect(
            abs(recording.pitch - Tone.frequency) < Tone.frequency * 0.05, "the tap hears the helper's 440 Hz tone",
            "\(recording.pitch) Hz")

        let file = scratch.root.appending(path: "tap.m4a")
        do { try recording.write(to: file) } catch {
            return record.fail("the recording is written as .m4a", "\(error)")
        }
        guard let ffprobe = Shell.locate("ffprobe") else {
            return record.skip("ffprobe reads the .m4a as AAC", "ffprobe is not installed")
        }
        let probe = try await Shell.run(
            ffprobe,
            [
                "-v", "error", "-select_streams", "a:0", "-show_entries", "stream=codec_name,duration", "-of", "json",
                file.path,
            ])
        let streams = ((try? JSONSerialization.jsonObject(with: probe.stdout)) as? [String: Any])?["streams"]
        let stream = (streams as? [[String: Any]])?.first
        let duration = (stream?["duration"] as? String).flatMap(Double.init) ?? 0
        record.expect(
            probe.succeeded && stream?["codec_name"] as? String == "aac" && abs(duration - 2) < 0.3,
            "ffprobe reads the .m4a as AAC", "codec \(stream?["codec_name"] ?? "none"), \(duration) seconds")
    }

    // MARK: 3. SIGKILL in the middle of a chunk

    /// Complete top-level `moof` boxes of a movie that is still being written. The last box may
    /// be cut off, and a fragment header that is cut off itself does not count yet.
    static func fragments(_ file: URL) -> Int {
        guard let bytes = try? Data(contentsOf: file, options: .mappedIfSafe) else { return 0 }
        var offset = 0
        var found = 0
        func number(_ range: Range<Int>) -> UInt64 { bytes[range].reduce(0) { $0 << 8 | UInt64($1) } }
        while bytes.count - offset >= 8 {
            var length = number(offset..<(offset + 4))
            let header = length == 1 ? 16 : 8
            if length == 1 {
                guard bytes.count - offset >= 16 else { break }
                length = number((offset + 8)..<(offset + 16))
            }
            guard length >= UInt64(header), length <= UInt64(bytes.count - offset) else { break }
            if bytes[(offset + 4)..<(offset + 8)].elementsEqual(Array("moof".utf8)) { found += 1 }
            offset += Int(length)
        }
        return found
    }

    static func killRecovery(_ context: Context, _ record: Recorder) async throws {
        if let blocker = Desktop.inspect().blocker { throw SkipTest(blocker) }
        let marker = "RECALLD_KILL_" + UUID().uuidString.prefix(8).uppercased()
        // The window keeps the picture changing, so frames keep arriving until the kill.
        try await withHelper(context, ["--helper-window", marker]) { _ in
            try await crashAndRecover(context.bundle, record)
        }
    }

    private static func crashAndRecover(_ bundle: Bundled, _ record: Recorder) async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try L1.dismissOnboarding(scratch)
        let wal = scratch.home.appending(path: "recalld.db-wal")
        let size = { (file: URL) in Int(fileSize(file)) }

        let first = try await AppSession.launch(bundle, home: scratch.home)
        do {
            try await startCapture(first, record)
            // A fragment closes every ten seconds, so two of them take about half a minute.
            let ready = await eventually(180, every: 1) {
                movies(scratch).contains { fragments($0) >= 2 } && size(wal) > 0
            }
            try record.require(
                ready, "a movie has two fragments and the WAL is not empty",
                "fragments \(movies(scratch).map(fragments)), WAL \(size(wal)) bytes")
        } catch {
            await first.stop()
            throw error
        }
        // No warning and no cleanup: this is the crash.
        kill(first.pid, SIGKILL)
        record.expect(await eventually(5, every: 0.05) { !first.isRunning }, "SIGKILL ends Recalld mid-chunk")
        await first.stop()

        // The read-only helper, straight away, on what the crash left.
        let crashed = try await Shell.run(bundle.helper, ["doctor", "--json"], environment: scratch.environment)
        let report = (try? JSONSerialization.jsonObject(with: crashed.stdout)) as? [String: Any]
        record.expect(
            !crashed.signaled && !crashed.timedOut && crashed.lines.count == 1 && report?["healthy"] != nil,
            "doctor reads the crashed archive without crashing",
            "status \(crashed.status), signaled \(crashed.signaled), output: \(crashed.text.prefix(200))")

        try await relaunchAndVerify(bundle, scratch, record)
    }

    private static func relaunchAndVerify(_ bundle: Bundled, _ scratch: Scratch, _ record: Recorder) async throws {
        let second = try await AppSession.launch(bundle, home: scratch.home)
        do {
            try record.require(await second.openPopover(), "Recalld starts again on the same archive")
            let settled = await eventually(60) {
                let now = second.control("recalld.menu.detail")?.text.first ?? ""
                return !now.isEmpty && now != L1.checking
            }
            record.expect(
                settled && second.control("recalld.menu.state")?.text.first != "Needs Attention",
                "recovery finishes and the archive opens",
                "the menu reads: \(second.control("recalld.menu.detail")?.text.first ?? "nothing")")
            await second.closePopover()
            record.expect(await quit(second), "Recalld quits cleanly after recovery")
        } catch {
            await second.stop()
            throw error
        }
        await second.stop()

        let verify = try await Shell.run(
            bundle.helper, ["doctor", "--json", "--verify"], environment: scratch.environment, timeout: 120)
        let integrity =
            ((try? JSONSerialization.jsonObject(with: verify.stdout)) as? [String: Any])?["integrity"] as? [String: Any]
        record.expect(
            integrity?["ok"] as? Bool == true && integrity?["fts5_failed"] as? Int == 0,
            "the database, foreign keys and every FTS5 index verify after recovery", "\(integrity ?? [:])")
        let recovered = movies(scratch)
        record.expect(!recovered.isEmpty, "the interrupted movie is still there")
        for movie in recovered { await decode(movie, record) }
    }
}
