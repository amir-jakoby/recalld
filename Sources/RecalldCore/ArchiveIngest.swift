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

    private struct LocatedLine {
        let text: String
        let box: LineBox

        var midY: Int { Int(box.minY) + Int(box.maxY) }
        var height: Int { Int(box.maxY) - Int(box.minY) }

        func covers(_ other: LocatedLine) -> Bool {
            let minX = max(Int(box.minX), Int(other.box.minX))
            let maxX = min(Int(box.maxX), Int(other.box.maxX))
            let minY = max(Int(box.minY), Int(other.box.minY))
            let maxY = min(Int(box.maxY), Int(other.box.maxY))
            guard maxX > minX, maxY > minY else { return false }
            let h1 = height
            let h2 = other.height
            let w2 = Int(other.box.maxX) - Int(other.box.minX)
            guard h1 > 0, h2 > 0, w2 > 0 else { return false }
            return (maxY - minY) * 2 >= min(h1, h2) && (maxX - minX) * 5 >= w2 * 3
        }
    }

    private static func locatedLines(body: String, lines: [LineBox]) -> [LocatedLine] {
        let utf8 = body.utf8
        let count = utf8.count
        return lines.compactMap { box in
            let start = Int(box.start)
            let end = start + Int(box.length)
            guard box.length > 0, end <= count, box.minX < box.maxX, box.minY < box.maxY else { return nil }
            let lo = utf8.index(utf8.startIndex, offsetBy: start)
            let hi = utf8.index(utf8.startIndex, offsetBy: end)
            guard let text = String(utf8[lo..<hi]), !text.isEmpty else { return nil }
            return LocatedLine(text: text, box: box)
        }
    }

    /// Keep all located lines from `preferred`, adding non-overlapping located lines from
    /// `fallback` in reading order. Returns nil when `fallback` adds no uncovered lines.
    private static func mergingLocated(
        source: TextSource, preferred: Observation, fallback: Observation
    ) -> Observation? {
        let kept = locatedLines(body: preferred.text, lines: preferred.lines)
        let extra = locatedLines(body: fallback.text, lines: fallback.lines).filter { candidate in
            !kept.contains { $0.covers(candidate) }
        }
        guard !extra.isEmpty else { return nil }
        let ordered = (kept + extra).sorted {
            ($0.midY, $0.box.minX, $0.box.maxX) < ($1.midY, $1.box.minX, $1.box.maxX)
        }
        var arranged: [LocatedLine] = []
        arranged.reserveCapacity(ordered.count)
        var start = 0
        while start < ordered.count {
            let first = ordered[start]
            var end = start + 1
            while end < ordered.count,
                (ordered[end].midY - first.midY) * 10 < max(first.height, ordered[end].height) * 11
            {
                end += 1
            }
            arranged += ordered[start..<end].sorted { ($0.box.minX, $0.midY) < ($1.box.minX, $1.midY) }
            start = end
        }
        var body = ""
        var boxes: [LineBox] = []
        boxes.reserveCapacity(arranged.count)
        for item in arranged {
            if !body.isEmpty { body.append("\n") }
            let offset = UInt32(body.utf8.count)
            let length = UInt32(item.text.utf8.count)
            body.append(item.text)
            boxes.append(
                LineBox(
                    start: offset, length: length,
                    minX: Double(item.box.minX) / 65535.0, minY: Double(item.box.minY) / 65535.0,
                    maxX: Double(item.box.maxX) / 65535.0, maxY: Double(item.box.maxY) / 65535.0))
        }
        return Observation(source, body, lines: boxes)
    }

    private static func deleteOrphanContent(_ db: Database, id: Int64) throws {
        try db.execute(
            sql: """
                DELETE FROM text_contents WHERE id=? AND NOT EXISTS
                    (SELECT 1 FROM text_observations WHERE text_content_id=?)
                """, arguments: [id, id])
    }

    /// The normal path still does one primary-key probe. When an inspection won
    /// the race, add the rest of the screen without replacing its finer locations.
    /// Returns true when an existing observation was already present for this source.
    @discardableResult
    package static func finishCaptureOCR(_ db: Database, frameID: Int64, observation: Observation) throws -> Bool {
        let id = 4 * frameID + Int64(observation.source.rawValue)
        guard
            let old = try Row.fetchOne(
                db,
                sql: """
                    SELECT o.body, o.text_content_id, o.segment_id, t.body AS content_body, t.layout_blob
                    FROM text_observations o JOIN text_contents t ON t.id=o.text_content_id
                    WHERE o.id=?
                    """, arguments: [id])
        else {
            try publish(db, frameID: frameID, observation: observation)
            return false
        }
        let priorBody: String = old["body"]
        let previousContent: Int64 = old["text_content_id"]
        let segment: Int64 = old["segment_id"]
        let priorContentBody: String = old["content_body"]
        let priorLines = (try? RCL1Codec.decode(old["layout_blob"])) ?? []
        let priorContent = Observation(observation.source, priorContentBody, lines: priorLines)
        let mergedContent = mergingLocated(source: observation.source, preferred: priorContent, fallback: observation)
        let body = preservingLines(of: observation.text, after: priorBody)
        let bodyChanged = body.utf8.count > priorBody.utf8.count
        if let mergedContent {
            let content = try contentID(db, segment: segment, observation: mergedContent)
            if bodyChanged {
                try db.execute(
                    sql: "UPDATE text_observations SET body=?, text_content_id=?, published_seq=? WHERE id=?",
                    arguments: [body, content, try nextSequence(db), id])
            } else {
                try db.execute(
                    sql: "UPDATE text_observations SET text_content_id=? WHERE id=?",
                    arguments: [content, id])
            }
            try deleteOrphanContent(db, id: previousContent)
        } else if bodyChanged {
            try db.execute(
                sql: "UPDATE text_observations SET body=?, published_seq=? WHERE id=?",
                arguments: [body, try nextSequence(db), id])
        }
        return true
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

    /// Historical OCR must respect the current exclusions and retention policy,
    /// both for an inspection and for a surviving frame after a timeline cut.
    package static func indexableSegment(
        _ db: Database, frameID: Int64, timeMS: Int64, now: Int64 = Timestamp.now
    ) throws -> Int64? {
        guard
            let frame = try Row.fetchOne(
                db,
                sql: """
                    SELECT f.segment_id, a.bundle_id, s.window_title, p.max_age_days
                    FROM frames f JOIN segments s ON s.id=f.segment_id JOIN apps a ON a.id=s.app_id
                    LEFT JOIN retention_policies p ON p.tier='text' AND p.enabled=1
                    WHERE f.id=? AND f.captured_at_ms=?
                    """, arguments: [frameID, timeMS])
        else { return nil }
        if let days: Int64 = frame["max_age_days"], (1...3_650_000).contains(days),
            timeMS < now - days * 86_400_000
        {
            return nil
        }
        guard try !CaptureExclusions.load(db).excludes(bundle: frame["bundle_id"], title: frame["window_title"])
        else { return nil }
        return frame["segment_id"]
    }

    /// Only the app writer publishes an inspected region. Never mark an inspection
    /// as a completed capture job or promote a partial reading to a duplicate donor.
    package static func indexScreenText(
        _ db: Database, frameID: Int64, timeMS: Int64, reading: Observation, now: Int64 = Timestamp.now
    ) throws -> Bool {
        guard reading.source != .axLite, !reading.lines.isEmpty, !reading.text.isEmpty,
            let segment = try indexableSegment(db, frameID: frameID, timeMS: timeMS, now: now)
        else { return false }
        let id = 4 * frameID + Int64(reading.source.rawValue)
        let old = try Row.fetchOne(
            db,
            sql: """
                SELECT o.body, o.text_content_id, t.body AS content_body, t.layout_blob
                FROM text_observations o JOIN text_contents t ON t.id=o.text_content_id
                WHERE o.id=?
                """, arguments: [id])
        var textChanged = true
        if let old {
            // Keep the visible text and RCL1 offsets together. Preserve older spellings
            // in the searchable snapshot without displaying duplicate lines on the image.
            let prior: String = old["body"]
            let priorContentBody: String = old["content_body"]
            let priorLines = (try? RCL1Codec.decode(old["layout_blob"])) ?? []
            let priorContent = Observation(reading.source, priorContentBody, lines: priorLines)
            let mergedContent =
                mergingLocated(source: reading.source, preferred: reading, fallback: priorContent) ?? reading
            let indexed = Set(prior.split(separator: "\n").map { Data($0.utf8) })
            let hasNewText = mergedContent.text.split(separator: "\n").contains { !indexed.contains(Data($0.utf8)) }
            let priorContentSet = Set(priorContentBody.split(separator: "\n").map { Data($0.utf8) })
            let readingSet = Set(mergedContent.text.split(separator: "\n").map { Data($0.utf8) })
            let recoversLayout = priorLines.isEmpty && priorContentSet.isSubset(of: readingSet)
            guard hasNewText || recoversLayout else { return false }
            let content = try contentID(db, segment: segment, observation: mergedContent)
            if hasNewText {
                let body = preservingLines(of: prior, after: mergedContent.text)
                try db.execute(
                    sql: "UPDATE text_observations SET body=?, text_content_id=?, published_seq=? WHERE id=?",
                    arguments: [body, content, try nextSequence(db), id])
            } else {
                textChanged = false
                try db.execute(
                    sql: "UPDATE text_observations SET text_content_id=? WHERE id=?",
                    arguments: [content, id])
            }
            try deleteOrphanContent(db, id: old["text_content_id"])
        } else {
            try insert(db, segment: segment, frameID: frameID, observation: reading)
        }
        if textChanged {
            // Updating an observation invalidates derived vectors. Rebuild only
            // this frame's compact vector, using the same path as the app indexer.
            try upsertFrameSemanticVector(db, frameID: frameID, capturedAtMS: timeMS)
        }
        return true
    }

    package static func upsertFrameSemanticVector(_ db: Database, frameID: Int64, capturedAtMS: Int64) throws {
        let text = try String.fetchAll(
            db, sql: "SELECT substr(body,1,1200) FROM text_observations WHERE id IN (?,?) ORDER BY id",
            arguments: [4 * frameID, 4 * frameID + 2]
        ).joined(separator: "\n")
        upsertSemanticVector(in: db, kind: "frame", itemID: frameID, capturedAtMS: capturedAtMS, text: text)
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
