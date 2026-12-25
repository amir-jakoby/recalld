import Darwin
import Foundation
import GRDB
import MCP
import RecalldCore
import RecalldMedia
import RecalldReplay
import RecalldTestKit
import Testing

@testable import RecalldTool

struct ContractTests {
    let store: DatabaseStore
    let reader: DatabaseStore
    let audit: AuditStore
    let start = "2023-11-14T22:00:00Z"
    let end = "2023-11-14T23:00:00Z"

    init() throws {
        let paths = try RecalldPaths(home: RecalldPaths.resolve().home.appending(path: UUID().uuidString))
        store = try DatabaseStore(paths, readOnly: false)
        let replay = ReplayDriver(store: store)
        for name in ["terminal-compiler-error", "hebrish-slack-ocr", "bilingual-meeting"] {
            try replay.ingest(Fixtures.load(name))
        }
        reader = try DatabaseStore(paths)
        audit = try AuditStore(paths)
    }

    func connected(_ scope: Scope = Scope(), body: (Client) async throws -> Void) async throws {
        let service = SearchService(store: reader, scope: scope, media: MediaArchiveReader())
        let server = try await MemoryServer(service: service, audit: audit, client: "contract", scope: scope).server()
        let (c, s) = InMemoryTransport.makePair()
        try await server.start(transport: s)
        let client = Client(info: .init(name: "test", version: "1"))
        try await client.connect(transport: c)
        do { try await body(client) } catch {
            await client.disconnect()
            await server.stop()
            throw error
        }
        await client.disconnect()
        await server.stop()
    }

    private final class TestBundle {}

    func process(_ args: [String], requests: [String] = [], expectedExit: Int32 = 0) throws -> Data {
        let proc = Process()
        let folder = Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent()
        proc.executableURL = folder.appending(path: "recalld-cli")
        proc.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["RECALLD_HOME"] = store.paths.home.path
        proc.environment = env
        let out = Pipe()
        let input = Pipe()
        proc.standardOutput = out
        proc.standardInput = input
        try proc.run()
        // Read each complete reply before closing stdin. The SDK cancels work on EOF.
        var data = Data()
        for request in requests {
            try input.fileHandleForWriting.write(contentsOf: Data((request + "\n").utf8))
            let start = data.count
            while data.count == start || data.last != 10 {
                var fd = pollfd(fd: out.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&fd, 1, 5000) == 1 else {
                    proc.terminate()
                    throw ArchiveError.unavailable
                }
                let part = out.fileHandleForReading.availableData
                if part.isEmpty { break }
                data.append(part)
            }
        }
        try input.fileHandleForWriting.close()
        data.append(out.fileHandleForReading.readDataToEndOfFile())
        proc.waitUntilExit()
        #expect(proc.terminationReason == .exit && proc.terminationStatus == expectedExit)
        return data
    }

