import Foundation
import GRDB

extension SearchService {
    static func statusTimes(_ db: Database, _ request: Request) throws -> Row? {
        let f = request.filter(time: "r.captured_at_ms", app: "a.bundle_id")
        // Independent extrema permit two index seeks. Keep both authorization joins
        // and use the same numbered parameters in both halves of the statement.
        let source = """
            FROM frames r JOIN segments s ON s.id=r.segment_id JOIN apps a ON a.id=s.app_id WHERE \(f.sql)
            """
        // A bundle filter can drive the join from apps, making one aggregation cheaper.
        if request.scope.apps != nil || request.args["bundle_id"] != nil {
            return try Row.fetchOne(
                db, sql: "SELECT min(r.captured_at_ms) AS first,max(r.captured_at_ms) AS last \(source)",
                arguments: f.arguments)
        }
        return try Row.fetchOne(
            db,
            sql: """
                SELECT (SELECT min(r.captured_at_ms) \(source)) AS first,
                       (SELECT max(r.captured_at_ms) \(source)) AS last
                """, arguments: f.arguments)
    }

    func status(_ db: Database, _ request: Request, _ runtime: Row?) throws -> Object {
        let times = try Self.statusTimes(db, request)
        let age = (runtime?["heartbeat_at_ms"] as Int64?).flatMap {
            $0 <= request.frozen.now ? request.frozen.now - $0 : nil
        }
        let now = Date(timeIntervalSince1970: Double(request.frozen.now) / 1000)
        var storage: Object = [
            "oldest_frame_iso": (times?["first"] as Int64?).map { .string(Timestamp.iso($0)) } ?? .null,
            "newest_frame_iso": (times?["last"] as Int64?).map { .string(Timestamp.iso($0)) } ?? .null,
            "media_budget_bytes": try Int64.fetchOne(
                db, sql: "SELECT max_bytes FROM retention_policies WHERE tier='media'"
            ).map(JSON.int) ?? .null,
        ]
        if scope.apps == nil && scope.since == nil {
            let size = try store.paths.database.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            storage["db_bytes"] = .int(Int64(size))
            storage["media_bytes"] = .int(
                try Int64.fetchOne(
                    db,
                    sql: """
                        SELECT coalesce((SELECT sum(byte_size) FROM media_chunks WHERE status!='pruned'),0)
                          + coalesce((SELECT sum(byte_size) FROM audio_segments WHERE status!='pruned'),0)
                        """) ?? 0)
            storage["thumbs_bytes"] = .int(
                try Int64.fetchOne(db, sql: "SELECT sum(thumb_byte_size) FROM media_chunks WHERE status!='pruned'") ?? 0
            )
        }
        return [
            "daemon_running": .bool(age.map { $0 < 30000 } ?? false),
            "heartbeat_age_ms": age.map(JSON.int) ?? .null, "timezone": .string(TimeZone.current.identifier),
            "now_local": .string(now.ISO8601Format(.init(timeZoneSeparator: .colon, timeZone: .current))),
            "power_profile": .string(runtime?["power_profile"] ?? "unknown"), "storage": .object(storage),
            "capture_state": .object([
                "paused": .bool(runtime?["capture_paused"] ?? true),
                "hw_hevc_available": .bool(runtime?["hw_hevc_available"] ?? false),
                "ocr_queue_depth": .int(runtime?["ocr_queue_depth"] ?? 0),
                "audio_tap_silent_warning": .bool(runtime?["audio_tap_silent_warning"] ?? false),
                "degraded": .bool((runtime?["last_error"] as String?) != nil),
            ]),
        ]
    }

    private func nearest(_ db: Database, _ request: Request, _ time: Int64, seconds: Int64? = nil) throws -> Int64? {
        var f = request.filter(time: "r.captured_at_ms", app: "a.bundle_id")
        f.clauses.append("r.id <= \(f.bind(request.frozen.max_capture_id))")
        if let seconds {
            f.clauses.append("r.captured_at_ms BETWEEN \(f.bind(time-1000*seconds)) AND \(f.bind(time+1000*seconds))")
        }
        let target = f.bind(time)
        let base = """
            SELECT r.id,r.captured_at_ms AS t FROM frames r JOIN segments s ON s.id=r.segment_id
            JOIN apps a ON a.id=s.app_id WHERE \(f.sql)
            """
        return try Int64.fetchOne(
            db,
            sql: """
                SELECT id FROM (
                  SELECT * FROM (\(base) AND r.captured_at_ms <= \(target) ORDER BY r.captured_at_ms DESC LIMIT 1)
                  UNION ALL
                  SELECT * FROM (\(base) AND r.captured_at_ms > \(target) ORDER BY r.captured_at_ms LIMIT 1)
                ) ORDER BY abs(t-\(target)),id DESC LIMIT 1
                """, arguments: f.arguments)
    }

