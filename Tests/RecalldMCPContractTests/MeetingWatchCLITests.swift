import Foundation
import GRDB
import MCP
import RecalldCore
import RecalldMedia
import RecalldReplay
import RecalldTestKit
import Testing

@testable import RecalldTool

struct MeetingWatchCLITests {
    private final class TestBundle {}

    private static var helperBinary: URL {
        Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent().appending(path: "recalld-cli")
    }

    @Test func cliEventsAndSyntheticWatchAndLiveSignalWakeupWorkEndToEnd() throws {
        let home = RecalldPaths.testScratch("watch-cli-\(UUID().uuidString)")
        let paths = RecalldPaths(home: home)
        let store = try DatabaseStore(paths, readOnly: false)
        let base: Int64 = 1_760_200_000_000

        let meetingID: Int64 = try store.pool.write { db in
            try db.execute(
                sql:
                    "INSERT INTO meetings(started_at_ms, ended_at_ms, title, source_bundle_id) VALUES (?, ?, 'Demo', 'us.zoom.xos')",
                arguments: [base, base + 45_000])
            let id = db.lastInsertedRowID
            try MeetingEvents.recordStarted(db, paths: paths, meetingID: id, atMS: base)
            try MeetingEvents.recordEnded(db, paths: paths, meetingID: id, atMS: base + 45_000, interrupted: false)
            try db.execute(
                sql: """
                    INSERT INTO transcript_chunks(meeting_id, audio_offset_ms, started_at_ms, ended_at_ms,
                        published_seq, channel, speaker_label, language, engine, text)
                    VALUES (?, 1000, ?, ?, ?, 'mic', 'me', 'en', 'whisperkit_en_turbo', 'Ship the meeting events feature')
                    """, arguments: [id, base + 1_000, base + 40_000, try ArchiveIngest.nextSequence(db)])
            try MeetingEvents.publishReadyIfChanged(db, paths: paths, meetingID: id, nowMS: base + 50_000)
            return id
        }

        // 1. `recalld events --events transcript_ready --json` returns the ready event + durable checkpoint.
        let eventsProc = Process()
        eventsProc.executableURL = Self.helperBinary
        eventsProc.arguments = ["events", "--events", "transcript_ready", "--min-speech-ms", "10000", "--json"]
        var env = ProcessInfo.processInfo.environment
        env["RECALLD_HOME"] = home.path
        eventsProc.environment = env
        let eventsOut = Pipe()
        eventsProc.standardOutput = eventsOut
        try eventsProc.run()
        eventsProc.waitUntilExit()
        #expect(eventsProc.terminationStatus == 0)
        let eventsJSON = try JSONDecoder().decode(
            Object.self, from: eventsOut.fileHandleForReading.readDataToEndOfFile())
        #expect(eventsJSON["items"]?.array?.count == 1)
        let checkpoint = try #require(eventsJSON["checkpoint"]?.string)
        #expect(checkpoint.hasPrefix("me1."))

        // 2. `recalld watch --meeting <id> --json` emits a single synthetic test payload.
        let synthProc = Process()
        synthProc.executableURL = Self.helperBinary
        synthProc.arguments = ["watch", "--meeting", "\(meetingID)", "--json"]
        synthProc.environment = env
        let synthOut = Pipe()
        synthProc.standardOutput = synthOut
        try synthProc.run()
        synthProc.waitUntilExit()
        #expect(synthProc.terminationStatus == 0)
        let synthData = synthOut.fileHandleForReading.readDataToEndOfFile()
        let synthJSON = try JSONDecoder().decode(Object.self, from: synthData)
        #expect(synthJSON["meeting_id"] == .int(meetingID))
        #expect(synthJSON["synthetic"] == .bool(true))
        #expect(synthJSON["transcript_revision"] == .int(1))
        #expect(synthJSON["event"] == .string("transcript_ready"))

        // 3. Live `recalld watch --after <checkpoint> --events transcript_ready --once --timeout 10s`
        // wakes immediately on `$RECALLD_HOME/meetings.signal` write and exits 0.
        let watchProc = Process()
        watchProc.executableURL = Self.helperBinary
        watchProc.arguments = [
            "watch", "--after", checkpoint, "--events", "transcript_ready", "--min-speech-ms", "10000",
            "--once", "--timeout", "10s", "--json",
        ]
        watchProc.environment = env
        let watchOut = Pipe()
        watchProc.standardOutput = watchOut
        try watchProc.run()

        // Commit a revision 2 update which writes `meetings.signal` on commit.
        try store.pool.write { db in
            try db.execute(
                sql: "UPDATE transcript_chunks SET text = 'Ship the meeting events feature today' WHERE meeting_id = ?",
                arguments: [meetingID])
            let rev2 = try MeetingEvents.publishReadyIfChanged(
                db, paths: paths, meetingID: meetingID, nowMS: base + 60_000)
            #expect(rev2 == 2)
        }

        watchProc.waitUntilExit()
        #expect(watchProc.terminationStatus == 0)
        let watchLine = watchOut.fileHandleForReading.readDataToEndOfFile()
        let watchedJSON = try JSONDecoder().decode(Object.self, from: watchLine)
        #expect(watchedJSON["meeting_id"] == .int(meetingID))
        #expect(watchedJSON["revision"] == .int(2))
        #expect(watchedJSON["event"] == .string("transcript_ready"))
    }

