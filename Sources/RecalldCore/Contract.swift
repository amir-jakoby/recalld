import Foundation

public typealias Object = [String: JSON]
public enum JSON: Sendable, Equatable, Codable {
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)
    case array([JSON])
    case object(Object)
    case null
    public var string: String? {
        if case .string(let v) = self { return v }
        return nil
    }
    public var int: Int64? {
        if case .int(let v) = self { return v }
        return nil
    }
    public var number: Double? {
        if case .double(let v) = self { return v }
        return int.map(Double.init)
    }
    public var array: [JSON]? {
        if case .array(let v) = self { return v }
        return nil
    }
    public var object: Object? {
        if case .object(let v) = self { return v }
        return nil
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let v = try? c.decode(String.self) {
            self = .string(v)
        } else if let v = try? c.decode(Int64.self) {
            self = .int(v)
        } else if let v = try? c.decode(Double.self) {
            self = .double(v)
        } else if let v = try? c.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? c.decode([JSON].self) {
            self = .array(v)
        } else {
            self = .object(try c.decode(Object.self))
        }
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .string(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

public func encoded<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
}

public enum Timestamp {
    public static var now: Int64 { Int64(Date.now.timeIntervalSince1970 * 1000) }
    public static func parse(_ s: String) throws -> Int64 {
        // Foundation normalizes invalid dates (e.g. February 30) into a different range.
        guard
            let m = s.wholeMatch(
                of:
                    /([0-9]{4})-([0-9]{2})-([0-9]{2})T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.[0-9]+)?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])/
            ),
            let year = Int(m.1), let month = Int(m.2), let day = Int(m.3),
            (1...12).contains(month), year > 0,
            let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: s.contains(".")).parse(s)
        else { throw ArchiveError.invalid }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...days[month - 1]).contains(day) else { throw ArchiveError.invalid }
        return Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
    public static func iso(_ ms: Int64) -> String {
        // Formatting a fractional Date can truncate .001 to .000 after binary rounding.
        let seconds = ms / 1000 - (ms % 1000 < 0 ? 1 : 0)
        let fraction = (ms % 1000 + 1000) % 1000
        let whole = Date(timeIntervalSince1970: Double(seconds)).ISO8601Format()
        return whole.dropLast() + "." + String(fraction + 1000).dropFirst() + "Z"
    }
    public static func since(_ s: String, now: Int64 = now) throws -> Int64 {
        if let last = s.last,
            let unit = ["s": 1000, "m": 60000, "h": 3_600_000, "d": 86_400_000, "w": 604_800_000][String(last)],
            let n = Int64(s.dropLast()), (1...1_000_000).contains(n)
        {
            return now - n * Int64(unit)
        }
        return try parse(s)
    }
}

public struct Scope: Sendable, Codable {
    public let since: Int64?
    public let apps: [String]?
    public init(since: Int64? = nil, apps: [String]? = nil) {
        self.since = since
        self.apps = apps?.sorted()
    }
}

public enum ToolName: String, CaseIterable, Sendable {
    case status = "get_status"
    case activity = "activity_summary"
    case search = "search_memory"
    case timeline = "get_timeline"
    case frame = "get_frame_context"
    case screenshot = "get_screenshot"
    case meetings = "list_meetings"
    case transcript = "get_meeting_transcript"
    case recentContext = "get_recent_context"
    case meetingBrief = "get_meeting_brief"
    case errorsSeen = "find_errors_seen"
    case personTimeline = "person_timeline"
    case semanticSearch = "semantic_search"
    case meetingEvents = "list_meeting_events"