    /// An unrestricted page only needs the first occurrence of each segment.
    /// A frame always has a segment and app via non-null foreign keys. Scan the
    /// time index once, including *all* IDs tied at the boundary, since frame
    /// ID order and segment ID order need not agree after a clock change.
    private static func firstVisits(_ db: Database, _ filter: Filter, count: Int) throws -> Set<Int64>? {
        let frames = try Row.fetchCursor(
            db,
            sql: """
                SELECT r.segment_id,r.captured_at_ms FROM frames r INDEXED BY idx_frames_time_id
                WHERE \(filter.sql) ORDER BY r.captured_at_ms,r.id
                """, arguments: filter.arguments)
        let capacity = min(512, db.maximumStatementArgumentCount - filter.count)
        var ids = Set<Int64>()
        var last: Int64?
        var boundary: Int64?
        while let row = try frames.next() {
            if let boundary, (row[1] as Int64) != boundary { break }
            let id: Int64 = row[0]
            if id == last { continue }
            last = id
            guard ids.insert(id).inserted else { continue }
            // A large timestamp tie can use the same plan as a deep page.
            guard ids.count <= capacity else { return nil }
            if ids.count == count { boundary = row[1] }
        }
        return ids
    }

    static func timelineRows(_ db: Database, _ request: Request, limit: Int) throws -> RowCursor {
        let snap = request.frozen
        var f = request.filter(time: "r.captured_at_ms", app: "a.bundle_id")
        f.clauses.append("r.id<=\(f.bind(snap.max_capture_id))")
        let span = request.end.subtractingReportingOverflow(request.start)
        if span.overflow || span.partialValue > 3_600_000 {
            // Derive every sort key from eligible frames, even after clock jumps
            // or trimming. For deep pages seek once per visit. On shallow pages
            // stop the time scan when enough distinct visits have been found.
            let visible = f.sql
            let visit = "FROM frames r WHERE r.segment_id=s.id AND \(visible)"
            let owners: String
            if snap.position < 200, request.scope.apps == nil, request.args["bundle_id"] == nil,
                let ids = try firstVisits(db, f, count: snap.position + limit + 1)
            {
                owners = "s.id IN (" + ids.map { _ in "?" }.joined(separator: ",") + ")"
                f.arguments += StatementArguments(ids)
            } else {
                // Application predicates reuse the first numbered bindings in the full filter.
                owners = request.appFilter("a.bundle_id").sql
            }
            // Page needs one additional visit to detect continuation. Hydrate
            // only those visits, with the same authorization and frozen cutoff.
            let query = """
                WITH page AS MATERIALIZED (
                    SELECT s.id AS segment_id, (SELECT min(r.captured_at_ms) \(visit)) AS first_ms
                    FROM segments s JOIN apps a ON a.id=s.app_id WHERE \(owners)
                    ORDER BY first_ms NULLS LAST,segment_id LIMIT \(limit + 1) OFFSET \(snap.position)
                )
                SELECT s.id AS segment_id,a.name AS app_name,a.bundle_id,s.window_title,s.url,
                  p.first_ms AS start,(SELECT max(r.captured_at_ms) \(visit)) AS end,
                  (SELECT count(*) \(visit)) AS frame_count,(SELECT max(r.id) \(visit)) AS frame_id
                FROM page p CROSS JOIN segments s ON s.id=p.segment_id CROSS JOIN apps a ON a.id=s.app_id
                WHERE p.first_ms IS NOT NULL ORDER BY start,segment_id
                """
            return try Row.fetchCursor(db, sql: query, arguments: f.arguments)
        }
        let sql = """
            SELECT s.id AS segment_id,a.name AS app_name,a.bundle_id,s.window_title,s.url,
              min(r.captured_at_ms) AS start,max(r.captured_at_ms) AS end,
              count(*) AS frame_count,max(r.id) AS frame_id
            FROM frames r JOIN segments s ON s.id=r.segment_id JOIN apps a ON a.id=s.app_id
            WHERE \(f.sql) GROUP BY s.id ORDER BY start,segment_id
            """
        return try Row.fetchCursor(db, sql: sql + " LIMIT -1 OFFSET \(snap.position)", arguments: f.arguments)
    }