    @Test func staleWatcherReopensOnlyOnceWithTheSameScopeAndCheckpoint() throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch("watch-vnode-\(UUID().uuidString)"))
        let writer = try DatabaseStore(paths, readOnly: false)
        let scope = Scope(since: 1_760_200_000_000, apps: ["us.zoom.xos"])
        var service = try SearchService(store: DatabaseStore(paths), scope: scope)
        let checkpoint = try #require(service.call(.meetingEvents, ["after": .string("now")])["checkpoint"]?.string)
        try writer.pool.write { db in
            try db.execute(
                sql: "INSERT INTO meetings(started_at_ms, source_bundle_id) VALUES (1760200001000, 'us.zoom.xos')")
            try MeetingEvents.recordStarted(db, paths: paths, meetingID: db.lastInsertedRowID, atMS: 1_760_200_001_000)
        }
        let old = service.store.pool
        var attempts = 0
        let page = try MeetingWatcher.readEvents(&service) { reader in
            attempts += 1
            if reader.store.pool === old { throw DatabaseError(resultCode: .SQLITE_IOERR_VNODE) }
            return try reader.call(.meetingEvents, ["after": .string(checkpoint)])
        }
        #expect(attempts == 2)
        #expect(page["items"]?.array?.count == 1)
        let next = try #require(page["checkpoint"]?.string)
        let empty = try MeetingWatcher.readEvents(&service) { reader in
            try reader.call(.meetingEvents, ["after": .string(next)])
        }
        #expect(empty["items"]?.array?.isEmpty == true)

        attempts = 0
        #expect(throws: DatabaseError.self) {
            try MeetingWatcher.readEvents(&service) { _ in
                attempts += 1
                throw DatabaseError(resultCode: .SQLITE_IOERR_VNODE)
            }
        }
        #expect(attempts == 2)
        attempts = 0
        #expect(throws: ArchiveError.expired) {
            try MeetingWatcher.readEvents(&service) { _ in
                attempts += 1
                throw ArchiveError.expired
            }
        }
        #expect(attempts == 1)
    }

    @Test func syntheticLegacyReplayReportsZeroStoredRevisionWithoutChangingEventKey() throws {
        let home = RecalldPaths.testScratch("watch-legacy-\(UUID().uuidString)")
        let store = try DatabaseStore(RecalldPaths(home: home), readOnly: false)
        try store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(id,started_at_ms,ended_at_ms,transcript_state,transcript_revision)
                    VALUES (1,1760200000000,1760200045000,'legacy',0)
                    """)
        }
        let proc = Process()
        proc.executableURL = Self.helperBinary
        proc.arguments = ["watch", "--meeting", "1", "--json"]
        proc.environment = ProcessInfo.processInfo.environment.merging(["RECALLD_HOME": home.path]) { _, new in new }
        let output = Pipe()
        proc.standardOutput = output
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)
        let event = try JSONDecoder().decode(Object.self, from: output.fileHandleForReading.readDataToEndOfFile())
        #expect(event["synthetic"] == .bool(true))
        #expect(event["transcript_revision"] == .int(0))
        #expect(event["revision"] == .int(1))
    }

    @Test func mcpLazyServiceReopensAfterArchiveAppears() async throws {
        let home = RecalldPaths.testScratch("mcp-lazy-\(UUID().uuidString)")
        let paths = RecalldPaths(home: home)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let audit = try AuditStore(paths)
        let server = try await MemoryServer(
            serviceProvider: { try? SearchService(store: DatabaseStore(paths), scope: Scope()) },
            audit: audit, client: "lazy-test", scope: Scope()
        ).server()
        let (c, s) = InMemoryTransport.makePair()
        try await server.start(transport: s)
        let client = Client(info: .init(name: "test", version: "1"))
        try await client.connect(transport: c)

        // Before `recalld.db` exists, calls fail closed with DB_UNAVAILABLE.
        let before = try await client.callTool(name: "list_meeting_events", arguments: [:])
        #expect(before.isError == true)
        #expect(before.structuredContent?.objectValue?["error"] == "DB_UNAVAILABLE")

        // Once the app creates `recalld.db`, the exact same MCP server session recovers cleanly!
        _ = try DatabaseStore(paths, readOnly: false)
        let after = try await client.callTool(name: "list_meeting_events", arguments: ["after": .string("now")])
        #expect(after.isError != true)
        #expect(after.structuredContent?.objectValue?["checkpoint"]?.stringValue?.hasPrefix("me1.") == true)

        await client.disconnect()
        await server.stop()
    }
}
