import CryptoKit
import Dispatch
import Foundation
import GRDB
import RecalldCore
import RecalldEmbed

/// Tuning knobs for the serial idle-on-AC neural embedding indexer.
public struct NeuralIndexingPolicy: Sendable, Equatable {
    public var idleThresholdSeconds: TimeInterval
    public var screenWindowTokens: Int
    public var maxWindowsPerFrame: Int
    public var transcriptWindowTokens: Int
    public var transcriptOverlapTokens: Int
    public var maxWindowsPerTranscript: Int
    public var briefWindowTokens: Int
    public var maxWindowsPerBrief: Int
    public var batchSize: Int
    public var interWindowPause: Duration

    public init(
        idleThresholdSeconds: TimeInterval = 120,
        screenWindowTokens: Int = 64,
        maxWindowsPerFrame: Int = 8,
        transcriptWindowTokens: Int = 128,
        transcriptOverlapTokens: Int = 16,
        maxWindowsPerTranscript: Int = 8,
        briefWindowTokens: Int = 64,
        maxWindowsPerBrief: Int = 4,
        batchSize: Int = 16,
        interWindowPause: Duration = .zero
    ) {
        self.idleThresholdSeconds = max(0, idleThresholdSeconds)
        self.screenWindowTokens = max(16, min(128, screenWindowTokens))
        self.maxWindowsPerFrame = max(1, maxWindowsPerFrame)
        self.transcriptWindowTokens = max(16, min(128, transcriptWindowTokens))
        self.transcriptOverlapTokens = max(0, min(64, transcriptOverlapTokens))
        self.maxWindowsPerTranscript = max(1, maxWindowsPerTranscript)
        self.briefWindowTokens = max(16, min(128, briefWindowTokens))
        self.maxWindowsPerBrief = max(1, maxWindowsPerBrief)
        self.batchSize = max(1, batchSize)
        self.interWindowPause = interWindowPause
    }
}

/// Pure, deterministic windowing, within-visit exact line deduplication, and source-revision hashing.
public enum NeuralWindowBuilder {
    /// Emits only non-empty trimmed lines not yet seen in the current visit segment.
    /// Bounds `seenLines` to `maxTrackedLines` so pathological infinite scrolls cannot grow RAM unboundedly.
    public static func deduplicateVisitLines(
        body: String, seenLines: inout Set<String>, maxTrackedLines: Int = 4096
    ) -> String {
        var novel: [String] = []
        for rawLine in body.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if seenLines.contains(line) { continue }
            if seenLines.count >= maxTrackedLines { seenLines.removeAll(keepingCapacity: true) }
            seenLines.insert(line)
            novel.append(line)
        }
        return novel.joined(separator: "\n")
    }

    /// Chunks text into compact word-aligned windows sized to fit cleanly within `tokenLimit` BPE tokens
    /// across both English and Hebrew scripts without mid-word splits.
    public static func chunkWindows(
        text: String, prefix: String? = nil, approxWordsPerWindow: Int, overlapWords: Int = 0, maxWindows: Int
    ) -> [String] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let cleanPrefix = prefix?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else {
            if let cleanPrefix, !cleanPrefix.isEmpty { return [cleanPrefix] }
            return []
        }
        let step = max(1, approxWordsPerWindow - max(0, min(overlapWords, approxWordsPerWindow - 1)))
        var windows: [String] = []
        windows.reserveCapacity(min(maxWindows, (words.count / step) + 1))
        var start = 0
        while start < words.count && windows.count < maxWindows {
            let end = min(words.count, start + approxWordsPerWindow)
            let bodySlice = words[start..<end].joined(separator: " ")
            if windows.isEmpty, let cleanPrefix, !cleanPrefix.isEmpty {
                windows.append("\(cleanPrefix): \(bodySlice)")
            } else {
                windows.append(bodySlice)
            }
            if end >= words.count { break }
            start += step
        }
        return windows
    }

    public static func buildScreenWindows(
        appName: String, windowTitle: String, novelBody: String, fallbackBody: String,
        includeHeader: Bool, maxWindows: Int = 8
    ) -> [String] {
        let header: String? =
            if includeHeader {
                windowTitle.isEmpty ? appName : "\(appName) — \(windowTitle)"
            } else {
                nil
            }
        let sourceText = novelBody.isEmpty ? fallbackBody : novelBody
        let cap = novelBody.isEmpty ? 1 : maxWindows
        // ~38 whitespace-delimited words comfortably stays within 64 BPE tokens for bilingual EN/HE text.
        return chunkWindows(
            text: sourceText, prefix: header, approxWordsPerWindow: 38, overlapWords: 0, maxWindows: cap)
    }

    public static func buildTranscriptWindows(
        speaker: String, text: String, maxWindows: Int = 8
    ) -> [String] {
        let cleanSpeaker = speaker.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = cleanSpeaker.isEmpty ? nil : cleanSpeaker
        // ~76 words stays within the 128-token local-attention window with 12-word sliding overlap.
        return chunkWindows(
            text: text, prefix: prefix, approxWordsPerWindow: 76, overlapWords: 12, maxWindows: maxWindows)
    }

    public static func buildBriefWindows(searchableText: String, maxWindows: Int = 4) -> [String] {
        chunkWindows(
            text: searchableText, prefix: nil, approxWordsPerWindow: 40, overlapWords: 0, maxWindows: maxWindows)
    }

    /// 32-byte SHA-256 fingerprint of a source item's exact identity and revision payload.
    public static func sourceRevision(kind: String, itemID: Int64, publishedSeq: Int64, content: String) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data("\(kind)|\(itemID)|\(publishedSeq)|".utf8))
        hasher.update(data: Data(content.utf8))
        return Data(hasher.finalize())
    }
}

