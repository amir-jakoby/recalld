import Foundation
import GRDB

public struct MeetingBriefRecord: Sendable, Equatable, Codable {
    public let meetingID: Int64
    public let summary: String
    public let decisions: [String]
    public let actionItems: [String]
    public let openQuestions: [String]
    public let linksAndRefs: [String]
    public let engine: String
    public let generatedAtMS: Int64
    public let sourceChunkCount: Int

    public init(
        meetingID: Int64, summary: String, decisions: [String], actionItems: [String],
        openQuestions: [String], linksAndRefs: [String], engine: String,
        generatedAtMS: Int64, sourceChunkCount: Int
    ) {
        self.meetingID = meetingID
        self.summary = summary
        self.decisions = decisions
        self.actionItems = actionItems
        self.openQuestions = openQuestions
        self.linksAndRefs = linksAndRefs
        self.engine = engine
        self.generatedAtMS = generatedAtMS
        self.sourceChunkCount = sourceChunkCount
    }

    public static func fetch(from db: Database, meetingID: Int64) throws -> MeetingBriefRecord? {
        guard
            let row = try Row.fetchOne(
                db, sql: "SELECT * FROM meeting_briefs WHERE meeting_id = ?", arguments: [meetingID])
        else { return nil }
        return Self.from(row: row)
    }

    public static func from(row: Row) -> MeetingBriefRecord {
        MeetingBriefRecord(
            meetingID: row["meeting_id"],
            summary: row["summary"] ?? "",
            decisions: decodeList(row["decisions_json"] ?? "[]"),
            actionItems: decodeList(row["action_items_json"] ?? "[]"),
            openQuestions: decodeList(row["open_questions_json"] ?? "[]"),
            linksAndRefs: decodeList(row["links_and_refs_json"] ?? "[]"),
            engine: row["engine"] ?? "local",
            generatedAtMS: row["generated_at_ms"] ?? 0,
            sourceChunkCount: row["source_chunk_count"] ?? 0)
    }

