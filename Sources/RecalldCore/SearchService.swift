import CryptoKit
import Foundation
import GRDB

// Preserve the serialized cursor keys.
// swift-format-ignore: AlwaysUseLowerCamelCase
struct Snapshot: Codable {
    let query_fingerprint: String
    let max_capture_id: Int64
    let max_published_seq: Int64
    let max_audio_id: Int64
    let max_meeting_id: Int64
    let now: Int64
    var exclusive_before_id: Int64 = .max
    var audioBefore: Int64 = .max
    var byte_offset = 0
    var position = 0
    var lastSegment: Int64?
    var seenMeetings: Set<Int64> = []
    var rankedSegments: Set<Int64> = []
    var visualRank: Double?
    var audioRank: Double?
    var neural_generation: String?

    static func open(_ db: Database, _ tool: ToolName, _ args: Object, _ scope: Scope) throws -> Self {
        var identity = args
        for key in ["cursor", "max_chars", "limit"] { identity.removeValue(forKey: key) }
        identity["tool"] = .string(tool.rawValue)
        let digest = try SHA256.hash(data: encoded(identity) + encoded(scope))
        let fingerprint = Data(digest).base64EncodedString()
        if let cursor = args["cursor"]?.string {
            guard let data = Data(base64Encoded: cursor),
                let snapshot = try? JSONDecoder().decode(Self.self, from: data),
                snapshot.query_fingerprint == fingerprint, snapshot.position >= 0, snapshot.byte_offset >= 0,
                (0...253_402_300_799_999).contains(snapshot.now)
            else { throw ArchiveError.expired }
            return snapshot
        }
        return try Self(
            query_fingerprint: fingerprint,
            max_capture_id: Int64.fetchOne(db, sql: "SELECT max(id) FROM frames") ?? 0,
            max_published_seq: Int64.fetchOne(db, sql: "SELECT last_seq FROM publication_counter") ?? 0,
            max_audio_id: Int64.fetchOne(db, sql: "SELECT max(id) FROM transcript_chunks") ?? 0,
            max_meeting_id: Int64.fetchOne(db, sql: "SELECT max(id) FROM meetings") ?? 0, now: Timestamp.now)
    }
}

struct Page {
    var snapshot: Snapshot
    var remaining: Int
    let limit: Int
    var items = [JSON]()
    var more = false
    var timedOut = false
    /// Optional tighter `[start, end)` window for `coverage.gaps` on point/item queries
    /// (e.g. `get_screenshot`, `get_frame_context`, `get_recent_context`, `get_meeting_brief`).
    var coverageRange: (start: Int64, end: Int64)?
    /// Durable resumable checkpoint returned by `list_meeting_events`.
    var checkpoint: String?

    // The budget is shared by all verbatim fields. Continuation offsets are UTF-8 bytes,
    // while the public budget counts Unicode scalars, including combining marks.
    mutating func append(_ item: Object, fields: [String]) throws -> Bool {
        guard items.count < limit, remaining > 0 else {
            more = true
            return false
        }
        var partial = item
        var skip = snapshot.byte_offset
        for key in fields {
            guard let text = item[key]?.string else { continue }
            let n = text.utf8.count
            if skip >= n {
                skip -= n
                partial[key] = .string("")
                continue
            }
            let bytes = text.utf8.dropFirst(skip)
            guard let part = String(bytes: bytes, encoding: .utf8) else { throw ArchiveError.expired }
            skip = 0
            let slice = String(part.unicodeScalars.prefix(remaining))
            remaining -= slice.unicodeScalars.count
            snapshot.byte_offset += slice.utf8.count
            partial[key] = .string(slice)
            if slice.utf8.count < bytes.count { more = true }
        }
        guard skip == 0 else { throw ArchiveError.expired }
        items.append(.object(partial))
        if more { return false }
        snapshot.byte_offset = 0
        snapshot.position += 1
        return true
    }
}

struct Filter {
    var clauses: [String] = []
    var arguments = StatementArguments()
    var count = 0
    mutating func bind(_ value: any DatabaseValueConvertible) -> String {
        arguments += [value]
        count += 1
        return "?\(count)"
    }
    mutating func allow(_ column: String, _ values: [String]?) {
        guard let values else { return }
        let params = values.map { bind($0) }.joined(separator: ",")
        clauses.append("\(column) IN (\(params))")
    }
    var sql: String { clauses.isEmpty ? "1" : clauses.joined(separator: " AND ") }
}

struct Request {
    let tool: ToolName
    let args: Object
    let scope: Scope
    let start, end: Int64
    let frozen: Snapshot
    init(_ db: Database, tool: ToolName, args: Object, scope: Scope) throws {
        self.tool = tool
        self.args = args
        self.scope = scope
        let snapshot = try Snapshot.open(db, tool, args, scope)
        frozen = snapshot
        let lower =
            try args["start_iso"]?.string.map(Timestamp.parse) ?? (tool == .activity ? snapshot.now - 14_400_000 : .min)
        end = try args["end_iso"]?.string.map(Timestamp.parse) ?? (tool == .activity ? snapshot.now : .max)
        guard lower < end else { throw ArchiveError.invalid }
        if let since = scope.since, end <= since { throw ArchiveError.denied }
        start = max(lower, scope.since ?? .min)
        if let app = args["bundle_id"]?.string, scope.apps?.contains(app) == false { throw ArchiveError.denied }
    }

    func appFilter(_ app: String) -> Filter {
        var f = Filter()
        f.allow(app, scope.apps)
        if let bundle = args["bundle_id"]?.string { f.allow(app, [bundle]) }
        return f
    }

