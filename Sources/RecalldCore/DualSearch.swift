import Foundation
import GRDB
import SQLite3

private enum LiteralQuery {
    // FTS5 treats each quote as syntax even when a combining mark follows it.
    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
    }

    /// A subset of the literal's trigrams suffices. The caller verifies the whole string.
    static func trigrams(_ term: String) -> String {
        let scalars = Array(term.unicodeScalars.prefix(34))
        let grams = (0..<(scalars.count - 2)).map {
            quote(String(String.UnicodeScalarView(scalars[$0...($0 + 2)])))
        }
        return "(" + grams.joined(separator: " AND ") + ")"
    }
}

extension SearchService {
    static let personScreenLimit = 60
    private static let sparseLimit = 512

    /// Necessary conditions for LIKE, never sufficient ones. A wildcard or a short
    /// alternative must not eliminate a true hit from any branch of the disjunction.
    private static func mentionMatch(_ needles: [String]) -> String? {
        var groups: [String] = []
        for needle in needles {
            // LIKE matches the supplied scalar sequence. Do not normalize away a mixed form.
            guard needle.utf8.count <= 8192,
                let literal = needle.unicodeScalars.split(whereSeparator: { $0 == "%" || $0 == "_" })
                    .max(by: { $0.count < $1.count }), literal.count >= 3
            else { return nil }
            groups.append(LiteralQuery.trigrams(String(String.UnicodeScalarView(literal))))
        }
        return groups.isEmpty ? nil : groups.joined(separator: " OR ")
    }

    static func sparseScreenIDs(_ db: Database, needles: [String]) throws -> [Int64]? {
        guard let match = mentionMatch(needles) else { return nil }
        // A 0.1% match rate still leaves hundreds of hits on a long archive.
        // Stop after one extra row to bound the overhead of dense terms.
        let ids = try Int64.fetchAll(
            db, sql: "SELECT rowid FROM text_literal_fts WHERE text_literal_fts MATCH ? LIMIT ?",
            arguments: [match, sparseLimit + 1])
        return ids.count <= sparseLimit ? ids : nil
    }

    static func sparsePersonIDs(_ db: Database, person: String, filter: Filter, scoped: Bool) throws -> [Int64]? {
        guard let match = mentionMatch([person]) else { return nil }
        let count =
            try Int.fetchOne(
                db,
                sql: """
                    SELECT count(*) FROM (
                        SELECT rowid FROM text_literal_fts WHERE text_literal_fts MATCH ? LIMIT ?
                    )
                    """, arguments: [match, sparseLimit + 1]) ?? 0
        guard count <= sparseLimit else { return nil }
        guard count > 0 else { return [] }

        // If every hit fits, defer all filters to the final query. Otherwise apply every
        // predicate before clipping, including LIKE since trigrams can give false positives.
        let clip = count > personScreenLimit
        let f = clip ? filter : Filter()
        guard f.count < db.maximumStatementArgumentCount else { return nil }
        let apps = clip && scoped ? "CROSS JOIN apps a ON a.id=o.app_id" : ""
        // The original ORDER BY has no tiebreaker. A tied group in the first 60
        // (even across the cutoff) must use the original scan to retain its order.
        let ids = try Int64?.fetchAll(
            db,
            sql: """
                SELECT CASE WHEN count(*)=1 THEN min(o.id) END
                FROM text_literal_fts CROSS JOIN text_observations o ON o.id=text_literal_fts.rowid
                \(apps)
                WHERE \(f.sql) AND text_literal_fts MATCH ?
                GROUP BY o.captured_at_ms ORDER BY o.captured_at_ms DESC LIMIT \(personScreenLimit)
                """, arguments: f.arguments + [match])
        guard !ids.contains(nil) else { return nil }
        return ids.compactMap { $0 }
    }
}

private struct Query {
    let terms: [[String]]
    let folded: Bool
    let words: Bool
    let ranked: Bool
    let match: String
    let short: Bool

    init(_ args: Object) throws {
        guard let text = args["query"]?.string else { throw ArchiveError.invalid }
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty, tokens.count <= 64, text.utf8.count <= 8192 else { throw ArchiveError.invalid }
        words = args["mode"] == .string("words")
        ranked = args["order"] == .string("relevance")
        folded = !text.unicodeScalars.contains { $0.properties.isUppercase }
        terms = tokens.map { token in
            let a = token.precomposedStringWithCanonicalMapping
            let b = token.decomposedStringWithCanonicalMapping
            return Array(a.utf8) != Array(b.utf8) ? [a, b] : [a]
        }
        if words {
            match = tokens.enumerated().map { i, t in
                LiteralQuery.quote(t) + (i == tokens.count - 1 ? "*" : "")
            }.joined(separator: " ")
        } else {
            match = terms.compactMap { variants -> String? in
                guard variants.allSatisfy({ $0.unicodeScalars.count >= 3 }) else { return nil }
                let groups = variants.map(LiteralQuery.trigrams)
                return "(" + groups.joined(separator: " OR ") + ")"
            }.joined(separator: " AND ")
        }
        short = match.isEmpty
    }

