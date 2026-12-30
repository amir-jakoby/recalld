import Foundation
import GRDB

/// Snapshot used by the stream filter and by the writer before accepting any pixels or AX text.
public struct CaptureExclusions: Sendable, Equatable {
    public private(set) var bundles: Set<String>
    public private(set) var titlePatterns: [String]
    public var excludePrivateBrowsing: Bool

    public init(bundles: Set<String> = [], titlePatterns: [String] = [], excludePrivateBrowsing: Bool = true) {
        self.bundles = bundles.union([RecalldPaths.development, RecalldPaths.production])
        self.titlePatterns = titlePatterns
        self.excludePrivateBrowsing = excludePrivateBrowsing
    }

    public init(store: DatabaseStore, excludePrivateBrowsing: Bool = true) throws {
        self = try store.pool.read { try Self.load($0, excludePrivateBrowsing: excludePrivateBrowsing) }
    }

    package static func load(_ db: Database, excludePrivateBrowsing: Bool = true) throws -> Self {
        var exclusions = Self(excludePrivateBrowsing: excludePrivateBrowsing)
        for row in try Row.fetchAll(
            db, sql: "SELECT rule_type,pattern FROM capture_exclusions WHERE enabled=1 ORDER BY id")
        {
            let pattern: String = row["pattern"]
            if row["rule_type"] as String == "bundle_id" {
                exclusions.bundles.insert(pattern)
            } else {
                exclusions.titlePatterns.append(pattern)
            }
        }
        return exclusions
    }

    public var hasWindowFilters: Bool { !titlePatterns.isEmpty || excludePrivateBrowsing }

    public func excludes(bundle: String, title: String = "") -> Bool {
        if bundles.contains(bundle) { return true }
        if excludePrivateBrowsing, PrivateBrowsingDetector.isPrivateWindowTitle(bundleID: bundle, title: title) {
            return true
        }
        return titlePatterns.contains { title.range(of: $0, options: .regularExpression) != nil }
    }
}

/// Advance a copy inside the transaction and retain it only after commit.
package struct SegmentCursor: Sendable {
    private var last: Frame?
    private var segment: Int64?

    package init() {}

    package mutating func record(_ db: Database, frame: Frame) throws -> Int64 {
        guard
            let appID = try Int64.fetchOne(
                db,
                sql: """
                    INSERT INTO apps(bundle_id,name,last_seen_ms) VALUES(?,?,?)
                    ON CONFLICT(bundle_id) DO UPDATE SET name=excluded.name,last_seen_ms=excluded.last_seen_ms RETURNING id
                    """, arguments: [frame.bundle, frame.app, frame.timeMS])
        else { throw ArchiveError.unavailable }
        if let last, last.bundle == frame.bundle, last.window == frame.window,
            last.title.utf8.elementsEqual(frame.title.utf8), last.url.utf8.elementsEqual(frame.url.utf8),
            frame.timeMS >= last.timeMS
        {
            try db.execute(
                sql: "UPDATE segments SET ended_at_ms=?,frame_count=frame_count+1 WHERE id=?",
                arguments: [frame.timeMS, segment])
        } else {
            try db.execute(
                sql: """
                    INSERT INTO segments(app_id,window_id,window_title,url,started_at_ms,ended_at_ms,frame_count)
                    VALUES(?,?,?,?,?,?,1)
                    """,
                arguments: [appID, frame.window, frame.title, frame.url, frame.timeMS, frame.timeMS])
            segment = db.lastInsertedRowID
        }
        last = frame
        guard let segment else { throw ArchiveError.unavailable }
        return segment
    }
}