    func list(_ db: Database, _ request: Request, _ page: inout Page) throws {
        let snap = request.frozen
        var f: Filter
        var sql: String
        switch request.tool {
        case .timeline:
            let cursor = try Self.timelineRows(db, request, limit: page.limit)
            return try appendRows(cursor, db, request, &page)
        case .activity:
            f = Filter()
            f.allow("a.bundle_id", request.scope.apps)
            if request.scope.apps == nil {
                let excluded = KnownApps.systemAuthOverlayBundles.map { f.bind($0) }.joined(separator: ",")
                f.clauses.append("a.bundle_id NOT IN (\(excluded))")
            }
            let lower = f.bind(request.start)
            let upper = f.bind(request.end)
            let cutoff = f.bind(snap.max_capture_id)
            // Clip the visit interval, including activity between sparse frames. No out-of-scope
            // frame identifiers or counts are returned by this aggregate.
            sql = """
                WITH visits AS (
                  SELECT a.name AS app_name,a.bundle_id,s.window_title,s.url,
                         max(s.started_at_ms,\(lower)) AS start,min(s.ended_at_ms,\(upper)) AS end
                  FROM segments s JOIN apps a ON a.id=s.app_id
                  WHERE s.started_at_ms < \(upper) AND s.ended_at_ms >= \(lower) AND \(f.sql)
                    AND EXISTS(SELECT 1 FROM frames r WHERE r.segment_id=s.id AND r.id<=\(cutoff))
                ), totals AS (
                  SELECT app_name,bundle_id,sum(end-start) AS duration_ms,count(*) AS visits FROM visits GROUP BY bundle_id
                )
                SELECT *, (SELECT window_title FROM visits v WHERE v.bundle_id=t.bundle_id
                  GROUP BY window_title ORDER BY sum(end-start) DESC,window_title LIMIT 1) AS top_title,
                  (SELECT url FROM visits v WHERE v.bundle_id=t.bundle_id AND url!=''
                  GROUP BY url ORDER BY sum(end-start) DESC,url LIMIT 1) AS top_url
                FROM totals t ORDER BY duration_ms DESC,bundle_id
                """
        case .meetings:
            let hasV10 = (try? db.tableExists("meeting_events")) ?? false
            f = request.filter(time: "m.started_at_ms", app: "m.source_bundle_id")
            f.clauses.append("m.id <= \(f.bind(snap.max_meeting_id))")
            let v10Columns =
                hasV10
                ? """
                m.transcript_state,m.transcript_revision,m.speech_ms,
                coalesce(m.end_reason='interrupted',0) AS interrupted,
                (SELECT count(*) FROM meeting_participants mp WHERE mp.meeting_id=m.id) AS participant_count,
                """
                : ""
            sql = """
                SELECT m.id AS meeting_id,m.title,m.source_bundle_id,m.language_mode,m.started_at_ms AS start,
                m.ended_at_ms AS end,m.ended_at_ms-m.started_at_ms AS duration_ms,
                \(v10Columns)
                (SELECT count(*) FROM transcript_chunks t WHERE t.meeting_id=m.id AND t.is_final=1
                    AND t.published_seq<=\(f.bind(snap.max_published_seq)) AND t.started_at_ms>=\(f.bind(request.start))
                    AND t.started_at_ms<\(f.bind(request.end))) AS chunk_count,
                EXISTS(SELECT 1 FROM audio_segments a WHERE a.meeting_id=m.id AND a.status IN ('open','recovered','finalized')
                    AND a.started_at_ms>=\(f.bind(request.start)) AND a.started_at_ms<\(f.bind(request.end))) AS audio_available
                FROM meetings m WHERE \(f.sql) ORDER BY start DESC,m.id DESC
                """
        case .transcript:
            let hasV10 = (try? db.tableExists("meeting_events")) ?? false
            f = request.filter(time: "t.started_at_ms", app: "m.source_bundle_id")
            if let id = request.args["meeting_id"]?.int {
                guard let m = try Row.fetchOne(db, sql: "SELECT * FROM meetings WHERE id=?", arguments: [id])
                else { throw ArchiveError.missing }
                let mStart: Int64 = m["started_at_ms"]
                let mEnd: Int64 = (m["ended_at_ms"] as Int64?) ?? request.frozen.now
                try request.authorize(time: mStart, app: m["source_bundle_id"])
                if let expectedRev = request.args["if_revision"]?.int {
                    guard hasV10 else { throw ArchiveError.revisionChanged }
                    let currentRev: Int64 = m["transcript_revision"] ?? 0
                    guard currentRev == expectedRev else { throw ArchiveError.revisionChanged }
                }
                f.clauses.append("t.meeting_id=\(f.bind(id))")
                let covStart = max(request.start, mStart)
                let covEnd = min(request.end, max(covStart < .max ? covStart + 1 : .max, mEnd))
                if covStart < covEnd { page.coverageRange = (covStart, covEnd) }
            } else if request.args["if_revision"] != nil {
                throw ArchiveError.invalid
            }
            if let channel = request.args["channel"]?.string, channel != "all" { f.allow("t.channel", [channel]) }
            f.clauses.append("t.published_seq<=\(f.bind(snap.max_published_seq)) AND t.is_final=1")
            let revColumn = hasV10 ? "coalesce(m.transcript_revision, 0) AS transcript_revision," : ""
            sql = """
                SELECT t.id AS chunk_id,t.meeting_id,t.channel,t.speaker_label,t.language,t.engine,
                    t.started_at_ms AS start,t.ended_at_ms AS end,t.text,
                    \(revColumn)
                    m.started_at_ms AS meeting_started_at_ms
                FROM transcript_chunks t LEFT JOIN meetings m ON m.id=t.meeting_id
                WHERE \(f.sql) ORDER BY start,t.id
                """
        default: throw ArchiveError.invalid
        }
        let cursor = try Row.fetchCursor(db, sql: sql + " LIMIT -1 OFFSET \(snap.position)", arguments: f.arguments)
        try appendRows(cursor, db, request, &page)
    }

