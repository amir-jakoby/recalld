import CoreGraphics
import Foundation
import GRDB
import ImageIO
import RecalldCore
import RecalldEmbed
import RecalldMedia

public enum MomentAnchor: Sendable, Equatable {
    case latest
    case frame(Int64)
    /// The frame on screen at this instant: the last one captured at or before it.
    case time(Int64)
}

public struct MomentWindow: Sendable, Equatable {
    public var moments: [Moment]
    /// The anchor frame, or the last frame at or before an anchor instant. Nil when every
    /// loaded frame is later than the anchor.
    public var anchorIndex: Int?
    /// True when no older, respectively newer, frame exists outside `moments`.
    public var reachedStart, reachedEnd: Bool
    public init(moments: [Moment] = [], anchorIndex: Int? = nil, reachedStart: Bool = true, reachedEnd: Bool = true) {
        self.moments = moments
        self.anchorIndex = anchorIndex
        self.reachedStart = reachedStart
        self.reachedEnd = reachedEnd
    }
}

/// Everything the HUD reads. The view model never touches SQL, so tests can order completions.
public protocol HUDDataSource: Sendable {
    func search(_ request: SearchRequest, cursor: String?) async throws -> SearchPage
    func recent(source: SourceFilter, limit: Int) async throws -> [HUDResult]
    func recent(source: SourceFilter, timeRange: ClosedRange<Int64>?, limit: Int) async throws -> [HUDResult]
    func rangeSummary(_ range: ClosedRange<Int64>) async throws -> TimeRangeSummary
    func context(frameID: Int64) async throws -> FrameContext?
    /// Up to `radius` frames on each side of the anchor, ordered by capture time then ID.
    func moments(around anchor: MomentAnchor, radius: Int) async throws -> MomentWindow
    /// Nearest background call/meeting window captured around `timeMS` (within `maxAgeMS` before
    /// or 15s after), so the HUD can render both the foreground screen and background meeting window.
    func companionBackgroundMoment(at timeMS: Int64, maxAgeMS: Int64) async throws -> Moment?
    func timeline(_ range: ClosedRange<Int64>) async throws -> TimelineData
    func meeting(id: Int64) async throws -> MeetingDetail?
    func thumbnail(frameID: Int64) async -> CGImage?
    func adjacentSync(chunkID: Int64, syncIndex: Int, forward: Bool) async -> SyncRef?
    func knownSpeakers(forMeeting meetingID: Int64?) async -> [String]
    /// Computes separated, high-precision, click-to-confirm speaker suggestions for one remote label.
    func speakerSuggestions(forMeeting meetingID: Int64, label: String) async -> SpeakerSuggestionSheet
    func speakerSuggestions(forMeeting meetingID: Int64, label: String, near timeMS: Int64?) async
        -> SpeakerSuggestionSheet
    /// Renames a remote speaker across a meeting and learns their saved voiceprint when available.
    /// Returns true if a local voiceprint centroid was saved or updated.
    func renameSpeaker(meetingID: Int64, from oldLabel: String, to newName: String) async throws -> Bool
    func renameSpeaker(meetingID: Int64, from oldLabel: String, to newName: String, learnVoice: Bool) async throws
        -> Bool
    /// Renames ONLY a single remote transcript chunk after verifying the chunk ID and expected
    /// label are still current. Never learns a voiceprint, relabels a cluster, or writes manual hints.
    func renameSpeakerChunk(meetingID: Int64, chunkID: Int64, expectedLabel: String, to newName: String) async throws
        -> Bool
    /// Runs on-demand bilingual OCR on a displayed or cropped image using a cached local pipeline.
    func recognizeLiveImage(_ image: CGImage) async -> [FrameText]
    /// Read a high-resolution region with one reader so the viewer can show results as they arrive.
    func recognizeTextDetail(_ image: CGImage, source: TextSource) async -> [FrameText]
    /// Persist an exact, user-inspected reading. Returns true only for a new publication.
    func indexScreenText(_ reading: FrameText, frameID: Int64, timeMS: Int64) async throws -> Bool
    /// Releases any cached on-demand OCR pipeline resources when the HUD hides.
    func releaseLiveOCR() async
}

public extension HUDDataSource {
    func recent(source: SourceFilter, timeRange: ClosedRange<Int64>?, limit: Int) async throws -> [HUDResult] {
        let items = try await recent(source: source, limit: limit)
        guard let timeRange else { return items }
        return items.filter { timeRange.contains($0.timeMS) }
    }
    func rangeSummary(_ range: ClosedRange<Int64>) async throws -> TimeRangeSummary { TimeRangeSummary() }
    func companionBackgroundMoment(at timeMS: Int64, maxAgeMS: Int64) async throws -> Moment? { nil }
    func knownSpeakers(forMeeting meetingID: Int64?) async -> [String] { [] }
    func speakerSuggestions(forMeeting meetingID: Int64, label: String) async -> SpeakerSuggestionSheet {
        SpeakerSuggestionSheet(selectedLabel: label)
    }
    func speakerSuggestions(forMeeting meetingID: Int64, label: String, near timeMS: Int64?) async
        -> SpeakerSuggestionSheet
    {
        await speakerSuggestions(forMeeting: meetingID, label: label)
    }
    func renameSpeaker(meetingID: Int64, from oldLabel: String, to newName: String) async throws -> Bool { false }
    func renameSpeaker(meetingID: Int64, from oldLabel: String, to newName: String, learnVoice: Bool) async throws
        -> Bool
    {
        try await renameSpeaker(meetingID: meetingID, from: oldLabel, to: newName)
    }
    func renameSpeakerChunk(meetingID: Int64, chunkID: Int64, expectedLabel: String, to newName: String) async throws
        -> Bool
    {
        false
    }
    func recognizeLiveImage(_ image: CGImage) async -> [FrameText] { [] }
    func indexScreenText(_ reading: FrameText, frameID: Int64, timeMS: Int64) async throws -> Bool { false }
    func recognizeTextDetail(_ image: CGImage, source: TextSource) async -> [FrameText] {
        source == .visionOCR ? await recognizeLiveImage(image) : []
    }
    func releaseLiveOCR() async {}
}

/// Caches one warm local OCR pipeline for on-demand HUD Live Text & crop reads so opening or
/// cropping frames does not cold-load ONNX sessions on every request.
private actor HUDLiveOCRCache {
    private let paths: RecalldPaths
    private var pipeline: BilingualOCRPipeline?
    private let vision = VisionOCREngine()

    init(paths: RecalldPaths) { self.paths = paths }

    func recognize(_ image: CGImage) async -> [FrameText] {
        let models = LocalModels(paths: paths)
        if models.rivokReady {
            let active = pipeline ?? BilingualOCRPipeline(models: models)
            pipeline = active
            let extracted = await active.recognize(image, hints: OCRHints(hebrewApp: true, alwaysBilingual: true))
            return extracted.observations.map { FrameText(source: $0.source, body: $0.text, lines: $0.lines) }
        }
        if let vis = try? await vision.recognize(image) {
            return [FrameText(source: vis.source, body: vis.text, lines: vis.lines)]
        }
        return []
    }

    func detail(_ image: CGImage, source: TextSource) async -> [FrameText] {
        if source == .paddleOCRHe {
            guard LocalModels(paths: paths).rivokReady, !Task.isCancelled else { return [] }
            return await recognize(image).filter { $0.source == .paddleOCRHe }
        }
        guard source == .visionOCR else { return [] }
        guard let latin = try? await vision.selectionWords(image) else {
            return Task.isCancelled ? [] : await recognize(image)
        }
        return [FrameText(source: latin.source, body: latin.text, lines: latin.lines)]
    }

    func release() { pipeline = nil }
}

/// Read-mostly HUD facade over `DatabaseStore` (only `renameSpeaker` writes back speaker labels
/// and learned voiceprints).
public struct HUDArchive: HUDDataSource {
    public let store: DatabaseStore
    private let service: SearchService
    private let liveOCR: HUDLiveOCRCache

    public init(store: DatabaseStore) {
        self.store = store
        let neural: NeuralQueryEmbedder? =
            if HelperSettings.load(store.paths).neuralEmbeddingsEnabled,
                let runtime = BekkoPackLoader.discoverVerifiedPack(in: store.paths.neuralModels)
            {
                NeuralQueryEmbedder(
                    generation: runtime.manifest.generation,
                    dimension: runtime.manifest.dimension,
                    embedQuery: { query in try runtime.embedText(query, tokenLimit: 64) },
                    dotProduct: { queryVec, payload in QuantizedVectorCodec.dot(query: queryVec, payload: payload) })
            } else {
                nil
            }
        service = SearchService(store: store, neural: neural)
        liveOCR = HUDLiveOCRCache(paths: store.paths)
    }