    public var summary: String {
        switch self {
        case .status: "Read daemon, permission and storage health."
        case .activity: "Summarize active time by app over a time interval."
        case .search: "Find screen and transcript excerpts by literal substring or word prefix."
        case .timeline: "List foreground visits chronologically."
        case .frame: "Read verbatim frame text and optional nearby line changes."
        case .screenshot: "Return exact frame JPEG by frame ID or timestamp, optionally cropped."
        case .meetings: "List recorded meetings and audio availability."
        case .transcript: "Read chronological transcript chunks by meeting or time range."
        case .recentContext: "Return a compact memory pack of recent screens, watched windows, and speech."
        case .meetingBrief:
            "Read the local bilingual brief (decisions, action items, links) for a meeting or latest call."
        case .errorsSeen: "Find recent compiler errors, stack traces, exceptions, and HTTP 5xx alerts seen on screen."
        case .personTimeline: "Return a unified timeline of meetings, utterances, and screens mentioning a person."
        case .semanticSearch: "Search screens, transcripts, and briefs by cross-language Hebrew/English meaning."
        case .meetingEvents:
            "Read durable meeting lifecycle events (meeting_started, meeting_ended, transcript_ready) with a resumable checkpoint."
        }
    }

    public static let sources = TextSource.allCases.map(\.name) + ["audio"]
    public static let meetingEventKinds = MeetingEventKind.allCases.map(\.rawValue)

    public var schema: Object {
        func integer(_ min: Int64, _ max: Int64 = .max, _ value: Int64? = nil) -> JSON {
            var spec: Object = ["type": .string("integer"), "minimum": .int(min), "maximum": .int(max)]
            if let value { spec["default"] = .int(value) }
            return .object(spec)
        }
        func choice(_ values: [String]) -> JSON {
            .object(["type": .string("string"), "enum": .array(values.map(JSON.string)), "default": .string(values[0])])
        }
        let string = JSON.object(["type": .string("string"), "minLength": .int(1)])
        var p: Object = [:]
        var required: [String] = []
        if self != .screenshot {
            p["max_chars"] = integer(500, 32000, self == .transcript ? 16000 : 8000)
            if self != .status { p["cursor"] = string }
        }
        if [.search, .activity, .timeline, .meetings, .transcript, .errorsSeen, .personTimeline, .semanticSearch]
            .contains(self)
        {
            p["start_iso"] = string
            p["end_iso"] = string
        }
        switch self {
        case .status: break
        case .activity: p["limit"] = integer(1, 50, 15)
        case .timeline:
            required = ["start_iso", "end_iso"]
            p["bundle_id"] = string
            p["limit"] = integer(1, 100, 40)
        case .search:
            required = ["query"]
            for key in ["query", "bundle_id", "app_name", "url_contains"] { p[key] = string }
            p["mode"] = choice(["substring", "words"])
            p["order"] = choice(["recency", "relevance"])
            p["group_by"] = choice(["segment", "none"])
            p["language"] = choice(["any", "he", "en"])
            p["sources"] = .object([
                "type": .string("array"), "items": choice(Self.sources),
                "default": .array(Self.sources.map(JSON.string)), "minItems": .int(1),
            ])
            p["limit"] = integer(1, 50, 15)
        case .frame:
            required = ["frame_id"]
            p["frame_id"] = integer(1)
            p["window_seconds"] = integer(0, 300, 0)
        case .screenshot:
            p["frame_id"] = integer(1)
            p["timestamp_iso"] = string
            p["max_width"] = integer(320, 1920, 1280)
            p["max_bytes"] = integer(32768, 2_097_152, 524288)
            p["crop"] = .object([
                "type": .string("array"), "minItems": .int(4), "maxItems": .int(4),
                "items": .object(["type": .string("number"), "minimum": .int(0), "maximum": .int(1)]),
            ])
        case .meetings: p["limit"] = integer(1, 50, 20)
        case .transcript:
            p["meeting_id"] = integer(1)
            p["channel"] = choice(["all", "mic", "system"])
            p["if_revision"] = integer(1)
        case .recentContext:
            p["minutes"] = integer(1, 1440, 10)
            p["limit"] = integer(1, 50, 15)
        case .meetingBrief:
            p["meeting_id"] = integer(1)
        case .errorsSeen:
            p["bundle_id"] = string
            p["limit"] = integer(1, 50, 15)
        case .personTimeline:
            required = ["person"]
            p["person"] = string
            p["language"] = choice(["any", "he", "en"])
            p["sources"] = .object([
                "type": .string("array"), "items": choice(Self.sources),
                "default": .array(Self.sources.map(JSON.string)), "minItems": .int(1),
            ])
            p["limit"] = integer(1, 50, 20)
        case .semanticSearch:
            required = ["query"]
            p["query"] = string
            p["language"] = choice(["any", "he", "en"])
            p["sources"] = .object([
                "type": .string("array"), "items": choice(Self.sources),
                "default": .array(Self.sources.map(JSON.string)), "minItems": .int(1),
            ])
            p["limit"] = integer(1, 50, 15)
        case .meetingEvents:
            p["after"] = string
            p["events"] = .object([
                "type": .string("array"),
                "items": .object([
                    "type": .string("string"), "enum": .array(Self.meetingEventKinds.map(JSON.string)),
                ]),
                "minItems": .int(1),
            ])
            p["min_speech_ms"] = integer(0)
            p["limit"] = integer(1, 200, 50)
        }
        var schema: Object = [
            "type": .string("object"), "properties": .object(p), "additionalProperties": .bool(false),
            "required": .array(required.map(JSON.string)),
        ]
        if self == .screenshot || self == .transcript {
            let alternatives =
                self == .screenshot ? [["frame_id"], ["timestamp_iso"]] : [["meeting_id"], ["start_iso", "end_iso"]]
            schema["anyOf"] = .array(alternatives.map { .object(["required": .array($0.map(JSON.string))]) })
        }
        return schema
    }

