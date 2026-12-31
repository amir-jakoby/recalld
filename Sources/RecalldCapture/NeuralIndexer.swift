import CryptoKit
import Dispatch
import Foundation
import GRDB
import RecalldCore
import RecalldEmbed
import Synchronization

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
        NeuralSourceRevision.digest(kind: kind, itemID: itemID, publishedSeq: publishedSeq, content: content)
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
    // Per-lease only. Cache the digest of the exact model input (including truncation),
    // never the original screen text or reversible token IDs.
    private var vectors: [SHA256Digest: Data] = [:]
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
        let tokens = try rt.tokenizer.encode(text, limit: tokenLimit)
        guard !tokens.overflow else { throw EmbedError.tokenOverflow }
        let key = tokens.ids.withUnsafeBytes { SHA256.hash(data: $0) }
        if let vector = vectors[key] { return vector }
        let vec = try rt.encoder.embed(tokens.ids)
        guard let encoded = QuantizedVectorCodec.encode(vec) else { return nil }
        if vectors.count >= 512 { vectors.removeAll(keepingCapacity: true) }
        vectors[key] = encoded
        return encoded
    }

    public func releaseMemory() async {
        runtime = nil
        vectors.removeAll()
    }
}

/// An insert-only wake-up can visit just the newly published evidence. Replacements,
/// deletions, requests to invalidate an unknown region, and large bursts take the full
/// path so that a previously represented duplicate can become eligible again. No
/// watermarks are persisted. A new observer always starts with a full pass.
private final class NeuralSourceChanges: TransactionObserver, Sendable {
    private struct Batch: Sendable {
        var full = false
        var inserted: [Int64] = []

        mutating func add(_ rowID: Int64?) {
            guard !full else { return }
            guard let rowID, inserted.count < 256 else {
                full = true
                inserted.removeAll()
                return
            }
            inserted.append(rowID)
        }
    }

    private let state = Mutex((staged: Batch(), committed: Batch()))

    var dirty: Bool {
        state.withLock { $0.committed.full || !$0.committed.inserted.isEmpty }
    }

    func consume() -> [Int64]? {
        state.withLock { changes in
            defer { changes.committed = Batch() }
            return changes.committed.full ? nil : changes.committed.inserted
        }
    }

    func observes(eventsOfKind event: DatabaseEventKind) -> Bool {
        switch event.tableName.lowercased() {
        case "text_observations", "transcript_chunks", "meeting_briefs", "meetings": true
        default: false
        }
    }

    func databaseDidChange() {
        state.withLock { $0.staged.add(nil) }
    }

    func databaseDidChange(with event: DatabaseEvent) {
        // SQLite virtual table triggers can report their internal writes during
        // the same statement. Only observe the actual source tables.
        let id: Int64?
        switch event.tableName.lowercased() {
        case "text_observations": id = event.kind == .insert ? event.rowID : nil
        case "transcript_chunks", "meeting_briefs", "meetings": id = nil
        default: return
        }
        state.withLock { $0.staged.add(id) }
    }

    func databaseDidCommit(_ db: Database) {
        state.withLock { changes in
            if changes.staged.full {
                changes.committed.add(nil)
            } else {
                for id in changes.staged.inserted { changes.committed.add(id) }
            }
            changes.staged = Batch()
        }
    }

    func databaseDidRollback(_ db: Database) {
        state.withLock { $0.staged = Batch() }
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
    private var drained = false
    private var changes: NeuralSourceChanges?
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
            let source = NeuralSourceChanges()
            store.pool.add(transactionObserver: source)
            changes = source
            schedule()
        } else {
            changes = nil
            drained = false
            visitLineCache.removeAll()
            visitOrder.removeAll()
            headerEmittedVisits.removeAll()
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

    /// The heartbeat still enforces power, call and user activity gates. An idle heartbeat
    /// with no new evidence needs neither an archive scan nor a new model lease.
    func scheduleIfNeeded() {
        guard enabled, worker == nil, !drained || changes?.dirty == true else { return }
        startWorker()
    }

    public func schedule() {
        guard enabled else { return }
        drained = false
        startWorker()
    }

    private func startWorker() {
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
            frameID: Int64, observationID: Int64, segmentID: Int64, capturedAtMS: Int64, publishedSeq: Int64,
            appName: String, windowTitle: String, body: String)
        case transcript(chunkID: Int64, startedAtMS: Int64, publishedSeq: Int64, speaker: String, text: String)
        case brief(meetingID: Int64, startedAtMS: Int64, searchableText: String)
    }