    public func recognizeLiveImage(_ image: CGImage) async -> [FrameText] {
        await liveOCR.recognize(image)
    }

    public func recognizeTextDetail(_ image: CGImage, source: TextSource) async -> [FrameText] {
        await liveOCR.detail(image, source: source)
    }

    public func indexScreenText(_ reading: FrameText, frameID: Int64, timeMS: Int64) async throws -> Bool {
        guard store.thumbs != nil, !reading.isBorrowed else { return false }
        return try await store.pool.write { db in
            try Task.checkCancellation()
            return try ArchiveIngest.indexScreenText(
                db, frameID: frameID, timeMS: timeMS,
                reading: Observation(reading.source, reading.body, lines: reading.lines))
        }
    }

    public func releaseLiveOCR() async {
        await liveOCR.release()
    }

    // MARK: Search

    public func search(_ request: SearchRequest, cursor: String?) async throws -> SearchPage {
        let trimmed = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !request.fromSelection, trimmed.hasPrefix("@"), trimmed.count >= 2 {
            let person = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            if !person.isEmpty {
                return try searchPerson(person, request: request, cursor: cursor)
            }
        }
        if request.mode == .semantic {
            return try searchSemantic(trimmed, request: request, cursor: cursor)
        }

        var args: Object = [
            "query": .string(request.query), "mode": .string(request.mode.rawValue),
            "group_by": .string(request.fromSelection ? "none" : "segment"), "limit": .int(50),
            "max_chars": .int(32000),
        ]
        if request.mode == .words { args["order"] = .string("relevance") }
        Self.applyFilters(request, to: &args)
        if let cursor { args["cursor"] = .string(cursor) }
        let output: Object
        do { output = try service.call(.search, args) } catch ArchiveError.invalid {
            // Whitespace or an over-long query is an empty search, never an error banner.
            return SearchPage()
        }
        let matcher = QueryMatcher(request.query, mode: request.mode)
        let items = output["items"]?.array?.compactMap(\.object) ?? []
        let meetings = Set(items.compactMap { $0["meeting_id"]?.int })
        let titles = try meetingTitles(meetings)
        let results = items.compactMap { Self.result($0, matcher: matcher, meetings: titles) }
        // In Words mode, if exact FTS5 returns 0 hits, fall back to cross-language HE<->EN semantic search.
        if results.isEmpty, cursor == nil, request.mode == .words, trimmed.count >= 3 {
            return try searchSemantic(trimmed, request: request, cursor: nil)
        }
        return SearchPage(
            results: results, nextCursor: output["next_cursor"]?.string,
            deadlineReached: output["coverage"]?.object?["deadline_reached"] == .bool(true))
    }

    private static func applyFilters(_ request: SearchRequest, to args: inout Object) {
        if let range = request.timeRange {
            args["start_iso"] = .string(Timestamp.iso(range.lowerBound))
            args["end_iso"] = .string(Timestamp.iso(max(range.lowerBound + 1, range.upperBound + 1)))
        }
        switch request.source {
        case .all: break
        case .screen: args["sources"] = .array(TextSource.allCases.map { .string($0.name) })
        case .meetings: args["sources"] = .array([.string("audio")])
        }
        if request.language != .all { args["language"] = .string(request.language.rawValue) }
    }

    private func searchPerson(_ person: String, request: SearchRequest, cursor: String?) throws -> SearchPage {
        var args: Object = ["person": .string(person), "limit": .int(50), "max_chars": .int(32000)]
        Self.applyFilters(request, to: &args)
        if let cursor { args["cursor"] = .string(cursor) }
        let output = try service.call(.personTimeline, args)
        let items = output["items"]?.array?.compactMap(\.object) ?? []
        let matcher = QueryMatcher(person, mode: .words)
        let results = items.enumerated().compactMap { idx, item -> HUDResult? in
            guard let iso = item["captured_at_iso"]?.string, let time = try? Timestamp.parse(iso) else { return nil }
            let kind = item["kind"]?.string ?? ""
            let excerpt = item["excerpt"]?.string ?? ""
            let (snippet, emphasis) = Self.snippet(excerpt, hit: nil, matcher: matcher)
            switch kind {
            case "meeting":
                guard let mid = item["meeting_id"]?.int else { return nil }
                return HUDResult(
                    id: "pm\(mid)-\(idx)", kind: .meeting(meetingID: mid, chunkID: nil),
                    appName: "Meeting", bundleID: item["bundle_id"]?.string ?? "meeting",
                    title: item["title"]?.string ?? "Recorded meeting", timeMS: time,
                    snippet: "@\(person) attended", emphasis: [], badge: "Person · Call")
            case "speech":
                guard let cid = item["chunk_id"]?.int, let mid = item["meeting_id"]?.int else { return nil }
                let who = item["speaker_label"]?.string ?? person
                return HUDResult(
                    id: "ps\(cid)-\(idx)", kind: .meeting(meetingID: mid, chunkID: cid),
                    appName: who.isEmpty ? "Meeting" : who, bundleID: "meeting",
                    title: item["title"]?.string ?? "Recorded meeting", timeMS: time,
                    snippet: snippet.isEmpty ? excerpt : snippet, emphasis: emphasis, badge: "Spoke")
            default:
                guard let fid = item["frame_id"]?.int else { return nil }
                return HUDResult(
                    id: "pf\(fid)-\(idx)", kind: .screen(frameID: fid),
                    appName: item["app_name"]?.string ?? "Screen",
                    bundleID: item["bundle_id"]?.string ?? "",
                    title: item["window_title"]?.string ?? (item["url"]?.string ?? ""),
                    timeMS: time, snippet: snippet.isEmpty ? excerpt : snippet, emphasis: emphasis,
                    badge: "Mentioned")
            }
        }
        return SearchPage(results: results, nextCursor: output["next_cursor"]?.string)
    }