    private func appendRows(_ cursor: RowCursor, _ db: Database, _ request: Request, _ page: inout Page) throws {
        while let row = try cursor.next() {
            var item: Object = [:]
            for (key, value) in row {
                switch key {
                case "meeting_started_at_ms": continue
                case "start", "end":
                    item[key == "start" ? "started_at_iso" : "ended_at_iso"] =
                        (row[key] as Int64?).map { .string(Timestamp.iso($0)) } ?? .null
                case "audio_available", "interrupted": item[key] = .bool(row[key])
                default:
                    switch value.storage {
                    case .int64(let v): item[key] = .int(v)
                    case .string(let v): item[key] = .string(v)
                    default: item[key] = .null
                    }
                }
            }
            if request.tool == .meetings, let meetingID = item["meeting_id"]?.int {
                item["meeting_url"] = .string(MeetingDeepLink.meetingURL(id: meetingID))
            }
            if request.tool == .transcript {
                let startMS: Int64 = row["start"]
                item["nearest_frame_id"] = try nearest(db, request, startMS).map(JSON.int) ?? .null
                if let meetingID = item["meeting_id"]?.int {
                    let meetingStart: Int64 = (row["meeting_started_at_ms"] as Int64?) ?? startMS
                    let offsetMS = max(0, startMS - meetingStart)
                    item["offset_ms"] = .int(offsetMS)
                    item["moment_url"] = .string(MeetingDeepLink.meetingURL(id: meetingID, offsetMS: offsetMS))
                }
            }
            if try !page.append(
                item,
                fields: ["text", "speaker_label", "title", "window_title", "url", "top_title", "top_url", "app_name"])
            {
                break
            }
        }
    }