/// Abstract embedding backend for `NeuralIndexer` so production uses `RecalldEmbed` while tests
/// can drive deterministic, fast, or fault-injecting backends without requiring 200 MB model weights.
public protocol NeuralEmbeddingBackend: Sendable {
    var generation: String { get }
    var dimension: Int { get }
    /// Encodes `text` with `tokenLimit` into a 388-byte quantized `vec_q8` payload (or `nil` if degenerate).
    func embedWindow(_ text: String, tokenLimit: Int) async throws -> Data?
    /// Drops any mapped weights / runtime buffers immediately.
    func releaseMemory() async
}

/// Production `RecalldEmbed` backend with lazy mmap leasing and automatic unload on memory pressure.
public actor BekkoNeuralBackend: NeuralEmbeddingBackend {
    public nonisolated let generation: String
    public nonisolated let dimension: Int
    private let packDirectory: URL
    private let pinnedManifestSHA256: String?
    private var runtime: BekkoRuntime?
    private var memoryPressureSource: (any DispatchSourceMemoryPressure)?

    public init(packDirectory: URL, generation: String, dimension: Int = 384, pinnedManifestSHA256: String? = nil) {
        self.packDirectory = packDirectory
        self.generation = generation
        self.dimension = dimension
        self.pinnedManifestSHA256 = pinnedManifestSHA256
    }

    private func ensureMemoryPressureMonitor() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: DispatchQueue.global(qos: .utility))
        source.setEventHandler { [weak self] in
            Task { await self?.releaseMemory() }
        }
        source.resume()
        memoryPressureSource = source
    }

    private func ensureRuntime() throws -> BekkoRuntime {
        if let runtime { return runtime }
        ensureMemoryPressureMonitor()
        let loaded = try BekkoPackLoader.openFast(in: packDirectory, pinnedManifestSHA256: pinnedManifestSHA256)
        guard loaded.manifest.generation == generation, loaded.manifest.dimension == dimension else {
            throw EmbedError.manifestMismatch
        }
        runtime = loaded
        return loaded
    }

    public func embedWindow(_ text: String, tokenLimit: Int) async throws -> Data? {
        let rt = try ensureRuntime()
        let vec = try rt.embedText(text, tokenLimit: tokenLimit)
        return QuantizedVectorCodec.encode(vec)
    }

    public func releaseMemory() async {
        runtime = nil
    }
}

