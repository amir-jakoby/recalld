import Foundation
import MCP
import RecalldCore
import RecalldEmbed
import RecalldMedia

struct Options {
    var values: [String: String] = [:]
    var positional = [String]()
    var verify = false
    var json = false
    var logQueries = false
    var once = false
    var scope = Scope()
    var client = "local"
    /// nil follows the app's setting.
    var retention: Int?

    init(_ args: [String]) throws {
        var iter = args.makeIterator()
        let aliases = [
            "app": "app_name", "meeting": "meeting_id", "window": "window_seconds", "start": "start_iso",
            "end": "end_iso", "timestamp": "timestamp_iso",
        ]
        while let token = iter.next() {
            switch token {
            case "--verify":
                guard !verify else { throw ArchiveError.invalid }
                verify = true
            case "--json": json = true
            case "--log-queries": logQueries = true
            case "--once":
                guard !once else { throw ArchiveError.invalid }
                once = true
            case "--today":
                values["start_iso"] = Calendar.current.startOfDay(for: .now).ISO8601Format()
                values["end_iso"] = Timestamp.iso(Timestamp.now)
            default:
                if token.hasPrefix("--") {
                    guard let value = iter.next(), !value.isEmpty, !value.hasPrefix("--") else {
                        throw ArchiveError.invalid
                    }
                    let flag = String(token.dropFirst(2)).replacingOccurrences(of: "-", with: "_")
                    let key = aliases[flag] ?? flag
                    guard values[key] == nil else { throw ArchiveError.invalid }
                    values[key] = value
                } else {
                    positional.append(token)
                }
            }
        }
        client = values.removeValue(forKey: "client") ?? "local"
        let since = try values.removeValue(forKey: "since").map { try Timestamp.since($0) }
        let apps = values.removeValue(forKey: "apps")?.components(separatedBy: ",")
        guard apps?.contains("") != true else { throw ArchiveError.invalid }
        scope = Scope(since: since, apps: apps)
        if let days = values.removeValue(forKey: "audit_days") {
            guard let n = Int(days), AuditPolicy.days.contains(n) else { throw ArchiveError.invalid }
            retention = n
        }
    }

    func arguments(_ tool: ToolName) throws -> Object {
        var fields = values
        if let first = positional.first {
            let key: String
            switch tool {
            case .frame, .screenshot: key = "frame_id"
            case .transcript, .meetingBrief: key = "meeting_id"
            case .search, .semanticSearch: key = "query"
            case .personTimeline: key = "person"
            default: throw ArchiveError.invalid
            }
            guard fields[key] == nil, positional.count == 1 else { throw ArchiveError.invalid }
            fields[key] = first
        }
        if tool == .timeline {
            fields["start_iso"] = fields["start_iso"] ?? Timestamp.iso(scope.since ?? Timestamp.now - 14_400_000)
            fields["end_iso"] = fields["end_iso"] ?? Timestamp.iso(Timestamp.now)
        }
        var obj: Object = [:]
        let schema = tool.schema["properties"]?.object
        for (key, value) in fields {
            switch schema?[key]?.object?["type"]?.string {
            case "integer":
                guard let n = Int64(value) else { throw ArchiveError.invalid }
                obj[key] = .int(n)
            case "array":
                obj[key] = .array(
                    try value.components(separatedBy: ",").map { part in
                        if key != "crop" { return .string(part) }
                        guard let d = Double(part) else { throw ArchiveError.invalid }
                        return .double(d)
                    })
            case "string": obj[key] = .string(value)
            default: throw ArchiveError.invalid
            }
        }
        return obj
    }
}

@main
enum RecalldTool {
    static let commands: [String: ToolName] = [
        "status": .status, "activity": .activity, "search": .search, "timeline": .timeline,
        "frame": .frame, "screenshot": .screenshot, "meetings": .meetings, "transcript": .transcript,
        "recent": .recentContext, "brief": .meetingBrief, "errors": .errorsSeen,
        "person": .personTimeline, "semantic": .semanticSearch, "events": .meetingEvents,
    ]

