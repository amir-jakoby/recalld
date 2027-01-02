import AVFoundation
import AppKit
import Carbon.HIToolbox
import Darwin
import Foundation
import GRDB
import RecalldCapture
import RecalldCore
import RecalldMedia
import RecalldReplay
import RecalldTestKit
@testable import RecalldUI
import Testing

/// Headless black-box E2E tests against the real built `recalld-cli` / bundled `Recalld.app`
/// binaries over real OS pipes, `sandbox-exec`, real muted `AVAudioPlayer`, and offscreen AppKit
/// layout checks. Runs with zero TCC prompts and zero arbitrary sleeps.
/// Serialized so the offscreen AppKit/CoreText HUD render tests never race `HUDFixture` CoreText synthesis.
@Suite(.serialized)
struct BlackBoxE2ETests {
    private final class TestBundle {}

    private static var helperBinary: URL {
        if let bundle = ProcessInfo.processInfo.environment["RECALLD_E2E_BUNDLE"], !bundle.isEmpty {
            return URL(filePath: bundle).appending(path: "Contents/Helpers/recalld")
        }
        return Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent().appending(path: "recalld-cli")
    }

    private static var appBinary: URL {
        if let bundle = ProcessInfo.processInfo.environment["RECALLD_E2E_BUNDLE"], !bundle.isEmpty {
            return URL(filePath: bundle).appending(path: "Contents/MacOS/Recalld")
        }
        return Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent().appending(path: "Recalld")
    }

    private struct ChildResult {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    private static func runBinary(
        _ executable: URL, args: [String], home: URL, requests: [String] = []
    ) throws -> ChildResult {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["RECALLD_HOME"] = home.path
        proc.environment = env
        let out = Pipe()
        let err = Pipe()
        let input = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        proc.standardInput = input
        try proc.run()
        defer { if proc.isRunning { proc.terminate() } }

        var stdoutData = Data()
        for line in requests {
            try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
            let startCount = stdoutData.count
            while stdoutData.count == startCount || stdoutData.last != 10 {
                var fd = pollfd(fd: out.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&fd, 1, 10_000) == 1 else {
                    proc.terminate()
                    throw ArchiveError.unavailable
                }
                let chunk = out.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                stdoutData.append(chunk)
            }
        }
        try input.fileHandleForWriting.close()
        stdoutData.append(out.fileHandleForReading.readDataToEndOfFile())
        let stderrData = err.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return ChildResult(status: proc.terminationStatus, stdout: stdoutData, stderr: stderrData)
    }

    private static func seedRichArchive(at home: URL) throws -> (store: DatabaseStore, nowMS: Int64) {
        let paths = RecalldPaths(home: home)
        let store = try DatabaseStore(paths, readOnly: false)
        let replay = ReplayDriver(store: store)
        for name in ["terminal-compiler-error", "hebrish-slack-ocr", "bilingual-meeting"] {
            try replay.ingest(Fixtures.load(name))
        }
        let now = Timestamp.now
        try store.pool.write { db in
            // Add a recent Terminal frame + error + semantic vector, and a Slack frame + semantic vector,
            // plus a Zoom meeting + participant + brief + semantic vector so all 13 tools and --apps scope are proven.
            var cursor = SegmentCursor()
            let termSeg = try cursor.record(
                db,
                frame: Frame(
                    timeMS: now - 120_000, monotonicNS: 1_000_000_000,
                    display: Display(uuid: "d1", width: 1280, height: 800, scale: 2),
                    bundle: "com.apple.Terminal", app: "Terminal", title: "cargo build — Alex"))
            let slackSeg = try cursor.record(
                db,
                frame: Frame(
                    timeMS: now - 90_000, monotonicNS: 2_000_000_000,
                    display: Display(uuid: "d1", width: 1280, height: 800, scale: 2),
                    bundle: "com.tinyspeck.slackmacgap", app: "Slack", title: "#secret-channel"))
            let disp = try Int64.fetchOne(db, sql: "SELECT id FROM displays LIMIT 1") ?? 1
            let chunkID = try Int64.fetchOne(db, sql: "SELECT id FROM media_chunks LIMIT 1") ?? 1

            try db.execute(
                sql: """
                    INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,
                        frame_index,pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor,ocr_status)
                    VALUES(?,?,?,?,?,0,0,1,0,1280,800,2,'done')
                    """, arguments: [now - 120_000, 1_000_000_000, termSeg, disp, chunkID])
            let termFrameID = db.lastInsertedRowID
            let termBody = "error[E0382]: borrow of moved value\nDiscussed postgres migration lock timeout with Alex"
            try ArchiveIngest.publish(db, frameID: termFrameID, observation: Observation(.axLite, termBody))
            let termVec = SemanticVectorCodec.encode(CrossLingualEmbedder.embed(termBody))
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO semantic_vectors(item_kind,item_id,captured_at_ms,model,dim,vector_blob,snippet)
                    VALUES('frame',?,?,?, ?,?,?)
                    """,
                arguments: [
                    termFrameID, now - 120_000, CrossLingualEmbedder.modelID, CrossLingualEmbedder.dimension,
                    termVec, termBody,
                ])

            try db.execute(
                sql: """
                    INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,
                        frame_index,pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor,ocr_status)
                    VALUES(?,?,?,?,?,0,0,1,0,1280,800,2,'done')
                    """, arguments: [now - 90_000, 2_000_000_000, slackSeg, disp, chunkID])
            let slackFrameID = db.lastInsertedRowID
            let slackBody = "PRIVATE_SLACK_CANARY postgres migration lock timeout"
            try ArchiveIngest.publish(db, frameID: slackFrameID, observation: Observation(.axLite, slackBody))
            let slackVec = SemanticVectorCodec.encode(CrossLingualEmbedder.embed(slackBody))
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO semantic_vectors(item_kind,item_id,captured_at_ms,model,dim,vector_blob,snippet)
                    VALUES('frame',?,?,?, ?,?,?)
                    """,
                arguments: [
                    slackFrameID, now - 90_000, CrossLingualEmbedder.modelID, CrossLingualEmbedder.dimension,
                    slackVec, slackBody,
                ])

