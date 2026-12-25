import Foundation
import GRDB

/// One row of `capture_exclusions`. The table starts empty and only the user fills it.
public struct ExclusionRule: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        case bundleID = "bundle_id"
        case titleRegex = "window_title_regex"
    }
    public enum Problem: Error, Equatable, Sendable { case empty, bundleID, regex, duplicate }

    public let id: Int64
    public let kind: Kind
    public let pattern: String
    public let enabled: Bool

    /// Capture treats a pattern that does not compile as "never matches", which would record
    /// a window the user meant to exclude. Refuse it here instead.
    public static func checked(_ pattern: String, _ kind: Kind) throws(Problem) -> String {
        switch kind {
        case .bundleID:
            let id = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { throw .empty }
            guard id.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil else { throw .bundleID }
            return id
        case .titleRegex:
            guard !pattern.isEmpty else { throw .empty }
            guard (try? NSRegularExpression(pattern: pattern)) != nil else { throw .regex }
            return pattern
        }
    }
}

extension DatabaseStore {
    // MARK: Exclusions

    /// The capture coordinator reads the table again at every heartbeat, so edits need no restart.
    public func exclusionRules() throws -> [ExclusionRule] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT id,rule_type,pattern,enabled FROM capture_exclusions ORDER BY id")
                .compactMap { row in
                    ExclusionRule.Kind(rawValue: row["rule_type"]).map {
                        ExclusionRule(id: row["id"], kind: $0, pattern: row["pattern"], enabled: row["enabled"])
                    }
                }
        }
    }

    public func addExclusion(_ kind: ExclusionRule.Kind, _ pattern: String) throws {
        let pattern = try ExclusionRule.checked(pattern, kind)
        try pool.write { db in
            try db.execute(
                sql: "INSERT OR IGNORE INTO capture_exclusions(rule_type,pattern) VALUES(?,?)",
                arguments: [kind.rawValue, pattern])
            guard db.changesCount == 1 else { throw ExclusionRule.Problem.duplicate }
        }
    }

    public func setExclusion(_ id: Int64, enabled: Bool) throws {
        try pool.write {
            try $0.execute(sql: "UPDATE capture_exclusions SET enabled=? WHERE id=?", arguments: [enabled, id])
        }
    }

    public func removeExclusion(_ id: Int64) throws {
        try pool.write { try $0.execute(sql: "DELETE FROM capture_exclusions WHERE id=?", arguments: [id]) }
    }

    // MARK: Media budget

    /// nil means unlimited.
    public func mediaBudget() throws -> Int64? {
        try pool.read {
            try Int64.fetchOne($0, sql: "SELECT max_bytes FROM retention_policies WHERE tier='media' AND enabled=1")
        }
    }

    public func setMediaBudget(_ bytes: Int64) throws {
        guard bytes > 0 else { throw ArchiveError.invalid }
        try pool.write {
            try $0.execute(
                sql: """
                    UPDATE retention_policies SET max_bytes=?,updated_at_ms=? WHERE tier='media' AND max_bytes IS NOT ?
                    """, arguments: [bytes, Timestamp.now, bytes])
        }
    }

    // MARK: Statistics

    /// Counts and sizes only. Nothing here carries captured content.
    public struct Statistics: Sendable, Equatable {
        public var frames = 0
        public var segments = 0
        public var mediaBytes: Int64 = 0
        public var budgetBytes: Int64?
        public init(frames: Int = 0, segments: Int = 0, mediaBytes: Int64 = 0, budgetBytes: Int64? = nil) {
            self.frames = frames
            self.segments = segments
            self.mediaBytes = mediaBytes
            self.budgetBytes = budgetBytes
        }
    }

    public func statistics() async throws -> Statistics {
        try await pool.read { db in
            Statistics(
                frames: try Int.fetchOne(db, sql: "SELECT count(*) FROM frames") ?? 0,
                segments: try Int.fetchOne(db, sql: "SELECT count(*) FROM segments") ?? 0,
                mediaBytes: try Int64.fetchOne(
                    db,
                    sql: """
                        SELECT coalesce((SELECT sum(byte_size+thumb_byte_size) FROM media_chunks WHERE status!='pruned'),0)
                             + coalesce((SELECT sum(byte_size) FROM audio_segments WHERE status!='pruned'),0)
                        """) ?? 0,
                budgetBytes: try Int64.fetchOne(
                    db, sql: "SELECT max_bytes FROM retention_policies WHERE tier='media' AND enabled=1"))
        }
    }

    /// Work the indexers still owe plus completed totals for progress bars and ETA.
    public struct Backlog: Sendable, Equatable {
        public var pictures: Int
        public var audio: Int
        public var picturesDone: Int
        public var picturesSkipped: Int
        public var picturesTotal: Int
        public var audioDone: Int
        public var audioTotal: Int
        public init(
            pictures: Int = 0, audio: Int = 0, picturesDone: Int = 0, picturesSkipped: Int = 0,
            picturesTotal: Int = 0, audioDone: Int = 0, audioTotal: Int = 0
        ) {
            self.pictures = pictures
            self.audio = audio
            self.picturesDone = picturesDone
            self.picturesSkipped = picturesSkipped
            self.picturesTotal = picturesTotal
            self.audioDone = audioDone
            self.audioTotal = audioTotal
        }

        public var picturesProcessed: Int { picturesDone + picturesSkipped }
        public var totalWork: Int {
            max(picturesTotal, picturesProcessed + pictures) + max(audioTotal, audioDone + audio)
        }
        public var completedWork: Int { picturesProcessed + audioDone }
        public var fractionComplete: Double {
            let total = totalWork
            guard total > 0 else { return 1 }
            return min(1, max(0, Double(completedWork) / Double(total)))
        }
    }

    public func backlog() async throws -> Backlog {
        try await pool.read { try Self.readBacklog($0) }
    }

    static func readBacklog(_ db: Database) throws -> Backlog {
        // A read-only helper may open an older archive before the app upgrades it.
        guard try db.tableExists("backlog_counts") else { return try scanBacklog(db) }
        var result = Backlog()
        for row in try Row.fetchAll(db, sql: "SELECT state,pictures,audio FROM backlog_counts") {
            let pictures: Int = row["pictures"]
            let audio: Int = row["audio"]
            result.picturesTotal += pictures
            result.audioTotal += audio
            switch row["state"] as String {
            case "pending":
                result.pictures = pictures
                result.audio = audio
            case "done":
                result.picturesDone = pictures
                result.audioDone += audio
            case "skipped":
                result.picturesSkipped = pictures
                result.audioDone += audio
            default: break
            }
        }
        return result
    }

    /// Audit all eight values independently, including the two states the menu combines.
    static func backlogIsConsistent(_ db: Database) throws -> Bool {
        guard try db.tableExists("backlog_counts") else {
            guard try db.tableExists("grdb_migrations") else { return true }
            return try Int.fetchOne(db, sql: "SELECT 1 FROM grdb_migrations WHERE identifier='v8'") == nil
        }
        return try Bool.fetchOne(
            db,
            sql: """
                WITH p AS (SELECT ocr_status AS state,count(*) AS n FROM frames GROUP BY ocr_status),
                     a AS (SELECT asr_status AS state,count(*) AS n FROM audio_segments
                           WHERE status IN ('finalized','recovered') GROUP BY asr_status)
                SELECT count(*)=4 FROM backlog_counts
                LEFT JOIN p USING(state) LEFT JOIN a USING(state)
                WHERE pictures=coalesce(p.n,0) AND audio=coalesce(a.n,0)
                """) == true
    }

    static func scanBacklog(_ db: Database) throws -> Backlog {
        var pendingPic = 0
        var donePic = 0
        var skippedPic = 0
        var totalPic = 0
        for row in try Row.fetchAll(db, sql: "SELECT ocr_status, count(*) AS cnt FROM frames GROUP BY ocr_status") {
            let status: String = row["ocr_status"] ?? ""
            let count: Int = row["cnt"] ?? 0
            totalPic += count
            switch status {
            case "pending": pendingPic = count
            case "done": donePic = count
            case "skipped": skippedPic = count
            default: break
            }
        }
        var pendingAud = 0
        var doneAud = 0
        var totalAud = 0
        for row in try Row.fetchAll(
            db,
            sql: """
                SELECT asr_status, count(*) AS cnt FROM audio_segments
                WHERE status IN ('finalized','recovered') GROUP BY asr_status
                """)
        {
            let status: String = row["asr_status"] ?? ""
            let count: Int = row["cnt"] ?? 0
            totalAud += count
            switch status {
            case "pending": pendingAud = count
            case "done", "skipped": doneAud += count
            default: break
            }
        }
        return Backlog(
            pictures: pendingPic, audio: pendingAud, picturesDone: donePic, picturesSkipped: skippedPic,
            picturesTotal: totalPic, audioDone: doneAud, audioTotal: totalAud)
    }
}

