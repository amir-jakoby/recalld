import Foundation
import GRDB

/// Deterministic bilingual (EN + HE) extractive meeting briefer.
/// Used immediately when an on-device LLM brief is not yet generated or unavailable,
/// and also extracts exact URLs, Linear/GitHub ticket IDs, and numbers shown on screen.
public enum ExtractiveMeetingBriefer {
    private static let decisionMarkers = [
        "decided", "decision", "let's go with", "we'll use", "approved", "agreed", "ship it", "moving forward with",
        "החלטנו", "החלטה", "סגור", "נסגור על", "מוסכם", "אישרנו", "נלך על",
    ]
    private static let actionMarkers = [
        "i will ", "i'll ", "action item", "follow up", "todo", "to-do", "will send", "will open", "will check",
        "will fix", "can you ", "please ", "next step", "by tomorrow", "by friday",
        "אטפל", "אשלח", "אבדוק", "אפתח", "נעשה", "משימה", "לטפל ב", "לשלוח", "לבדוק", "דדליין",
    ]

    public static func build(
        meetingID: Int64, title: String?, utterances: [(speaker: String, text: String)],
        onScreenTexts: [String], nowMS: Int64 = Timestamp.now
    ) -> MeetingBriefRecord {
        var decisions: [String] = []
        var actions: [String] = []
        var questions: [String] = []
        var refs: [String] = []
        var seenDecisions: Set<String> = []
        var seenActions: Set<String> = []
        var seenQuestions: Set<String> = []
        var seenRefs: Set<String> = []

        for u in utterances {
            let clean = u.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 4 else { continue }
            let lower = clean.lowercased()
            let attributed = u.speaker.isEmpty ? clean : "\(u.speaker): \(clean)"

            if decisionMarkers.contains(where: { lower.contains($0) }),
                seenDecisions.insert(lower).inserted, decisions.count < 5
            {
                decisions.append(String(attributed.prefix(220)))
            }
            if actionMarkers.contains(where: { lower.contains($0) }),
                seenActions.insert(lower).inserted, actions.count < 6
            {
                actions.append(String(attributed.prefix(220)))
            }
            if (clean.contains("?") || lower.hasPrefix("should we") || lower.hasPrefix("how do")
                || lower.hasPrefix("האם ") || lower.hasPrefix("מה ")),
                seenQuestions.insert(lower).inserted, questions.count < 5
            {
                questions.append(String(attributed.prefix(220)))
            }
            collectRefs(from: clean, into: &refs, seen: &seenRefs)
        }

        for screen in onScreenTexts {
            collectRefs(from: screen, into: &refs, seen: &seenRefs)
        }

        let summary: String
        if utterances.isEmpty {
            summary = title?.isEmpty == false ? "\(title!) — no spoken transcript yet." : "No spoken transcript yet."
        } else {
            let lead = utterances.prefix(3).map { u in
                let t = u.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return u.speaker.isEmpty ? t : "\(u.speaker): \(t)"
            }.joined(separator: " ")
            let prefix = title?.isEmpty == false ? "\(title!) — " : ""
            summary = String((prefix + lead).prefix(320))
        }

        return MeetingBriefRecord(
            meetingID: meetingID,
            summary: summary,
            decisions: decisions,
            actionItems: actions,
            openQuestions: questions,
            linksAndRefs: Array(refs.prefix(8)),
            engine: "extractive_bilingual",
            generatedAtMS: nowMS,
            sourceChunkCount: utterances.count)
    }

    private static func collectRefs(from text: String, into refs: inout [String], seen: inout Set<String>) {
        guard refs.count < 10 else { return }
        for token in text.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ")" || $0 == "(" || $0 == "\"" }
        ) {
            let raw = String(token).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:<>[]'"))
            guard raw.count >= 4 else { continue }
            let isURL = raw.hasPrefix("https://") || raw.hasPrefix("http://")
            let isTicket =
                raw.wholeMatch(of: /[A-Z]{2,8}-[0-9]{1,6}/) != nil
                || raw.wholeMatch(of: /#[0-9]{2,6}/) != nil
            if isURL || isTicket {
                if seen.insert(raw).inserted {
                    refs.append(raw)
                    if refs.count >= 10 { return }
                }
            }
        }
    }
}

extension SearchService {
    static func recentScreenRows(_ db: Database, _ request: Request, cutoff: Int64) throws -> [Row] {
        var sf = Filter()
        sf.allow("a.bundle_id", request.scope.apps)
        sf.clauses.append("o.captured_at_ms >= \(sf.bind(cutoff))")
        sf.clauses.append("o.frame_id <= \(sf.bind(request.frozen.max_capture_id))")
        sf.clauses.append("o.published_seq <= \(sf.bind(request.frozen.max_published_seq))")
        // An unrestricted scan can stop at 120 recent observations. A sparse
        // app scope may never reach 120, so let SQLite start from the owners.
        let access = request.scope.apps == nil ? "INDEXED BY idx_text_obs_time_id" : ""
        return try Row.fetchAll(
            db,
            sql: """
                SELECT o.frame_id, o.captured_at_ms, o.source_code, o.body,
                       a.name AS app_name, a.bundle_id, s.window_title, s.url,
                       r.capture_kind, bc.kind AS bg_kind
                FROM text_observations o \(access)
                JOIN frames r ON r.id = o.frame_id
                JOIN segments s ON s.id = r.segment_id
                JOIN apps a ON a.id = o.app_id
                LEFT JOIN background_captures bc ON bc.frame_id = r.id
                WHERE \(sf.sql)
                ORDER BY o.captured_at_ms DESC, o.source_code ASC, o.id DESC
                LIMIT 120
                """, arguments: sf.arguments)
    }