    func validate(_ input: Object) throws -> Object {
        let schema = schema
        let properties = schema["properties"]?.object ?? [:]
        var result = input
        for key in schema["required"]?.array ?? [] where input[key.string ?? ""] == nil { throw ArchiveError.invalid }
        for (key, value) in input {
            guard let field = properties[key]?.object else { throw ArchiveError.invalid }
            switch field["type"]?.string {
            case "integer":
                guard let n = value.int, n >= field["minimum"]?.int ?? 0, n <= field["maximum"]?.int ?? .max
                else { throw ArchiveError.invalid }
            case "string":
                guard let s = value.string, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    !s.utf8.contains(0), field["enum"]?.array?.contains(value) != false
                else { throw ArchiveError.invalid }
                if key.hasSuffix("_iso") { _ = try Timestamp.parse(s) }
            case "array":
                guard let list = value.array, !list.isEmpty else { throw ArchiveError.invalid }
                if key == "sources" {
                    guard list.allSatisfy({ Self.sources.contains($0.string ?? "") }) else {
                        throw ArchiveError.invalid
                    }
                } else if key == "events" {
                    guard list.allSatisfy({ Self.meetingEventKinds.contains($0.string ?? "") }) else {
                        throw ArchiveError.invalid
                    }
                } else {
                    let c = list.compactMap(\.number)
                    guard c.count == 4, list.count == 4, c.allSatisfy({ (0...1).contains($0) }),
                        c[2] > 0, c[3] > 0, c[0] + c[2] <= 1, c[1] + c[3] <= 1
                    else { throw ArchiveError.invalid }
                }
            default: throw ArchiveError.invalid
            }
        }
        for (key, field) in properties where result[key] == nil { result[key] = field.object?["default"] }
        if self == .screenshot && input["frame_id"] == nil && input["timestamp_iso"] == nil {
            throw ArchiveError.invalid
        }
        if self == .transcript && input["meeting_id"] == nil && (input["start_iso"] == nil || input["end_iso"] == nil) {
            throw ArchiveError.invalid
        }
        if result["order"] == .string("relevance") && result["mode"] != .string("words") { throw ArchiveError.invalid }
        return result
    }
}