            try db.execute(
                sql:
                    "INSERT INTO meetings(started_at_ms,ended_at_ms,title,source_bundle_id) VALUES(?,?,'DB Sync','us.zoom.xos')",
                arguments: [now - 180_000, now - 60_000])
            let meetingID = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO meeting_participants(meeting_id,display_name) VALUES(?,'Alex Rivera')",
                arguments: [meetingID])
            try db.execute(
                sql: """
                    INSERT INTO transcript_chunks(meeting_id,audio_segment_id,audio_offset_ms,started_at_ms,ended_at_ms,
                        published_seq,channel,speaker_label,language,engine,text)
                    VALUES(?,NULL,0,?,?,?,'system','Alex Rivera','he','whisperkit_ivrit_turbo',
                        'המיגרציה של הפוסטגרס נתקעה על לוק, החלטנו לדחות לבוקר')
                    """,
                arguments: [meetingID, now - 150_000, now - 140_000, try ArchiveIngest.nextSequence(db)])
            try db.execute(
                sql: """
                    INSERT INTO meeting_briefs(meeting_id,generated_at_ms,engine,summary,decisions_json,
                        action_items_json,open_questions_json,links_and_refs_json)
                    VALUES(?,?,'extractive_v1','DB Sync brief','["החלטנו לדחות לבוקר"]','["Open PR #42"]','[]','["#42"]')
                    """, arguments: [meetingID, now - 60_000])
        }
        return (store, now)
    }

    private static func jsonRPCRequest(id: Int, method: String, params: Object) throws -> String {
        let payload: Object = [
            "jsonrpc": .string("2.0"),
            "id": .int(Int64(id)),
            "method": .string(method),
            "params": .object(params),
        ]
        return String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
    }

    @Test func stdioMCPExercisesAll13ToolsWithPureJSONRPCAndAudit() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "recalld-bb13-\(UUID().uuidString).noindex")
        defer { try? FileManager.default.removeItem(at: home) }
        let _ = try Self.seedRichArchive(at: home)

        let initReq = try Self.jsonRPCRequest(
            id: 1, method: "initialize",
            params: [
                "protocolVersion": .string("2025-06-18"),
                "capabilities": .object([:]),
                "clientInfo": .object(["name": .string("bb-e2e"), "version": .string("1.0")]),
            ])
        let listReq = try Self.jsonRPCRequest(id: 2, method: "tools/list", params: [:])
        let toolCalls: [(String, Object)] = [
            ("get_status", [:]),
            (
                "activity_summary",
                ["start_iso": .string("2023-11-14T22:00:00Z"), "end_iso": .string("2023-11-14T23:00:00Z")]
            ),
            ("search_memory", ["query": .string("token_claim")]),
            (
                "get_timeline",
                ["start_iso": .string("2023-11-14T22:00:00Z"), "end_iso": .string("2023-11-14T23:00:00Z")]
            ),
            ("get_frame_context", ["frame_id": .int(1)]),
            ("get_screenshot", ["frame_id": .int(1), "max_bytes": .int(65536)]),
            ("list_meetings", [:]),
            ("get_meeting_transcript", ["meeting_id": .int(1)]),
            ("get_recent_context", ["minutes": .int(30)]),
            ("get_meeting_brief", [:]),
            ("find_errors_seen", [:]),
            ("person_timeline", ["person": .string("Alex")]),
            ("semantic_search", ["query": .string("postgres migration lock timeout")]),
            ("list_meeting_events", ["after": .string("beginning")]),
        ]
        var requests = [initReq, listReq]
        for (idx, call) in toolCalls.enumerated() {
            requests.append(
                try Self.jsonRPCRequest(
                    id: idx + 3, method: "tools/call",
                    params: ["name": .string(call.0), "arguments": .object(call.1)]))
        }

        let result = try Self.runBinary(
            Self.helperBinary, args: ["mcp", "--client", "bb-e2e"], home: home, requests: requests)
        #expect(result.status == 0)
        // Virtualized Apple Silicon CI VMs emit a benign IOKit scaler driver line to stderr on ImageIO/IOSurface use.
        let filteredStderr = String(decoding: result.stderr, as: UTF8.self)
            .split(separator: "\n")
            .filter { !$0.hasPrefix("IOServiceMatchingfailed for: AppleM2ScalerParavirtDriver") }
        #expect(filteredStderr.isEmpty)

        // Every single stdout line must be strict JSON-RPC 2.0!
        let lines = result.stdout.split(separator: 10)
        #expect(lines.count == requests.count)
        let responses = try lines.map { try JSONDecoder().decode(Object.self, from: Data($0)) }
        for response in responses {
            #expect(response["jsonrpc"] == .string("2.0"))
            #expect(response["error"] == nil)
        }
        // Verify tools/list exposes all 13 tools under a reasonable token/byte budget.
        let listBytes = lines[1].count
        #expect(listBytes < 48_000)
        let listedTools = try #require(responses[1]["result"]?.object?["tools"]?.array)
        #expect(listedTools.count == ToolName.allCases.count)
        for idx in 2..<responses.count {
            let res = try #require(responses[idx]["result"]?.object)
            #expect(res["isError"] != .bool(true))
            let structured = try #require(res["structuredContent"]?.object)
            #expect(structured["untrusted_evidence"] == .bool(true))
            #expect(structured["schema_version"] == .int(1))
        }
        // Verify audit.db recorded all 13 ok tool calls with zero raw query text by default.
        let auditDB = try DatabaseQueue(path: RecalldPaths(home: home).audit.path)
        let count = try auditDB.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM mcp_audit WHERE client_label='bb-e2e' AND outcome='ok'")
        }
        let leakedQueries = try auditDB.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM mcp_audit WHERE query_text IS NOT NULL")
        }
        #expect(count == ToolName.allCases.count)
        #expect(leakedQueries == 0)
    }

    @Test func scopedStdioMCPBlocksDisallowedAppsIncludingSemanticVectors() throws {
        let home = FileManager.default.temporaryDirectory.appending(
            path: "recalld-bb-scope-\(UUID().uuidString).noindex")
        defer { try? FileManager.default.removeItem(at: home) }
        let _ = try Self.seedRichArchive(at: home)

        let requests = [
            try Self.jsonRPCRequest(
                id: 1, method: "initialize",
                params: [
                    "protocolVersion": .string("2025-06-18"),
                    "capabilities": .object([:]),
                    "clientInfo": .object(["name": .string("scoped-bb"), "version": .string("1.0")]),
                ]),
            try Self.jsonRPCRequest(
                id: 2, method: "tools/call",
                params: [
                    "name": .string("semantic_search"),
                    "arguments": .object(["query": .string("postgres migration lock timeout")]),
                ]),
            try Self.jsonRPCRequest(
                id: 3, method: "tools/call",
                params: [
                    "name": .string("search_memory"),
                    "arguments": .object(["query": .string("PRIVATE_SLACK_CANARY")]),
                ]),
            try Self.jsonRPCRequest(
                id: 4, method: "tools/call",
                params: [
                    "name": .string("get_screenshot"),
                    "arguments": .object(["frame_id": .int(1)]),
                ]),
        ]

        let result = try Self.runBinary(
            Self.helperBinary,
            args: ["mcp", "--client", "scoped-bb", "--apps", "com.apple.Terminal"],
            home: home, requests: requests)
        #expect(result.status == 0)
        #expect(result.stderr.isEmpty)

        let lines = result.stdout.split(separator: 10)
        #expect(lines.count == 4)
        let semanticOut = String(decoding: Data(lines[1]), as: UTF8.self)
        #expect(semanticOut.contains("borrow of moved value"))
        #expect(!semanticOut.contains("PRIVATE_SLACK_CANARY"))

        let searchRes = try JSONDecoder().decode(Object.self, from: Data(lines[2]))
        let searchItems = searchRes["result"]?.object?["structuredContent"]?.object?["items"]?.array ?? []
        #expect(searchItems.isEmpty)

        // App-scoped clients must always be denied full-display screenshots.
        let shotRes = try JSONDecoder().decode(Object.self, from: Data(lines[3]))
        #expect(shotRes["result"]?.object?["isError"] == .bool(true))
    }

    @Test func missingArchiveFailsClosedWithPureJSONRPC() throws {
        let home = FileManager.default.temporaryDirectory.appending(
            path: "recalld-bb-empty-\(UUID().uuidString).noindex")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let requests = [
            try Self.jsonRPCRequest(
                id: 1, method: "initialize",
                params: [
                    "protocolVersion": .string("2025-06-18"),
                    "capabilities": .object([:]),
                    "clientInfo": .object(["name": .string("empty-bb"), "version": .string("1.0")]),
                ]),
            try Self.jsonRPCRequest(
                id: 2, method: "tools/call",
                params: ["name": .string("search_memory"), "arguments": .object(["query": .string("test")])]),
        ]
        let result = try Self.runBinary(
            Self.helperBinary, args: ["mcp", "--client", "empty-bb"], home: home, requests: requests)
        #expect(result.status == 0)
        let lines = result.stdout.split(separator: 10)
        #expect(lines.count == 2)
        let callRes = try JSONDecoder().decode(Object.self, from: Data(lines[1]))
        #expect(callRes["result"]?.object?["isError"] == .bool(true))
    }

    @Test func speakerCuesRequiresCurrentRevisionAndNeverGuessesFromRosterAlone() throws {
        let home = FileManager.default.temporaryDirectory.appending(
            path: "recalld-bb-cues-\(UUID().uuidString).noindex")
        defer { try? FileManager.default.removeItem(at: home) }
        let store = try DatabaseStore(RecalldPaths(home: home), readOnly: false)
        try store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(id,started_at_ms,ended_at_ms,source_bundle_id,transcript_revision,transcript_state,end_reason)
                    VALUES(1,1000,31000,'us.zoom.xos',5,'ready','closed');
                    INSERT INTO meeting_participants(meeting_id,display_name,invited,in_call)
                    VALUES(1,'Dana Quinn',1,1),(1,'Alex Rivera',1,0);
                    """)
        }
        func check(_ args: [String], status: Int32, expected: Object) throws {
            let result = try Self.runBinary(
                Self.helperBinary, args: ["speaker-cues", "1"] + args + ["--json"], home: home)
            #expect(result.status == status)
            let payload = try JSONDecoder().decode(Object.self, from: result.stdout)
            #expect(payload == expected)
        }
        try check([], status: 1, expected: ["error": .string("INVALID_ARGUMENT")])
        try check(["--if-revision", "4"], status: 1, expected: ["error": .string("REVISION_CHANGED")])
        try check(
            ["--if-revision", "5", "--apps", "us.zoom.xos"], status: 1,
            expected: ["error": .string("SCOPE_DENIED")])
        try check(
            ["--if-revision", "5"], status: 0,
            expected: [
                "meeting_id": .int(1), "transcript_revision": .int(5), "items": .array([]),
                "scan_complete": .bool(false), "frames_planned": .int(0), "frames_examined": .int(0),
            ])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["RECALLD_E2E_BUNDLE"]?.isEmpty == false))
    func bundledDigitReaderWorksOfflineByDefaultAndHonorsOptOut() throws {
        let home = RecalldPaths.testScratch()
        func probe(_ flags: [String]) throws -> Object {
            let result = try Self.runBinary(
                URL(filePath: "/usr/bin/sandbox-exec"),
                args: [
                    "-p", "(version 1)(allow default)(deny network*)", "/usr/bin/env",
                    "-u", "RECALLD_LIVE_DIGITS", "-u", "RECALLD_ENERGY_LIVE_CTC",
                ] + flags + [Self.appBinary.path, "--bench", "live-digits"], home: home)
            try #require(result.status == 0)
            return try JSONDecoder().decode(Object.self, from: result.stdout)
        }
        let enabled = try probe([])
        #expect(enabled == ["digit_reader": .bool(true), "recovered": .bool(true), "preserved": .bool(true)])
        #expect(try probe(["RECALLD_LIVE_DIGITS=0"]) == ["digit_reader": .bool(false)])
        #expect(try probe(["RECALLD_ENERGY_LIVE_CTC=0"]) == ["digit_reader": .bool(false)])
        #expect(!FileManager.default.fileExists(atPath: RecalldPaths(home: home).database.path))
    }

    @Test func liveOCRProbeHonorsDisableAndNeverOpensAnArchive() throws {
        let home = RecalldPaths.testScratch()
        func probe(_ flag: String) throws -> ChildResult {
            try Self.runBinary(
                URL(filePath: "/usr/bin/env"),
                args: ["RECALLD_ENERGY_LIVE_CTC=" + flag, Self.appBinary.path, "--bench", "live-ocr"], home: home)
        }
        let disabled = try probe("0")
        #expect(disabled.status == 0)
        let result = try JSONDecoder().decode(Object.self, from: disabled.stdout)
        #expect(result == ["enabled": .bool(false)])
        let missingPack = try probe("1")
        #expect(missingPack.status != 0)
        #expect(missingPack.stdout.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: RecalldPaths(home: home).database.path))
    }

    @Test func bundledHelperAndReplayPassUnderSandboxWithAllNetworkDenied() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "recalld-bb-sb-\(UUID().uuidString).noindex")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let profile = "(version 1)(allow default)(deny network-outbound (remote ip))(deny network-inbound (local ip))"
        let sandbox = URL(filePath: "/usr/bin/sandbox-exec")

        let replay = try Self.runBinary(
            sandbox,
            args: ["-p", profile, Self.helperBinary.path, "replay", "terminal-compiler-error", "--json"],
            home: home)
        #expect(replay.status == 0)

        let search = try Self.runBinary(
            sandbox,
            args: ["-p", profile, Self.helperBinary.path, "search", "error[E0382]", "--json"],
            home: home)
        #expect(search.status == 0)
        let searchObj = try JSONDecoder().decode(Object.self, from: search.stdout)
        #expect((searchObj["items"]?.array?.isEmpty) == false)

        let doctor = try Self.runBinary(
            sandbox,
            args: ["-p", profile, Self.helperBinary.path, "doctor", "--verify", "--json"],
            home: home)
        // Unsigned replay archive has healthy=false (no live heartbeat) but integrity.ok must be true.
        let docObj = try JSONDecoder().decode(Object.self, from: doctor.stdout)
        #expect(docObj["integrity"]?.object?["ok"] == .bool(true))
    }

    @MainActor
    private final class MutedAVTrackPlayer: AudioTrackPlayer {
        private let player: AVAudioPlayer
        init(url: URL) throws {
            player = try AVAudioPlayer(contentsOf: url)
            player.enableRate = true
            player.volume = 0
            player.prepareToPlay()
        }
        var duration: TimeInterval { player.duration }
        var currentTime: TimeInterval {
            get { player.currentTime }
            set { player.currentTime = newValue }
        }
        var isPlaying: Bool { player.isPlaying }
        var rate: Float {
            get { player.rate }
            set { player.rate = newValue }
        }
        func play(afterDelay delay: TimeInterval) {
            if delay > 0 {
                if !player.play(atTime: player.deviceCurrentTime + delay) { player.play() }
            } else {
                player.play()
            }
        }
        func pause() { player.pause() }
    }

    @Test @MainActor func demoMeetingRunsRealMutedAVAudioPlayersAndOffscreenHUDRendersCleanly() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "recalld-bb-hud-\(UUID().uuidString).noindex")
        defer { try? FileManager.default.removeItem(at: home) }
        let store = try DatabaseStore(RecalldPaths(home: home), readOnly: false)
        let now = Timestamp.now
        try await HUDFixture.installDemo(into: store, nowMS: now)

        let controller = HUDPanelController(data: HUDArchive(store: store), capture: DetachedCapture())
        let model = controller.model
        var createdPlayers = 0
        // Wrap real AVAudioPlayer solely to mute output on CI runners while exercising real AAC playback!
        model.makePlayer = { url in
            let player = try MutedAVTrackPlayer(url: url)
            createdPlayers += 1
            return player
        }
        defer { model.deactivate() }

        controller.panel.setFrame(CGRect(x: 0, y: 0, width: 1280, height: 800), display: false)
        model.activate()
        await model.searchTask?.value
        #expect(!model.results.isEmpty)

        // Open the demo bilingual meeting and drive real muted AVAudioPlayer tracks.
        model.setSource(.meetings)
        await model.searchTask?.value
        if let meetingIdx = model.results.firstIndex(where: { if case .meeting = $0.kind { true } else { false } }) {
            model.selectResult(meetingIdx)
        }
        await model.meetingTask?.value
        let playback = try #require(model.playback)
        playback.toggle()
        #expect(createdPlayers >= 1)
        #expect(playback.isPlaying)
        playback.setRate(1.5)
        #expect(playback.rate == 1.5)

        // Switching to .screen must preserve playheadMS and cleanly detach meeting audio playback.
        let beforeMS = model.playheadMS
        model.setSource(.screen)
        #expect(model.playheadMS == beforeMS)
        #expect(model.meeting == nil && model.playback == nil)

        // Offscreen AppKit layout render must produce a non-empty bitmap in dark mode.
        let view = controller.content
        controller.panel.appearance = HUDTheme.appearance(dark: true, highContrast: false)
        view.applyTheme()
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        #expect(bitmap.pixelsWide >= 1200 && bitmap.pixelsHigh >= 750)
        // Verify rendered image contains actual varied pixels (not blank or uniform fill).
        var distinctSamples: Set<UInt32> = []
        for y in stride(from: 20, to: min(bitmap.pixelsHigh, 700), by: 40) {
            for x in stride(from: 20, to: min(bitmap.pixelsWide, 1200), by: 60) {
                if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                    let key =
                        (UInt32((c.redComponent * 255).rounded()) << 16)
                        | (UInt32((c.greenComponent * 255).rounded()) << 8)
                        | UInt32((c.blueComponent * 255).rounded())
                    distinctSamples.insert(key)
                }
            }
        }
        #expect(distinctSamples.count >= 5)
    }

    /// End-to-end test over a real multi-hour SQLite archive + real `HUDPanelController` + real
    /// AppKit `TimeNavigationView` and `TimelineScrubView` keyboard & Shift+drag mouse events.
    @Test @MainActor func industrialTimePickerFiltersLast30mStepsZoomsBrushesAndJumpsEndToEnd() async throws {
        let home = FileManager.default.temporaryDirectory.appending(
            path: "recalld-bb-time-\(UUID().uuidString).noindex")
        defer { try? FileManager.default.removeItem(at: home) }
        let store = try DatabaseStore(RecalldPaths(home: home), readOnly: false)
        let now = Timestamp.now
        let display = Display(uuid: "d1", width: 1280, height: 800, scale: 2)

        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO displays(display_uuid,cg_display_id,pixel_width,pixel_height,scale_factor,last_seen_ms)
                    VALUES('d1',1,1280,800,2,?)
                    """, arguments: [now])
            let dispID = db.lastInsertedRowID
            var cursor = SegmentCursor()

            // Window A: 150m..140m ago (Slack)
            let segA = try cursor.record(
                db,
                frame: Frame(
                    timeMS: now - 150 * 60_000, monotonicNS: 1_000_000_000, display: display,
                    bundle: "com.tinyspeck.slackmacgap", app: "Slack", title: "#old-incident"))
            try db.execute(
                sql: """
                    INSERT INTO media_chunks(display_id,kind,codec,timescale,quality,gop_length,pixel_width,pixel_height,
                        file_rel_path,started_at_ms,ended_at_ms,frame_count,byte_size,status)
                    VALUES(?,'heic_still','heic',1000000,0.78,1,1280,800,'m.heic',?,?,30,1024,'finalized')
                    """, arguments: [dispID, now - 160 * 60_000, now])
            let chunkID = db.lastInsertedRowID
            try db.execute(
                sql: "UPDATE segments SET ended_at_ms=? WHERE id=?", arguments: [now - 140 * 60_000, segA])
            try db.execute(
                sql: """
                    INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,
                        frame_index,pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor,ocr_status)
                    VALUES(?,?,?,?,?,0,0,1,0,1280,800,2,'done')
                    """, arguments: [now - 145 * 60_000, 1_000_000_000, segA, dispID, chunkID])
            try ArchiveIngest.publish(
                db, frameID: db.lastInsertedRowID, observation: Observation(.axLite, "OLD_INCIDENT_TOKEN alert"))

            // Window B: 50m..40m ago (Xcode + Architecture Sync meeting)
            let segB = try cursor.record(
                db,
                frame: Frame(
                    timeMS: now - 50 * 60_000, monotonicNS: 2_000_000_000, display: display,
                    bundle: "com.apple.dt.Xcode", app: "Xcode", title: "CompilerBuild.swift"))
            try db.execute(
                sql: "UPDATE segments SET ended_at_ms=? WHERE id=?", arguments: [now - 40 * 60_000, segB])
            try db.execute(
                sql: """
                    INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,
                        frame_index,pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor,ocr_status)
                    VALUES(?,?,?,?,?,1,1000,1,1,1280,800,2,'done')
                    """, arguments: [now - 45 * 60_000, 2_000_000_000, segB, dispID, chunkID])
            try ArchiveIngest.publish(
                db, frameID: db.lastInsertedRowID, observation: Observation(.axLite, "PREV_30M_TOKEN build log"))
            try db.execute(
                sql:
                    "INSERT INTO meetings(started_at_ms,ended_at_ms,title,source_bundle_id) VALUES(?,?,'Architecture Sync','us.zoom.xos')",
                arguments: [now - 48 * 60_000, now - 42 * 60_000])

            // Window C: 18m..5m ago (Terminal, 12 distinct frames inside Last 30m)
            let segC = try cursor.record(
                db,
                frame: Frame(
                    timeMS: now - 18 * 60_000, monotonicNS: 3_000_000_000, display: display,
                    bundle: "com.apple.Terminal", app: "Terminal", title: "deploy-verify"))
            try db.execute(
                sql: "UPDATE segments SET ended_at_ms=? WHERE id=?", arguments: [now - 5 * 60_000, segC])
            for i in 0..<12 {
                let ts = now - (18 - Int64(i)) * 60_000
                try db.execute(
                    sql: """
                        INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,
                            frame_index,pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor,ocr_status)
                        VALUES(?,?,?,?,?,?,?,1,?,1280,800,2,'done')
                        """,
                    arguments: [ts, Int64(3 + i) * 1_000_000_000, segC, dispID, chunkID, i + 2, i * 1000, i + 2])
                if i == 11 {
                    try ArchiveIngest.publish(
                        db, frameID: db.lastInsertedRowID,
                        observation: Observation(.axLite, "LAST_30M_TOKEN deployment green"))
                }
            }
        }

        let controller = HUDPanelController(data: HUDArchive(store: store), capture: DetachedCapture())
        let model = controller.model
        let view = controller.content
        model.now = { now }
        var dismissed = false
        model.onDismiss = { _ in dismissed = true }
        defer { model.deactivate() }

        controller.panel.setFrame(CGRect(x: 0, y: 0, width: 1280, height: 800), display: false)
        view.layoutSubtreeIfNeeded()
        model.activate()
        await model.searchTask?.value
        #expect(model.results.count == 4)  // 3 screen segments + 1 meeting under All time

        func keyEvent(_ keyCode: Int, flags: NSEvent.ModifierFlags, chars: String) throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: controller.panel.windowNumber, context: nil, characters: chars,
                    charactersIgnoringModifiers: chars, isARepeat: false, keyCode: UInt16(keyCode)))
        }

        // 1. Real mouse click through HUDPanel.sendEvent + hitTest on TimeFilterButton opens the picker,
        //    and a real mouse click on the "Last 1h" QuickRangeRow inside NSGlassEffectView applies it immediately!
        func clickView(_ target: NSView, at localPoint: CGPoint? = nil) throws {
            view.layoutSubtreeIfNeeded()
            let pt = localPoint ?? CGPoint(x: target.bounds.midX, y: target.bounds.midY)
            let winPt = target.convert(pt, to: nil)
            let hit = view.hitTest(winPt)
            #expect(hit === target || hit?.isDescendant(of: target) == true)
            let down = try #require(
                NSEvent.mouseEvent(
                    with: .leftMouseDown, location: winPt, modifierFlags: [], timestamp: 0,
                    windowNumber: controller.panel.windowNumber, context: nil, eventNumber: 10,
                    clickCount: 1, pressure: 1))
            let up = try #require(
                NSEvent.mouseEvent(
                    with: .leftMouseUp, location: winPt, modifierFlags: [], timestamp: 0.05,
                    windowNumber: controller.panel.windowNumber, context: nil, eventNumber: 11,
                    clickCount: 1, pressure: 1))
            hit?.mouseDown(with: down)
            hit?.mouseUp(with: up)
        }

        try clickView(view.timeFilterBtn)
        #expect(view.isTimePanelOpen && model.timePanelMode == .range)
        let row1h = try #require(view.timePanelView.quickRows.first { $0.filter == .lastHour })
        try clickView(row1h)
        await model.searchTask?.value
        await model.rangeSummaryTask?.value
        #expect(!view.isTimePanelOpen)
        #expect(model.timeRange == .lastHour)
        #expect(model.results.contains { $0.appName == "Terminal" })
        #expect(model.results.contains { $0.appName == "Xcode" })
        #expect(!model.results.contains { $0.appName == "Slack" })

        // Real mouse click on "×" clear segment of TimeFilterButton resets back to All time.
        try clickView(view.timeFilterBtn, at: CGPoint(x: view.timeFilterBtn.bounds.width - 10, y: 13))
        await model.searchTask?.value
        #expect(model.timeRange == .any && model.results.count == 4)

        // Real mouse click on right-column "1h" quick span pill updates FROM draft & Apply Range commits it.
        try clickView(view.timeFilterBtn)
        #expect(view.isTimePanelOpen)
        let span1h = try #require(view.timePanelView.spanPills.first { $0.label == "1h" })
        try clickView(span1h.view)
        #expect(span1h.view.selected)
        view.timePanelView.applyRangeBtn.performClick(nil)
        await model.searchTask?.value
        #expect(!view.isTimePanelOpen && model.timeRange.isActive)
        #expect(!model.results.contains { $0.appName == "Slack" })

        // 2. Real ⌘T key event opens the industrial time picker in .range mode,
        //    and typing "last 30 minutes" + Return narrows strictly to Window C.
        #expect(controller.handleKey(try keyEvent(kVK_ANSI_T, flags: .command, chars: "t")))
        #expect(view.isTimePanelOpen && model.timePanelMode == .range)
        view.timePanelView.commandInput.stringValue = "last 30 minutes"
        view.timePanelView.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: view.timePanelView.commandInput))
        #expect(controller.handleKey(try keyEvent(kVK_Return, flags: [], chars: "\r")))
        await model.searchTask?.value
        await model.rangeSummaryTask?.value
        await model.timelineTask?.value
        view.layoutSubtreeIfNeeded()

        #expect(!view.isTimePanelOpen)
        #expect(model.timeRange == .last30Minutes)
        #expect(model.results.map(\.appName) == ["Terminal"])
        #expect(model.timeRangeSummary?.frameCount == 12)
        #expect(model.timeRangeSummary?.segmentCount == 1)
        #expect(model.timeRangeSummary?.meetingCount == 0)
        #expect(!view.railRangeBanner.isHidden)
        #expect(view.timeline.highlightedRange == model.resolvedTimeRange)
        // Timeline framing must keep the ENTIRE 30-minute span visible when playhead is at the end.
        let bounds30m = try #require(model.resolvedTimeRange)
        #expect(view.timeline.layout.visibleRange.lowerBound <= bounds30m.lowerBound)

        // 3. Full-text search inside Last 30m excludes older tokens and finds in-window tokens.
        model.setQuery("OLD_INCIDENT_TOKEN")
        await model.searchTask?.value
        #expect(model.results.isEmpty)
        model.setQuery("LAST_30M_TOKEN")
        await model.searchTask?.value
        #expect(model.results.count == 1 && model.results[0].appName == "Terminal")
        model.setQuery("")
        await model.searchTask?.value

        // 4. Grafana-style stepping backward (‹) shifts to [now-60m, now-30m] showing Window B + meeting!
        model.stepTimeRange(-1)
        await model.searchTask?.value
        await model.rangeSummaryTask?.value
        #expect(model.canStepTimeRangeForward)
        #expect(Set(model.results.map(\.appName)).isSuperset(of: ["Xcode"]))
        #expect(model.results.contains { if case .meeting = $0.kind { true } else { false } })
        #expect(model.timeRangeSummary?.meetingCount == 1)

        // Stepping forward (›) returns to [now-30m, now], and 2× zoom-out widens to [now-60m, now].
        model.stepTimeRange(1)
        await model.searchTask?.value
        #expect(model.results.map(\.appName) == ["Terminal"])
        model.zoomOutTimeRange()
        await model.searchTask?.value
        #expect(model.results.contains { $0.appName == "Terminal" })
        #expect(model.results.contains { $0.appName == "Xcode" })
        #expect(!model.results.contains { $0.appName == "Slack" })

        // 5. Real Shift+Drag brushing on TimelineScrubView narrows directly to Window A (Slack).
        view.timeline.setCenter(now - 90 * 60_000, animated: false)
        view.timeline.setVisibleSeconds(4 * 3600)
        view.layoutSubtreeIfNeeded()
        let xStart = CGFloat(view.timeline.layout.x(forTimeMS: now - 155 * 60_000))
        let xEnd = CGFloat(view.timeline.layout.x(forTimeMS: now - 135 * 60_000))
        let ptStart = view.timeline.convert(NSPoint(x: xStart, y: 45), to: nil)
        let ptEnd = view.timeline.convert(NSPoint(x: xEnd, y: 45), to: nil)
        let down = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: ptStart, modifierFlags: .shift, timestamp: 0,
                windowNumber: controller.panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let drag = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDragged, location: ptEnd, modifierFlags: .shift, timestamp: 0.1,
                windowNumber: controller.panel.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
        let up = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseUp, location: ptEnd, modifierFlags: .shift, timestamp: 0.2,
                windowNumber: controller.panel.windowNumber, context: nil, eventNumber: 3, clickCount: 1, pressure: 1))
        view.timeline.mouseDown(with: down)
        view.timeline.mouseDragged(with: drag)
        view.timeline.mouseUp(with: up)
        await model.searchTask?.value
        #expect(model.results.map(\.appName) == ["Slack"])

        // 6. Real ⌘G opens Go to Time; Esc closes ONLY the overlay; typing "-45m" + Return jumps cleanly.
        #expect(controller.handleKey(try keyEvent(kVK_ANSI_G, flags: .command, chars: "g")))
        #expect(model.timePanelMode == .jump)
        #expect(controller.handleKey(try keyEvent(kVK_Escape, flags: [], chars: "\u{1B}")))
        #expect(!view.isTimePanelOpen && !dismissed)

        #expect(controller.handleKey(try keyEvent(kVK_ANSI_G, flags: .command, chars: "g")))
        view.timePanelView.commandInput.stringValue = "-45m"
        view.timePanelView.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: view.timePanelView.commandInput))
        #expect(controller.handleKey(try keyEvent(kVK_Return, flags: [], chars: "\r")))
        await model.searchTask?.value
        #expect(abs(model.playheadMS - (now - 45 * 60_000)) <= 1000)
        #expect(model.timeRange == .any)
        #expect(model.toast?.hasPrefix("Jumped to ") == true)

        // 7. Offscreen render with the industrial picker open succeeds cleanly in both Dark & Light mode.
        model.setTimeRange(.last30Minutes)
        await model.searchTask?.value
        await model.rangeSummaryTask?.value
        await model.timelineTask?.value
        model.openTimePanel(.range)
        for dark in [true, false] {
            controller.panel.appearance = HUDTheme.appearance(dark: dark, highContrast: false)
            view.applyTheme()
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let bmp = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bmp)
            #expect(bmp.pixelsWide >= 1200 && bmp.pixelsHigh >= 750)
        }
    }
}