    func recentContext(_ db: Database, _ request: Request, _ page: inout Page) throws {
        let minutes = request.args["minutes"]?.int ?? 10
        let cutoff = max(request.scope.since ?? .min, request.frozen.now - minutes * 60_000)
        if cutoff < request.frozen.now { page.coverageRange = (cutoff, request.frozen.now) }
        var events: [(time: Int64, item: Object)] = []

        // 1. Recent screen observations (including background call / watched windows), preferring AX verbatim.
        let screenRows = try Self.recentScreenRows(db, request, cutoff: cutoff)
        var seenFrame: Set<Int64> = []
        var seenSegmentText: Set<String> = []
        for row in screenRows {
            let fid: Int64 = row["frame_id"]
            guard seenFrame.insert(fid).inserted else { continue }
            let body: String = row["body"] ?? ""
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let appName: String = row["app_name"] ?? ""
            let dedupKey = "\(appName)|\(trimmed.prefix(120))"
            guard seenSegmentText.insert(dedupKey).inserted else { continue }
            let t: Int64 = row["captured_at_ms"]
            let kind: String = row["bg_kind"] ?? (row["capture_kind"] ?? "display")
            events.append(
                (
                    t,
                    [
                        "kind": .string(kind == "display" ? "screen" : kind),
                        "frame_id": .int(fid),
                        "captured_at_iso": .string(Timestamp.iso(t)),
                        "app_name": .string(appName),
                        "bundle_id": .string(row["bundle_id"] ?? ""),
                        "window_title": .string(row["window_title"] ?? ""),
                        "url": .string(row["url"] ?? ""),
                        "excerpt": .string(String(trimmed.prefix(600))),
                    ]
                ))
        }

        // 2. Recent spoken meeting utterances in the same window.
        var af = Filter()
        af.allow("m.source_bundle_id", request.scope.apps)
        af.clauses.append("t.started_at_ms >= \(af.bind(cutoff))")
        af.clauses.append("t.published_seq <= \(af.bind(request.frozen.max_published_seq))")
        af.clauses.append("t.is_final = 1")
        let audioRows = try Row.fetchAll(
            db,
            sql: """
                SELECT t.id AS chunk_id, t.meeting_id, t.started_at_ms, t.channel,
                       t.speaker_label, t.language, t.text, m.title AS meeting_title
                FROM transcript_chunks t
                LEFT JOIN meetings m ON m.id = t.meeting_id
                WHERE \(af.sql)
                ORDER BY t.started_at_ms DESC, t.id DESC
                LIMIT 60
                """, arguments: af.arguments)
        for row in audioRows {
            let t: Int64 = row["started_at_ms"]
            let speaker: String = row["speaker_label"] ?? (row["channel"] == "mic" ? "Me" : "System")
            events.append(
                (
                    t,
                    [
                        "kind": .string("speech"),
                        "chunk_id": .int(row["chunk_id"]),
                        "meeting_id": (row["meeting_id"] as Int64?).map(JSON.int) ?? .null,
                        "meeting_title": .string(row["meeting_title"] ?? ""),
                        "captured_at_iso": .string(Timestamp.iso(t)),
                        "speaker_label": .string(speaker),
                        "language": .string(row["language"] ?? ""),
                        "excerpt": .string(row["text"] ?? ""),
                    ]
                ))
        }

        events.sort { $0.time > $1.time }
        for entry in events.dropFirst(request.frozen.position) {
            if try !page.append(entry.item, fields: ["excerpt", "window_title", "meeting_title", "url"]) { break }
        }
    }