/// One MCP call as the helper recorded it.
public struct AuditEntry: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let calledAtMS: Int64
    public let client: String
    public let tool: String
    public let resultCount: Int
    public let payloadBytes: Int
    public let outcome: String
    /// Present only when the user opted in to raw query logging.
    public let query: String?
}

extension AuditStore {
    /// Reads `audit.db` without creating or changing it. No file yet means no calls yet.
    public static func recent(_ paths: RecalldPaths, limit: Int = 200) throws -> [AuditEntry] {
        guard FileManager.default.fileExists(atPath: paths.audit.path) else { return [] }
        var config = Configuration()
        config.readonly = true
        config.busyMode = .timeout(2)
        let queue = try DatabaseQueue(path: paths.audit.path, configuration: config)
        return try queue.read { db in
            guard try db.tableExists("mcp_audit") else { return [] }
            return try Row.fetchAll(
                db,
                sql: """
                    SELECT id,called_at_ms,client_label,tool_name,result_count,payload_bytes,outcome,query_text
                    FROM mcp_audit ORDER BY called_at_ms DESC,id DESC LIMIT ?
                    """, arguments: [limit]
            ).map { row in
                AuditEntry(
                    id: row["id"], calledAtMS: row["called_at_ms"], client: row["client_label"], tool: row["tool_name"],
                    resultCount: row["result_count"], payloadBytes: row["payload_bytes"], outcome: row["outcome"],
                    query: row["query_text"])
            }
        }
    }
}