    func cursor(_ db: Database, _ request: Request, audio: Bool) throws -> RowCursor? {
        let args = request.args
        let sources = args["sources"]?.array?.compactMap(\.string) ?? []
        let codes = TextSource.allCases.filter { sources.contains($0.name) }.map { String($0.rawValue) }
        if audio ? (!sources.contains("audio") || args["url_contains"] != nil) : codes.isEmpty { return nil }
        let snapshot = request.frozen
        let table = audio ? "transcript_chunks" : "text_observations"
        let fts = (audio ? "transcript" : "text") + (words ? "_words_fts" : "_literal_fts")
        let time = audio ? "o.started_at_ms" : "o.captured_at_ms"
        let app = audio ? "m.source_bundle_id" : "a.bundle_id"
        let body = audio ? "o.text" : "o.body"
        let columns = audio ? [body] : [body, "o.window_title", "o.url"]
        var f = request.filter(time: time, app: app)
        var select = ["o.id", "\(time) AS time", "\(body) AS body", "\(app) AS bundle"]
        var from = "\(table) o NOT INDEXED"
        if !short {
            // Drive the join from the FTS rowid iterator, especially for recency LIMITs.
            from = "\(fts) CROSS JOIN \(table) o ON o.id=\(fts).rowid"
            f.clauses.append("\(fts) MATCH \(f.bind(match))")
        }
        f.clauses.append("o.published_seq <= \(f.bind(snapshot.max_published_seq))")
        if audio {
            from += " LEFT JOIN meetings m ON m.id=o.meeting_id LEFT JOIN apps a ON a.bundle_id=m.source_bundle_id"
            f.clauses.append("o.id <= \(f.bind(snapshot.max_audio_id)) AND o.is_final=1")
            select += ["o.meeting_id AS group_id", "o.language", "o.channel", "o.speaker_label"]
        } else {
            from +=
                " CROSS JOIN apps a ON a.id=o.app_id CROSS JOIN frames r ON r.id=o.frame_id LEFT JOIN media_chunks c ON c.id=r.media_chunk_id"
            f.clauses.append(
                "o.frame_id <= \(f.bind(snapshot.max_capture_id)) AND o.source_code IN (\(codes.joined(separator:",")))"
            )
            select += [
                "o.segment_id AS group_id", "o.frame_id", "o.source_code", "o.window_title", "o.url", "o.app_name",
                "c.status IN ('open','finalized','recovered') AS available",
            ]
            if let url = args["url_contains"]?.string { f.clauses.append("instr(o.url,\(f.bind(url)))>0") }
        }
        if let name = args["app_name"]?.string { f.clauses.append("a.name=\(f.bind(name)) COLLATE NOCASE") }
        if let language = args["language"]?.string, language != "any" {
            f.clauses.append(
                audio
                    ? "o.language IN (\(f.bind(language)),'he-en')"
                    : (language == "he" ? "o.body GLOB '*[א-ת]*'" : "o.body GLOB '*[a-zA-Z]*'"))
        }
        let before = audio ? snapshot.audioBefore : snapshot.exclusive_before_id
        let key = short ? "o.id" : "\(fts).rowid"
        if ranked {
            let maximum =
                audio
                ? snapshot.max_audio_id
                : (try Int64.fetchOne(
                    db, sql: "SELECT max(id) FROM text_observations WHERE frame_id <= ?",
                    arguments: [snapshot.max_capture_id]) ?? 0)
            let floor =
                try Int64.fetchOne(
                    db,
                    sql:
                        "SELECT id FROM \(table) WHERE id<=? AND published_seq<=? ORDER BY id DESC LIMIT 1 OFFSET 19999",
                    arguments: [maximum, snapshot.max_published_seq]) ?? 0
            f.clauses.append("\(key) >= \(f.bind(floor))")
            select.append("bm25(\(fts)) AS score")
            if let rank = audio ? snapshot.audioRank : snapshot.visualRank {
                let b = f.bind(rank)
                f.clauses.append("(bm25(\(fts)) > \(b) OR (bm25(\(fts)) = \(b) AND \(key) < \(f.bind(before))))")
            }
        } else {
            f.clauses.append("\(key) < \(f.bind(before))")
        }
        if !words {
            func blob(_ s: String) -> String { "CAST(" + (folded ? "lower(\(s))" : s) + " AS BLOB)" }
            for (i, variants) in terms.enumerated() {
                for (j, variant) in variants.enumerated() {
                    let needle = blob(f.bind(variant))
                    for (k, col) in columns.enumerated() {
                        select.append("instr(\(blob(col)),\(needle))-1 AS hit\(i)_\(j)_\(k)")
                    }
                }
            }
        }
        let order = ranked ? "score ASC,\(key) DESC" : "\(key) DESC"
        return try Row.fetchCursor(
            db, sql: "SELECT \(select.joined(separator:",")) FROM \(from) WHERE \(f.sql) ORDER BY \(order)",
            arguments: f.arguments)
    }