    private func canProceed() -> Bool {
        enabled && !Task.isCancelled && shouldContinue()
    }

    // Each pass advances even if an item vanished while encoding or produced no vector.
    // A source change can schedule another pass, but never sends the active pass back to its head.
    private struct Cursor: Sendable {
        enum Phase { case briefs, transcripts, screens, done }
        var phase = Phase.briefs
        var beforeMS = Int64.max
        var beforeID = Int64.max
        var segment = Int64.max
        var afterObservation: Int64 = -1
        var inserted: [Int64]?

        mutating func advance(to next: Phase) {
            phase = next
            beforeMS = .max
            beforeID = .max
        }
    }

    private func run() async {
        defer {
            worker = nil
            if Task.isCancelled && enabled && shouldContinue() { schedule() }
        }
        while canProceed() {
            let version = revision
            let inserted = changes?.consume()
            var cursor = Cursor()
            if drained, let inserted, !inserted.isEmpty {
                cursor.phase = .screens
                cursor.inserted = inserted
            }
            drained = false
            do {
                while cursor.phase != .done {
                    try checkBudget()
                    let (batch, next) = try await fetchNextBatch(cursor)
                    cursor = next
                    for item in batch {
                        try checkBudget()
                        do {
                            try await process(item)
                        } catch EmbedError.tokenOverflow {
                            // Oversized unbroken input cannot be tokenized. Leave the source
                            // untouched and continue with the rest of the queue.
                            continue
                        }
                    }
                }
                lastError = nil
                drained = revision == version
            } catch is CancellationError {
                await backend.releaseMemory()
                return
            } catch {
                lastError = "neural_index_failed"
                await backend.releaseMemory()
                return
            }
            await backend.releaseMemory()
            if version == revision { return }
        }
    }

    private func checkBudget() throws {
        guard canProceed() else { throw CancellationError() }
    }