    public func save(to db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO meeting_briefs (
                    meeting_id, summary, decisions_json, action_items_json,
                    open_questions_json, links_and_refs_json, engine,
                    generated_at_ms, source_chunk_count
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(meeting_id) DO UPDATE SET
                    summary = excluded.summary,
                    decisions_json = excluded.decisions_json,
                    action_items_json = excluded.action_items_json,
                    open_questions_json = excluded.open_questions_json,
                    links_and_refs_json = excluded.links_and_refs_json,
                    engine = excluded.engine,
                    generated_at_ms = excluded.generated_at_ms,
                    source_chunk_count = excluded.source_chunk_count
                """,
            arguments: [
                meetingID, summary, Self.encodeList(decisions), Self.encodeList(actionItems),
                Self.encodeList(openQuestions), Self.encodeList(linksAndRefs), engine,
                generatedAtMS, sourceChunkCount,
            ])
        try db.execute(sql: "UPDATE meetings SET brief_status = 'done' WHERE id = ?", arguments: [meetingID])
    }

    public var searchableText: String {
        var parts: [String] = []
        if !summary.isEmpty { parts.append(summary) }
        parts.append(contentsOf: decisions)
        parts.append(contentsOf: actionItems)
        parts.append(contentsOf: openQuestions)
        parts.append(contentsOf: linksAndRefs)
        return parts.joined(separator: "\n")
    }

    private static func encodeList(_ list: [String]) -> String {
        guard let data = try? JSONEncoder().encode(list) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func decodeList(_ raw: String) -> [String] {
        guard let data = raw.data(using: .utf8),
            let list = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return list
    }
}

public struct WatchedWindowRecord: Sendable, Equatable, Identifiable, Hashable {
    public let id: Int64
    public let bundleID: String
    public let appName: String
    public let windowTitle: String
    public let windowID: Int64?
    public let enabled: Bool
    public let createdAtMS: Int64

    public init(
        id: Int64, bundleID: String, appName: String, windowTitle: String,
        windowID: Int64?, enabled: Bool, createdAtMS: Int64
    ) {
        self.id = id
        self.bundleID = bundleID
        self.appName = appName
        self.windowTitle = windowTitle
        self.windowID = windowID
        self.enabled = enabled
        self.createdAtMS = createdAtMS
    }

    public static func listEnabled(from db: Database) throws -> [WatchedWindowRecord] {
        let rows = try Row.fetchAll(
            db, sql: "SELECT * FROM watched_windows WHERE enabled = 1 ORDER BY created_at_ms DESC, id DESC")
        return rows.map(Self.from(row:))
    }

    public static func listAll(from db: Database) throws -> [WatchedWindowRecord] {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM watched_windows ORDER BY created_at_ms DESC, id DESC")
        return rows.map(Self.from(row:))
    }

    @discardableResult
    public static func pin(
        in db: Database, bundleID: String, appName: String, windowTitle: String,
        windowID: Int64?, nowMS: Int64 = Timestamp.now
    ) throws -> Int64 {
        try db.execute(
            sql: """
                INSERT INTO watched_windows (bundle_id, app_name, window_title, window_id, enabled, created_at_ms)
                VALUES (?, ?, ?, ?, 1, ?)
                ON CONFLICT(bundle_id, window_title) DO UPDATE SET
                    app_name = excluded.app_name,
                    window_id = excluded.window_id,
                    enabled = 1
                """,
            arguments: [bundleID, appName, windowTitle, windowID, nowMS])
        return try Int64.fetchOne(
            db, sql: "SELECT id FROM watched_windows WHERE bundle_id = ? AND window_title = ?",
            arguments: [bundleID, windowTitle]) ?? db.lastInsertedRowID
    }

    public static func unpin(in db: Database, id: Int64) throws {
        try db.execute(sql: "DELETE FROM watched_windows WHERE id = ?", arguments: [id])
    }

    private static func from(row: Row) -> WatchedWindowRecord {
        WatchedWindowRecord(
            id: row["id"],
            bundleID: row["bundle_id"],
            appName: row["app_name"],
            windowTitle: row["window_title"] ?? "",
            windowID: row["window_id"],
            enabled: (row["enabled"] as Int? ?? 1) != 0,
            createdAtMS: row["created_at_ms"] ?? 0)
    }
}

/// Strict-memory-safe Float32 vector codec and cosine math for on-device semantic search.
public enum SemanticVectorCodec {
    public static func normalize(_ values: [Float]) -> [Float] {
        var normSq: Float = 0
        for v in values { normSq += v * v }
        let norm = normSq.squareRoot()
        guard norm > 1e-7 else { return values }
        let inv = 1.0 / norm
        return values.map { $0 * inv }
    }

    public static func encode(_ values: [Float]) -> Data {
        let unit = normalize(values)
        var bytes = [UInt8]()
        bytes.reserveCapacity(unit.count * 4)
        for v in unit {
            let bits = v.bitPattern
            bytes.append(UInt8(truncatingIfNeeded: bits))
            bytes.append(UInt8(truncatingIfNeeded: bits >> 8))
            bytes.append(UInt8(truncatingIfNeeded: bits >> 16))
            bytes.append(UInt8(truncatingIfNeeded: bits >> 24))
        }
        return Data(bytes)
    }

    public static func decode(_ data: Data, dim: Int) -> [Float]? {
        guard dim > 0, data.count == dim * 4 else { return nil }
        let bytes = [UInt8](data)
        var result = [Float]()
        result.reserveCapacity(dim)
        var offset = 0
        for _ in 0..<dim {
            let bits =
                UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
            result.append(Float(bitPattern: bits))
            offset += 4
        }
        return result
    }

    public static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var sum: Float = 0
        for i in 0..<a.count { sum += a[i] * b[i] }
        return sum
    }
}

/// Lightweight, 100% deterministic cross-lingual concept + character-trigram vectorizer.
/// Maps bilingual Hebrew/English technical & workplace concepts into a shared 128-dim vector space
/// so Hebrew queries match English text and vice versa even without downloading an external embedding model.
public enum CrossLingualEmbedder {
    public static let modelID = "recalld-bilingual-v1"
    public static let dimension = 128

    // Shared bilingual concept anchors (EN <-> HE) so cross-language queries land on identical dimensions.
    private static let conceptBuckets: [(Int, [String])] = [
        (
            0,
            [
                "database", "postgres", "postgresql", "sql", "sqlite", "clickhouse", "db", "דאטאבייס", "מסד", "פוסטגרס",
                "טבלה", "שאילתה",
            ]
        ),
        (1, ["migration", "migrate", "schema", "alter", "מיגרציה", "סכמה", "שדרוג"]),
        (
            2,
            [
                "timeout", "latency", "slow", "freeze", "hang", "stuck", "lag", "איטי", "תקוע", "נתקע", "נתקעה", "זמן",
                "עיכוב", "לייטנסי",
            ]
        ),
        (3, ["lock", "deadlock", "mutex", "contention", "לוק", "נעילה", "ננעל"]),
        (
            4,
            [
                "deploy", "deployment", "release", "rollout", "staging", "prod", "production", "דיפלוי", "הפצה",
                "פרודקשן", "פרוד", "סטייגינג", "גרסה",
            ]
        ),
        (
            5,
            [
                "error", "exception", "crash", "panic", "fail", "failed", "failure", "bug", "broken", "שגיאה", "תקלה",
                "באג", "נכשל", "קריסה", "שבור",
            ]
        ),
        (
            6,
            [
                "auth", "login", "oauth", "token", "jwt", "sso", "permission", "clerk", "התחברות", "הרשאה", "טוקן",
                "כניסה",
            ]
        ),
        (
            7,
            [
                "cost", "billing", "budget", "price", "pricing", "invoice", "aws", "spend", "עלות", "מחיר", "תקציב",
                "חיוב", "חשבונית", "תשלום",
            ]
        ),
        (
            8,
            [
                "customer", "client", "account", "onboarding", "churn", "deal", "לקוח", "לקוחות", "חשבון", "עסקה",
                "מכירה",
            ]
        ),
        (
            9,
            ["meeting", "call", "zoom", "teams", "huddle", "sync", "standup", "פגישה", "שיחה", "זום", "סינק", "דיילי"]
        ),
        (
            10,
            [
                "decision", "decided", "agree", "agreed", "approve", "approved", "החלטה", "החלטנו", "מוסכם", "אישור",
                "אישרנו",
            ]
        ),
        (
            11,
            [
                "action", "todo", "followup", "follow", "assign", "owner", "deadline", "משימה", "משימות", "אחראי",
                "דדליין", "לטפל", "אטפל", "לעשות",
            ]
        ),
        (
            12,
            ["security", "vulnerability", "secret", "leak", "audit", "compliance", "אבטחה", "סוד", "דליפה", "ביקורת"]
        ),
        (
            13,
            [
                "memory", "ram", "oom", "cpu", "gpu", "battery", "thermal", "performance", "זיכרון", "מעבד", "סוללה",
                "ביצועים",
            ]
        ),
        (14, ["network", "dns", "http", "api", "endpoint", "webhook", "tls", "ssl", "רשת", "שרת", "בקשה"]),
        (
            15,
            [
                "collector", "otel", "pipeline", "telemetry", "logs", "metrics", "traces", "קולקטור", "לוגים",
                "מטריקות", "פייפליין",
            ]
        ),
        (
            16,
            [
                "kubernetes", "k8s", "pod", "cluster", "helm", "argocd", "docker", "container", "קוברנטיס", "קלאסטר",
                "פוד", "דוקר",
            ]
        ),
        (17, ["test", "testing", "e2e", "ci", "lint", "build", "compile", "בדיקה", "בדיקות", "טסט", "בילד"]),
        (
            18,
            [
                "ui", "ux", "design", "layout", "figma", "screen", "window", "button", "עיצוב", "מסך", "חלון", "כפתור",
                "ממשק",
            ]
        ),
        (
            19,
            ["hire", "hiring", "interview", "candidate", "team", "engineer", "גיוס", "ראיון", "מועמד", "צוות", "מהנדס"]
        ),
        (
            20,
            [
                "roadmap", "quarter", "q1", "q2", "q3", "q4", "milestone", "priority", "רודמאפ", "רבעון", "עדיפות",
                "תכנון",
            ]
        ),
        (
            21,
            [
                "search", "index", "ocr", "transcript", "audio", "whisper", "speaker", "חיפוש", "אינדקס", "תמלול",
                "אודיו", "דובר",
            ]
        ),
        (22, ["alert", "incident", "pagerduty", "outage", "sev1", "oncall", "התראה", "תקלת", "תקרית", "כונן"]),
        (23, ["slack", "email", "message", "thread", "channel", "draft", "סלאק", "מייל", "הודעה", "ערוץ"]),
    ]

    public static func embed(_ text: String) -> [Float] {
        var vector = [Float](repeating: 0, count: dimension)
        let lowered = text.lowercased()
        let tokens = lowered.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard !tokens.isEmpty else { return vector }

        for token in tokens where token.count >= 2 {
            // Strip common Hebrew single-letter prefixes (ה/ו/ב/ל/כ/מ/ש) for concept matching.
            let stripped = stripHebrewPrefix(token)
            for (bucket, keywords) in conceptBuckets {
                if keywords.contains(token) || (stripped != token && keywords.contains(stripped)) {
                    vector[bucket] += 2.2
                }
            }
            // Hash full token + stripped stem + character trigrams into dimensions 24..<128.
            addFeature(token, weight: 1.0, to: &vector)
            if stripped != token, stripped.count >= 2 {
                addFeature(stripped, weight: 0.9, to: &vector)
            }
            let scalars = Array(token.unicodeScalars)
            if scalars.count >= 3 {
                for i in 0...(scalars.count - 3) {
                    let gram = String(String.UnicodeScalarView(scalars[i..<(i + 3)]))
                    addFeature(gram, weight: 0.35, to: &vector)
                }
            }
        }
        return SemanticVectorCodec.normalize(vector)
    }

    private static func stripHebrewPrefix(_ token: String) -> String {
        guard let first = token.unicodeScalars.first, token.unicodeScalars.count >= 4 else { return token }
        let prefixes: Set<Unicode.Scalar> = [
            "\u{05D4}", "\u{05D5}", "\u{05D1}", "\u{05DC}", "\u{05DB}", "\u{05DE}", "\u{05E9}",
        ]
        if prefixes.contains(first) {
            return String(token.unicodeScalars.dropFirst())
        }
        return token
    }

    private static func addFeature(_ feature: String, weight: Float, to vector: inout [Float]) {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in feature.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let span = dimension - 24
        let idx = 24 + Int(hash % UInt64(span))
        let sign: Float = ((hash >> 63) == 0) ? 1.0 : -1.0
        vector[idx] += sign * weight
    }
}