    func hits(_ row: Row, audio: Bool) -> [JSON]? {
        if words { return [] }
        let fields = audio ? ["text"] : ["text", "window_title", "url"]
        var hits: [JSON] = []
        for (i, variants) in terms.enumerated() {
            var first: (Int, Int, Int)?
            for (j, variant) in variants.enumerated() {
                for (k, _) in fields.enumerated() {
                    let offset: Int = row["hit\(i)_\(j)_\(k)"]
                    if offset >= 0 {
                        let hit = (k, offset, variant.utf8.count)
                        if first.map({ hit < $0 }) ?? true { first = hit }
                    }
                }
            }
            guard let (field, start, length) = first else { return nil }
            hits.append(
                .object([
                    "field": .string(fields[field]), "utf8_start": .int(Int64(start)), "utf8_len": .int(Int64(length)),
                ]))
        }
        return hits
    }
}

private struct ScanDeadline {
    let clock: (any Clock)?
    let start: Int64

    init(_ clock: (any Clock)?) {
        self.clock = clock
        start = clock?.monotonicNS ?? Int64(DispatchTime.now().uptimeNanoseconds)
    }

    var expired: Bool {
        let now = clock?.monotonicNS ?? Int64(DispatchTime.now().uptimeNanoseconds)
        return now &- start >= 40_000_000
    }
}

extension SearchService {
    func search(_ db: Database, _ request: Request, _ page: inout Page) throws {
        let query = try Query(request.args)
        let grouped = request.args["group_by"] == .string("segment")
        let deadline = ScanDeadline(clock)
        // Interrupt long SQLite steps as well as checking between rows. The handler's
        // context is borrowed only while the pool's serial connection is checked out.
        try withUnsafePointer(to: deadline) { ptr in
            if query.short {
                unsafe sqlite3_progress_handler(
                    db.sqliteConnection, 1000,
                    { context in
                        guard let context = unsafe context else { return 1 }
                        return unsafe context.assumingMemoryBound(to: ScanDeadline.self).pointee.expired ? 1 : 0
                    }, UnsafeMutableRawPointer(mutating: ptr))
            }
            defer { if query.short { unsafe sqlite3_progress_handler(db.sqliteConnection, 0, nil, nil) } }
            do {
                let visual = try query.cursor(db, request, audio: false)
                let audio = try query.cursor(db, request, audio: true)
                var screen = try visual?.next()
                var sound = try audio?.next()
                while screen != nil || sound != nil {
                    if query.short && deadline.expired {
                        page.timedOut = true
                        page.more = true
                        break
                    }
                    let useAudio: Bool
                    if let screen, let sound {
                        let a: Double = query.ranked ? sound["score"] : 0
                        let b: Double = query.ranked ? screen["score"] : 0
                        useAudio = a != b ? a < b : (sound["time"] as Int64) > (screen["time"] as Int64)
                    } else {
                        useAudio = screen == nil
                    }
                    guard let row = useAudio ? sound : screen else { break }
                    let id: Int64 = row["id"]
                    let group: Int64? = row["group_id"]
                    let seen =
                        group.map { key in
                            if useAudio { return page.snapshot.seenMeetings.contains(key) }
                            return query.ranked
                                ? page.snapshot.rankedSegments.contains(key) : page.snapshot.lastSegment == key
                        } ?? false
                    if !grouped || !seen, let hits = query.hits(row, audio: useAudio) {
                        var item: Object = [
                            "text": .string(row["body"]), "matches": .array(hits),
                            "bundle_id": (row["bundle"] as String?).map(JSON.string) ?? .null,
                            "captured_at_iso": .string(Timestamp.iso(row["time"])),
                        ]
                        if useAudio {
                            item["source"] = .string("audio")
                            item["chunk_id"] = .int(id)
                            item["meeting_id"] = group.map(JSON.int) ?? .null
                            for field in ["language", "channel", "speaker_label"] { item[field] = .string(row[field]) }
                        } else {
                            item["source"] = .string(TextSource(rawValue: row["source_code"])?.name ?? "")
                            item["observation_id"] = .int(id)
                            item["frame_id"] = .int(row["frame_id"])
                            item["segment_id"] = group.map(JSON.int)
                            item["has_screenshot"] = .bool(row["available"] ?? false)
                            for field in ["window_title", "url", "app_name"] { item[field] = .string(row[field]) }
                        }
                        guard
                            try page.append(item, fields: ["text", "window_title", "url", "app_name", "speaker_label"])
                        else { break }
                        if grouped, let group {
                            if useAudio {
                                page.snapshot.seenMeetings.insert(group)
                            } else if query.ranked {
                                page.snapshot.rankedSegments.insert(group)
                            } else {
                                page.snapshot.lastSegment = group
                            }
                        }
                    }
                    if useAudio {
                        page.snapshot.audioBefore = id
                        if query.ranked { page.snapshot.audioRank = row["score"] }
                        sound = try audio?.next()
                    } else {
                        page.snapshot.exclusive_before_id = id
                        if query.ranked { page.snapshot.visualRank = row["score"] }
                        screen = try visual?.next()
                    }
                }
            } catch let e as DatabaseError where query.short && e.resultCode == .SQLITE_INTERRUPT {
                page.timedOut = true
                page.more = true
            }
        }
    }
}
