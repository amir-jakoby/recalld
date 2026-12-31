import CryptoKit
import Foundation
import GRDB

/// Shared by the writer's transaction guard and the reader selecting the matching excerpt.
package enum NeuralSourceRevision {
    package static func digest(kind: String, itemID: Int64, publishedSeq: Int64, content: String) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data("\(kind)|\(itemID)|\(publishedSeq)|".utf8))
        hasher.update(data: Data(content.utf8))
        return Data(hasher.finalize())
    }
}

extension SearchService {
    private static let rrfK: Double = 60.0
    private static let rrfDepth: Int = 50
    private static let maxNeuralRowsScanned: Int = 25_000

    private struct ItemKey: Hashable {
        let kind: String
        let id: Int64
    }

    private struct DenseHit {
        let key: ItemKey
        let capturedAtMS: Int64
        let cosine: Float
    }

    /// Executes authorized hybrid dense (`neural_windows`) + raw FTS5 lexical RRF search.
    /// Returns `true` when the neural path served the request, or `false` on page 1 when the
    /// neural generation is unavailable/empty or query embedding fails (allowing clean v1 fallback).
    /// When `pinnedCursor == true`, any generation unavailability or query embed failure throws
    /// `ArchiveError.expired` so pagination never mixes rankings across models.
    @discardableResult
    func runNeuralHybridSearch(
        _ db: Database, _ request: Request, _ page: inout Page,
        neural: NeuralQueryEmbedder, query: String, pinnedCursor: Bool
    ) throws -> Bool {
        guard try db.tableExists("neural_windows") else {
            if pinnedCursor { throw ArchiveError.expired }
            return false
        }
        let hasRows =
            try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM neural_windows WHERE generation = ? AND indexed_seq <= ? LIMIT 1",
                arguments: [neural.generation, request.frozen.max_published_seq]) != nil
        guard hasRows else {
            if pinnedCursor { throw ArchiveError.expired }
            return false
        }

        let queryVec: [Float]
        do {
            queryVec = try neural.embedQuery(query)
        } catch {
            if pinnedCursor { throw ArchiveError.expired }
            return false
        }
        guard queryVec.count == neural.dimension else {
            if pinnedCursor { throw ArchiveError.expired }
            return false
        }

        page.snapshot.neural_generation = neural.generation

        // 1. Authorized dense retrieval over `neural_windows` (max window cosine per (kind, item_id)).
        let denseTop = try denseNeuralCandidates(db, request, neural: neural, queryVec: queryVec)

        // 2. Direct raw lexical retrieval (FTS5 words + trigram + authorized briefs) WITHOUT
        //    routing through `Page.append` so `max_chars` never truncates the RRF candidate pool.
        let lexicalTop = try rawLexicalCandidates(db, request, query: query)

        // 3. Reciprocal Rank Fusion (k = 60, depth = 50) with single-channel brief normalization
        //    so a #1 cross-lingual dense brief is never outranked by a weak #50 two-channel frame.
        var denseRankByKey: [ItemKey: (rank: Int, cosine: Float, time: Int64)] = [:]
        for (idx, hit) in denseTop.enumerated() {
            denseRankByKey[hit.key] = (rank: idx + 1, cosine: hit.cosine, time: hit.capturedAtMS)
        }
        var lexRankByKey: [ItemKey: (rank: Int, time: Int64)] = [:]
        for (idx, hit) in lexicalTop.enumerated() {
            lexRankByKey[hit.key] = (rank: idx + 1, time: hit.time)
        }

        var allKeys = Set<ItemKey>(denseRankByKey.keys)
        allKeys.formUnion(lexRankByKey.keys)

        struct FusedEntry {
            let key: ItemKey
            let rrf: Double
            let displayScore: Double
            let time: Int64
        }