    private func fetchNextBatch(_ cursor: Cursor) async throws -> ([WorkItem], Cursor) {
        let gen = backend.generation
        let limit = policy.batchSize
        return try await store.pool.read { db in
            var next = cursor
            var items: [WorkItem] = []
            items.reserveCapacity(limit)
            if cursor.phase == .briefs {
                guard try db.tableExists("neural_windows") else {
                    next.advance(to: .done)
                    return ([], next)
                }
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT b.meeting_id, m.started_at_ms, b.summary, b.decisions_json,
                               b.action_items_json, b.open_questions_json, b.links_and_refs_json
                        FROM meetings m JOIN meeting_briefs b ON m.id = b.meeting_id
                        WHERE m.brief_status = 'done' AND (m.started_at_ms, m.id) < (?, ?)
                          AND NOT EXISTS (
                              SELECT 1 FROM neural_windows w
                              WHERE w.generation = ? AND w.item_kind = 'brief' AND w.item_id = b.meeting_id
                          )
                        ORDER BY m.started_at_ms DESC, m.id DESC
                        LIMIT ?
                        """, arguments: [cursor.beforeMS, cursor.beforeID, gen, limit])
                for row in rows {
                    next.beforeMS = row["started_at_ms"]
                    next.beforeID = row["meeting_id"]
                    let searchable = Self.composeBriefText(row)
                    guard !searchable.isEmpty else { continue }
                    items.append(
                        .brief(meetingID: next.beforeID, startedAtMS: next.beforeMS, searchableText: searchable))
                }
                if rows.count < limit { next.advance(to: .transcripts) }
            } else if cursor.phase == .transcripts {
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT t.id, t.started_at_ms, t.published_seq, t.speaker_label, t.channel, t.text
                        FROM transcript_chunks t
                        WHERE t.is_final = 1 AND (t.started_at_ms, t.id) < (?, ?)
                          AND NOT EXISTS (
                              SELECT 1 FROM neural_windows w
                              WHERE w.generation = ? AND w.item_kind = 'transcript' AND w.item_id = t.id
                          )
                          AND length(trim(t.text)) >= 4
                        ORDER BY t.started_at_ms DESC, t.id DESC
                        LIMIT ?
                        """, arguments: [cursor.beforeMS, cursor.beforeID, gen, limit])
                for row in rows {
                    next.beforeMS = row["started_at_ms"]
                    next.beforeID = row["id"]
                    let speaker: String = row["speaker_label"] ?? (row["channel"] == "mic" ? "Me" : "System")
                    items.append(
                        .transcript(
                            chunkID: next.beforeID, startedAtMS: next.beforeMS, publishedSeq: row["published_seq"],
                            speaker: speaker, text: row["text"] ?? ""))
                }
                if rows.count < limit { next.advance(to: .screens) }
            } else {
                try Self.readScreens(db, generation: gen, limit: limit, cursor: &next, items: &items)
            }
            return (items, next)
        }
    }

    /// Walk the segment index newest visit first. Within a visit the immutable observation ID
    /// (4 * frame + source) gives capture order, with Vision before AX before Hebrew on a tie.
    /// Never rank, sort or materialize all remaining screen text to select a single batch.
    private static func readScreens(
        _ db: Database, generation: String, limit: Int, cursor: inout Cursor, items: inout [WorkItem]
    ) throws {
        let visits: [Row]
        if let ids = cursor.inserted {
            // Row IDs are immutable capture order, NOT commit order. Late OCR for
            // an older frame must be included even after newer frames were indexed.
            let slots = Array(repeating: "?", count: ids.count).joined(separator: ",")
            visits = try Row.fetchAll(
                db,
                sql: """
                    SELECT segment_id AS id, MIN(id) - 1 AS lower_bound FROM text_observations
                    WHERE id IN (\(slots)) AND segment_id <= ?
                    GROUP BY segment_id ORDER BY segment_id DESC LIMIT 32
                    """, arguments: StatementArguments(ids + [cursor.segment]))
        } else {
            visits = try Row.fetchAll(
                db, sql: "SELECT id, -1 AS lower_bound FROM segments WHERE id <= ? ORDER BY id DESC LIMIT 32",
                arguments: [cursor.segment])
        }
        let candidates = try db.cachedStatement(
            sql: """
                SELECT o.id, o.frame_id, o.captured_at_ms, o.published_seq, o.text_content_id,
                       o.app_name, o.window_title, o.body
                FROM text_observations o
                WHERE o.segment_id = ? AND o.id > ?
                  AND NOT EXISTS (
                      SELECT 1 FROM neural_windows w
                      WHERE w.generation = ? AND w.item_kind = 'frame' AND w.item_id = o.frame_id
                  )
                  AND length(trim(o.body)) >= 4
                ORDER BY o.id ASC
                """)
        let represented = try representationQuery(db)
        for visitRow in visits {
            try Task.checkCancellation()
            let visit: Int64 = visitRow["id"]
            let lowerBound: Int64 = visitRow["lower_bound"]
            cursor.afterObservation = cursor.segment == visit ? max(cursor.afterObservation, lowerBound) : lowerBound
            cursor.segment = visit
            let rows = try Row.fetchCursor(candidates, arguments: [visit, cursor.afterObservation, generation])
            var seen: Set<Int64> = []
            var selectedFrame: Int64?
            while let row = try rows.next() {
                try Task.checkCancellation()
                let frameID: Int64 = row["frame_id"]
                let contentID: Int64 = row["text_content_id"]
                // A frame-level vector represents only the source we actually encoded.
                // An unused secondary source is still eligible on a later frame, even
                // when that earlier frame was already committed in a different batch.
                guard selectedFrame != frameID, seen.insert(contentID).inserted else { continue }
                if try isRepresented(represented, generation: generation, contentID: contentID, visit: visit) {
                    continue
                }
                selectedFrame = frameID
                let observationID: Int64 = row["id"]
                items.append(Self.screenItem(row, visit: visit))
                if items.count == limit {
                    // All sources of this frame have a single destination (kind, frameID).
                    cursor.afterObservation = observationID | 3
                    return
                }
            }
            cursor.segment = visit - 1
            cursor.afterObservation = -1
        }
        if visits.count < 32 { cursor.advance(to: .done) }
    }

    private static func representationQuery(_ db: Database) throws -> Statement {
        try db.cachedStatement(
            sql: """
                SELECT other.frame_id, other.published_seq, other.body, w.source_revision
                FROM text_observations other
                JOIN neural_windows w ON w.generation = ? AND w.item_kind = 'frame'
                    AND w.item_id = other.frame_id AND w.ordinal = 0
                WHERE other.text_content_id = ? AND other.segment_id = ?
                """)
    }

    private static func isRepresented(
        _ query: Statement, generation: String, contentID: Int64, visit: Int64
    ) throws -> Bool {
        let matches = try Row.fetchCursor(query, arguments: [generation, contentID, visit])
        while let other = try matches.next() {
            try Task.checkCancellation()
            let revision = NeuralWindowBuilder.sourceRevision(
                kind: "frame", itemID: other["frame_id"], publishedSeq: other["published_seq"], content: other["body"])
            if revision == (other["source_revision"] as Data) { return true }
        }
        return false
    }

    private static func screenItem(_ row: Row, visit: Int64) -> WorkItem {
        .frame(
            frameID: row["frame_id"], observationID: row["id"], segmentID: visit,
            capturedAtMS: row["captured_at_ms"], publishedSeq: row["published_seq"],
            appName: row["app_name"] ?? "", windowTitle: row["window_title"] ?? "", body: row["body"] ?? "")
    }

    /// A long unbroken string or a degenerate vector should not strand another
    /// usable source. IDs strictly increase within the same frame (at most three).
    private func nextSource(frame: Int64, visit: Int64, after id: Int64) async throws -> WorkItem? {
        let generation = backend.generation
        return try await store.pool.read { db in
            let represented = try Self.representationQuery(db)
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT id, frame_id, captured_at_ms, published_seq, app_name, window_title, body, text_content_id
                    FROM text_observations
                    WHERE frame_id = ? AND segment_id = ? AND id > ? AND length(trim(body)) >= 4
                    ORDER BY id
                    """, arguments: [frame, visit, id])
            while let row = try rows.next() {
                if try Self.isRepresented(
                    represented, generation: generation, contentID: row["text_content_id"], visit: visit)
                {
                    continue
                }
                return Self.screenItem(row, visit: visit)
            }
            return nil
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
        case .frame(let fid, let observationID, let segID, let ts, let seq, let app, let title, let body):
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
            let blobs: [Data]
            do {
                blobs = try await encodeWindows(windows, tokenLimit: tokenLimit)
            } catch EmbedError.tokenOverflow {
                blobs = []
            }
            if blobs.isEmpty {
                try checkBudget()
                if let alternative = try await nextSource(frame: fid, visit: segID, after: observationID) {
                    try checkBudget()
                    try await process(alternative)
                }
                return
            }
            let committed = try await commitWindows(
                kind: kind, itemID: itemID, capturedAtMS: capturedAtMS, sourceRevision: sourceRev, blobs: blobs,
                observationID: observationID)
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

        let blobs = try await encodeWindows(windows, tokenLimit: tokenLimit)
        let committed = try await commitWindows(
            kind: kind, itemID: itemID, capturedAtMS: capturedAtMS, sourceRevision: sourceRev, blobs: blobs)
        if committed { indexedItemCount += 1 }
    }

    /// Encodes all windows for one item, checking `canProceed()` before EVERY single window encode.
    /// Throws on cancellation or lost eligibility so partial rows are never written.
    private func encodeWindows(_ windows: [String], tokenLimit: Int) async throws -> [Data] {
        var encoded: [Data] = []
        encoded.reserveCapacity(windows.count)
        for window in windows {
            try checkBudget()
            if let blob = try await backend.embedWindow(window, tokenLimit: tokenLimit) {
                encoded.append(blob)
            }
            if policy.interWindowPause > .zero {
                try await Task.sleep(for: policy.interWindowPause)
            }
        }
        try checkBudget()
        return encoded
    }

    /// Atomically verifies live source existence + unchanged `source_revision` inside the write
    /// transaction before inserting `neural_windows`, guaranteeing zero resurrection after deletion
    /// or concurrent mutation (see `specs/MutationGenResurrection.tla`).
    private func commitWindows(
        kind: String, itemID: Int64, capturedAtMS: Int64, sourceRevision: Data, blobs: [Data],
        observationID: Int64? = nil
    ) async throws -> Bool {
        guard !blobs.isEmpty else { return false }
        let gen = backend.generation
        let dim = backend.dimension
        return try await store.pool.write { db in
            guard
                try Self.sourceMatchesRevision(
                    db, kind: kind, itemID: itemID, expectedRevision: sourceRevision, observationID: observationID)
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
        _ db: Database, kind: String, itemID: Int64, expectedRevision: Data, observationID: Int64?
    ) throws -> Bool {
        switch kind {
        case "frame":
            // A frame may have usable AX or Hebrew text even when its Vision result
            // was too short or already indexed in this visit. Recheck the chosen row.
            guard let observationID,
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT o.published_seq, o.body FROM text_observations o
                        JOIN frames f ON f.id = o.frame_id
                        WHERE f.id = ? AND o.id = ?
                        """, arguments: [itemID, observationID])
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