    @Test func allToolsAndCLI() async throws {
        try await connected { client in
            let list = try await client.listTools()
            #expect(Set(list.tools.map(\.name)) == Set(ToolName.allCases.map(\.rawValue)))
            for tool in list.tools {
                #expect(tool.annotations.readOnlyHint == true)
                #expect(tool.outputSchema != nil)
                #expect(tool.description?.contains("untrusted") == true)
            }
            let range: [String: Value] = ["start_iso": .string(start), "end_iso": .string(end)]
            let cases: [(ToolName, [String: Value], [String])] = [
                (.status, [:], ["status"]), (.activity, range, ["activity", "--start", start, "--end", end]),
                (.timeline, range, ["timeline", "--start", start, "--end", end]),
                (.search, ["query": "token_claim"], ["search", "token_claim"]),
                (.frame, ["frame_id": 1], ["frame", "1"]),
                (
                    .screenshot, ["frame_id": 1, "crop": [0, 0, 0.5, 0.5], "max_bytes": 32768],
                    ["screenshot", "1", "--crop", "0,0,0.5,0.5", "--max-bytes", "32768"]
                ),
                (.meetings, [:], ["meetings"]), (.transcript, ["meeting_id": 1], ["transcript", "--meeting", "1"]),
            ]
            for (tool, args, cli) in cases {
                let result = try await client.callTool(name: tool.rawValue, arguments: args)
                #expect(result.isError != true)
                var object = try #require(result.structuredContent?.objectValue)
                #expect(object["untrusted_evidence"] == true)
                #expect(object["schema_version"] == 1)
                #expect(object["coverage"] != nil)
                if tool != .status { #expect(object["items"]?.arrayValue?.isEmpty == false) }
                if tool == .screenshot {
                    #expect(result.content.count == 2)
                    let bytes = try #require(object["image_base64"]?.stringValue.flatMap { Data(base64Encoded: $0) })
                    #expect(bytes.count <= 32768 && bytes.prefix(2) == Data([255, 216]))
                }
                var other = try #require(JSONDecoder().decode(Value.self, from: process(cli + ["--json"])).objectValue)
                for key in ["now_local", "heartbeat_age_ms"] {
                    object[key] = nil
                    other[key] = nil
                }
                #expect(other == object, "CLI parity for \(tool.rawValue)")
            }
        }
        try await audit.queue.read { db throws -> Void in
            #expect(
                try Int.fetchOne(
                    db,
                    sql:
                        "SELECT count(*) FROM mcp_audit WHERE outcome='ok' AND client_label='contract' AND query_text IS NULL AND payload_bytes>0"
                ) == 8)
            #expect(
                try String.fetchOne(db, sql: "SELECT returned_ids FROM mcp_audit WHERE tool_name='get_frame_context'")
                    == "[1,1]")
        }
    }

    @Test func scopes() async throws {
        try await connected(Scope(apps: ["test.Terminal"])) { client in
            for (tool, args) in [
                (ToolName.frame, ["frame_id": Value.int(2)]), (.screenshot, ["frame_id": 1]),
                (.transcript, ["meeting_id": 1]), (.search, ["query": "deploy", "bundle_id": "test.Slack"]),
            ] {
                let r = try await client.callTool(name: tool.rawValue, arguments: args)
                #expect(r.structuredContent?.objectValue?["error"] == "SCOPE_DENIED")
            }
            let timeline = try await client.callTool(
                name: "get_timeline", arguments: ["start_iso": .string(start), "end_iso": .string(end)])
            #expect(timeline.structuredContent?.objectValue?["items"]?.arrayValue?.count == 1)
            let ctx = try await client.callTool(
                name: "get_frame_context", arguments: ["frame_id": 1, "window_seconds": 300])
            #expect(ctx.structuredContent?.objectValue?["items"]?.arrayValue?.count == 2)
            let meetings = try await client.callTool(name: "list_meetings")
            #expect(meetings.structuredContent?.objectValue?["items"] == [])
            let hits = try await client.callTool(name: "search_memory", arguments: ["query": "deploy"])
            #expect(hits.structuredContent?.objectValue?["items"] == [])
        }
        try await connected(Scope(since: 1_700_000_040_000)) { client in
            for (tool, args) in [
                (ToolName.frame, ["frame_id": Value.int(1)]), (.screenshot, ["frame_id": 1]),
                (.transcript, ["meeting_id": 1]),
            ] {
                let r = try await client.callTool(name: tool.rawValue, arguments: args)
                #expect(r.structuredContent?.objectValue?["error"] == "SCOPE_DENIED")
            }
            for tool in [ToolName.timeline, .activity, .meetings, .transcript, .search] {
                var args: [String: Value] = ["start_iso": .string(start), "end_iso": .string(end)]
                if tool == .search { args["query"] = "deploy" }
                let r = try await client.callTool(name: tool.rawValue, arguments: args)
                #expect(r.structuredContent?.objectValue?["items"] == [])
            }
        }
        #expect(
            try await audit.queue.read {
                try Int.fetchOne($0, sql: "SELECT count(*) FROM mcp_audit WHERE outcome='SCOPE_DENIED'")
            } == 7)
    }

    @Test func validation() async throws {
        try await connected { client in
            let bad: [(ToolName, [String: Value])] = [
                (.search, [:]), (.status, ["max_chars": 499]), (.search, ["query": "x", "mode": "raw"]),
                (.search, ["query": "x", "sources": ["other"]]), (.activity, ["limit": 51]), (.status, ["apps": "*"]),
                (.timeline, ["start_iso": .string(end), "end_iso": .string(start)]),
                (.meetings, ["end_iso": "2023-11-14T23:00:00"]), (.frame, ["frame_id": true]),
                (.frame, ["frame_id": 1, "window_seconds": 301]), (.screenshot, [:]),
                (.screenshot, ["frame_id": 1, "crop": [0.9, 0, 1, 1]]),
                (.screenshot, ["frame_id": 1, "max_bytes": 2_097_153]), (.transcript, ["end_iso": .string(end)]),
            ]
            for (tool, args) in bad {
                let r = try await client.callTool(name: tool.rawValue, arguments: args)
                #expect(r.isError == true)
                #expect(r.structuredContent?.objectValue?["error"] == "INVALID_ARGUMENT")
            }
        }
    }

    @Test func stdioOnlyJSONRPC() throws {
        let rpc =
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
        let initialized = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
        let list = #"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#
        let search =
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_memory","arguments":{"query":"deploy"}}}"#
        let out = try process(
            ["mcp", "--client", "stdio", "--apps", "test.Terminal"], requests: [rpc, initialized + "\n" + list, search])
        let lines = try out.split(separator: 10, omittingEmptySubsequences: false).dropLast().map {
            try JSONDecoder().decode(Object.self, from: Data($0))
        }
        #expect(out.last == 10)
        #expect(lines.map { $0["id"] } == [.int(1), .int(2), .int(3)])
        for line in lines { #expect(line["jsonrpc"] == .string("2.0")) }
        #expect(lines.first?["result"]?.object?["serverInfo"] != nil)
        #expect(lines.dropFirst().first?["result"]?.object?["tools"]?.array?.count == ToolName.allCases.count)
        #expect(lines.last?["result"]?.object?["structuredContent"]?.object?["items"] == .array([]))
        #expect(try audit.queue.read { try String.fetchOne($0, sql: "SELECT client_label FROM mcp_audit") } == "stdio")
    }

    /// The app writes the choice, the helper process reads it. No flag is involved.
    @Test func theHelperFollowsTheSavedAuditChoice() throws {
        let rpc =
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
        let search =
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"# + "\n"
            + #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search_memory","arguments":{"query":"שלום"}}}"#
        _ = try process(["mcp", "--client", "default"], requests: [rpc, search])
        try Data(#"{"auditLogRawQueries":true,"auditRetentionDays":7}"#.utf8).write(to: store.paths.settings)
        _ = try process(["mcp", "--client", "opted-in"], requests: [rpc, search])
        let logged = try AuditStore.recent(store.paths)
        #expect(logged.map(\.client) == ["opted-in", "default"])
        #expect(logged.map(\.query) == ["שלום", nil])
        #expect(logged.allSatisfy { $0.outcome == "ok" })
    }
}