        let maxPossibleRRF = 2.0 / (Self.rrfK + 1.0)
        var fused: [FusedEntry] = []
        fused.reserveCapacity(allKeys.count)
        for key in allKeys {
            let d = denseRankByKey[key]
            let l = lexRankByKey[key]
            var rrf = 0.0
            if let d { rrf += 1.0 / (Self.rrfK + Double(d.rank)) }
            if let l { rrf += 1.0 / (Self.rrfK + Double(l.rank)) }
            // Single-channel brief normalization when a brief matches strongly via cross-lingual dense
            // embeddings with zero lexical overlap (since briefs have no FTS5 virtual table).
            if key.kind == "brief", let d, l == nil, d.cosine >= 0.42 {
                rrf *= 1.85
            }
            let normRRF = min(1.0, rrf / maxPossibleRRF)
            // Blend normalized RRF with dense cosine for an intuitive (0, 1] confidence score.
            let displayScore = d.map { min(1.0, max(0.0, 0.55 * Double($0.cosine) + 0.45 * normRRF)) } ?? normRRF
            let time = d?.time ?? l?.time ?? 0
            fused.append(FusedEntry(key: key, rrf: rrf, displayScore: displayScore, time: time))
        }

        fused.sort { a, b in
            if abs(a.rrf - b.rrf) > 1e-9 { return a.rrf > b.rrf }
            if a.time != b.time { return a.time > b.time }
            if a.key.kind != b.key.kind { return a.key.kind < b.key.kind }
            return a.key.id > b.key.id
        }

        // 4. Materialize authorized live items with segment deduplication for frames and centered excerpts.
        let queryAnalysis = CrossLingualEmbedder.analyze(query)
        var seenSegments = Set<Int64>()
        var seenSnippets = Set<String>()
        var materialized: [Object] = []
        materialized.reserveCapacity(min(fused.count, Self.rrfDepth))

        for entry in fused {
            guard
                let item = try materializeHybridItem(
                    db, request: request, key: entry.key, score: entry.displayScore,
                    denseGeneration: denseRankByKey[entry.key] == nil ? nil : neural.generation,
                    queryAnalysis: queryAnalysis, seenSegments: &seenSegments, seenSnippets: &seenSnippets)
            else { continue }
            materialized.append(item)
        }