/// Shared by replay and the app writer so live and replay publication use identical IDs and FTS rules.
package enum ArchiveIngest {
    package static func displayID(_ db: Database, frame: Frame, cgID: UInt32 = 0) throws -> Int64 {
        let display = frame.display
        guard
            let displayID = try Int64.fetchOne(
                db,
                sql: """
                    INSERT INTO displays(display_uuid,cg_display_id,pixel_width,pixel_height,scale_factor,last_seen_ms)
                    VALUES(?,?,?,?,?,?) ON CONFLICT(display_uuid) DO UPDATE SET
                    cg_display_id=excluded.cg_display_id,pixel_width=excluded.pixel_width,pixel_height=excluded.pixel_height,
                    scale_factor=excluded.scale_factor,last_seen_ms=excluded.last_seen_ms RETURNING id
                    """, arguments: [display.uuid, cgID, display.width, display.height, display.scale, frame.timeMS])
        else { throw ArchiveError.unavailable }
        return displayID
    }

    package static func nextSequence(_ db: Database) throws -> Int64 {
        guard
            let seq = try Int64.fetchOne(
                db, sql: "UPDATE publication_counter SET last_seq=last_seq+1 RETURNING last_seq")
        else { throw ArchiveError.unavailable }
        return seq
    }

    package static func publish(_ db: Database, frameID: Int64, observation: Observation) throws {
        guard
            let segment = try Int64.fetchOne(db, sql: "SELECT segment_id FROM frames WHERE id=?", arguments: [frameID])
        else { throw ArchiveError.missing }
        try insert(db, segment: segment, frameID: frameID, observation: observation)
        if observation.source != .axLite {
            try db.execute(sql: "UPDATE frames SET ocr_status='done' WHERE id=?", arguments: [frameID])
        }
    }

    private static func contentID(_ db: Database, segment: Int64, observation: Observation) throws -> Int64 {
        let source = observation.source.rawValue
        let layout = try RCL1Codec.encode(observation.lines)
        let bytes = observation.text.utf8
        let count = bytes.count
        func boundary(_ offset: Int) -> Bool {
            offset == count || (offset < count && bytes[bytes.index(bytes.startIndex, offsetBy: offset)] & 0xC0 != 0x80)
        }
        guard observation.lines.allSatisfy({ boundary(Int($0.start)) && boundary(Int($0.start + $0.length)) }) else {
            throw ArchiveError.invalid
        }
        // Stable FNV-1a, with byte comparison and linear probing on collisions.
        var hash = Int64(bitPattern: 14_695_981_039_346_656_037)
        for b in observation.text.utf8 { hash = (hash ^ Int64(b)) &* 1_099_511_628_211 }
        for b in layout { hash = (hash ^ Int64(b)) &* 1_099_511_628_211 }
        var content: Int64
        while true {
            if let existing = try Row.fetchOne(
                db,
                sql: """
                    SELECT id,body,layout_blob FROM text_contents WHERE segment_id=? AND source_code=? AND content_layout_hash=?
                    """, arguments: [segment, source, hash])
            {
                if (existing["body"] as String).utf8.elementsEqual(observation.text.utf8),
                    existing["layout_blob"] as Data == layout
                {
                    content = existing["id"]
                    break
                }
                hash &+= 1
            } else {
                try db.execute(
                    sql: """
                        INSERT INTO text_contents(segment_id,source_code,content_layout_hash,body,layout_blob,byte_count)
                        VALUES(?,?,?,?,?,?)
                        """, arguments: [segment, source, hash, observation.text, layout, count])
                content = db.lastInsertedRowID
                break
            }
        }
        return content
    }

    private static func insert(_ db: Database, segment: Int64, frameID: Int64, observation: Observation) throws {
        let source = observation.source.rawValue
        let content = try contentID(db, segment: segment, observation: observation)
        try db.execute(
            sql: """
                INSERT INTO text_observations(id,frame_id,segment_id,app_id,source_code,captured_at_ms,published_seq,
                    text_content_id,body,window_title,url,app_name)
                SELECT 4*f.id+?,f.id,s.id,s.app_id,?,f.captured_at_ms,?,?,?,s.window_title,s.url,a.name
                FROM frames f JOIN segments s ON s.id=f.segment_id JOIN apps a ON a.id=s.app_id WHERE f.id=?
                """, arguments: [source, source, try nextSequence(db), content, observation.text, frameID])
    }

    /// The normal path still does one existence check. When an inspection won
    /// the race, add the rest of the screen without replacing its finer locations.
    package static func finishCaptureOCR(_ db: Database, frameID: Int64, observation: Observation) throws {
        let id = 4 * frameID + Int64(observation.source.rawValue)
        guard
            let text = try String.fetchOne(
                db, sql: "SELECT body FROM text_observations WHERE id=?", arguments: [id])
        else { return try publish(db, frameID: frameID, observation: observation) }
        guard !text.utf8.elementsEqual(observation.text.utf8) else { return }
        let body = preservingLines(of: observation.text, after: text)
        guard body.utf8.count > text.utf8.count else { return }
        try db.execute(
            sql: "UPDATE text_observations SET body=?, published_seq=? WHERE id=?",
            arguments: [body, try nextSequence(db), id])
    }

    private static func preservingLines(of prior: String, after text: String) -> String {
        var body = text
        let existing = Set(text.split(separator: "\n").map { Data($0.utf8) })
        for line in prior.split(separator: "\n") where !existing.contains(Data(line.utf8)) {
            if !body.isEmpty { body += "\n" }
            body += line
        }
        return body
    }

    /// Only the app writer publishes an inspected region. Never mark an inspection
    /// as a completed capture job or promote a partial reading to a duplicate donor.
    package static func indexScreenText(
        _ db: Database, frameID: Int64, timeMS: Int64, reading: Observation, now: Int64 = Timestamp.now
    ) throws -> Bool {
        guard reading.source != .axLite, !reading.lines.isEmpty, !reading.text.isEmpty,
            let frame = try Row.fetchOne(
                db,
                sql: """
                    SELECT f.segment_id, a.bundle_id, s.window_title, p.max_age_days
                    FROM frames f JOIN segments s ON s.id=f.segment_id JOIN apps a ON a.id=s.app_id
                    LEFT JOIN retention_policies p ON p.tier='text' AND p.enabled=1
                    WHERE f.id=? AND f.captured_at_ms=?
                    """, arguments: [frameID, timeMS])
        else { return false }
        if let days: Int64 = frame["max_age_days"], (1...3_650_000).contains(days),
            timeMS < now - days * 86_400_000
        {
            return false
        }
        guard try !CaptureExclusions.load(db).excludes(bundle: frame["bundle_id"], title: frame["window_title"])
        else { return false }
        let segment: Int64 = frame["segment_id"]
        let id = 4 * frameID + Int64(reading.source.rawValue)
        let old = try Row.fetchOne(
            db, sql: "SELECT body,text_content_id FROM text_observations WHERE id=?", arguments: [id])
        if let old {
            // Keep the visible text and RCL1 offsets together. Preserve older spellings
            // in the searchable snapshot without displaying duplicate lines on the image.
            let prior: String = old["body"]
            let indexed = Set(prior.split(separator: "\n").map { Data($0.utf8) })
            guard reading.text.split(separator: "\n").contains(where: { !indexed.contains(Data($0.utf8)) })
            else { return false }
            let body = preservingLines(of: prior, after: reading.text)
            let content = try contentID(db, segment: segment, observation: reading)
            try db.execute(
                sql: "UPDATE text_observations SET body=?, text_content_id=?, published_seq=? WHERE id=?",
                arguments: [body, content, try nextSequence(db), id])
            let previous: Int64 = old["text_content_id"]
            try db.execute(
                sql: """
                    DELETE FROM text_contents WHERE id=? AND NOT EXISTS
                        (SELECT 1 FROM text_observations WHERE text_content_id=?)
                    """, arguments: [previous, previous])
        } else {
            try insert(db, segment: segment, frameID: frameID, observation: reading)
        }
        // Updating an observation invalidates derived vectors. Rebuild only
        // this frame's compact vector, using the same path as the app indexer.
        let text = try String.fetchAll(
            db, sql: "SELECT substr(body,1,1200) FROM text_observations WHERE id IN (?,?) ORDER BY id",
            arguments: [4 * frameID, 4 * frameID + 2]
        ).joined(separator: "\n")
        upsertSemanticVector(in: db, kind: "frame", itemID: frameID, capturedAtMS: timeMS, text: text)
        return true
    }

    package static func upsertSemanticVector(
        in db: Database, kind: String, itemID: Int64, capturedAtMS: Int64, text: String
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return }
        let snippet = String(trimmed.prefix(320))
        let blob = SemanticVectorCodec.encode(CrossLingualEmbedder.embed(String(trimmed.prefix(1200))))
        try? db.execute(
            sql: """
                INSERT INTO semantic_vectors(item_kind, item_id, captured_at_ms, model, dim, vector_blob, snippet)
                VALUES(?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(item_kind, item_id, model) DO UPDATE SET
                    captured_at_ms = excluded.captured_at_ms,
                    vector_blob = excluded.vector_blob,
                    snippet = excluded.snippet
                """,
            arguments: [
                kind, itemID, capturedAtMS, CrossLingualEmbedder.modelID, CrossLingualEmbedder.dimension,
                blob, snippet,
            ])
    }
}