    func meetingEvents(_ db: Database, _ request: Request, _ page: inout Page) throws {
        guard try db.tableExists("meeting_events") else {
            throw ArchiveError.unavailable
        }
        let epoch = try MeetingEvents.feedEpochHex(db)
        let floorSeq = try Int64.fetchOne(db, sql: "SELECT floor_seq FROM meeting_feed WHERE id = 1") ?? 0
        let headSeq = try Int64.fetchOne(db, sql: "SELECT coalesce(max(seq), 0) FROM meeting_events") ?? 0
        let scopeFP = try MeetingEvents.scopeFingerprint(request.scope)

        let rawEvents = request.args["events"]?.array?.compactMap(\.string)
        let normalizedEvents: [String]? = rawEvents.map { Array(Set($0)).sorted() }
        let minSpeechMS = request.args["min_speech_ms"]?.int

        func makeCheckpoint(_ seq: Int64) throws -> String {
            try MeetingEventCheckpoint(
                epoch: epoch, seq: seq, scopeFingerprint: scopeFP,
                events: normalizedEvents, minSpeechMS: minSpeechMS
            ).encodeToken()
        }

        let afterArg = request.args["after"]?.string
        let startSeq: Int64
        if let afterArg {
            switch afterArg {
            case "now":
                page.checkpoint = try makeCheckpoint(headSeq)
                return
            case "beginning":
                startSeq = floorSeq
            default:
                let decoded = try MeetingEventCheckpoint.decodeToken(afterArg)
                guard decoded.epoch == epoch,
                    decoded.scopeFingerprint == scopeFP,
                    decoded.events == normalizedEvents,
                    decoded.minSpeechMS == minSpeechMS,
                    decoded.seq >= floorSeq,
                    decoded.seq <= headSeq
                else { throw ArchiveError.expired }
                startSeq = decoded.seq
            }
        } else {
            startSeq = floorSeq
        }

        var f = request.filter(time: "m.started_at_ms", app: "m.source_bundle_id")
        f.clauses.append("e.seq > \(f.bind(startSeq))")
        f.clauses.append("e.seq <= \(f.bind(headSeq))")
        if let normalizedEvents {
            f.allow("e.event", normalizedEvents)
        }
        if let minSpeechMS {
            f.clauses.append("(e.event != 'transcript_ready' OR coalesce(e.speech_ms, 0) >= \(f.bind(minSpeechMS)))")
        }

        let sql = """
            SELECT e.seq, e.meeting_id, e.event, e.revision, e.at_ms, e.speech_ms, e.quality,
                   m.started_at_ms, m.ended_at_ms, coalesce(m.end_reason = 'interrupted', 0) AS interrupted,
                   (SELECT count(*) FROM transcript_chunks t
                    WHERE t.meeting_id = m.id AND t.is_final = 1) AS chunk_count
            FROM meeting_events e
            JOIN meetings m ON m.id = e.meeting_id
            WHERE \(f.sql)
            ORDER BY e.seq ASC
            LIMIT -1 OFFSET \(request.frozen.position)
            """
        let cursor = try Row.fetchCursor(db, sql: sql, arguments: f.arguments)
        var lastDeliveredSeq = startSeq
        while let row = try cursor.next() {
            let seq: Int64 = row["seq"]
            let meetingID: Int64 = row["meeting_id"]
            let eventName: String = row["event"]
            let rev: Int64 = row["revision"]
            let atMS: Int64 = row["at_ms"]
            let startMS: Int64 = row["started_at_ms"]
            let endMS: Int64? = row["ended_at_ms"]
            let durationMS: Int64? = endMS.map { max(0, $0 - startMS) }
            let speechMS: Int64? = row["speech_ms"]
            let quality: String? = row["quality"]
            let interrupted: Bool = row["interrupted"]
            let chunkCount: Int64 = row["chunk_count"]
            let itemCheckpoint = try makeCheckpoint(seq)
            // Never include titles, participant names, or transcript excerpts in event payloads.
            let item: Object = [
                "seq": .int(seq),
                "event": .string(eventName),
                "meeting_id": .int(meetingID),
                "revision": .int(rev),
                "at_iso": .string(Timestamp.iso(atMS)),
                "duration_ms": durationMS.map(JSON.int) ?? .null,
                "speech_ms": speechMS.map(JSON.int) ?? .null,
                "chunk_count": .int(chunkCount),
                "quality": quality.map(JSON.string) ?? .null,
                "interrupted": .bool(interrupted),
                "meeting_url": .string(MeetingDeepLink.meetingURL(id: meetingID)),
                "checkpoint": .string(itemCheckpoint),
            ]
            if try !page.append(item, fields: []) {
                break
            }
            lastDeliveredSeq = seq
        }
        // Only advance past unobserved non-matching tail rows when the listing is NOT truncated.
        let finalSeq = page.more ? lastDeliveredSeq : headSeq
        page.checkpoint = try makeCheckpoint(finalSeq)
    }