        for item in materialized.dropFirst(request.frozen.position) {
            if try !page.append(item, fields: ["excerpt", "title", "window_title", "url"]) { break }
        }
        return true
    }

    /// Scans authorized `neural_windows` rows for `neural.generation`, takes the max cosine across
    /// windows per `(item_kind, item_id)`, and returns the top `rrfDepth` live candidates.
    private func denseNeuralCandidates(
        _ db: Database, _ request: Request, neural: NeuralQueryEmbedder, queryVec: [Float]
    ) throws -> [DenseHit] {
        let rows = try authorizedNeuralWindowRows(db, request, generation: neural.generation, dim: neural.dimension)
        var bestByItem: [ItemKey: (cosine: Float, time: Int64)] = [:]
        bestByItem.reserveCapacity(min(rows.count, 1024))

        for row in rows {
            guard let blob = row[3] as Data?, let cos = neural.dotProduct(queryVec, blob), cos.isFinite else {
                continue
            }
            guard cos >= 0.15 else { continue }
            let key = ItemKey(kind: row[0], id: row[1])
            let time: Int64 = row[2]
            if let existing = bestByItem[key] {
                if cos > existing.cosine { bestByItem[key] = (cos, time) }
            } else {
                bestByItem[key] = (cos, time)
            }
        }

        let sorted = bestByItem.map { DenseHit(key: $0.key, capturedAtMS: $0.value.time, cosine: $0.value.cosine) }
            .sorted { a, b in
                if abs(a.cosine - b.cosine) > 1e-6 { return a.cosine > b.cosine }
                if a.capturedAtMS != b.capturedAtMS { return a.capturedAtMS > b.capturedAtMS }
                return a.key.id > b.key.id
            }

        let filters = QueryFilters(request.args)
        var liveTop: [DenseHit] = []
        liveTop.reserveCapacity(Self.rrfDepth)
        for hit in sorted {
            guard
                try Self.semanticSourceIsLive(
                    db, kind: hit.key.kind, id: hit.key.id, snapshot: request.frozen, filters: filters)
            else { continue }
            liveTop.append(hit)
            if liveTop.count >= Self.rrfDepth { break }
        }
        return liveTop
    }

    /// Fetches only authorized `(item_kind, item_id, captured_at_ms, vec_q8)` rows for `generation`.
    /// When unscoped, scans clustered `neural_windows` directly (zero multi-table JOIN overhead).
    /// When app-scoped (`scope.apps` or `bundle_id`), drives from authorized app/meeting owners so
    /// unauthorized rows are never read or scored.
    private func authorizedNeuralWindowRows(
        _ db: Database, _ request: Request, generation: String, dim: Int
    ) throws -> [Row] {
        let filters = QueryFilters(request.args)
        guard filters.includeScreens || filters.includeAudio else { return [] }
        var allowedBundles: [String]? = request.scope.apps
        if let requestedBundle = request.args["bundle_id"]?.string {
            if let scoped = allowedBundles {
                allowedBundles = scoped.contains(requestedBundle) ? [requestedBundle] : []
            } else {
                allowedBundles = [requestedBundle]
            }
        }

        var baseFilter = Filter()
        baseFilter.clauses.append("w.generation = \(baseFilter.bind(generation))")
        baseFilter.clauses.append("w.dim = \(baseFilter.bind(dim))")
        baseFilter.clauses.append("w.indexed_seq <= \(baseFilter.bind(request.frozen.max_published_seq))")
        if request.start != .min { baseFilter.clauses.append("w.captured_at_ms >= \(baseFilter.bind(request.start))") }
        if request.end != .max { baseFilter.clauses.append("w.captured_at_ms < \(baseFilter.bind(request.end))") }
        if let kinds = filters.allowedVectorKindsSQL {
            baseFilter.clauses.append("w.item_kind IN (\(kinds))")
        }

        guard let bundles = allowedBundles else {
            if filters.isFiltered {
                var branches: [String] = []
                if filters.includeScreens {
                    var inner = [
                        "o.frame_id = w.item_id",
                        "o.published_seq <= \(baseFilter.bind(request.frozen.max_published_seq))",
                    ]
                    if !filters.hasAllScreenSources {
                        inner.append("o.source_code IN (\(filters.screenSourceListSQL))")
                    }
                    if let glob = filters.scriptGlobSQL { inner.append("o.body GLOB \(glob)") }
                    branches.append(
                        "(w.item_kind = 'frame' AND EXISTS (SELECT 1 FROM text_observations o WHERE \(inner.joined(separator: " AND "))))"
                    )
                }
                if filters.includeAudio {
                    var tInner = [
                        "t.id = w.item_id", "t.is_final = 1",
                        "t.published_seq <= \(baseFilter.bind(request.frozen.max_published_seq))",
                    ]
                    if filters.isLanguageFiltered {
                        tInner.append("t.language IN (\(baseFilter.bind(filters.language)),'he-en')")
                    }
                    branches.append(
                        "(w.item_kind = 'transcript' AND EXISTS (SELECT 1 FROM transcript_chunks t WHERE \(tInner.joined(separator: " AND "))))"
                    )
                    var bInner = ["b.meeting_id = w.item_id", "m.brief_status = 'done'"]
                    if let briefClause = filters.briefLanguageClause(alias: "b") { bInner.append(briefClause) }
                    branches.append(
                        "(w.item_kind = 'brief' AND EXISTS (SELECT 1 FROM meeting_briefs b JOIN meetings m ON m.id = b.meeting_id WHERE \(bInner.joined(separator: " AND "))))"
                    )
                }
                baseFilter.clauses.append("(\(branches.joined(separator: " OR ")))")
            }
            return try Row.fetchAll(
                db,
                sql: """
                    SELECT w.item_kind, w.item_id, w.captured_at_ms, w.vec_q8
                    FROM neural_windows w
                    WHERE \(baseFilter.sql)
                    ORDER BY w.captured_at_ms DESC
                    LIMIT \(Self.maxNeuralRowsScanned)
                    """, arguments: baseFilter.arguments)
        }
        guard !bundles.isEmpty else { return [] }

        // Owner-driven authorized scan across enabled item kinds.
        var scoped = baseFilter
        var unions: [String] = []
        if filters.includeScreens {
            let frameBundles = bundles.map { scoped.bind($0) }.joined(separator: ",")
            var extra = ""
            if filters.isFiltered {
                var inner = [
                    "o.frame_id = f.id",
                    "o.published_seq <= \(scoped.bind(request.frozen.max_published_seq))",
                ]
                if !filters.hasAllScreenSources { inner.append("o.source_code IN (\(filters.screenSourceListSQL))") }
                if let glob = filters.scriptGlobSQL { inner.append("o.body GLOB \(glob)") }
                extra = " AND EXISTS (SELECT 1 FROM text_observations o WHERE \(inner.joined(separator: " AND ")))"
            }
            unions.append(
                """
                SELECT w.item_kind, w.item_id, w.captured_at_ms, w.vec_q8
                FROM apps a
                JOIN segments s ON s.app_id = a.id
                JOIN frames f ON f.segment_id = s.id
                JOIN neural_windows w ON w.generation = ?1 AND w.item_kind = 'frame' AND w.item_id = f.id
                WHERE a.bundle_id IN (\(frameBundles)) AND \(baseFilter.sql)\(extra)
                """)
        }
        if filters.includeAudio {
            let transcriptBundles = bundles.map { scoped.bind($0) }.joined(separator: ",")
            var tExtra = ""
            if filters.isLanguageFiltered {
                tExtra = " AND t.language IN (\(scoped.bind(filters.language)),'he-en')"
            }
            unions.append(
                """
                SELECT w.item_kind, w.item_id, w.captured_at_ms, w.vec_q8
                FROM meetings m
                JOIN transcript_chunks t ON t.meeting_id = m.id
                JOIN neural_windows w ON w.generation = ?1 AND w.item_kind = 'transcript' AND w.item_id = t.id
                WHERE m.source_bundle_id IN (\(transcriptBundles)) AND \(baseFilter.sql)\(tExtra)
                """)
            let briefBundles = bundles.map { scoped.bind($0) }.joined(separator: ",")
            var bExtra = ""
            if let briefClause = filters.briefLanguageClause(alias: "b") {
                bExtra = " AND EXISTS (SELECT 1 FROM meeting_briefs b WHERE b.meeting_id = m.id AND \(briefClause))"
            }
            unions.append(
                """
                SELECT w.item_kind, w.item_id, w.captured_at_ms, w.vec_q8
                FROM meetings m
                JOIN neural_windows w ON w.generation = ?1 AND w.item_kind = 'brief' AND w.item_id = m.id
                WHERE m.source_bundle_id IN (\(briefBundles)) AND \(baseFilter.sql)\(bExtra)
                """)
        }
        guard !unions.isEmpty else { return [] }
        return try Row.fetchAll(
            db,
            sql: """
                \(unions.joined(separator: "\nUNION ALL\n"))
                ORDER BY captured_at_ms DESC
                LIMIT \(Self.maxNeuralRowsScanned)
                """, arguments: scoped.arguments)
    }

    /// Collects up to `rrfDepth` authorized lexical hits directly from FTS5 (`words` + `trigram`)
    /// and finalized `meeting_briefs`, completely bypassing `Page.append` so `max_chars` never
    /// truncates RRF inputs.
    private func rawLexicalCandidates(
        _ db: Database, _ request: Request, query: String
    ) throws -> [(key: ItemKey, time: Int64)] {
        let filters = QueryFilters(request.args)
        let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return [] }

        func quoteFTS(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
        }
        let wordsMatch = tokens.prefix(16).enumerated().map { idx, tok in
            quoteFTS(tok) + (idx == min(tokens.count, 16) - 1 ? "*" : "")
        }.joined(separator: " ")

        struct LexHit {
            let key: ItemKey
            let rankScore: Double  // higher is better
            let time: Int64
        }
        var bestByKey: [ItemKey: LexHit] = [:]
        func record(_ key: ItemKey, score: Double, time: Int64) {
            if let existing = bestByKey[key], existing.rankScore >= score { return }
            bestByKey[key] = LexHit(key: key, rankScore: score, time: time)
        }

        if filters.includeScreens {
            // A. Screen words FTS (BM25; more negative bm25() is a stronger match).
            var sf = request.filter(time: "o.captured_at_ms", app: "a.bundle_id")
            sf.clauses.append("o.frame_id <= \(sf.bind(request.frozen.max_capture_id))")
            sf.clauses.append("o.published_seq <= \(sf.bind(request.frozen.max_published_seq))")
            filters.applyScreen(to: &sf, alias: "o")
            let wordsBind = sf.bind(wordsMatch)
            if let rows = try? Row.fetchAll(
                db,
                sql: """
                    SELECT o.frame_id, o.captured_at_ms, bm25(text_words_fts) AS rank
                    FROM text_words_fts
                    JOIN text_observations o ON o.id = text_words_fts.rowid
                    JOIN apps a ON a.id = o.app_id
                    WHERE text_words_fts MATCH \(wordsBind) AND \(sf.sql)
                    ORDER BY rank ASC, o.id DESC
                    LIMIT \(Self.rrfDepth)
                    """, arguments: sf.arguments)
            {
                for (idx, row) in rows.enumerated() {
                    let key = ItemKey(kind: "frame", id: row["frame_id"])
                    record(key, score: 100.0 - Double(idx), time: row["captured_at_ms"])
                }
            }

            // B. Screen literal trigram FTS (exact tokens / error codes / Hebrew stems).
            let trigramTerms = tokens.filter { $0.unicodeScalars.count >= 3 }.prefix(4)
            for term in trigramTerms {
                let scalars = Array(term.unicodeScalars.prefix(34))
                let grams = (0..<(scalars.count - 2)).map { i in
                    quoteFTS(String(String.UnicodeScalarView(scalars[i...(i + 2)])))
                }
                let triMatch = "(" + grams.joined(separator: " AND ") + ")"
                var lf = request.filter(time: "o.captured_at_ms", app: "a.bundle_id")
                lf.clauses.append("o.frame_id <= \(lf.bind(request.frozen.max_capture_id))")
                lf.clauses.append("o.published_seq <= \(lf.bind(request.frozen.max_published_seq))")
                filters.applyScreen(to: &lf, alias: "o")
                let triBind = lf.bind(triMatch)
                if let rows = try? Row.fetchAll(
                    db,
                    sql: """
                        SELECT o.frame_id, o.captured_at_ms
                        FROM text_literal_fts
                        JOIN text_observations o ON o.id = text_literal_fts.rowid
                        JOIN apps a ON a.id = o.app_id
                        WHERE text_literal_fts MATCH \(triBind) AND \(lf.sql)
                        ORDER BY o.captured_at_ms DESC, o.id DESC
                        LIMIT 25
                        """, arguments: lf.arguments)
                {
                    for (idx, row) in rows.enumerated() {
                        let key = ItemKey(kind: "frame", id: row["frame_id"])
                        record(key, score: 85.0 - Double(idx), time: row["captured_at_ms"])
                    }
                }
            }
        }

        if filters.includeAudio {
            // C. Transcript words FTS (finalized chunks only).
            var tf = request.filter(time: "t.started_at_ms", app: "m.source_bundle_id")
            tf.clauses.append("t.id <= \(tf.bind(request.frozen.max_audio_id))")
            tf.clauses.append("t.is_final = 1 AND t.published_seq <= \(tf.bind(request.frozen.max_published_seq))")
            filters.applyTranscript(to: &tf, alias: "t")
            let tWordsBind = tf.bind(wordsMatch)
            if let rows = try? Row.fetchAll(
                db,
                sql: """
                    SELECT t.id, t.started_at_ms, bm25(transcript_words_fts) AS rank
                    FROM transcript_words_fts
                    JOIN transcript_chunks t ON t.id = transcript_words_fts.rowid
                    LEFT JOIN meetings m ON m.id = t.meeting_id
                    WHERE transcript_words_fts MATCH \(tWordsBind) AND \(tf.sql)
                    ORDER BY rank ASC, t.id DESC
                    LIMIT \(Self.rrfDepth)
                    """, arguments: tf.arguments)
            {
                for (idx, row) in rows.enumerated() {
                    let key = ItemKey(kind: "transcript", id: row["id"])
                    record(key, score: 100.0 - Double(idx), time: row["started_at_ms"])
                }
            }

            // D. Authorized finalized meeting briefs lexical matching (keeps briefs in two-channel RRF).
            let loweredTokens = tokens.map { $0.lowercased() }.filter { $0.count >= 2 }
            if !loweredTokens.isEmpty {
                var bf = request.filter(time: "m.started_at_ms", app: "m.source_bundle_id")
                bf.clauses.append("m.id <= \(bf.bind(request.frozen.max_meeting_id))")
                bf.clauses.append("m.brief_status = 'done'")
                filters.applyBrief(to: &bf, alias: "b")
                if let rows = try? Row.fetchAll(
                    db,
                    sql: """
                        SELECT b.meeting_id, m.started_at_ms, b.summary, b.decisions_json, b.action_items_json
                        FROM meeting_briefs b
                        JOIN meetings m ON m.id = b.meeting_id
                        WHERE \(bf.sql)
                        ORDER BY m.started_at_ms DESC
                        LIMIT 200
                        """, arguments: bf.arguments)
                {
                    for row in rows {
                        let combined =
                            ((row["summary"] as String? ?? "") + " "
                            + (row["decisions_json"] as String? ?? "") + " "
                            + (row["action_items_json"] as String? ?? "")).lowercased()
                        var hits = 0
                        for tok in loweredTokens where combined.contains(tok) { hits += 1 }
                        if hits > 0 {
                            let frac = Double(hits) / Double(loweredTokens.count)
                            let key = ItemKey(kind: "brief", id: row["meeting_id"])
                            record(key, score: 70.0 + frac * 30.0, time: row["started_at_ms"])
                        }
                    }
                }
            }
        }

        return bestByKey.values.sorted { a, b in
            if abs(a.rankScore - b.rankScore) > 1e-9 { return a.rankScore > b.rankScore }
            if a.time != b.time { return a.time > b.time }
            return a.key.id > b.key.id
        }
        .prefix(Self.rrfDepth)
        .map { ($0.key, $0.time) }
    }

    private func materializeHybridItem(
        _ db: Database, request: Request, key: ItemKey, score: Double, denseGeneration: String?,
        queryAnalysis: CrossLingualEmbedder.QueryAnalysis,
        seenSegments: inout Set<Int64>, seenSnippets: inout Set<String>
    ) throws -> Object? {
        let filters = QueryFilters(request.args)
        let roundedScore = (score * 1000.0).rounded() / 1000.0
        switch key.kind {
        case "frame":
            guard filters.includeScreens else { return nil }
            var f = Filter()
            f.clauses.append("o.frame_id = \(f.bind(key.id))")
            f.clauses.append("o.published_seq <= \(f.bind(request.frozen.max_published_seq))")
            filters.applyScreen(to: &f, alias: "o")
            let choices = try Row.fetchAll(
                db,
                sql: """
                    SELECT o.frame_id, o.segment_id, o.captured_at_ms, o.body, o.published_seq,
                           a.name AS app_name, a.bundle_id, s.window_title, s.url
                    FROM text_observations o
                    JOIN frames r ON r.id = o.frame_id
                    JOIN segments s ON s.id = r.segment_id
                    JOIN apps a ON a.id = o.app_id
                    WHERE \(f.sql)
                    ORDER BY o.source_code ASC, o.id ASC
                    """, arguments: f.arguments)
            guard var row = choices.first else { return nil }
            // At most three authorized sources per frame. For a dense hit, prefer the
            // precise evidence behind its vector over a short or repeated Vision row.
            if choices.count > 1, let denseGeneration,
                let revision = try Data.fetchOne(
                    db,
                    sql: """
                        SELECT source_revision FROM neural_windows
                        WHERE generation = ? AND item_kind = 'frame' AND item_id = ?
                          AND ordinal = 0 AND indexed_seq <= ?
                        """, arguments: [denseGeneration, key.id, request.frozen.max_published_seq])
            {
                row =
                    choices.first { candidate in
                        NeuralSourceRevision.digest(
                            kind: "frame", itemID: key.id, publishedSeq: candidate["published_seq"],
                            content: candidate["body"]) == revision
                    } ?? row
            }
            let segID: Int64 = row["segment_id"]
            guard seenSegments.insert(segID).inserted else { return nil }
            let body: String = row["body"] ?? ""
            let excerpt = CrossLingualEmbedder.centeredExcerpt(
                in: body, primaryTerms: queryAnalysis.tokens, fallbackTerms: queryAnalysis.matchTerms)
            let snipKey = String(excerpt.prefix(96))
            if !snipKey.isEmpty && !seenSnippets.insert(snipKey).inserted { return nil }
            let t: Int64 = row["captured_at_ms"]
            return [
                "kind": .string("frame"),
                "frame_id": .int(key.id),
                "captured_at_iso": .string(Timestamp.iso(t)),
                "score": .double(roundedScore),
                "app_name": .string(row["app_name"] ?? ""),
                "bundle_id": .string(row["bundle_id"] ?? ""),
                "window_title": .string(row["window_title"] ?? ""),
                "url": .string(row["url"] ?? ""),
                "excerpt": .string(excerpt),
            ]

        case "transcript":
            guard filters.includeAudio else { return nil }
            var f = Filter()
            f.clauses.append("t.id = \(f.bind(key.id))")
            f.clauses.append("t.is_final = 1")
            f.clauses.append("t.published_seq <= \(f.bind(request.frozen.max_published_seq))")
            filters.applyTranscript(to: &f, alias: "t")
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT t.id, t.meeting_id, t.started_at_ms, t.speaker_label, t.text, m.title
                        FROM transcript_chunks t
                        LEFT JOIN meetings m ON m.id = t.meeting_id
                        WHERE \(f.sql)
                        """, arguments: f.arguments)
            else { return nil }
            let t: Int64 = row["started_at_ms"]
            return [
                "kind": .string("transcript"),
                "chunk_id": .int(key.id),
                "meeting_id": (row["meeting_id"] as Int64?).map(JSON.int) ?? .null,
                "captured_at_iso": .string(Timestamp.iso(t)),
                "score": .double(roundedScore),
                "speaker_label": .string(row["speaker_label"] ?? ""),
                "title": .string(row["title"] ?? ""),
                "excerpt": .string(row["text"] ?? ""),
            ]

        case "brief":
            guard filters.includeAudio else { return nil }
            var f = Filter()
            f.clauses.append("b.meeting_id = \(f.bind(key.id))")
            f.clauses.append("m.brief_status = 'done'")
            filters.applyBrief(to: &f, alias: "b")
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT b.meeting_id, m.started_at_ms, m.title, b.summary
                        FROM meeting_briefs b
                        JOIN meetings m ON m.id = b.meeting_id
                        WHERE \(f.sql)
                        """, arguments: f.arguments)
            else { return nil }
            let t: Int64 = row["started_at_ms"]
            return [
                "kind": .string("brief"),
                "meeting_id": .int(key.id),
                "captured_at_iso": .string(Timestamp.iso(t)),
                "score": .double(roundedScore),
                "title": .string(row["title"] ?? ""),
                "excerpt": .string(row["summary"] ?? ""),
            ]

        default:
            return nil
        }
    }
}