    private func searchSemantic(_ query: String, request: SearchRequest, cursor: String?) throws -> SearchPage {
        guard !query.isEmpty else { return SearchPage() }
        var args: Object = ["query": .string(query), "limit": .int(50), "max_chars": .int(32000)]
        Self.applyFilters(request, to: &args)
        if let cursor { args["cursor"] = .string(cursor) }
        let output: Object
        do { output = try service.call(.semanticSearch, args) } catch ArchiveError.invalid { return SearchPage() }
        let items = output["items"]?.array?.compactMap(\.object) ?? []
        let results = items.enumerated().compactMap { idx, item -> HUDResult? in
            guard let iso = item["captured_at_iso"]?.string, let time = try? Timestamp.parse(iso) else { return nil }
            let kind = item["kind"]?.string ?? ""
            let scorePct = Int(((item["score"]?.number ?? 0) * 100).rounded())
            let badge = "Meaning · \(scorePct)%"
            let excerpt = item["excerpt"]?.string ?? ""
            switch kind {
            case "transcript":
                guard let cid = item["chunk_id"]?.int else { return nil }
                let mid = item["meeting_id"]?.int ?? 0
                return HUDResult(
                    id: "st\(cid)-\(idx)", kind: .meeting(meetingID: mid, chunkID: cid),
                    appName: item["speaker_label"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? "Meeting",
                    bundleID: "meeting", title: item["title"]?.string ?? "Recorded meeting",
                    timeMS: time, snippet: excerpt, emphasis: [], badge: badge)
            case "brief":
                guard let mid = item["meeting_id"]?.int else { return nil }
                return HUDResult(
                    id: "sb\(mid)-\(idx)", kind: .meeting(meetingID: mid, chunkID: nil),
                    appName: "Meeting Brief", bundleID: "meeting",
                    title: item["title"]?.string ?? "Meeting Brief", timeMS: time,
                    snippet: excerpt, emphasis: [], badge: "Brief · \(scorePct)%")
            default:
                guard let fid = item["frame_id"]?.int else { return nil }
                return HUDResult(
                    id: "sf\(fid)-\(idx)", kind: .screen(frameID: fid),
                    appName: item["app_name"]?.string ?? "Screen",
                    bundleID: item["bundle_id"]?.string ?? "",
                    title: item["window_title"]?.string ?? (item["url"]?.string ?? ""),
                    timeMS: time, snippet: excerpt, emphasis: [], badge: badge)
            }
        }
        return SearchPage(results: results, nextCursor: output["next_cursor"]?.string)
    }

    private func meetingTitles(_ ids: Set<Int64>) throws -> [Int64: String] {
        guard !ids.isEmpty else { return [:] }
        return try store.pool.read { db in
            var titles: [Int64: String] = [:]
            for id in ids {
                titles[id] = try String.fetchOne(db, sql: "SELECT title FROM meetings WHERE id=?", arguments: [id])
            }
            return titles
        }
    }

    static func result(_ item: Object, matcher: QueryMatcher, meetings: [Int64: String]) -> HUDResult? {
        guard let iso = item["captured_at_iso"]?.string, let time = try? Timestamp.parse(iso) else { return nil }
        let text = item["text"]?.string ?? ""
        let hit = item["matches"]?.array?.compactMap(\.object).first { $0["field"] == .string("text") }
        let (snippet, emphasis) = Self.snippet(text, hit: hit?["utf8_start"]?.int.map(Int.init), matcher: matcher)
        if item["source"] == .string("audio") {
            guard let chunk = item["chunk_id"]?.int else { return nil }
            let meeting = item["meeting_id"]?.int
            let channel = item["channel"]?.string == "mic" ? "Me" : "System"
            let language = (item["language"]?.string ?? "").uppercased().replacingOccurrences(of: "-", with: "·")
            return HUDResult(
                id: "t\(chunk)", kind: .meeting(meetingID: meeting ?? 0, chunkID: chunk), appName: "Meeting",
                bundleID: item["bundle_id"]?.string ?? "meeting",
                title: meeting.flatMap { meetings[$0] } ?? "", timeMS: time, snippet: snippet,
                emphasis: emphasis, badge: "\(channel) · \(language)")
        }
        guard let frame = item["frame_id"]?.int, let observation = item["observation_id"]?.int else { return nil }
        let badge = ["ax_lite": "AX", "paddleocr_he": "HE OCR", "vision_ocr": "OCR"][item["source"]?.string ?? ""]
        let title = item["window_title"]?.string ?? ""
        return HUDResult(
            id: "o\(observation)", kind: .screen(frameID: frame), appName: item["app_name"]?.string ?? "",
            bundleID: item["bundle_id"]?.string ?? "", title: title.isEmpty ? item["url"]?.string ?? "" : title,
            timeMS: time, snippet: snippet, emphasis: emphasis, badge: badge ?? "")
    }

    /// One readable line around the hit. A budget-truncated body may not contain the hit at all.
    static func snippet(_ text: String, hit: Int?, matcher: QueryMatcher) -> (String, [Range<Int>]) {
        var anchor = hit.flatMap { $0 < text.utf8.count ? $0 : nil } ?? matcher.ranges(in: text).first?.lowerBound
        if anchor == nil, let first = text.split(separator: "\n").first(where: { !$0.allSatisfy(\.isWhitespace) }) {
            anchor = text.utf8.distance(from: text.utf8.startIndex, to: first.startIndex)
        }
        guard let anchor, let line = text.line(containingUTF8: anchor) else { return ("", []) }
        var characters = Array(line.text)
        var prefix = ""
        let offset = min(max(0, anchor - line.range.lowerBound), line.text.utf8.count)
        let column = line.text[..<line.text.utf8.index(line.text.utf8.startIndex, offsetBy: offset)].count
        // A row shows about forty characters. A hit further in would be cut off, so the snippet
        // then starts at a word shortly before it.
        if column > 18 {
            let lead = characters[(column - 12)..<column].firstIndex(of: " ").map { $0 + 1 } ?? column - 12
            prefix = "…"
            characters.removeFirst(lead)
        }
        characters = Array(characters.prefix(160))
        let body = String(characters).replacingOccurrences(of: "\t", with: " ")
        let snippet = prefix + body.trimmingCharacters(in: .whitespaces)
        let emphasis = matcher.ranges(in: snippet).compactMap { range -> Range<Int>? in
            snippet.utf16Range(forUTF8: range).flatMap(Range.init)
        }
        return (snippet, emphasis)
    }

    private static func meetingAppDisplayName(for bundleID: String) -> String {
        KnownApps.meetingDisplayName(for: bundleID)
    }

    public func recent(source: SourceFilter, limit: Int) async throws -> [HUDResult] {
        try await recent(source: source, timeRange: nil, limit: limit)
    }

    public func recent(source: SourceFilter, timeRange: ClosedRange<Int64>?, limit: Int) async throws -> [HUDResult] {
        try await store.pool.read { db in
            var screenResults: [HUDResult] = []
            var meetingResults: [HUDResult] = []
            if source != .meetings {
                let rows: [Row]
                if let range = timeRange {
                    rows = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT s.id,a.name,a.bundle_id,s.window_title,s.url,s.started_at_ms,s.ended_at_ms,
                              (SELECT max(id) FROM frames WHERE segment_id=s.id AND capture_kind='display'
                                AND captured_at_ms BETWEEN ? AND ?) AS frame_id,
                              (SELECT max(captured_at_ms) FROM frames WHERE segment_id=s.id AND capture_kind='display'
                                AND captured_at_ms BETWEEN ? AND ?) AS frame_ms
                            FROM segments s JOIN apps a ON a.id=s.app_id
                            WHERE s.started_at_ms <= ? AND s.ended_at_ms >= ?
                              AND EXISTS (
                                SELECT 1 FROM frames f WHERE f.segment_id=s.id AND f.capture_kind='display'
                                  AND f.captured_at_ms BETWEEN ? AND ?
                              )
                            ORDER BY s.id DESC LIMIT ?
                            """,
                        arguments: [
                            range.lowerBound, range.upperBound, range.lowerBound, range.upperBound,
                            range.upperBound, range.lowerBound, range.lowerBound, range.upperBound, limit,
                        ])
                } else {
                    rows = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT s.id,a.name,a.bundle_id,s.window_title,s.url,s.started_at_ms,s.ended_at_ms,
                              (SELECT max(id) FROM frames WHERE segment_id=s.id AND capture_kind='display') AS frame_id,
                              s.ended_at_ms AS frame_ms
                            FROM segments s JOIN apps a ON a.id=s.app_id
                            WHERE EXISTS (SELECT 1 FROM frames f WHERE f.segment_id=s.id AND f.capture_kind='display')
                            ORDER BY s.id DESC LIMIT ?
                            """, arguments: [limit])
                }
                for row in rows {
                    guard let frame = row["frame_id"] as Int64? else { continue }
                    let title: String = row["window_title"]
                    let url: String = row["url"]
                    let start: Int64 = row["started_at_ms"]
                    let end: Int64 = row["ended_at_ms"]
                    let timeMS = (row["frame_ms"] as Int64?) ?? end
                    screenResults.append(
                        HUDResult(
                            id: "s\(row["id"] as Int64)", kind: .screen(frameID: frame), appName: row["name"],
                            bundleID: row["bundle_id"], title: title, timeMS: timeMS,
                            snippet: title.isEmpty ? url : title, durationMS: max(0, end - start)))
                }
            }
            if source != .screen {
                let rows: [Row]
                if let range = timeRange {
                    rows = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT m.id,m.title,m.source_bundle_id,m.started_at_ms,m.ended_at_ms,
                              (SELECT max(ended_at_ms) FROM audio_segments a WHERE a.meeting_id=m.id) AS audio_end_ms
                            FROM meetings m
                            WHERE m.started_at_ms <= ?
                              AND COALESCE(m.ended_at_ms,
                                  (SELECT max(ended_at_ms) FROM audio_segments a WHERE a.meeting_id=m.id),
                                  m.started_at_ms) >= ?
                            ORDER BY m.started_at_ms DESC,m.id DESC LIMIT ?
                            """, arguments: [range.upperBound, range.lowerBound, limit])
                } else {
                    rows = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT m.id,m.title,m.source_bundle_id,m.started_at_ms,m.ended_at_ms,
                              (SELECT max(ended_at_ms) FROM audio_segments a WHERE a.meeting_id=m.id) AS audio_end_ms
                            FROM meetings m ORDER BY m.started_at_ms DESC,m.id DESC LIMIT ?
                            """, arguments: [limit])
                }
                let observed = try Self.observedParticipants(db, meetingIDs: rows.map { $0["id"] })
                for row in rows {
                    let id: Int64 = row["id"]
                    let rawTitle: String = row["title"]
                    let bundleID: String = row["source_bundle_id"] ?? "meeting"
                    let appLabel = Self.meetingAppDisplayName(for: bundleID)
                    let start: Int64 = row["started_at_ms"]
                    let end = max(start, (row["ended_at_ms"] as Int64?) ?? (row["audio_end_ms"] as Int64?) ?? start)
                    let duration = max(0, end - start)
                    let participants = observed[id]?.count ?? 0
                    let cleanTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    let displayTitle = cleanTitle.isEmpty ? "\(appLabel) Call" : cleanTitle
                    meetingResults.append(
                        HUDResult(
                            id: "m\(id)", kind: .meeting(meetingID: id, chunkID: nil), appName: appLabel,
                            bundleID: bundleID, title: displayTitle, timeMS: start, snippet: displayTitle,
                            durationMS: duration, participantCount: participants))
                }
            }
            if source == .all, !meetingResults.isEmpty, !screenResults.isEmpty {
                // Reserve slots for recent meetings so high-frequency screen segments today never
                // completely bury yesterday's recorded calls in the combined "All" rail.
                let reservedMeetings = min(meetingResults.count, min(limit / 4, timeRange == nil ? 8 : 20))
                let keptMeetings = Array(meetingResults.prefix(reservedMeetings))
                let screenBudget = max(0, limit - keptMeetings.count)
                let combined = Array(screenResults.prefix(screenBudget)) + keptMeetings
                return combined.sorted { ($0.timeMS, $0.id) > ($1.timeMS, $1.id) }
            }
            return Array(
                (screenResults + meetingResults).sorted { ($0.timeMS, $0.id) > ($1.timeMS, $1.id) }.prefix(limit))
        }
    }

    public func rangeSummary(_ range: ClosedRange<Int64>) async throws -> TimeRangeSummary {
        try await store.pool.read { db in
            try Self.rangeSummary(db, range)
        }
    }

    static func rangeSummary(_ db: Database, _ range: ClosedRange<Int64>) throws -> TimeRangeSummary {
        let frameRow = try Row.fetchOne(
            db,
            sql: """
                SELECT count(*) AS c, min(captured_at_ms) AS lo, max(captured_at_ms) AS hi
                FROM frames WHERE capture_kind='display' AND captured_at_ms BETWEEN ? AND ?
                """, arguments: [range.lowerBound, range.upperBound])
        let frameCount: Int = frameRow?["c"] ?? 0
        // Avoid walking historical segments for a small edit. Bound the temporary
        // distinct set for large ranges by retaining the original existence probe.
        let segCount: Int
        if frameCount <= 4096 {
            segCount =
                try Int.fetchOne(
                    db,
                    sql: """
                        SELECT count(*) FROM (
                            SELECT DISTINCT segment_id FROM frames
                            WHERE capture_kind='display' AND captured_at_ms BETWEEN ? AND ?
                        ) AS visits CROSS JOIN segments s ON s.id=visits.segment_id
                        WHERE s.started_at_ms <= ? AND s.ended_at_ms >= ?
                        """, arguments: [range.lowerBound, range.upperBound, range.upperBound, range.lowerBound]) ?? 0
        } else {
            segCount =
                try Int.fetchOne(
                    db,
                    sql: """
                        SELECT count(*) FROM segments s
                        WHERE s.started_at_ms <= ? AND s.ended_at_ms >= ?
                          AND EXISTS (
                            SELECT 1 FROM frames f WHERE f.segment_id=s.id AND f.capture_kind='display'
                              AND f.captured_at_ms BETWEEN ? AND ?
                          )
                        """,
                    arguments: [range.upperBound, range.lowerBound, range.lowerBound, range.upperBound]) ?? 0
        }
        let meetingCount =
            try Int.fetchOne(
                db,
                sql: """
                    SELECT count(*) FROM meetings m
                    WHERE m.started_at_ms <= ?
                      AND COALESCE(m.ended_at_ms,
                          (SELECT max(ended_at_ms) FROM audio_segments a WHERE a.meeting_id=m.id),
                          m.started_at_ms) >= ?
                    """, arguments: [range.upperBound, range.lowerBound]) ?? 0
        return TimeRangeSummary(
            frameCount: frameCount, segmentCount: segCount, meetingCount: meetingCount,
            firstMS: frameRow?["lo"], lastMS: frameRow?["hi"])
    }

    // MARK: Frames

    public func context(frameID: Int64) async throws -> FrameContext? {
        try await store.pool.read { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT r.segment_id,r.captured_at_ms,r.ocr_status,r.capture_kind,r.pixel_width,r.pixel_height,
                          a.name,a.bundle_id,s.window_title,s.url,s.file_path
                        FROM frames r JOIN segments s ON s.id=r.segment_id JOIN apps a ON a.id=s.app_id WHERE r.id=?
                        """, arguments: [frameID])
            else { return nil }
            func fetchTexts(for targetFrameID: Int64) throws -> [FrameText] {
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT o.source_code,t.body,t.layout_blob FROM text_observations o
                        JOIN text_contents t ON t.id=o.text_content_id WHERE o.frame_id=? ORDER BY o.source_code
                        """, arguments: [targetFrameID]
                ).compactMap { text -> FrameText? in
                    guard let source = TextSource(rawValue: text["source_code"]) else { return nil }
                    // A damaged layout only loses its boxes. The verbatim text stays copyable.
                    let lines = (try? RCL1Codec.decode(text["layout_blob"])) ?? []
                    return FrameText(source: source, body: text["body"], lines: lines)
                }
            }
            var texts = try fetchTexts(for: frameID)
            let ocrStatus: String = row["ocr_status"] ?? ""
            let locatedSources = Set(texts.filter { !$0.lines.isEmpty }.map(\.source))
            let needsDonorOCR = !locatedSources.contains(.visionOCR) || !locatedSources.contains(.paddleOCRHe)
            // A `skipped` frame is a visual duplicate of a recently indexed frame in the same app/segment.
            // Inherit the nearest indexed frame's missing OCR sources so Live Text selection and Copy Text
            // work seamlessly on every frame — even when one source was already inspected on this frame.
            if needsDonorOCR, ocrStatus == "skipped" {
                let segmentID: Int64 = row["segment_id"]
                let capturedAtMS: Int64 = row["captured_at_ms"]
                let bundleID: String = row["bundle_id"]
                let captureKind: String = row["capture_kind"] ?? "display"
                // 1. Prefer the nearest preceding `done` frame in the same segment.
                var donorID: Int64? = try Int64.fetchOne(
                    db,
                    sql: """
                        SELECT id FROM frames
                        WHERE segment_id=? AND ocr_status='done' AND capture_kind=?
                          AND captured_at_ms <= ?
                        ORDER BY captured_at_ms DESC, id DESC LIMIT 1
                        """, arguments: [segmentID, captureKind, capturedAtMS])
                // 2. Next try the nearest following `done` frame in the same segment (within 6s, e.g. settled burst tail).
                if donorID == nil {
                    donorID = try Int64.fetchOne(
                        db,
                        sql: """
                            SELECT id FROM frames
                            WHERE segment_id=? AND ocr_status='done' AND capture_kind=?
                              AND captured_at_ms BETWEEN ? AND ?
                            ORDER BY captured_at_ms ASC, id ASC LIMIT 1
                            """, arguments: [segmentID, captureKind, capturedAtMS, capturedAtMS + 6_000])
                }
                // 3. Finally, if this frame was skipped by cross-segment App-LRU, borrow the closest `done` frame
                //    in the same app within 2 minutes.
                if donorID == nil {
                    donorID = try Int64.fetchOne(
                        db,
                        sql: """
                            SELECT f.id FROM frames f
                            JOIN segments s ON s.id=f.segment_id
                            JOIN apps a ON a.id=s.app_id
                            WHERE a.bundle_id=? AND f.ocr_status='done' AND f.capture_kind=?
                              AND abs(f.captured_at_ms - ?) <= 120000
                            ORDER BY abs(f.captured_at_ms - ?) ASC, f.id DESC LIMIT 1
                            """, arguments: [bundleID, captureKind, capturedAtMS, capturedAtMS])
                }
                if let donorID {
                    let donorOCR = try fetchTexts(for: donorID).filter {
                        $0.source == .visionOCR || $0.source == .paddleOCRHe
                    }
                    let existingSources = Set(texts.map(\.source))
                    for var item in donorOCR where !existingSources.contains(item.source) {
                        item.isBorrowed = true
                        texts.append(item)
                    }
                }
            }
            return FrameContext(
                frameID: frameID, timeMS: row["captured_at_ms"], appName: row["name"], bundleID: row["bundle_id"],
                title: row["window_title"], url: row["url"], filePath: row["file_path"],
                pixelWidth: row["pixel_width"], pixelHeight: row["pixel_height"], texts: texts)
        }
    }

    private static let momentSQL = """
        SELECT r.id,r.captured_at_ms,r.segment_id,r.media_chunk_id,r.frame_index,r.pts_ns,r.preceding_sync_idx,
          c.file_rel_path,c.kind,c.status,k.id AS sync_id,k.pts_ns AS sync_pts
        FROM frames r LEFT JOIN media_chunks c ON c.id=r.media_chunk_id
        LEFT JOIN frames k ON k.media_chunk_id=r.media_chunk_id AND k.frame_index=r.preceding_sync_idx
        """

    public func moments(around anchor: MomentAnchor, radius: Int) async throws -> MomentWindow {
        try await store.pool.read { db in
            let time: Int64
            let id: Int64
            var kindFilter = "display"
            switch anchor {
            case .latest:
                time = .max
                id = .max
            case .time(let instant):
                time = instant
                id = .max
            case .frame(let frame):
                guard
                    let found = try Row.fetchOne(
                        db, sql: "SELECT captured_at_ms, capture_kind FROM frames WHERE id=?", arguments: [frame])
                else { return MomentWindow() }
                time = found["captured_at_ms"]
                kindFilter = found["capture_kind"] ?? "display"
                id = frame
            }
            let before = try Row.fetchAll(
                db,
                sql: """
                    \(Self.momentSQL) WHERE r.capture_kind=? AND (r.captured_at_ms,r.id) <= (?,?)
                    ORDER BY r.captured_at_ms DESC,r.id DESC LIMIT ?
                    """, arguments: [kindFilter, time, id, radius + 1])
            let after = try Row.fetchAll(
                db,
                sql: """
                    \(Self.momentSQL) WHERE r.capture_kind=? AND (r.captured_at_ms,r.id) > (?,?)
                    ORDER BY r.captured_at_ms,r.id LIMIT ?
                    """, arguments: [kindFilter, time, id, radius])
            var files: [Int64: URL?] = [:]
            let moments = (before.reversed() + after).map { row -> Moment in
                var media: MediaRef?
                if let chunk = row["media_chunk_id"] as Int64?, let path = row["file_rel_path"] as String?,
                    let status = row["status"] as String?, ["open", "finalized", "recovered"].contains(status)
                {
                    if files[chunk] == nil { files[chunk] = .some(try? store.paths.mediaFile(path)) }
                    if let file = files[chunk] ?? nil {
                        let index: Int = row["frame_index"] ?? 0
                        var sync: SyncRef?
                        if let syncID = row["sync_id"] as Int64?, let pts = row["sync_pts"] as Int64?,
                            let syncIndex = row["preceding_sync_idx"] as Int?
                        {
                            sync = SyncRef(frameID: syncID, index: syncIndex, ptsNS: pts)
                        }
                        media = MediaRef(
                            chunkID: chunk, file: file, isMovie: row["kind"] as String? == "hevc_mov",
                            frameIndex: index, ptsNS: row["pts_ns"], sync: sync, sealed: status != "open")
                    }
                }
                return Moment(id: row["id"], timeMS: row["captured_at_ms"], segmentID: row["segment_id"], media: media)
            }
            return MomentWindow(
                moments: moments, anchorIndex: before.isEmpty ? nil : before.count - 1,
                reachedStart: before.count <= radius, reachedEnd: after.count < radius)
        }
    }

    public func companionBackgroundMoment(at timeMS: Int64, maxAgeMS: Int64) async throws -> Moment? {
        try await store.pool.read { db in
            let lo = timeMS - max(0, maxAgeMS)
            let hi = timeMS + 15_000
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        \(Self.momentSQL)
                        LEFT JOIN background_captures bc ON bc.frame_id=r.id
                        WHERE r.capture_kind='call_window'
                          AND coalesce(bc.kind, 'call_window')='call_window'
                          AND r.captured_at_ms BETWEEN ? AND ?
                        ORDER BY CASE WHEN r.captured_at_ms <= ? THEN 0 ELSE 1 END,
                                 abs(r.captured_at_ms - ?) ASC, r.id DESC
                        LIMIT 1
                        """, arguments: [lo, hi, timeMS, timeMS])
            else { return nil }
            var media: MediaRef?
            if let chunk = row["media_chunk_id"] as Int64?, let path = row["file_rel_path"] as String?,
                let status = row["status"] as String?, ["open", "finalized", "recovered"].contains(status),
                let file = try? store.paths.mediaFile(path)
            {
                let index: Int = row["frame_index"] ?? 0
                var sync: SyncRef?
                if let syncID = row["sync_id"] as Int64?, let pts = row["sync_pts"] as Int64?,
                    let syncIndex = row["preceding_sync_idx"] as Int?
                {
                    sync = SyncRef(frameID: syncID, index: syncIndex, ptsNS: pts)
                }
                media = MediaRef(
                    chunkID: chunk, file: file, isMovie: row["kind"] as String? == "hevc_mov",
                    frameIndex: index, ptsNS: row["pts_ns"], sync: sync, sealed: status != "open")
            }
            return Moment(id: row["id"], timeMS: row["captured_at_ms"], segmentID: row["segment_id"], media: media)
        }
    }

    public func thumbnail(frameID: Int64) async -> CGImage? {
        guard let queue = store.thumbs?.queue else { return nil }
        let jpeg = try? await queue.read { db in
            try Data.fetchOne(db, sql: "SELECT jpeg_blob FROM thumbnails WHERE frame_id=?", arguments: [frameID])
        }
        guard let jpeg, let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    public func adjacentSync(chunkID: Int64, syncIndex: Int, forward: Bool) async -> SyncRef? {
        let found = try? await store.pool.read { db -> SyncRef? in
            let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT id,frame_index,pts_ns FROM frames WHERE media_chunk_id=? AND is_keyframe=1
                      AND frame_index \(forward ? ">" : "<") ? ORDER BY frame_index \(forward ? "ASC" : "DESC") LIMIT 1
                    """, arguments: [chunkID, syncIndex])
            guard let row, let index = row["frame_index"] as Int?, let pts = row["pts_ns"] as Int64? else { return nil }
            return SyncRef(frameID: row["id"], index: index, ptsNS: pts)
        }
        return found ?? nil
    }

    // MARK: Timeline and meetings

    static func archiveBounds(_ db: Database) throws -> ClosedRange<Int64>? {
        let limits = try Row.fetchOne(
            db,
            sql: """
                SELECT min(lo) AS lo,max(hi) AS hi FROM (
                  SELECT (SELECT min(captured_at_ms) FROM frames) AS lo,
                         (SELECT max(captured_at_ms) FROM frames) AS hi
                  UNION ALL SELECT min(started_at_ms),max(coalesce(ended_at_ms,started_at_ms)) FROM meetings)
                """)
        var bounds: ClosedRange<Int64>?
        if let lo = limits?["lo"] as Int64?, let hi = limits?["hi"] as Int64?, lo <= hi { bounds = lo...hi }
        return bounds
    }

    public func timeline(_ range: ClosedRange<Int64>) async throws -> TimelineData {
        try await store.pool.read { db in
            let bounds = try Self.archiveBounds(db)
            let arguments: StatementArguments = [range.upperBound, range.lowerBound]
            let segments = try Row.fetchAll(
                db,
                sql: """
                    SELECT s.id,s.started_at_ms,s.ended_at_ms,a.bundle_id,a.name FROM segments s
                    JOIN apps a ON a.id=s.app_id
                    WHERE s.started_at_ms<=? AND s.ended_at_ms>=?
                      AND EXISTS (SELECT 1 FROM frames f WHERE f.segment_id=s.id AND f.capture_kind='display')
                    ORDER BY s.started_at_ms,s.id LIMIT 6000
                    """, arguments: arguments
            ).map {
                TimelineSegment(
                    id: $0["id"], startMS: $0["started_at_ms"], endMS: $0["ended_at_ms"], bundleID: $0["bundle_id"],
                    appName: $0["name"])
            }
            let gaps = try Row.fetchAll(
                db,
                sql: """
                    SELECT started_at_ms,ended_at_ms,pipeline,reason FROM capture_gaps
                    WHERE pipeline IN ('all','visual') AND started_at_ms<=?
                      AND (ended_at_ms IS NULL OR ended_at_ms>=?)
                    ORDER BY started_at_ms LIMIT 2000
                    """, arguments: arguments
            ).map {
                TimelineGap(
                    startMS: $0["started_at_ms"], endMS: $0["ended_at_ms"], pipeline: $0["pipeline"],
                    reason: $0["reason"])
            }
            let meetings = try Row.fetchAll(
                db,
                sql: """
                    SELECT id,started_at_ms,ended_at_ms,title FROM meetings
                    WHERE started_at_ms<=? AND (ended_at_ms IS NULL OR ended_at_ms>=?)
                    ORDER BY started_at_ms LIMIT 500
                    """, arguments: arguments
            ).map {
                TimelineMeeting(
                    id: $0["id"], startMS: $0["started_at_ms"], endMS: $0["ended_at_ms"], title: $0["title"])
            }
            return TimelineData(range: range, bounds: bounds, segments: segments, gaps: gaps, meetings: meetings)
        }
    }

    public func meeting(id: Int64) async throws -> MeetingDetail? {
        try await store.pool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM meetings WHERE id=?", arguments: [id])
            else { return nil }
            let tracks = try Row.fetchAll(
                db,
                sql: """
                    SELECT id,channel,file_rel_path,status,started_at_ms,ended_at_ms FROM audio_segments
                    WHERE meeting_id=? ORDER BY started_at_ms,id
                    """, arguments: [id]
            ).compactMap { track -> AudioTrack? in
                // An open file has no movie header yet and cannot be played.
                guard let end = track["ended_at_ms"] as Int64? else { return nil }
                let playable = ["finalized", "recovered"].contains(track["status"] as String)
                let file = playable ? try? store.paths.mediaFile(track["file_rel_path"], audio: true) : nil
                return AudioTrack(
                    id: track["id"], channel: track["channel"], file: file, startMS: track["started_at_ms"],
                    endMS: end)
            }
            let chunks = try Row.fetchAll(
                db,
                sql: """
                    SELECT id,audio_segment_id,audio_offset_ms,started_at_ms,ended_at_ms,channel,speaker_label,
                      language,engine,text,word_timings_blob FROM transcript_chunks
                    WHERE meeting_id=? AND is_final=1 ORDER BY started_at_ms,id
                    """, arguments: [id]
            ).map { chunk -> TranscriptChunk in
                let text: String = chunk["text"]
                return TranscriptChunk(
                    id: chunk["id"], audioSegmentID: chunk["audio_segment_id"],
                    audioOffsetMS: chunk["audio_offset_ms"], startMS: chunk["started_at_ms"],
                    endMS: chunk["ended_at_ms"], channel: chunk["channel"], speaker: chunk["speaker_label"],
                    language: chunk["language"], engine: chunk["engine"], text: text,
                    words: MeetingPlaybackController.decodeWordTimings(
                        chunk["word_timings_blob"] as Data? ?? Data(), text: text))
            }
            let start: Int64 = row["started_at_ms"]
            let ends = [row["ended_at_ms"] as Int64?, tracks.map(\.endMS).max(), chunks.map(\.endMS).max()]
            let end = max(start, ends.compactMap { $0 }.max() ?? start)
            let participants = try Self.observedParticipants(db, meetingIDs: [id])[id] ?? []
            // Representative visual moments across the meeting: one frame per distinct segment /
            // window transition, plus evenly distributed checkpoints when a single window stayed up.
            let frameRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT f.id, f.captured_at_ms, f.segment_id, a.name, a.bundle_id, s.window_title
                    FROM frames f JOIN segments s ON s.id=f.segment_id JOIN apps a ON a.id=s.app_id
                    WHERE f.capture_kind='display' AND f.captured_at_ms BETWEEN ? AND ?
                    ORDER BY f.captured_at_ms ASC, f.id ASC LIMIT 600
                    """, arguments: [start, max(start + 1000, end)])
            var moments: [MeetingVisualMoment] = []
            var lastKey = ""
            for f in frameRows {
                let appName: String = f["name"]
                let winTitle: String = f["window_title"]
                let key = appName + "\u{1}" + winTitle
                if key != lastKey {
                    lastKey = key
                    moments.append(
                        MeetingVisualMoment(
                            id: f["id"], timeMS: f["captured_at_ms"], appName: appName, title: winTitle,
                            bundleID: f["bundle_id"]))
                }
            }
            if moments.count <= 1 && frameRows.count >= 3 {
                // Single steady window (e.g. Zoom gallery stayed in front): pick up to 5 evenly spaced moments.
                let picks = min(5, frameRows.count)
                moments = (0..<picks).map { i in
                    let idx = picks == 1 ? 0 : (i * (frameRows.count - 1)) / (picks - 1)
                    let f = frameRows[idx]
                    return MeetingVisualMoment(
                        id: f["id"], timeMS: f["captured_at_ms"], appName: f["name"], title: f["window_title"],
                        bundleID: f["bundle_id"])
                }
            } else if moments.count > 12 {
                let stride = Double(moments.count - 1) / 11.0
                moments = (0..<12).map { moments[Int((Double($0) * stride).rounded())] }
            }

            // Background call-window snapshots captured while another app was in front during this call.
            let callRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT f.id, f.captured_at_ms, a.name, a.bundle_id, s.window_title,
                           coalesce(bc.is_slide_keyframe, 0) AS is_slide_keyframe,
                           coalesce(bc.slide_change_score, 0) AS slide_change_score
                    FROM frames f JOIN segments s ON s.id=f.segment_id JOIN apps a ON a.id=s.app_id
                    LEFT JOIN background_captures bc ON bc.frame_id=f.id
                    WHERE f.capture_kind='call_window'
                      AND coalesce(bc.kind, 'call_window')='call_window'
                      AND f.captured_at_ms BETWEEN ? AND ?
                    ORDER BY f.captured_at_ms ASC, f.id ASC LIMIT 120
                    """, arguments: [start, max(start + 1000, end)])
            var callWindowMoments = callRows.map { f in
                MeetingVisualMoment(
                    id: f["id"], timeMS: f["captured_at_ms"], appName: f["name"], title: f["window_title"],
                    bundleID: f["bundle_id"],
                    isSlideKeyframe: (f["is_slide_keyframe"] as Int? ?? 0) != 0,
                    slideChangeScore: f["slide_change_score"] as Double? ?? 0)
            }
            if callWindowMoments.count > 16 {
                let stride = Double(callWindowMoments.count - 1) / 15.0
                callWindowMoments = (0..<16).map { callWindowMoments[Int((Double($0) * stride).rounded())] }
            }
            let brief = try MeetingBriefRecord.fetch(from: db, meetingID: id)
            return MeetingDetail(
                id: id, title: row["title"], startMS: start, endMS: end,
                languageMode: MeetingLanguageMode(rawValue: row["language_mode"]) ?? .auto,
                sourceBundleID: row["source_bundle_id"] ?? "", tracks: tracks, chunks: chunks,
                participants: participants, visualMoments: moments, callWindowMoments: callWindowMoments,
                brief: brief)
        }
    }

    /// Both HUD surfaces add the local user once. Invitations and inferred calendar
    /// aliases belong in speaker review, never in the list of observed attendees.
    private static func observedParticipants(_ db: Database, meetingIDs: [Int64]) throws -> [Int64: [String]] {
        guard !meetingIDs.isEmpty, try db.tableExists("meeting_events") else { return [:] }
        let owner = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let owners = owner.isEmpty ? [] : [owner]
        var inputs: [Int64: [RosterParticipantInput]] = [:]
        // Fetch the visible meetings together, including for a time-filtered list.
        for offset in stride(from: 0, to: meetingIDs.count, by: 500) {
            let ids = Array(meetingIDs.dropFirst(offset).prefix(500))
            let request: SQLRequest<Row> = """
                SELECT meeting_id, display_name, email FROM meeting_participants
                WHERE meeting_id IN \(ids) AND in_call=1
                """
            let rows = try request.fetchCursor(db)
            while let row = try rows.next() {
                inputs[row["meeting_id"], default: []].append(
                    RosterParticipantInput(displayName: row["display_name"], email: row["email"], inCall: true))
            }
        }
        return inputs.mapValues {
            SpeakerIdentitySanitizer.canonicalizeRoster($0, ownerNames: owners).participants.map(\.displayName)
        }
    }

    private static func fetchParticipants(_ db: Database, meetingID: Int64) throws -> [RosterParticipantInput] {
        let hasV10 = (try? db.tableExists("meeting_events")) ?? false
        if hasV10 {
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT display_name, email, invited, in_call
                    FROM meeting_participants WHERE meeting_id=?
                    ORDER BY in_call DESC, invited DESC, display_name ASC
                    """, arguments: [meetingID])
            return rows.map {
                RosterParticipantInput(
                    displayName: $0["display_name"],
                    email: $0["email"],
                    invited: ($0["invited"] as Int? ?? 0) != 0,
                    inCall: ($0["in_call"] as Int? ?? 0) != 0)
            }
        }
        let names = try String.fetchAll(
            db,
            sql: "SELECT display_name FROM meeting_participants WHERE meeting_id=? ORDER BY display_name",
            arguments: [meetingID])
        return names.map { RosterParticipantInput(displayName: $0, email: nil, invited: false, inCall: false) }
    }

    public func knownSpeakers(forMeeting meetingID: Int64? = nil) async -> [String] {
        let ownerName = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let owners = ownerName.isEmpty ? [] : [ownerName]
        return
            (try? await store.pool.read { db in
                var result: [String] = []
                var seen: Set<String> = []
                if let meetingID {
                    let rawRoster = try Self.fetchParticipants(db, meetingID: meetingID)
                    let (canonical, _) = SpeakerIdentitySanitizer.canonicalizeRoster(rawRoster, ownerNames: owners)
                    for person in canonical where person.kind == .human {
                        if seen.insert(person.displayName.lowercased()).inserted {
                            result.append(person.displayName)
                        }
                    }
                }
                let saved = try String.fetchAll(
                    db, sql: "SELECT display_name FROM speakers ORDER BY updated_at_ms DESC LIMIT 20")
                for name in saved
                where SpeakerIdentitySanitizer.classify(name, ownerNames: owners) == .human
                    && seen.insert(name.lowercased()).inserted
                {
                    result.append(name)
                }
                return result
            }) ?? []
    }

    public func speakerSuggestions(forMeeting meetingID: Int64, label: String) async -> SpeakerSuggestionSheet {
        await speakerSuggestions(forMeeting: meetingID, label: label, near: nil)
    }

    public func speakerSuggestions(forMeeting meetingID: Int64, label: String, near timeMS: Int64?) async
        -> SpeakerSuggestionSheet
    {
        let ownerName = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let owners = ownerName.isEmpty ? [] : [ownerName]
        // Read just the isolated Zoom stills for this label, outside the HUD database read.
        // An unavailable archive, missing cached OCR, or a revision change leaves manual entry intact.
        let rev = try? await store.pool.read { db in
            try Int64.fetchOne(db, sql: "SELECT transcript_revision FROM meetings WHERE id=?", arguments: [meetingID])
        }
        let review: ZoomSpeakerCues.Review?
        if let rev, rev > 0 {
            review = try? await ZoomSpeakerCues.review(
                store: store, meetingID: meetingID, revision: rev,
                scope: Scope(), label: label, near: timeMS)
        } else {
            review = nil
        }
        return
            (try? await store.pool.read { db in
                let chunkRows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT id, started_at_ms, ended_at_ms, channel, speaker_label, text
                        FROM transcript_chunks
                        WHERE meeting_id=? AND is_final=1
                        ORDER BY started_at_ms ASC, id ASC
                        """, arguments: [meetingID])
                let chunks = chunkRows.enumerated().map { idx, row in
                    SpeakerChunkInput(
                        index: idx, id: row["id"], startMS: row["started_at_ms"], endMS: row["ended_at_ms"],
                        channel: row["channel"], speakerLabel: row["speaker_label"], text: row["text"])
                }

                let centroidRows = try Row.fetchAll(
                    db,
                    sql: "SELECT speaker_label, embedding_blob FROM meeting_speakers WHERE meeting_id=?",
                    arguments: [meetingID])
                var meetingCentroids: [String: [Float]] = [:]
                for row in centroidRows {
                    guard let spLabel: String = row["speaker_label"], let blob: Data = row["embedding_blob"] else {
                        continue
                    }
                    let emb = VoiceprintCodec.unpack(blob)
                    if !emb.isEmpty { meetingCentroids[spLabel] = emb }
                }

                let participants = try Self.fetchParticipants(db, meetingID: meetingID)
                let hintRows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT observed_at_ms, speaker_name, source FROM meeting_speaker_hints
                        WHERE meeting_id=? ORDER BY observed_at_ms ASC
                        """, arguments: [meetingID])
                let sameRevision =
                    review != nil
                    && (try? Int64.fetchOne(
                        db, sql: "SELECT transcript_revision FROM meetings WHERE id=?", arguments: [meetingID])) == rev
                let hints = hintRows.map {
                    SpeakerHint(
                        observedAtMS: $0["observed_at_ms"], speakerName: $0["speaker_name"], source: $0["source"])
                }

                let vpRows = try Row.fetchAll(
                    db,
                    sql:
                        "SELECT id, display_name, embedding_blob, sample_count FROM speakers ORDER BY updated_at_ms DESC"
                )
                let voiceprints = vpRows.compactMap { row -> SavedVoiceprint? in
                    guard let blob: Data = row["embedding_blob"] else { return nil }
                    let emb = VoiceprintCodec.unpack(blob)
                    guard !emb.isEmpty else { return nil }
                    return SavedVoiceprint(
                        id: row["id"], displayName: row["display_name"], embedding: emb,
                        sampleCount: row["sample_count"])
                }

                // Load up to 20 most recent prior meetings' centroids in two bounded O(1) queries
                // (never scaling with full archive history and avoiding per-meeting N+1 queries).
                let priorMeetingIDs = try Int64.fetchAll(
                    db,
                    sql: """
                        SELECT DISTINCT m.id
                        FROM meetings m
                        JOIN meeting_speakers ms ON ms.meeting_id = m.id
                        WHERE m.id != ?
                        ORDER BY m.started_at_ms DESC, m.id DESC
                        LIMIT 20
                        """, arguments: [meetingID])
                var priorCentroids: [PriorMeetingSpeakerCentroid] = []
                if !priorMeetingIDs.isEmpty {
                    let placeholders = priorMeetingIDs.map { _ in "?" }.joined(separator: ",")
                    let priorArgs = StatementArguments(priorMeetingIDs)
                    let priorRows = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT meeting_id, speaker_label, embedding_blob
                            FROM meeting_speakers
                            WHERE meeting_id IN (\(placeholders))
                            """, arguments: priorArgs)
                    var priorByMeeting: [Int64: [(label: String, emb: [Float])]] = [:]
                    for row in priorRows {
                        guard let mid: Int64 = row["meeting_id"],
                            let spLabel: String = row["speaker_label"],
                            let blob: Data = row["embedding_blob"]
                        else { continue }
                        let emb = VoiceprintCodec.unpack(blob)
                        if !emb.isEmpty {
                            priorByMeeting[mid, default: []].append((spLabel, emb))
                        }
                    }
                    let enrolledNamesLower = Set(voiceprints.map { $0.displayName.lowercased() })
                    var rosterByPriorMeeting: [Int64: [RosterParticipantInput]] = [:]
                    let hasV10 = (try? db.tableExists("meeting_events")) ?? false
                    let rSQL =
                        hasV10
                        ? "SELECT meeting_id, display_name, email, invited, in_call FROM meeting_participants WHERE meeting_id IN (\(placeholders))"
                        : "SELECT meeting_id, display_name, NULL AS email, 0 AS invited, 0 AS in_call FROM meeting_participants WHERE meeting_id IN (\(placeholders))"
                    for row in try Row.fetchAll(db, sql: rSQL, arguments: priorArgs) {
                        guard let mid: Int64 = row["meeting_id"] else { continue }
                        rosterByPriorMeeting[mid, default: []].append(
                            RosterParticipantInput(
                                displayName: row["display_name"],
                                email: row["email"],
                                invited: (row["invited"] as Int? ?? 0) != 0,
                                inCall: (row["in_call"] as Int? ?? 0) != 0))
                    }
                    for (priorID, entries) in priorByMeeting {
                        let priorRoster = rosterByPriorMeeting[priorID] ?? []
                        let (canonical, _) = SpeakerIdentitySanitizer.canonicalizeRoster(
                            priorRoster, ownerNames: owners)
                        let inCallHumans = canonical.filter { $0.inCall && $0.kind == .human }
                        let inCallNamesLower = Set(inCallHumans.map { $0.displayName.lowercased() })
                        let soleInCallHuman: String? =
                            (entries.count == 1 && inCallHumans.count == 1) ? inCallHumans[0].displayName : nil
                        for entry in entries {
                            let isHumanLabel =
                                !SpeakerIdentitySanitizer.isGenericSpeakerLabel(entry.label)
                                && SpeakerIdentitySanitizer.classify(entry.label, ownerNames: owners) == .human
                            let labelKey = entry.label.lowercased()
                            if isHumanLabel
                                && (enrolledNamesLower.contains(labelKey) || inCallNamesLower.contains(labelKey))
                            {
                                // Require either an enrolled voiceprint OR independent in-call roster
                                // corroboration so opted-out/unverified prior manual labels never leak.
                                priorCentroids.append(
                                    PriorMeetingSpeakerCentroid(
                                        meetingID: priorID, speakerLabel: entry.label, embedding: entry.emb,
                                        corroboratedName: entry.label,
                                        explicitlyNamedInPriorMeeting: enrolledNamesLower.contains(labelKey)))
                            } else if let soleInCallHuman {
                                priorCentroids.append(
                                    PriorMeetingSpeakerCentroid(
                                        meetingID: priorID, speakerLabel: entry.label, embedding: entry.emb,
                                        corroboratedName: soleInCallHuman, explicitlyNamedInPriorMeeting: false))
                            }
                        }
                    }
                }

                return SpeakerSuggestionEngine.build(
                    selectedLabel: label,
                    chunks: chunks,
                    meetingCentroids: meetingCentroids,
                    participants: participants,
                    hints: hints + (sameRevision ? review?.hints ?? [] : []),
                    savedVoiceprints: voiceprints,
                    priorMeetingCentroids: priorCentroids,
                    ownerNames: owners,
                    incompleteZoomTurn: sameRevision ? review?.incompleteTurnID : nil)
            }) ?? SpeakerSuggestionSheet(selectedLabel: label)
    }

    /// Renames a speaker across all remote utterances of a meeting (triggers FTS5 update automatically)
    /// and optionally learns/updates their local voiceprint when a per-meeting centroid exists.
    @discardableResult
    public func renameSpeaker(meetingID: Int64, from oldLabel: String, to newName: String) async throws -> Bool {
        try await renameSpeaker(meetingID: meetingID, from: oldLabel, to: newName, learnVoice: true)
    }

    @discardableResult
    public func renameSpeaker(
        meetingID: Int64, from oldLabel: String, to newName: String, learnVoice: Bool
    ) async throws -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != oldLabel else { return false }
        let nowMS = Timestamp.now
        return try await store.pool.write { [paths = store.paths] db in
            // Capture timestamps of matching remote chunks before rewriting so we can persist
            // durable `'manual'` hints (preserving manual renames across EN/HE repair re-runs).
            let anchorTimes: [Int64]
            if oldLabel == "System" || oldLabel == "remote" {
                anchorTimes = try Int64.fetchAll(
                    db,
                    sql: """
                        SELECT started_at_ms FROM transcript_chunks
                        WHERE meeting_id=? AND channel='system'
                          AND (speaker_label=? OR speaker_label='' OR speaker_label='remote')
                        ORDER BY (ended_at_ms - started_at_ms) DESC, started_at_ms ASC LIMIT 6
                        """, arguments: [meetingID, oldLabel])
            } else {
                anchorTimes = try Int64.fetchAll(
                    db,
                    sql: """
                        SELECT started_at_ms FROM transcript_chunks
                        WHERE meeting_id=? AND channel='system' AND speaker_label=?
                        ORDER BY (ended_at_ms - started_at_ms) DESC, started_at_ms ASC LIMIT 6
                        """, arguments: [meetingID, oldLabel])
            }

            try db.execute(
                sql: """
                    UPDATE transcript_chunks SET speaker_label=?
                    WHERE meeting_id=? AND channel='system' AND speaker_label=?
                    """, arguments: [trimmed, meetingID, oldLabel])
            var changedRows = db.changesCount
            // Also handle legacy unlabeled rows where speaker_label was empty or 'remote'.
            if oldLabel == "System" || oldLabel == "remote" {
                try db.execute(
                    sql: """
                        UPDATE transcript_chunks SET speaker_label=?
                        WHERE meeting_id=? AND channel='system' AND (speaker_label='' OR speaker_label='remote')
                        """, arguments: [trimmed, meetingID])
                changedRows += db.changesCount
            }
            // A stale sheet can still reference a cached centroid with no matching turns.
            guard changedRows > 0 else { return false }
            // Remove stale prior manual hints for the old label or same anchor timestamps so
            // updating a manual correction never propagates the previous name on repair.
            try db.execute(
                sql: "DELETE FROM meeting_speaker_hints WHERE meeting_id=? AND source='manual' AND speaker_name=?",
                arguments: [meetingID, oldLabel])
            for ts in anchorTimes {
                try db.execute(
                    sql: """
                        DELETE FROM meeting_speaker_hints
                        WHERE meeting_id=? AND source='manual' AND observed_at_ms=?
                        """, arguments: [meetingID, ts])
                try db.execute(
                    sql: """
                        INSERT INTO meeting_speaker_hints(meeting_id, observed_at_ms, speaker_name, source)
                        VALUES(?,?,?,'manual')
                        """, arguments: [meetingID, ts, trimmed])
            }
            // Always invalidate stale cached briefs and publish a new transcript revision inside
            // the rename transaction, even when no per-meeting diarization centroid exists.
            try db.execute(sql: "DELETE FROM meeting_briefs WHERE meeting_id=?", arguments: [meetingID])
            try db.execute(
                sql: "UPDATE meetings SET brief_status='pending' WHERE id=? AND brief_status='done'",
                arguments: [meetingID])
            try MeetingEvents.bumpInputVersion(db, meetingID: meetingID)
            try MeetingEvents.publishReadyIfChanged(
                db, paths: paths, meetingID: meetingID, allowLegacyPromotion: true, nowMS: nowMS)
            guard
                let blob = try Data.fetchOne(
                    db,
                    sql: "SELECT embedding_blob FROM meeting_speakers WHERE meeting_id=? AND speaker_label=?",
                    arguments: [meetingID, oldLabel])
            else { return false }
            let incoming = VoiceprintCodec.unpack(blob)
            guard !incoming.isEmpty else { return false }

            // When the user explicitly opted out of voice learning (or entered a non-human label),
            // drop the untrusted cluster centroid instead of promoting it under the new name so it
            // can never leak into later meetings' cross-call matching.
            guard learnVoice, SpeakerIdentitySanitizer.classify(trimmed) == .human else {
                if !learnVoice {
                    try db.execute(
                        sql: "DELETE FROM meeting_speakers WHERE meeting_id=? AND speaker_label=?",
                        arguments: [meetingID, oldLabel])
                }
                return false
            }

            // Move the per-meeting centroid under the new label (merging if the target name already exists in this call).
            if let existingMeetingBlob = try Data.fetchOne(
                db,
                sql: "SELECT embedding_blob FROM meeting_speakers WHERE meeting_id=? AND speaker_label=?",
                arguments: [meetingID, trimmed])
            {
                let mergedMeeting = VoiceprintCodec.merge(
                    existing: VoiceprintCodec.unpack(existingMeetingBlob), count: 1, incoming: incoming)
                try db.execute(
                    sql: "UPDATE meeting_speakers SET embedding_blob=? WHERE meeting_id=? AND speaker_label=?",
                    arguments: [VoiceprintCodec.pack(mergedMeeting), meetingID, trimmed])
                try db.execute(
                    sql: "DELETE FROM meeting_speakers WHERE meeting_id=? AND speaker_label=?",
                    arguments: [meetingID, oldLabel])
            } else {
                try db.execute(
                    sql: "UPDATE meeting_speakers SET speaker_label=? WHERE meeting_id=? AND speaker_label=?",
                    arguments: [trimmed, meetingID, oldLabel])
            }

            // Upsert or merge into the persistent cross-meeting voiceprint table.
            if let row = try Row.fetchOne(
                db,
                sql:
                    "SELECT id, embedding_blob, sample_count FROM speakers WHERE display_name=? COLLATE NOCASE ORDER BY id LIMIT 1",
                arguments: [trimmed])
            {
                let id: Int64 = row["id"]
                let existing = VoiceprintCodec.unpack(row["embedding_blob"])
                let count: Int = row["sample_count"]
                let merged = VoiceprintCodec.merge(existing: existing, count: count, incoming: incoming)
                try db.execute(
                    sql: "UPDATE speakers SET embedding_blob=?, sample_count=?, updated_at_ms=? WHERE id=?",
                    arguments: [VoiceprintCodec.pack(merged), count + 1, nowMS, id])
            } else {
                try db.execute(
                    sql: """
                        INSERT INTO speakers(display_name, embedding_blob, sample_count, updated_at_ms)
                        VALUES(?,?,1,?)
                        """, arguments: [trimmed, VoiceprintCodec.pack(incoming), nowMS])
            }
            return true
        }
    }

    /// Renames ONLY one remote transcript chunk, guarded by stable chunk ID and expected current
    /// label. Invalidates the split cluster's per-meeting centroid. Leaves all saved voices
    /// and manual hints untouched and never relabels the rest of the cluster.
    /// Scoped to the current transcript revision without requiring a schema migration.
    @discardableResult
    public func renameSpeakerChunk(
        meetingID: Int64, chunkID: Int64, expectedLabel: String, to newName: String
    ) async throws -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != expectedLabel else { return false }
        let nowMS = Timestamp.now
        return try await store.pool.write { [paths = store.paths] db in
            guard
                let currentRaw = try String.fetchOne(
                    db,
                    sql: "SELECT speaker_label FROM transcript_chunks WHERE id=? AND meeting_id=? AND channel='system'",
                    arguments: [chunkID, meetingID])
            else { return false }
            let matchesExpected: Bool
            if expectedLabel == "System" || expectedLabel == "remote" {
                matchesExpected = currentRaw == expectedLabel || currentRaw.isEmpty || currentRaw == "remote"
            } else {
                matchesExpected = currentRaw == expectedLabel
            }
            guard matchesExpected, currentRaw != trimmed else { return false }

            try db.execute(
                sql: "UPDATE transcript_chunks SET speaker_label=? WHERE id=? AND meeting_id=? AND channel='system'",
                arguments: [trimmed, chunkID, meetingID])
            guard db.changesCount == 1 else { return false }
            // The original centroid can cover both speakers. A later whole-label rename
            // must not promote that mixed sample into the cross-meeting voice library.
            try db.execute(
                sql: "DELETE FROM meeting_speakers WHERE meeting_id=? AND speaker_label=?",
                arguments: [meetingID, currentRaw])

            try db.execute(sql: "DELETE FROM meeting_briefs WHERE meeting_id=?", arguments: [meetingID])
            try db.execute(
                sql: "UPDATE meetings SET brief_status='pending' WHERE id=? AND brief_status='done'",
                arguments: [meetingID])
            try MeetingEvents.bumpInputVersion(db, meetingID: meetingID)
            try MeetingEvents.publishReadyIfChanged(
                db, paths: paths, meetingID: meetingID, allowLegacyPromotion: true, nowMS: nowMS)
            return true
        }
    }
}