/// Serial, idle-on-AC, resumable neural embedding indexer writing to `neural_windows`.
///
/// Guarantees:
/// - Never runs on battery, Low Power Mode, critical/serious thermals, active calls, or user activity.
/// - Re-checks `shouldContinue()` before every single window encode for millisecond-level abort on
///   AC unplug or keyboard/mouse input.
/// - Never resurrects deleted or mutated evidence: verifies live source existence and exact
///   `source_revision` inside the SQLite commit transaction (matching `MutationGenResurrection.tla`).
/// - Releases the mmap lease as soon as the queue drains or indexing pauses.
public actor NeuralIndexer {
    private let store: DatabaseStore
    private let backend: any NeuralEmbeddingBackend
    private let policy: NeuralIndexingPolicy
    private let shouldContinue: @Sendable () -> Bool

    private var enabled = false
    private var worker: Task<Void, Never>?
    private var revision = 0
    private var visitLineCache: [Int64: Set<String>] = [:]
    private var visitOrder: [Int64] = []
    private var headerEmittedVisits: Set<Int64> = []
    public private(set) var lastError: String?
    public private(set) var indexedItemCount = 0

    public init(
        store: DatabaseStore,
        backend: any NeuralEmbeddingBackend,
        policy: NeuralIndexingPolicy = NeuralIndexingPolicy(),
        shouldContinue: @escaping @Sendable () -> Bool = { true }
    ) {
        self.store = store
        self.backend = backend
        self.policy = policy
        self.shouldContinue = shouldContinue
    }

    public func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        enabled = value
        if value {
            schedule()
        } else {
            worker?.cancel()
            let pending = worker
            Task(priority: .background) { [weak self, backend] in
                await pending?.value
                if await self?.isEnabled == false {
                    await backend.releaseMemory()
                }
            }
        }
    }

    private var isEnabled: Bool { enabled }

    public func schedule() {
        guard enabled else { return }
        revision &+= 1
        if worker == nil {
            worker = Task(priority: .background) { [weak self] in
                await self?.run()
            }
        }
    }

    public func waitUntilIdle() async {
        await worker?.value
    }

    private enum WorkItem: Sendable {
        case frame(
            frameID: Int64, segmentID: Int64, capturedAtMS: Int64, publishedSeq: Int64,
            appName: String, windowTitle: String, body: String)
        case transcript(chunkID: Int64, startedAtMS: Int64, publishedSeq: Int64, speaker: String, text: String)
        case brief(meetingID: Int64, startedAtMS: Int64, searchableText: String)
    }

    private func canProceed() -> Bool {
        enabled && !Task.isCancelled && shouldContinue()
    }

    private func run() async {
        defer {
            worker = nil
            if Task.isCancelled && enabled && shouldContinue() { schedule() }
        }
        while canProceed() {
            let version = revision
            do {
                let batch = try await fetchNextBatch()
                guard !batch.isEmpty else {
                    if version == revision {
                        await backend.releaseMemory()
                        break
                    }
                    continue
                }
                for item in batch {
                    guard canProceed() else {
                        await backend.releaseMemory()
                        return
                    }
                    try await process(item)
                }
                lastError = nil
            } catch is CancellationError {
                await backend.releaseMemory()
                return
            } catch {
                lastError = "neural_index_failed"
                await backend.releaseMemory()
                return
            }
        }
        if !canProceed() {
            await backend.releaseMemory()
        }
    }

    private func fetchNextBatch() async throws -> [WorkItem] {
        let gen = backend.generation
        let limit = policy.batchSize
        return try await store.pool.read { db in
            guard try db.tableExists("neural_windows") else { return [] }
            var items: [WorkItem] = []
            items.reserveCapacity(limit)

            // 1. Finalized meeting briefs (compact, highest recall value per window).
            let briefRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT b.meeting_id, m.started_at_ms, b.summary, b.decisions_json,
                           b.action_items_json, b.open_questions_json, b.links_and_refs_json
                    FROM meeting_briefs b
                    JOIN meetings m ON m.id = b.meeting_id
                    WHERE m.brief_status = 'done'
                      AND NOT EXISTS (
                          SELECT 1 FROM neural_windows w
                          WHERE w.generation = ? AND w.item_kind = 'brief' AND w.item_id = b.meeting_id
                      )
                    ORDER BY m.started_at_ms DESC, b.meeting_id DESC
                    LIMIT ?
                    """, arguments: [gen, limit])
            for row in briefRows {
                let searchable = Self.composeBriefText(row)
                guard !searchable.isEmpty else { continue }
                items.append(
                    .brief(meetingID: row["meeting_id"], startedAtMS: row["started_at_ms"], searchableText: searchable))
            }
            if items.count >= limit { return items }

            // 2. Finalized transcript chunks (newest first).
            let transcriptRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT t.id, t.started_at_ms, t.published_seq, t.speaker_label, t.channel, t.text
                    FROM transcript_chunks t
                    WHERE t.is_final = 1 AND length(trim(t.text)) >= 4
                      AND NOT EXISTS (
                          SELECT 1 FROM neural_windows w
                          WHERE w.generation = ? AND w.item_kind = 'transcript' AND w.item_id = t.id
                      )
                    ORDER BY t.started_at_ms DESC, t.id DESC
                    LIMIT ?
                    """, arguments: [gen, limit - items.count])
            for row in transcriptRows {
                let speaker: String = row["speaker_label"] ?? (row["channel"] == "mic" ? "Me" : "System")
                items.append(
                    .transcript(
                        chunkID: row["id"], startedAtMS: row["started_at_ms"], publishedSeq: row["published_seq"],
                        speaker: speaker, text: row["text"] ?? ""))
            }
            if items.count >= limit { return items }

            // 3. Canonical screen observations (deduplicated per (segment_id, text_content_id) in SQL,
            //    newest visits first, chronological within each visit for exact within-visit line dedup).
            let frameRows = try Row.fetchAll(
                db,
                sql: """
                    WITH canonical AS (
                        SELECT o.frame_id, o.segment_id, o.captured_at_ms, o.published_seq,
                               o.app_name, o.window_title, o.body,
                               ROW_NUMBER() OVER (
                                   PARTITION BY o.segment_id, o.text_content_id
                                   ORDER BY o.source_code ASC, o.frame_id ASC
                               ) AS rn
                        FROM text_observations o
                        JOIN frames f ON f.id = o.frame_id
                        WHERE length(trim(o.body)) >= 4
                          AND NOT EXISTS (
                              SELECT 1 FROM neural_windows w
                              WHERE w.generation = ? AND w.item_kind = 'frame' AND w.item_id = o.frame_id
                          )
                          AND NOT EXISTS (
                              SELECT 1 FROM text_observations o2
                              JOIN neural_windows w2
                                ON w2.generation = ? AND w2.item_kind = 'frame' AND w2.item_id = o2.frame_id
                              WHERE o2.segment_id = o.segment_id AND o2.text_content_id = o.text_content_id
                          )
                    )
                    SELECT frame_id, segment_id, captured_at_ms, published_seq, app_name, window_title, body
                    FROM canonical
                    WHERE rn = 1
                    ORDER BY segment_id DESC, captured_at_ms ASC, frame_id ASC
                    LIMIT ?
                    """, arguments: [gen, gen, limit - items.count])
            for row in frameRows {
                items.append(
                    .frame(
                        frameID: row["frame_id"], segmentID: row["segment_id"], capturedAtMS: row["captured_at_ms"],
                        publishedSeq: row["published_seq"], appName: row["app_name"] ?? "",
                        windowTitle: row["window_title"] ?? "", body: row["body"] ?? ""))
            }
            return items
        }
    }

    private func process(_ item: WorkItem) async throws {
        let kind: String
        let itemID: Int64
        let capturedAtMS: Int64
        let tokenLimit: Int
        let windows: [String]
        let sourceRev: Data

        switch item {
        case .frame(let fid, let segID, let ts, let seq, let app, let title, let body):
            kind = "frame"
            itemID = fid
            capturedAtMS = ts
            tokenLimit = policy.screenWindowTokens
            sourceRev = NeuralWindowBuilder.sourceRevision(kind: kind, itemID: fid, publishedSeq: seq, content: body)
            var seen = visitLineCache[segID] ?? []
            let novel = NeuralWindowBuilder.deduplicateVisitLines(body: body, seenLines: &seen)
            let includeHeader = !headerEmittedVisits.contains(segID)
            windows = NeuralWindowBuilder.buildScreenWindows(
                appName: app, windowTitle: title, novelBody: novel, fallbackBody: body,
                includeHeader: includeHeader, maxWindows: policy.maxWindowsPerFrame)
            // Stage updated visit cache only after successful encode + commit below.
            guard
                let blobs = try await encodeWindows(windows, tokenLimit: tokenLimit)
            else { return }
            let committed = try await commitWindows(
                kind: kind, itemID: itemID, capturedAtMS: capturedAtMS, sourceRevision: sourceRev, blobs: blobs)
            if committed {
                recordVisitLines(segmentID: segID, seen: seen)
                headerEmittedVisits.insert(segID)
                indexedItemCount += 1
            }
            return

        case .transcript(let cid, let ts, let seq, let speaker, let text):
            kind = "transcript"
            itemID = cid
            capturedAtMS = ts
            tokenLimit = policy.transcriptWindowTokens
            sourceRev = NeuralWindowBuilder.sourceRevision(kind: kind, itemID: cid, publishedSeq: seq, content: text)
            windows = NeuralWindowBuilder.buildTranscriptWindows(
                speaker: speaker, text: text, maxWindows: policy.maxWindowsPerTranscript)

        case .brief(let mid, let ts, let searchable):
            kind = "brief"
            itemID = mid
            capturedAtMS = ts
            tokenLimit = policy.briefWindowTokens
            sourceRev = NeuralWindowBuilder.sourceRevision(
                kind: kind, itemID: mid, publishedSeq: 0, content: searchable)
            windows = NeuralWindowBuilder.buildBriefWindows(
                searchableText: searchable, maxWindows: policy.maxWindowsPerBrief)
        }

        guard let blobs = try await encodeWindows(windows, tokenLimit: tokenLimit) else { return }
        let committed = try await commitWindows(
            kind: kind, itemID: itemID, capturedAtMS: capturedAtMS, sourceRevision: sourceRev, blobs: blobs)
        if committed { indexedItemCount += 1 }
    }

    /// Encodes all windows for one item, checking `canProceed()` before EVERY single window encode.
    /// Returns `nil` if cancelled or aborted mid-item so partial rows are never written.
    private func encodeWindows(_ windows: [String], tokenLimit: Int) async throws -> [Data]? {
        var encoded: [Data] = []
        encoded.reserveCapacity(windows.count)
        for window in windows {
            guard canProceed() else { return nil }
            if let blob = try await backend.embedWindow(window, tokenLimit: tokenLimit) {
                encoded.append(blob)
            }
            if policy.interWindowPause > .zero {
                try await Task.sleep(for: policy.interWindowPause)
            }
        }
        guard canProceed() else { return nil }
        return encoded
    }

    /// Atomically verifies live source existence + unchanged `source_revision` inside the write
    /// transaction before inserting `neural_windows`, guaranteeing zero resurrection after deletion
    /// or concurrent mutation (see `specs/MutationGenResurrection.tla`).
    private func commitWindows(
        kind: String, itemID: Int64, capturedAtMS: Int64, sourceRevision: Data, blobs: [Data]
    ) async throws -> Bool {
        guard !blobs.isEmpty else { return false }
        let gen = backend.generation
        let dim = backend.dimension
        return try await store.pool.write { db in
            guard try Self.sourceMatchesRevision(db, kind: kind, itemID: itemID, expectedRevision: sourceRevision)
            else { return false }
            let seq = try ArchiveIngest.nextSequence(db)
            try db.execute(
                sql: "DELETE FROM neural_windows WHERE generation = ? AND item_kind = ? AND item_id = ?",
                arguments: [gen, kind, itemID])
            for (ordinal, blob) in blobs.enumerated() {
                try db.execute(
                    sql: """
                        INSERT INTO neural_windows(
                            generation, item_kind, item_id, ordinal, captured_at_ms,
                            indexed_seq, source_revision, dim, vec_q8
                        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [gen, kind, itemID, ordinal, capturedAtMS, seq, sourceRevision, dim, blob])
            }
            return true
        }
    }

    private static func sourceMatchesRevision(
        _ db: Database, kind: String, itemID: Int64, expectedRevision: Data
    ) throws -> Bool {
        switch kind {
        case "frame":
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT o.published_seq, o.body FROM text_observations o
                        JOIN frames f ON f.id = o.frame_id
                        WHERE f.id = ?
                        ORDER BY o.source_code ASC, o.id ASC LIMIT 1
                        """, arguments: [itemID])
            else { return false }
            let rev = NeuralWindowBuilder.sourceRevision(
                kind: "frame", itemID: itemID, publishedSeq: row["published_seq"], content: row["body"] ?? "")
            return rev == expectedRevision

        case "transcript":
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: "SELECT published_seq, text FROM transcript_chunks WHERE id = ? AND is_final = 1",
                    arguments: [itemID])
            else { return false }
            let rev = NeuralWindowBuilder.sourceRevision(
                kind: "transcript", itemID: itemID, publishedSeq: row["published_seq"], content: row["text"] ?? "")
            return rev == expectedRevision

        case "brief":
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT b.summary, b.decisions_json, b.action_items_json,
                               b.open_questions_json, b.links_and_refs_json
                        FROM meeting_briefs b
                        JOIN meetings m ON m.id = b.meeting_id
                        WHERE b.meeting_id = ? AND m.brief_status = 'done'
                        """, arguments: [itemID])
            else { return false }
            let rev = NeuralWindowBuilder.sourceRevision(
                kind: "brief", itemID: itemID, publishedSeq: 0, content: composeBriefText(row))
            return rev == expectedRevision

        default:
            return false
        }
    }

    private static func composeBriefText(_ row: Row) -> String {
        func decodeList(_ json: String?) -> [String] {
            guard let json, let data = json.data(using: .utf8),
                let list = try? JSONDecoder().decode([String].self, from: data)
            else { return [] }
            return list
        }
        var parts: [String] = []
        let summary: String = row["summary"] ?? ""
        if !summary.isEmpty { parts.append(summary) }
        parts.append(contentsOf: decodeList(row["decisions_json"]))
        parts.append(contentsOf: decodeList(row["action_items_json"]))
        parts.append(contentsOf: decodeList(row["open_questions_json"]))
        parts.append(contentsOf: decodeList(row["links_and_refs_json"]))
        return parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func recordVisitLines(segmentID: Int64, seen: Set<String>) {
        visitLineCache[segmentID] = seen
        if let idx = visitOrder.firstIndex(of: segmentID) {
            visitOrder.remove(at: idx)
        }
        visitOrder.append(segmentID)
        while visitOrder.count > 4 {
            let evicted = visitOrder.removeFirst()
            visitLineCache.removeValue(forKey: evicted)
            headerEmittedVisits.remove(evicted)
        }
    }
}
