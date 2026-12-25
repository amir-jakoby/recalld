import Foundation

/// Talks JSON-RPC 2.0 to `recalld mcp` over its standard input and output, as an MCP client
/// does. Every line the helper prints is kept, so a single stray byte is found.
@MainActor
final class MCPClient {
    let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var nextID = 1
    /// Set by the first `close`, so a second one changes nothing.
    private var isClosed = false
    private var exitStatus: Int32?
    /// Each line of standard output, exactly as it arrived.
    private(set) var lines: [String] = []

    var pid: pid_t { process.processIdentifier }

    init(helper: String, environment: [String: String]) throws {
        process.executableURL = URL(filePath: helper)
        process.arguments = ["mcp", "--client", "recalld-e2e"]
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        Ledger.started(pid)
    }

    /// Runs `body` with a connected helper and closes it whatever happens. A test that stops
    /// half way therefore leaves no helper behind to be mistaken for a leak.
    static func with(
        helper: String, environment: [String: String], _ body: (MCPClient) async throws -> Void
    ) async throws {
        let client = try MCPClient(helper: helper, environment: environment)
        do {
            try await body(client)
            _ = await client.close()
        } catch {
            _ = await client.close()
            throw error
        }
    }

    /// The handshake every MCP session starts with. Returns the helper's answer.
    @discardableResult
    func hello() throws -> [String: Any] {
        let answer = try request(
            "initialize",
            [
                "protocolVersion": "2025-06-18", "capabilities": [String: Any](),
                "clientInfo": ["name": "recalld-e2e", "version": "1"],
            ])
        try notify("notifications/initialized")
        return answer
    }

    private func send(_ message: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: message) + Data([10])
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    /// The next complete line, or nil after `seconds` or at end of file.
    private func readLine(_ seconds: Double) -> String? {
        let deadline = Date.now.addingTimeInterval(seconds)
        while true {
            if let end = buffer.firstIndex(of: 10) {
                let line = String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...end)
                lines.append(line)
                return line
            }
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return nil }
            var descriptor = pollfd(
                fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, Int32(min(left, 0.25) * 1000)) == 1 else { continue }
            let part = output.fileHandleForReading.availableData
            if part.isEmpty { return nil }
            buffer.append(part)
        }
    }

    func notify(_ method: String) throws {
        try send(["jsonrpc": "2.0", "method": method])
    }

    /// Sends a request and returns the reply that carries its id.
    func request(_ method: String, _ parameters: [String: Any] = [:], timeout: Double = 15) throws -> [String: Any] {
        let id = nextID
        nextID += 1
        try send(["jsonrpc": "2.0", "id": id, "method": method, "params": parameters])
        while let line = readLine(timeout) {
            guard let reply = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                throw Abort("the helper printed a line that is not a JSON object")
            }
            if reply["id"] as? Int == id { return reply }
        }
        throw Abort("no reply to \(method)")
    }

    /// The structured result of a tool call. Throws when the helper reports an error.
    func call(_ tool: String, _ arguments: [String: Any] = [:]) throws -> [String: Any] {
        let reply = try request("tools/call", ["name": tool, "arguments": arguments])
        guard let result = reply["result"] as? [String: Any], result["isError"] as? Bool != true,
            let content = result["structuredContent"] as? [String: Any]
        else { throw Abort("\(tool) returned an error") }
        return content
    }

    /// True for one JSON-RPC 2.0 message: a reply with a result or an error, or a call by name.
    nonisolated static func isMessage(_ line: String) -> Bool {
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
            message["jsonrpc"] as? String == "2.0"
        else { return false }
        let answers = message["id"] != nil && (message["result"] != nil || message["error"] != nil)
        return answers || message["method"] is String
    }

    /// Lines that are not a JSON-RPC 2.0 message. Empty on a clean run.
    var impure: [String] { lines.filter { !Self.isMessage($0) } }

    /// End of input is how a client says goodbye. Returns the exit status, or nil for a helper
    /// that had to be killed.
    func close() async -> Int32? {
        if isClosed { return exitStatus }
        try? input.fileHandleForWriting.close()
        let ended = await eventually(5, every: 0.05) { !process.isRunning }
        // Whatever was still on the way counts for purity too.
        while readLine(0.2) != nil {}
        if !buffer.isEmpty { lines.append(String(decoding: buffer, as: UTF8.self)) }
        await Ledger.stop(pid, grace: 1)
        exitStatus = ended && process.terminationReason == .exit ? process.terminationStatus : nil
        isClosed = true
        return exitStatus
    }
}

/// A small archive in English and Hebrew: two screens and one meeting. Invented text only.
enum SmokeFixture {
    static let english = "deploy"
    static let hebrew = "שלום"
    static let start = "2023-11-14T22:00:00Z"
    static let end = "2023-11-14T23:00:00Z"

    /// Written beside the scratch archive and handed to `--source fixture:<path>`.
    static func write(to folder: URL) throws -> URL {
        func line(_ text: String) -> [String: Any] {
            ["start": 0, "length": text.utf16.count, "minX": 5000, "minY": 5000, "maxX": 60000, "maxY": 9000]
        }
        func frame(_ ms: Int, _ app: String, _ title: String, _ window: Int) -> [String: Any] {
            let display: [String: Any] = ["uuid": "e2e", "width": 1280, "height": 720, "scale": 2]
            let frame: [String: Any] = [
                "timeMS": ms, "monotonicNS": ms - 1_700_000_000_000, "display": display, "bundle": "test." + app,
                "app": app, "title": title, "window": window, "url": "",
            ]
            return ["frame": ["frame": frame]]
        }
        func seen(_ frame: Int, _ source: Int, _ text: String) -> [String: Any] {
            ["observation": ["frame": frame, "value": ["source": source, "text": text, "lines": [line(text)]]]]
        }
        func said(_ ms: Int, _ file: String, _ channel: String, _ text: String, _ language: String) -> [[String: Any]] {
            [
                ["audio": ["chunk": ["startMS": ms, "endMS": ms + 12_000, "path": file, "channel": channel]]],
                ["transcript": ["value": ["text": text, "language": language, "speaker": "remote"]]],
            ]
        }
        let first = 1_700_000_000_000
        // Sources: 0 is Vision, 1 is the accessibility text, 2 is the Hebrew reader.
        let events: [[String: Any]] =
            [
                frame(first, "Terminal", "deploy log", 1), seen(0, 1, "cargo build && ./deploy --stage canary"),
                frame(first + 2000, "Slack", "צוות", 2), seen(1, 2, "שלום עולם, ה-deploy מוכן"),
                seen(1, 0, "deploy"),
                [
                    "meeting": [
                        "start": first + 10_000, "end": first + 34_000, "title": "Bilingual smoke",
                        "bundle": "test.Meet",
                    ]
                ],
            ] + said(first + 10_000, "smoke-0.m4a", "system", "Let's deploy the build", "en")
            + said(first + 22_000, "smoke-1.m4a", "system", "שלום לכולם", "he")
        let file = folder.appending(path: "bilingual-smoke.json")
        try JSONSerialization.data(withJSONObject: events, options: [.prettyPrinted]).write(to: file)
        return file
    }
}