    private func frame(_ db: Database, _ request: Request, _ id: Int64) throws -> Row {
        guard
            let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT r.*,a.bundle_id,c.status,c.file_rel_path,c.kind FROM frames r JOIN segments s ON s.id=r.segment_id
                    JOIN apps a ON a.id=s.app_id LEFT JOIN media_chunks c ON c.id=r.media_chunk_id WHERE r.id=?
                    """, arguments: [id])
        else { throw ArchiveError.missing }
        try request.authorize(time: row["captured_at_ms"], app: row["bundle_id"])
        return row
    }

    func context(_ db: Database, _ request: Request, _ page: inout Page) throws {
        let id = request.args["frame_id"]?.int ?? 0
        let anchor = try frame(db, request, id)
        let time: Int64 = anchor["captured_at_ms"]
        let radius = (request.args["window_seconds"]?.int ?? 0) * 1000
        let covStart = max(request.start, time &- radius)
        let covEndUpper = time < .max - radius ? time + radius + 1 : .max
        let covEnd = min(request.end, max(covStart < .max ? covStart + 1 : .max, covEndUpper))
        if covStart < covEnd { page.coverageRange = (covStart, covEnd) }
        var f = request.filter(time: "o.captured_at_ms", app: "a.bundle_id")
        f.clauses.append(
            "o.frame_id<=\(f.bind(request.frozen.max_capture_id)) AND o.published_seq<=\(f.bind(request.frozen.max_published_seq))"
        )
        if radius == 0 {
            f.clauses.append("o.frame_id=\(f.bind(id))")
        } else {
            f.clauses.append("o.captured_at_ms BETWEEN \(f.bind(time-radius)) AND \(f.bind(time+radius))")
        }
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT o.frame_id,o.captured_at_ms,o.source_code,o.body,c.status IN ('open','recovered','finalized') AS available
                FROM text_observations o JOIN apps a ON a.id=o.app_id JOIN frames r ON r.id=o.frame_id
                LEFT JOIN media_chunks c ON c.id=r.media_chunk_id WHERE \(f.sql)
                ORDER BY (o.frame_id=\(f.bind(id))) DESC,o.captured_at_ms,o.id
                """, arguments: f.arguments)
        var lines = [Int: Set<Data>]()
        var index = 0
        while let row = try rows.next() {
            let frameID: Int64 = row["frame_id"]
            let code: Int = row["source_code"]
            let text: String = row["body"]
            let parts = text.components(separatedBy: "\n")
            if frameID == id { lines[code] = Set(parts.map { Data($0.utf8) }) }
            let delta =
                frameID == id
                ? text : parts.filter { lines[code]?.contains(Data($0.utf8)) != true }.joined(separator: "\n")
            if delta.isEmpty && frameID != id { continue }
            defer { index += 1 }
            if index < request.frozen.position { continue }
            let item: Object = [
                "frame_id": .int(frameID), "captured_at_iso": .string(Timestamp.iso(row["captured_at_ms"])),
                "source": .string(TextSource(rawValue: code)?.name ?? ""), "text": .string(delta),
                "is_diff": .bool(frameID != id), "has_screenshot": .bool(row["available"] ?? false),
            ]
            if try !page.append(item, fields: ["text"]) { break }
        }
    }

    func screenshot(_ db: Database, _ request: Request, _ page: inout Page) throws -> ScreenshotRequest {
        guard scope.apps == nil else { throw ArchiveError.denied }
        let args = request.args
        let id: Int64
        if let explicit = args["frame_id"]?.int {
            id = explicit
        } else {
            let t = try Timestamp.parse(args["timestamp_iso"]?.string ?? "")
            try request.authorize(time: t, app: nil)
            guard let found = try nearest(db, request, t, seconds: 5) else { throw ArchiveError.missing }
            id = found
        }
        let row = try frame(db, request, id)
        switch row["status"] as String? {
        case "pruned", "evicting": throw ArchiveError.pruned
        case "open", nil: throw ArchiveError.pending
        case "recovered", "finalized": break
        default: throw ArchiveError.damaged
        }
        guard ["heic_still", "hevc_mov"].contains(row["kind"] as String) else { throw ArchiveError.damaged }
        let capturedAtMS: Int64 = row["captured_at_ms"]
        page.coverageRange = (capturedAtMS, capturedAtMS < .max ? capturedAtMS + 1 : .max)
        page.items = [
            .object(["frame_id": .int(id), "captured_at_iso": .string(Timestamp.iso(capturedAtMS))])
        ]
        return try ScreenshotRequest(
            file: store.paths.mediaFile(row["file_rel_path"]), frameIndex: row["frame_index"] ?? 0,
            ptsNS: row["pts_ns"],
            crop: args["crop"]?.array?.compactMap(\.number) ?? [0, 0, 1, 1],
            maxWidth: Int(args["max_width"]?.int ?? 1280), maxBytes: Int(args["max_bytes"]?.int ?? 524288))
    }
}