    func meetingBrief(_ db: Database, _ request: Request, _ page: inout Page) throws {
        let meetingRow: Row?
        if let id = request.args["meeting_id"]?.int {
            meetingRow = try Row.fetchOne(db, sql: "SELECT * FROM meetings WHERE id = ?", arguments: [id])
            guard let meetingRow else { throw ArchiveError.missing }
            try request.authorize(time: meetingRow["started_at_ms"], app: meetingRow["source_bundle_id"])
        } else {
            var f = request.filter(time: "started_at_ms", app: "source_bundle_id")
            f.clauses.append("id <= \(f.bind(request.frozen.max_meeting_id))")
            meetingRow = try Row.fetchOne(
                db,
                sql: "SELECT * FROM meetings WHERE \(f.sql) ORDER BY started_at_ms DESC, id DESC LIMIT 1",
                arguments: f.arguments)
        }
        guard let meeting = meetingRow else { return }
        let meetingID: Int64 = meeting["id"]
        let startMS: Int64 = meeting["started_at_ms"]
        let endMS: Int64 = meeting["ended_at_ms"] ?? request.frozen.now
        let title: String? = meeting["title"]
        let covEnd = max(startMS < .max ? startMS + 1 : .max, endMS)
        page.coverageRange = (startMS, covEnd)

        let hasV10 = (try? db.tableExists("meeting_events")) ?? false
        let participants = try String.fetchAll(
            db,
            sql: """
                SELECT DISTINCT name FROM (
                    SELECT display_name AS name FROM meeting_participants WHERE meeting_id = ?
                    UNION
                    SELECT speaker_label AS name FROM meeting_speakers WHERE meeting_id = ?
                    UNION
                    SELECT speaker_label AS name FROM transcript_chunks
                    WHERE meeting_id = ? AND speaker_label IS NOT NULL AND speaker_label != ''
                ) ORDER BY name
                """, arguments: [meetingID, meetingID, meetingID])

        let peopleRows: [JSON]
        if hasV10 {
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT display_name, email, invited, in_call
                    FROM meeting_participants
                    WHERE meeting_id = ?
                    ORDER BY invited DESC, in_call DESC, display_name ASC
                    """, arguments: [meetingID])
            peopleRows = rows.map { row in
                let email: String? = row["email"]
                let invited: Int = row["invited"] ?? 0
                let inCall: Int = row["in_call"] ?? 0
                return .object([
                    "name": .string(row["display_name"]),
                    "email": email.map(JSON.string) ?? .null,
                    "invited": .bool(invited != 0),
                    "in_call": .bool(inCall != 0),
                ])
            }
        } else {
            let rows = try String.fetchAll(
                db,
                sql: "SELECT display_name FROM meeting_participants WHERE meeting_id = ? ORDER BY display_name ASC",
                arguments: [meetingID])
            peopleRows = rows.map {
                .object([
                    "name": .string($0), "email": .null, "invited": .bool(false), "in_call": .bool(false),
                ])
            }
        }

        let slidesCount =
            try Int64.fetchOne(
                db,
                sql: """
                    SELECT count(*) FROM frames r
                    JOIN background_captures bc ON bc.frame_id = r.id
                    WHERE bc.kind = 'call_window' AND bc.is_slide_keyframe = 1
                      AND r.captured_at_ms BETWEEN ? AND ?
                    """, arguments: [startMS - 5000, endMS + 5000]) ?? 0

        let brief: MeetingBriefRecord
        let briefStatus: String = meeting["brief_status"] ?? "pending"
        if briefStatus == "done", let stored = try MeetingBriefRecord.fetch(from: db, meetingID: meetingID) {
            brief = stored
        } else {
            let chunkRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT channel, speaker_label, text FROM transcript_chunks
                    WHERE meeting_id = ? AND is_final = 1 AND published_seq <= ?
                    ORDER BY started_at_ms, id LIMIT 400
                    """, arguments: [meetingID, request.frozen.max_published_seq])
            let utterances = chunkRows.map { row -> (speaker: String, text: String) in
                let speaker: String = row["speaker_label"] ?? (row["channel"] == "mic" ? "Me" : "System")
                return (speaker, row["text"] ?? "")
            }
            let screenTexts = try String.fetchAll(
                db,
                sql: """
                    SELECT o.body FROM text_observations o
                    JOIN frames r ON r.id = o.frame_id
                    WHERE r.captured_at_ms BETWEEN ? AND ?
                      AND o.published_seq <= ?
                    ORDER BY (r.capture_kind = 'call_window') DESC, o.captured_at_ms DESC
                    LIMIT 40
                    """, arguments: [startMS, endMS, request.frozen.max_published_seq])
            brief = ExtractiveMeetingBriefer.build(
                meetingID: meetingID, title: title, utterances: utterances,
                onScreenTexts: screenTexts, nowMS: request.frozen.now)
        }