    func filter(time: String, app: String) -> Filter {
        var f = appFilter(app)
        if start != .min { f.clauses.append("\(time) >= \(f.bind(start))") }
        if end != .max { f.clauses.append("\(time) < \(f.bind(end))") }
        return f
    }

    func authorize(time: Int64, app: String?) throws {
        if let since = scope.since, time < since { throw ArchiveError.denied }
        if let apps = scope.apps, !apps.contains(app ?? "") { throw ArchiveError.denied }
    }
}

/// Optional query-time neural embedding provider injected by binaries that link `RecalldEmbed`,
/// keeping `RecalldCore` strictly independent of model loaders and Accelerate inference.
public struct NeuralQueryEmbedder: Sendable {
    public let generation: String
    public let dimension: Int
    public let embedQuery: @Sendable (String) throws -> [Float]
    public let dotProduct: @Sendable ([Float], Data) -> Float?

    public init(
        generation: String,
        dimension: Int,
        embedQuery: @escaping @Sendable (String) throws -> [Float],
        dotProduct: @escaping @Sendable ([Float], Data) -> Float?
    ) {
        self.generation = generation
        self.dimension = dimension
        self.embedQuery = embedQuery
        self.dotProduct = dotProduct
    }
}

public struct SearchService: Sendable {
    public let store: DatabaseStore
    public let scope: Scope
    let media: (any MediaReader)?
    let clock: (any Clock)?
    let neural: NeuralQueryEmbedder?
    public init(
        store: DatabaseStore, scope: Scope = Scope(), media: (any MediaReader)? = nil, clock: (any Clock)? = nil,
        neural: NeuralQueryEmbedder? = nil
    ) {
        self.clock = clock
        self.store = store
        self.scope = scope
        self.media = media
        self.neural = neural
    }

    public func call(_ tool: ToolName, _ input: Object = [:]) throws -> Object {
        let (output, image) = try resolve(tool, input)
        guard let image, let media else { return output }
        return try attach(media.jpeg(image), to: output, limit: image.maxBytes)
    }

    public func callAsync(_ tool: ToolName, _ input: Object = [:]) async throws -> Object {
        let (output, image) = try resolve(tool, input)
        guard let image, let media else { return output }
        return try await attach(media.jpegAsync(image), to: output, limit: image.maxBytes)
    }

    private func attach(_ data: Data, to result: Object, limit: Int) throws -> Object {
        guard data.count <= limit else { throw ArchiveError.damaged }
        var output = result
        output["image_base64"] = .string(data.base64EncodedString())
        output["mime_type"] = .string("image/jpeg")
        return output
    }

    private func resolve(_ tool: ToolName, _ input: Object) throws -> (Object, ScreenshotRequest?) {
        let args = try tool.validate(input)
        // Resolve the media reference under the snapshot. Never hold a WAL reader during decode.
        var image: ScreenshotRequest?
        let output = try store.pool.read { db -> Object in
            let request = try Request(db, tool: tool, args: args, scope: scope)
            var page = Page(
                snapshot: request.frozen, remaining: Int(args["max_chars"]?.int ?? 8000),
                limit: Int(args["limit"]?.int ?? 1000))
            let runtime = try Row.fetchOne(db, sql: "SELECT * FROM runtime_status")
            let permissions = ["screen_recording", "accessibility", "system_audio", "microphone"].reduce(into: Object())
            {
                $0[$1] = .string(runtime?["perm_" + $1] ?? "unknown")
            }
            var result: Object = ["schema_version": .int(1), "untrusted_evidence": .bool(true)]
            switch tool {
            case .status:
                result.merge(try status(db, request, runtime)) { _, new in new }
                result["permissions"] = .object(permissions)
            case .search: try search(db, request, &page)
            case .timeline, .meetings, .transcript, .activity: try list(db, request, &page)
            case .frame: try context(db, request, &page)
            case .screenshot: image = try screenshot(db, request, &page)
            case .recentContext: try recentContext(db, request, &page)
            case .meetingBrief: try meetingBrief(db, request, &page)
            case .errorsSeen: try errorsSeen(db, request, &page)
            case .personTimeline: try personTimeline(db, request, &page)
            case .semanticSearch: try semanticSearch(db, request, &page)
            case .meetingEvents: try meetingEvents(db, request, &page)
            }
            let covStart = page.coverageRange?.start ?? request.start
            let covEnd = page.coverageRange?.end ?? request.end
            let gaps = try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM capture_gaps WHERE started_at_ms < ? AND (ended_at_ms IS NULL OR ended_at_ms > ?)
                    ORDER BY started_at_ms DESC LIMIT 50
                    """, arguments: [covEnd, covStart])
            let records = gaps.map { row -> JSON in
                let time: Int64 = row["started_at_ms"]
                let end: Int64? = row["ended_at_ms"]
                return .object([
                    "started_at_iso": .string(Timestamp.iso(max(covStart, time))),
                    "ended_at_iso": end.map { .string(Timestamp.iso(min(covEnd, $0))) } ?? .null,
                    "pipeline": .string(row["pipeline"]), "reason": .string(row["reason"]),
                ])
            }
            result["coverage"] = .object([
                "complete": .bool(!page.timedOut && gaps.isEmpty),
                "deadline_reached": .bool(page.timedOut), "gaps": .array(records), "permissions": .object(permissions),
            ])
            result["items"] = .array(page.items)
            result["truncated"] = .bool(page.more)
            result["next_cursor"] = page.more ? .string(try encoded(page.snapshot).base64EncodedString()) : .null
            if let checkpoint = page.checkpoint {
                result["checkpoint"] = .string(checkpoint)
            }
            return result
        }
        if image != nil && media == nil { throw ArchiveError.damaged }
        return (output, image)
    }
}