    static func main() async {
        let rawCommand = CommandLine.arguments.dropFirst().first
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard let command = args.first else { throw ArchiveError.invalid }
            var options = try Options(Array(args.dropFirst()))
            guard !options.verify || command == "doctor" else { throw ArchiveError.invalid }
            guard !options.once || command == "watch" else { throw ArchiveError.invalid }
            let paths = try RecalldPaths.resolve()
            if command == "watch" {
                try await runWatch(paths: paths, options: options)
                return
            }
            if command == "events" {
                let service = try SearchService(store: DatabaseStore(paths), scope: options.scope)
                let result = try service.call(.meetingEvents, options.arguments(.meetingEvents))
                try emit(result, json: options.json)
                return
            }
            try MediaRuntime.prepare()
            if command == "replay" || command == "bench" {
                try runWriter(command, options)
                return
            }
            if command == "speaker-cues" {
                guard options.positional.count == 1,
                    let id = Int64(options.positional[0]), id > 0,
                    options.values.count == 1,
                    let raw = options.values["if_revision"], let rev = Int64(raw), rev > 0
                else { throw ArchiveError.invalid }
                let review = try await ZoomSpeakerCues.review(
                    store: DatabaseStore(paths), meetingID: id, revision: rev, scope: options.scope,
                    label: nil, near: nil)
                try emit(
                    [
                        "meeting_id": .int(id), "transcript_revision": .int(rev),
                        "scan_complete": .bool(review.scanComplete),
                        "frames_planned": .int(Int64(review.framesPlanned)),
                        "frames_examined": .int(Int64(review.framesExamined)),
                        "items": .array(
                            review.hints.map {
                                .object([
                                    "observed_at_ms": .int($0.observedAtMS),
                                    "name": .string($0.speakerName), "source": .string($0.source),
                                ])
                            }),
                    ], json: options.json)
                return
            }
            if command == "mcp" {
                guard options.values.isEmpty && options.positional.isEmpty else { throw ArchiveError.invalid }
                let neural = loadOptionalNeuralEmbedder(paths: paths)
                let scope = options.scope
                let audit = try AuditStore(paths) { [options] in
                    let saved = HelperSettings.load(paths).audit
                    return AuditPolicy(
                        logQueries: options.logQueries || saved.logQueries,
                        retentionDays: options.retention ?? saved.retentionDays)
                }
                let server = try await MemoryServer(
                    serviceProvider: {
                        try? SearchService(
                            store: DatabaseStore(paths), scope: scope, media: MediaArchiveReader(), neural: neural)
                    },
                    audit: audit, client: options.client, scope: scope
                ).server()
                try await server.start(transport: StdioTransport())
                try await server.waitUntilFinished()
                return
            }
            if command == "doctor" {
                guard options.values.isEmpty && options.positional.isEmpty else { throw ArchiveError.invalid }
                let result = try Doctor.run(paths, scope: options.scope, verify: options.verify)
                try emit(result, json: options.json)
                if result["healthy"] != .bool(true) { exit(1) }
                return
            }
            guard let tool = commands[command] ?? ToolName(rawValue: command) else { throw ArchiveError.invalid }
            let output = tool == .screenshot ? options.values.removeValue(forKey: "output") : nil
            let neural = tool == .semanticSearch ? loadOptionalNeuralEmbedder(paths: paths) : nil
            let service = try SearchService(
                store: DatabaseStore(paths), scope: options.scope, media: MediaArchiveReader(), neural: neural)
            var result = try await service.callAsync(tool, options.arguments(tool))
            if let output, let image = result.removeValue(forKey: "image_base64")?.string,
                let data = Data(base64Encoded: image)
            {
                let file = URL(filePath: output)
                try data.write(to: file, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
            try emit(result, json: options.json)
        } catch {
            if rawCommand == "watch" || rawCommand == "events" {
                let status = MeetingWatcher.exitCode(for: error)
                if status == 0 { exit(0) }
                let code =
                    if (error as? WatchExit) == .timedOut {
                        "WATCH_TIMEOUT"
                    } else {
                        (error as? ArchiveError ?? .unavailable).rawValue
                    }
                let message = Data("{\"error\":\"\(code)\"}\n".utf8)
                FileHandle.standardError.write(message)
                exit(status)
            }
            let code = (error as? ArchiveError ?? .unavailable).rawValue
            let message = Data("{\"error\":\"\(code)\"}\n".utf8)
            if CommandLine.arguments.dropFirst().first != "mcp" && CommandLine.arguments.contains("--json") {
                FileHandle.standardOutput.write(message)
            } else {
                FileHandle.standardError.write(message)
            }
            exit(1)
        }
    }

    private static func runWatch(paths: RecalldPaths, options: Options) async throws {
        guard options.positional.isEmpty else { throw ArchiveError.invalid }
        let allowedKeys: Set<String> = ["after", "events", "min_speech_ms", "timeout", "meeting_id"]
        guard options.values.keys.allSatisfy({ allowedKeys.contains($0) }) else { throw ArchiveError.invalid }
        let after = options.values["after"] ?? "now"
        let events: [String]? = try options.values["events"].map { raw in
            let list = raw.components(separatedBy: ",")
            guard !list.isEmpty, list.allSatisfy({ ToolName.meetingEventKinds.contains($0) }) else {
                throw ArchiveError.invalid
            }
            return list
        }
        let minSpeechMS: Int64? = try options.values["min_speech_ms"].map { raw in
            guard let n = Int64(raw), n >= 0 else { throw ArchiveError.invalid }
            return n
        }
        let timeoutSeconds: TimeInterval? = try options.values["timeout"].map(MeetingWatcher.parseDurationSeconds)
        let syntheticMeetingID: Int64? = try options.values["meeting_id"].map { raw in
            guard let n = Int64(raw), n > 0 else { throw ArchiveError.invalid }
            return n
        }
        try await MeetingWatcher.run(
            MeetingWatcher.Config(
                paths: paths, scope: options.scope, after: after, events: events,
                minSpeechMS: minSpeechMS, once: options.once, timeoutSeconds: timeoutSeconds,
                syntheticMeetingID: syntheticMeetingID))
    }

    static func emit(_ result: Object, json: Bool) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = json ? [.sortedKeys] : [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        FileHandle.standardOutput.write(try encoder.encode(result) + Data([10]))
    }

    /// Loads an opt-in verified Bekko pack only when explicitly enabled in `settings.json`
    /// (or selected via `RECALLD_NEURAL_PACK` for canary/testing). Returns `nil` cleanly so
    /// `v1` (`recalld-bilingual-v1`) remains the zero-overhead default and fallback.
    private static func loadOptionalNeuralEmbedder(paths: RecalldPaths) -> NeuralQueryEmbedder? {
        let envDir = ProcessInfo.processInfo.environment["RECALLD_NEURAL_PACK"]
        let packDir: URL
        if let envDir, envDir.hasPrefix("/"), envDir != "/" {
            packDir = URL(filePath: envDir, directoryHint: .isDirectory)
        } else {
            guard HelperSettings.load(paths).neuralEmbeddingsEnabled else { return nil }
            packDir = paths.neuralModels
        }
        guard let runtime = BekkoPackLoader.discoverVerifiedPack(in: packDir) else { return nil }
        return NeuralQueryEmbedder(
            generation: runtime.manifest.generation,
            dimension: runtime.manifest.dimension,
            embedQuery: { query in try runtime.embedText(query, tokenLimit: 64) },
            dotProduct: { queryVec, payload in QuantizedVectorCodec.dot(query: queryVec, payload: payload) })
    }

    // Synthetic writes are performed only by the sibling app executable in an explicit scratch home.
    static func runWriter(_ command: String, _ options: Options) throws {
        guard let executable = Bundle.main.executableURL, ProcessInfo.processInfo.environment["RECALLD_HOME"] != nil,
            options.scope.apps == nil, options.scope.since == nil, options.positional.count <= 1
        else { throw ArchiveError.invalid }
        let directory = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        let app =
            directory.lastPathComponent == "Helpers"
            ? directory.deletingLastPathComponent().appending(path: "MacOS") : directory
        let process = Process()
        process.executableURL = app.appending(path: "Recalld")
        if command == "bench" {
            guard options.positional.first ?? "search" == "search", options.values.keys.allSatisfy({ $0 == "docs" })
            else { throw ArchiveError.invalid }
            var env = ProcessInfo.processInfo.environment
            let scratch = URL.temporaryDirectory.appending(path: UUID().uuidString)
            env["RECALLD_HOME"] = scratch.path
            process.environment = env
            process.arguments = ["--bench", options.values["docs"] ?? "1000"]
            defer { try? FileManager.default.removeItem(at: scratch) }
            try process.run()
            process.waitUntilExit()
        } else {
            guard options.values.keys.allSatisfy({ ["source", "speed"].contains($0) }),
                options.values["speed"] ?? "unlimited" == "unlimited",
                let source = options.values["source"] ?? options.positional.first.map({ "fixture:" + $0 }),
                source.hasPrefix("fixture:")
            else { throw ArchiveError.invalid }
            process.arguments = ["--source", source]
            try process.run()
            process.waitUntilExit()
        }
        if process.terminationStatus != 0 { throw ArchiveError.unavailable }
    }
}