        let calendarEventID: String? = meeting["calendar_uid"]
        var item: Object = [
            "meeting_id": .int(meetingID),
            "title": .string(title ?? ""),
            "started_at_iso": .string(Timestamp.iso(startMS)),
            "ended_at_iso": (meeting["ended_at_ms"] as Int64?).map { .string(Timestamp.iso($0)) } ?? .null,
            "calendar_event_id": calendarEventID.map(JSON.string) ?? .null,
            "brief_status": .string(briefStatus),
            "source_chunk_count": .int(Int64(brief.sourceChunkCount)),
            "meeting_url": .string(MeetingDeepLink.meetingURL(id: meetingID)),
            "engine": .string(brief.engine),
            "summary": .string(brief.summary),
            "decisions": .array(brief.decisions.map(JSON.string)),
            "action_items": .array(brief.actionItems.map(JSON.string)),
            "open_questions": .array(brief.openQuestions.map(JSON.string)),
            "links_and_refs": .array(brief.linksAndRefs.map(JSON.string)),
            "participants": .array(participants.map(JSON.string)),
            "people": .array(peopleRows),
            "slides_count": .int(slidesCount),
        ]
        if hasV10 {
            item["transcript_state"] = .string(meeting["transcript_state"] ?? "processing")
            item["transcript_revision"] = .int(meeting["transcript_revision"] ?? 0)
            item["speech_ms"] = .int(meeting["speech_ms"] ?? 0)
        }
        _ = try page.append(item, fields: ["summary", "title"])
    }

    static let errorPatterns: [(label: String, needle: String)] = [
        ("compiler_error", "error["), ("fatal_error", "fatal error:"), ("swift_error", ": error:"),
        ("panic", "panic:"), ("exception", "Exception"), ("traceback", "Traceback (most recent call last)"),
        ("http_5xx", "HTTP/1.1 5"), ("status_5xx", "status 50"), ("k8s_crash", "CrashLoopBackOff"),
        ("k8s_oom", "OOMKilled"), ("sqlite_error", "SQLITE_"), ("segfault", "Segmentation fault"),
        ("test_failed", "Expectation failed"), ("build_failed", "Build failed"),
    ]

    static func mentionRows(_ db: Database, _ request: Request, person: String?) throws -> RowCursor? {
        var f = request.filter(time: "o.captured_at_ms", app: "a.bundle_id")
        f.clauses.append("o.frame_id <= \(f.bind(request.frozen.max_capture_id))")
        f.clauses.append("o.published_seq <= \(f.bind(request.frozen.max_published_seq))")
        let needles = person.map { [$0] } ?? errorPatterns.map(\.needle)
        let like = needles.map { "o.body LIKE \(f.bind("%" + $0 + "%"))" }.joined(separator: " OR ")
        f.clauses.append("(\(like))")
        let candidates: [Int64]?
        if let person {
            let scoped = request.scope.apps != nil || request.args["bundle_id"] != nil
            candidates = try sparsePersonIDs(db, person: person, filter: f, scoped: scoped)
        } else {
            candidates = try sparseScreenIDs(db, needles: needles)
        }
        var access = ""
        if let ids = candidates, ids.count <= db.maximumStatementArgumentCount - f.count {
            // No screen hits. Keep the caller's meeting and speech events and
            // skip preparing a join that cannot return any observations.
            if ids.isEmpty { return nil }
            // These anonymous parameters follow the numbered scope and LIKE bindings.
            let placeholders = String(repeating: "?,", count: ids.count).dropLast()
            f.clauses.append("o.id IN (\(placeholders))")
            f.arguments += StatementArguments(ids)
            access = "NOT INDEXED"
        }
        let order =
            person == nil ? "o.captured_at_ms DESC, o.id DESC" : "o.captured_at_ms DESC LIMIT \(personScreenLimit)"
        return try Row.fetchCursor(
            db,
            sql: """
                SELECT o.id AS observation_id, o.frame_id, o.captured_at_ms, o.source_code, o.body,
                       a.name AS app_name, a.bundle_id, s.window_title, s.url
                FROM text_observations o \(access)
                JOIN frames r ON r.id = o.frame_id
                JOIN segments s ON s.id = r.segment_id
                JOIN apps a ON a.id = o.app_id
                WHERE \(f.sql) ORDER BY \(order)
                """, arguments: f.arguments)
    }

    func errorsSeen(_ db: Database, _ request: Request, _ page: inout Page) throws {
        let patterns = Self.errorPatterns
        let rows = try Self.mentionRows(db, request, person: nil)
        var seenSignature: Set<String> = []
        var index = 0
        while let row = try rows?.next() {
            let body: String = row["body"] ?? ""
            let lines = body.components(separatedBy: .newlines)
            guard
                let match = lines.enumerated().first(where: { _, line in
                    patterns.contains { line.localizedCaseInsensitiveContains($0.needle) }
                })
            else { continue }
            let matchedPattern =
                patterns.first { match.element.localizedCaseInsensitiveContains($0.needle) }?.label ?? "error"
            let lo = max(0, match.offset - 1)
            let hi = min(lines.count - 1, match.offset + 3)
            let excerpt = lines[lo...hi].joined(separator: "\n")
            let sig =
                "\(row["bundle_id"] as String? ?? "")|\(match.element.trimmingCharacters(in: .whitespaces).prefix(100))"
            guard seenSignature.insert(sig).inserted else { continue }
            defer { index += 1 }
            if index < request.frozen.position { continue }
            let item: Object = [
                "observation_id": .int(row["observation_id"]),
                "frame_id": .int(row["frame_id"]),
                "captured_at_iso": .string(Timestamp.iso(row["captured_at_ms"])),
                "app_name": .string(row["app_name"] ?? ""),
                "bundle_id": .string(row["bundle_id"] ?? ""),
                "window_title": .string(row["window_title"] ?? ""),
                "url": .string(row["url"] ?? ""),
                "pattern": .string(matchedPattern),
                "excerpt": .string(excerpt),
            ]
            if try !page.append(item, fields: ["excerpt", "window_title", "url"]) { break }
        }
    }

    func personTimeline(_ db: Database, _ request: Request, _ page: inout Page) throws {
        let person = (request.args["person"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !person.isEmpty else { throw ArchiveError.invalid }
        let like = "%\(person)%"
        var events: [(time: Int64, item: Object)] = []

        // 1. Meetings with this person as participant or attributed speaker.
        var mf = request.filter(time: "m.started_at_ms", app: "m.source_bundle_id")
        mf.clauses.append("m.id <= \(mf.bind(request.frozen.max_meeting_id))")
        let p1 = mf.bind(like)
        let p2 = mf.bind(like)
        let p3 = mf.bind(like)
        mf.clauses.append(
            """
            (EXISTS(SELECT 1 FROM meeting_participants mp WHERE mp.meeting_id = m.id AND mp.display_name LIKE \(p1))
             OR EXISTS(SELECT 1 FROM meeting_speakers ms WHERE ms.meeting_id = m.id AND ms.speaker_label LIKE \(p2))
             OR EXISTS(SELECT 1 FROM transcript_chunks tc WHERE tc.meeting_id = m.id AND tc.speaker_label LIKE \(p3)))
            """)
        let meetingRows = try Row.fetchAll(
            db,
            sql: """
                SELECT m.id AS meeting_id, m.title, m.source_bundle_id, m.started_at_ms, m.ended_at_ms
                FROM meetings m WHERE \(mf.sql) ORDER BY m.started_at_ms DESC LIMIT 40
                """, arguments: mf.arguments)
        for row in meetingRows {
            let t: Int64 = row["started_at_ms"]
            events.append(
                (
                    t,
                    [
                        "kind": .string("meeting"),
                        "meeting_id": .int(row["meeting_id"]),
                        "captured_at_iso": .string(Timestamp.iso(t)),
                        "title": .string(row["title"] ?? "Recorded meeting"),
                        "bundle_id": .string(row["source_bundle_id"] ?? ""),
                    ]
                ))
        }

        // 2. Transcript utterances spoken by or mentioning this person.
        var tf = request.filter(time: "t.started_at_ms", app: "m.source_bundle_id")
        tf.clauses.append("t.is_final = 1 AND t.published_seq <= \(tf.bind(request.frozen.max_published_seq))")
        let tp1 = tf.bind(like)
        let tp2 = tf.bind(like)
        tf.clauses.append("(t.speaker_label LIKE \(tp1) OR t.text LIKE \(tp2))")
        let speechRows = try Row.fetchAll(
            db,
            sql: """
                SELECT t.id AS chunk_id, t.meeting_id, t.started_at_ms, t.speaker_label, t.text, m.title
                FROM transcript_chunks t LEFT JOIN meetings m ON m.id = t.meeting_id
                WHERE \(tf.sql) ORDER BY t.started_at_ms DESC LIMIT 60
                """, arguments: tf.arguments)
        for row in speechRows {
            let t: Int64 = row["started_at_ms"]
            events.append(
                (
                    t,
                    [
                        "kind": .string("speech"),
                        "chunk_id": .int(row["chunk_id"]),
                        "meeting_id": (row["meeting_id"] as Int64?).map(JSON.int) ?? .null,
                        "captured_at_iso": .string(Timestamp.iso(t)),
                        "speaker_label": .string(row["speaker_label"] ?? ""),
                        "title": .string(row["title"] ?? ""),
                        "excerpt": .string(row["text"] ?? ""),
                    ]
                ))
        }

        // 3. On-screen mentions (Slack, WhatsApp, Email, Zoom, etc.).
        let screenRows = try Self.mentionRows(db, request, person: person)
        var seenScreenSegment: Set<String> = []
        while let row = try screenRows?.next() {
            let t: Int64 = row["captured_at_ms"]
            let body: String = row["body"] ?? ""
            let appName: String = row["app_name"] ?? ""
            let windowTitle: String = row["window_title"] ?? ""
            let key = "\(appName)|\(windowTitle)|\(t / 30_000)"
            guard seenScreenSegment.insert(key).inserted else { continue }
            let excerpt =
                body.components(separatedBy: .newlines)
                .first { $0.localizedCaseInsensitiveContains(person) }
                ?? String(body.prefix(240))
            events.append(
                (
                    t,
                    [
                        "kind": .string("screen_mention"),
                        "observation_id": .int(row["observation_id"]),
                        "frame_id": .int(row["frame_id"]),
                        "captured_at_iso": .string(Timestamp.iso(t)),
                        "app_name": .string(appName),
                        "bundle_id": .string(row["bundle_id"] ?? ""),
                        "window_title": .string(windowTitle),
                        "url": .string(row["url"] ?? ""),
                        "excerpt": .string(String(excerpt.prefix(320))),
                    ]
                ))
        }

        events.sort { $0.time > $1.time }
        for entry in events.dropFirst(request.frozen.position) {
            if try !page.append(entry.item, fields: ["excerpt", "title", "window_title", "url"]) { break }
        }
    }

    static func vectorRows(_ db: Database, _ request: Request) throws -> [Row] {
        var vf = Filter()
        if request.start != .min { vf.clauses.append("sv.captured_at_ms >= \(vf.bind(request.start))") }
        if request.end != .max { vf.clauses.append("sv.captured_at_ms < \(vf.bind(request.end))") }
        vf.clauses.append("sv.model = \(vf.bind(CrossLingualEmbedder.modelID))")
        let columns = "sv.item_kind, sv.item_id, sv.captured_at_ms, sv.dim, sv.vector_blob, sv.snippet"
        func fetch(_ filter: Filter, timeIndex: Bool = false) throws -> [Row] {
            let access = timeIndex ? "INDEXED BY idx_semantic_vectors_time" : ""
            return try Row.fetchAll(
                db,
                sql: """
                    SELECT \(columns) FROM semantic_vectors sv \(access) WHERE \(filter.sql)
                    ORDER BY sv.captured_at_ms DESC LIMIT \(timeIndex ? 2501 : 2500)
                    """, arguments: filter.arguments)
        }
        guard let apps = request.scope.apps else { return try fetch(vf) }
        guard !apps.isEmpty else { return [] }

        var owned = vf
        let bundles = apps.map { owned.bind($0) }.joined(separator: ",")
        let frameList = apps.map { vf.bind($0) }.joined(separator: ",")
        let transcriptList = apps.map { vf.bind($0) }.joined(separator: ",")
        let briefList = apps.map { vf.bind($0) }.joined(separator: ",")
        vf.clauses.append(
            """
            (
                (sv.item_kind = 'frame' AND EXISTS (
                    SELECT 1 FROM frames f JOIN segments s ON s.id = f.segment_id
                    JOIN apps a ON a.id = s.app_id
                    WHERE f.id = sv.item_id AND a.bundle_id IN (\(frameList))
                ))
                OR (sv.item_kind = 'transcript' AND EXISTS (
                    SELECT 1 FROM transcript_chunks t LEFT JOIN meetings m ON m.id = t.meeting_id
                    WHERE t.id = sv.item_id AND m.source_bundle_id IN (\(transcriptList))
                ))
                OR (sv.item_kind = 'brief' AND EXISTS (
                    SELECT 1 FROM meetings m
                    WHERE m.id = sv.item_id AND m.source_bundle_id IN (\(briefList))
                ))
            )
            """)

        // One app can own the entire history. Cap the number of frame probes
        // before choosing an owner-driven plan, independent of planner statistics.
        let manyFrames =
            try apps.count > 4
            || Int.fetchOne(
                db,
                sql: """
                    SELECT 1 FROM apps a CROSS JOIN segments s ON s.app_id=a.id
                    CROSS JOIN frames f ON f.segment_id=s.id
                    WHERE a.bundle_id IN (\(apps.map { _ in "?" }.joined(separator: ","))) LIMIT 1 OFFSET 8192
                    """, arguments: StatementArguments(apps)) != nil
        var rows: [Row]
        if !manyFrames {
            // Drive small scopes from their owners. Sort only IDs and times across
            // all three kinds, then load embeddings for the global shortlist.
            rows = try Row.fetchAll(
                db,
                sql: """
                    WITH authorized AS MATERIALIZED (
                        SELECT sv.id,sv.captured_at_ms FROM apps a
                        CROSS JOIN segments s ON s.app_id=a.id CROSS JOIN frames f ON f.segment_id=s.id
                        CROSS JOIN semantic_vectors sv ON sv.item_kind='frame' AND sv.item_id=f.id
                        WHERE a.bundle_id IN (\(bundles)) AND \(owned.sql)
                        UNION ALL
                        SELECT sv.id,sv.captured_at_ms FROM meetings m
                        CROSS JOIN transcript_chunks t ON t.meeting_id=m.id
                        CROSS JOIN semantic_vectors sv ON sv.item_kind='transcript' AND sv.item_id=t.id
                        WHERE m.source_bundle_id IN (\(bundles)) AND \(owned.sql)
                        UNION ALL
                        SELECT sv.id,sv.captured_at_ms FROM meetings m
                        CROSS JOIN semantic_vectors sv ON sv.item_kind='brief' AND sv.item_id=m.id
                        WHERE m.source_bundle_id IN (\(bundles)) AND \(owned.sql)
                        ORDER BY captured_at_ms DESC LIMIT 2501
                    )
                    SELECT \(columns) FROM authorized v CROSS JOIN semantic_vectors sv ON sv.id=v.id
                    ORDER BY v.captured_at_ms DESC
                    """, arguments: owned.arguments)
        } else {
            // For dense scopes SQLite already uses chronological access after
            // ANALYZE. Before statistics, avoid a full multi-index OR and sort.
            if try db.tableExists("sqlite_stat1") { return try fetch(vf) }
            rows = try fetch(vf, timeIndex: true)
        }
        // The original order has no secondary key. Defer to it for ties, including
        // a tie across the cutoff, to preserve ranking and pagination exactly.
        var previous: Int64?
        for row in rows {
            let time: Int64 = row[2]
            if previous == time { return try fetch(vf) }
            previous = time
        }
        if rows.count == 2501 { rows.removeLast() }
        return rows
    }

    private static func ftsTrigramMatch(for term: String) -> String? {
        let scalars = Array(term.unicodeScalars.prefix(34))
        guard scalars.count >= 3 else { return nil }
        let grams = (0..<(scalars.count - 2)).map { idx -> String in
            let s = String(String.UnicodeScalarView(scalars[idx...(idx + 2)]))
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
        }
        return "(" + grams.joined(separator: " AND ") + ")"
    }

    func semanticSearch(_ db: Database, _ request: Request, _ page: inout Page) throws {
        let query = (request.args["query"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw ArchiveError.invalid }

        if request.args["cursor"] != nil {
            if let pinnedGen = request.frozen.neural_generation {
                guard let neural, neural.generation == pinnedGen else { throw ArchiveError.expired }
                try runNeuralHybridSearch(db, request, &page, neural: neural, query: query, pinnedCursor: true)
                return
            }
        } else if let neural {
            if try runNeuralHybridSearch(db, request, &page, neural: neural, query: query, pinnedCursor: false) {
                return
            }
        }

        let queryVec = CrossLingualEmbedder.embed(query)
        let queryAnalysis = CrossLingualEmbedder.analyze(query)

        struct Candidate {
            let kind: String
            let id: Int64
            let segmentID: Int64?
            let time: Int64
            let score: Float
            let rawTextForExcerpt: String?
            var item: Object
        }
        var ranked: [Candidate] = []
        var coveredKeys: Set<String> = []

        // 0. Full-archive FTS5 concept-expanded candidate retrieval (EN <-> HE) so matches older
        //    than the newest 2,500 semantic_vectors rows are still discovered in milliseconds.
        if !queryAnalysis.ftsTerms.isEmpty {
            var matchedObsIDs = Set<Int64>()
            for term in queryAnalysis.ftsTerms {
                guard let match = Self.ftsTrigramMatch(for: term) else { continue }
                let ids =
                    (try? Int64.fetchAll(
                        db,
                        sql:
                            "SELECT rowid FROM text_literal_fts WHERE text_literal_fts MATCH ? ORDER BY rowid DESC LIMIT 25",
                        arguments: [match])) ?? []
                matchedObsIDs.formUnion(ids)
            }
            if !matchedObsIDs.isEmpty {
                var ff = request.filter(time: "o.captured_at_ms", app: "a.bundle_id")
                ff.clauses.append("o.frame_id <= \(ff.bind(request.frozen.max_capture_id))")
                ff.clauses.append("o.published_seq <= \(ff.bind(request.frozen.max_published_seq))")
                let maxIDs = max(1, min(320, db.maximumStatementArgumentCount - ff.count - 8))
                let boundedIDs = Array(matchedObsIDs.sorted(by: >).prefix(maxIDs))
                let placeholders = boundedIDs.map { ff.bind($0) }.joined(separator: ",")
                ff.clauses.append("o.id IN (\(placeholders))")
                let ftsFrames = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT o.frame_id, o.segment_id, o.captured_at_ms, o.body,
                               a.name AS app_name, s.window_title, s.url
                        FROM text_observations o
                        JOIN frames r ON r.id = o.frame_id
                        JOIN segments s ON s.id = r.segment_id
                        JOIN apps a ON a.id = o.app_id
                        WHERE \(ff.sql)
                        ORDER BY o.captured_at_ms DESC
                        """, arguments: ff.arguments)
                var bestByFrame: [Int64: (score: Float, candidate: Candidate)] = [:]
                for row in ftsFrames {
                    let fid: Int64 = row["frame_id"]
                    let segID: Int64 = row["segment_id"]
                    let body: String = row["body"] ?? ""
                    let score = CrossLingualEmbedder.hybridScore(
                        query: queryAnalysis, queryVec: queryVec, text: String(body.prefix(1200)))
                    guard score >= 0.20 else { continue }
                    if let prev = bestByFrame[fid], prev.score >= score { continue }
                    let t: Int64 = row["captured_at_ms"]
                    bestByFrame[fid] = (
                        score,
                        Candidate(
                            kind: "frame", id: fid, segmentID: segID, time: t, score: score,
                            rawTextForExcerpt: body,
                            item: [
                                "kind": .string("frame"),
                                "frame_id": .int(fid),
                                "captured_at_iso": .string(Timestamp.iso(t)),
                                "score": .double(Double((score * 1000).rounded() / 1000)),
                                "app_name": .string(row["app_name"] ?? ""),
                                "window_title": .string(row["window_title"] ?? ""),
                                "url": .string(row["url"] ?? ""),
                                "excerpt": .string(String(body.prefix(320))),
                            ])
                    )
                }
                for (fid, entry) in bestByFrame {
                    coveredKeys.insert("frame:\(fid)")
                    ranked.append(entry.candidate)
                }
            }

            // Concept-expanded FTS5 probe over spoken transcripts across the full archive.
            var matchedChunkIDs = Set<Int64>()
            for term in queryAnalysis.ftsTerms {
                guard let match = Self.ftsTrigramMatch(for: term) else { continue }
                let ids =
                    (try? Int64.fetchAll(
                        db,
                        sql:
                            "SELECT rowid FROM transcript_literal_fts WHERE transcript_literal_fts MATCH ? ORDER BY rowid DESC LIMIT 30",
                        arguments: [match])) ?? []
                matchedChunkIDs.formUnion(ids)
            }
            if !matchedChunkIDs.isEmpty {
                var tf = request.filter(time: "t.started_at_ms", app: "m.source_bundle_id")
                tf.clauses.append("t.is_final = 1 AND t.published_seq <= \(tf.bind(request.frozen.max_published_seq))")
                let maxIDs = max(1, min(200, db.maximumStatementArgumentCount - tf.count - 8))
                let boundedIDs = Array(matchedChunkIDs.sorted(by: >).prefix(maxIDs))
                let placeholders = boundedIDs.map { tf.bind($0) }.joined(separator: ",")
                tf.clauses.append("t.id IN (\(placeholders))")
                let ftsSpeech = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT t.id, t.meeting_id, t.started_at_ms, t.speaker_label, t.text, m.title
                        FROM transcript_chunks t LEFT JOIN meetings m ON m.id = t.meeting_id
                        WHERE \(tf.sql) ORDER BY t.started_at_ms DESC
                        """, arguments: tf.arguments)
                for row in ftsSpeech {
                    let id: Int64 = row["id"]
                    let text: String = row["text"] ?? ""
                    let score = CrossLingualEmbedder.hybridScore(query: queryAnalysis, queryVec: queryVec, text: text)
                    guard score >= 0.20 else { continue }
                    coveredKeys.insert("transcript:\(id)")
                    let t: Int64 = row["started_at_ms"]
                    ranked.append(
                        Candidate(
                            kind: "transcript", id: id, segmentID: nil, time: t, score: score,
                            rawTextForExcerpt: nil,
                            item: [
                                "kind": .string("transcript"),
                                "chunk_id": .int(id),
                                "meeting_id": (row["meeting_id"] as Int64?).map(JSON.int) ?? .null,
                                "captured_at_iso": .string(Timestamp.iso(t)),
                                "score": .double(Double((score * 1000).rounded() / 1000)),
                                "speaker_label": .string(row["speaker_label"] ?? ""),
                                "title": .string(row["title"] ?? ""),
                                "excerpt": .string(text),
                            ]))
                }
            }
        }

        // 1. Score precomputed vectors in semantic_vectors (fast scan), enforcing --apps scope.
        let vecRows = try Self.vectorRows(db, request)
        for row in vecRows {
            let kind: String = row["item_kind"]
            let id: Int64 = row["item_id"]
            guard !coveredKeys.contains("\(kind):\(id)") else { continue }
            let dim: Int = row["dim"]
            guard let blob = row["vector_blob"] as Data?, let vec = SemanticVectorCodec.decode(blob, dim: dim) else {
                continue
            }
            let baseCos = SemanticVectorCodec.cosine(queryVec, vec)
            guard baseCos >= 0.08 else { continue }
            let snippet: String = row["snippet"] ?? ""
            let score = CrossLingualEmbedder.hybridScore(
                query: queryAnalysis, queryVec: queryVec, text: snippet, precomputedCosine: baseCos)
            guard score >= 0.20 else { continue }
            guard try Self.semanticSourceIsLive(db, kind: kind, id: id, snapshot: request.frozen) else { continue }
            let t: Int64 = row["captured_at_ms"]
            coveredKeys.insert("\(kind):\(id)")
            let idKey = kind == "frame" ? "frame_id" : (kind == "brief" ? "meeting_id" : "chunk_id")
            ranked.append(
                Candidate(
                    kind: kind, id: id, segmentID: nil, time: t, score: score,
                    rawTextForExcerpt: nil,
                    item: [
                        "kind": .string(kind),
                        idKey: .int(id),
                        "captured_at_iso": .string(Timestamp.iso(t)),
                        "score": .double(Double((score * 1000).rounded() / 1000)),
                        "excerpt": .string(snippet),
                    ]))
        }

        // 2. On-the-fly cross-lingual scoring over recent transcripts, briefs, and screen observations
        //    not yet backfilled into semantic_vectors so semantic search works immediately on every archive.
        var tf = request.filter(time: "t.started_at_ms", app: "m.source_bundle_id")
        tf.clauses.append("t.is_final = 1 AND t.published_seq <= \(tf.bind(request.frozen.max_published_seq))")
        let recentSpeech = try Row.fetchAll(
            db,
            sql: """
                SELECT t.id, t.meeting_id, t.started_at_ms, t.speaker_label, t.text, m.title
                FROM transcript_chunks t LEFT JOIN meetings m ON m.id = t.meeting_id
                WHERE \(tf.sql) ORDER BY t.started_at_ms DESC LIMIT 400
                """, arguments: tf.arguments)
        for row in recentSpeech {
            let id: Int64 = row["id"]
            guard !coveredKeys.contains("transcript:\(id)") else { continue }
            let text: String = row["text"] ?? ""
            let score = CrossLingualEmbedder.hybridScore(query: queryAnalysis, queryVec: queryVec, text: text)
            guard score >= 0.20 else { continue }
            let t: Int64 = row["started_at_ms"]
            ranked.append(
                Candidate(
                    kind: "transcript", id: id, segmentID: nil, time: t, score: score,
                    rawTextForExcerpt: nil,
                    item: [
                        "kind": .string("transcript"),
                        "chunk_id": .int(id),
                        "meeting_id": (row["meeting_id"] as Int64?).map(JSON.int) ?? .null,
                        "captured_at_iso": .string(Timestamp.iso(t)),
                        "score": .double(Double((score * 1000).rounded() / 1000)),
                        "speaker_label": .string(row["speaker_label"] ?? ""),
                        "title": .string(row["title"] ?? ""),
                        "excerpt": .string(text),
                    ]))
        }

        var sf = request.filter(time: "o.captured_at_ms", app: "a.bundle_id")
        sf.clauses.append("o.frame_id <= \(sf.bind(request.frozen.max_capture_id))")
        sf.clauses.append("o.published_seq <= \(sf.bind(request.frozen.max_published_seq))")
        let recentScreens = try Row.fetchAll(
            db,
            sql: """
                SELECT o.frame_id, o.segment_id, o.captured_at_ms, o.body, a.name AS app_name, s.window_title, s.url
                FROM text_observations o
                JOIN frames r ON r.id = o.frame_id
                JOIN segments s ON s.id = r.segment_id
                JOIN apps a ON a.id = o.app_id
                WHERE \(sf.sql) ORDER BY o.captured_at_ms DESC LIMIT 300
                """, arguments: sf.arguments)
        var seenFrame: Set<Int64> = []
        for row in recentScreens {
            let fid: Int64 = row["frame_id"]
            guard seenFrame.insert(fid).inserted, !coveredKeys.contains("frame:\(fid)") else { continue }
            let segID: Int64 = row["segment_id"]
            let body: String = row["body"] ?? ""
            let score = CrossLingualEmbedder.hybridScore(
                query: queryAnalysis, queryVec: queryVec, text: String(body.prefix(1200)))
            guard score >= 0.20 else { continue }
            let t: Int64 = row["captured_at_ms"]
            ranked.append(
                Candidate(
                    kind: "frame", id: fid, segmentID: segID, time: t, score: score,
                    rawTextForExcerpt: body,
                    item: [
                        "kind": .string("frame"),
                        "frame_id": .int(fid),
                        "captured_at_iso": .string(Timestamp.iso(t)),
                        "score": .double(Double((score * 1000).rounded() / 1000)),
                        "app_name": .string(row["app_name"] ?? ""),
                        "window_title": .string(row["window_title"] ?? ""),
                        "url": .string(row["url"] ?? ""),
                        "excerpt": .string(String(body.prefix(320))),
                    ]))
        }

        ranked.sort { a, b in
            if abs(a.score - b.score) > 0.005 { return a.score > b.score }
            return a.time > b.time
        }

        // Deduplicate repetitive consecutive frames from the same visit segment so one static
        // screen does not fill every result slot.
        var deduped: [Candidate] = []
        var seenSegments = Set<Int64>()
        var seenSnippets = Set<String>()
        for candidate in ranked {
            if candidate.kind == "frame" {
                if let segID = candidate.segmentID, !seenSegments.insert(segID).inserted { continue }
                let snipKey = String((candidate.item["excerpt"]?.string ?? "").prefix(96))
                if !snipKey.isEmpty && !seenSnippets.insert(snipKey).inserted { continue }
            }
            deduped.append(candidate)
        }

        for var candidate in deduped.dropFirst(request.frozen.position) {
            if let raw = candidate.rawTextForExcerpt {
                candidate.item["excerpt"] = .string(
                    CrossLingualEmbedder.centeredExcerpt(
                        in: raw, primaryTerms: queryAnalysis.tokens, fallbackTerms: queryAnalysis.matchTerms))
            }
            if try !page.append(candidate.item, fields: ["excerpt", "title", "window_title", "url"]) { break }
        }
    }

    /// Defense-in-depth live-source validation for `semantic_vectors` and `neural_windows` rows so
    /// expired, unfinalized, or orphaned vectors can never leak snippets even on pre-migration archives.
    static func semanticSourceIsLive(
        _ db: Database, kind: String, id: Int64, snapshot: Snapshot
    ) throws -> Bool {
        switch kind {
        case "frame":
            guard id <= snapshot.max_capture_id else { return false }
            return try Int.fetchOne(
                db,
                sql: """
                    SELECT 1 FROM text_observations o
                    JOIN frames f ON f.id = o.frame_id
                    WHERE f.id = ? AND o.published_seq <= ? LIMIT 1
                    """, arguments: [id, snapshot.max_published_seq]) != nil
        case "transcript":
            guard id <= snapshot.max_audio_id else { return false }
            return try Int.fetchOne(
                db,
                sql: """
                    SELECT 1 FROM transcript_chunks
                    WHERE id = ? AND is_final = 1 AND published_seq <= ? LIMIT 1
                    """, arguments: [id, snapshot.max_published_seq]) != nil
        case "brief":
            guard id <= snapshot.max_meeting_id else { return false }
            return try Int.fetchOne(
                db,
                sql: """
                    SELECT 1 FROM meeting_briefs b
                    JOIN meetings m ON m.id = b.meeting_id
                    WHERE b.meeting_id = ? AND m.brief_status = 'done' LIMIT 1
                    """, arguments: [id]) != nil
        default:
            return false
        }
    }
}
