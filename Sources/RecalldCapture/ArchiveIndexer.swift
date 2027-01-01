import CoreGraphics
import CoreVideo
import Foundation
import GRDB
import RecalldCore
import RecalldMedia
import Synchronization

/// The database is the queue. At most one OCR job and one ASR job are in
/// flight. Re-read the newest eligible row after each job, including after
/// wake. A missed notification or a restart never loses queued work.
actor ArchiveIndexer {
    private let store: DatabaseStore
    private let frames: LiveFrameRing
    private var decoder = HEVCDecoder()
    private let ocr: any ScreenTextExtracting
    private let speech: any MeetingTranscribing
    private let diarizer: any MeetingDiarizing
    private let briefer: any MeetingBriefing
    /// Serialize heavy ML work so OCR (Vision/Rivok), ASR (Whisper CoreML), and speaker
    /// diarization (SpeakerKit) never compete simultaneously for CPU, ANE, and unified memory.
    private let inferenceGate = OperationGate()
    private let adaptivePacing: Bool
    private var dynamicPicturePace: Duration
    private var dynamicAudioPace: Duration
    private let pictureStartDelay: Duration
    private let audioStartDelay: Duration
    private let deduplicatePictures: Bool
    private let reopenWindowMS: Int64
    private let clockNowMS: @Sendable () -> Int64
    private struct VisualBaseline {
        var frameID: Int64
        let timeMS: Int64
        let hebrew: Bool
        var fingerprint: VisualFingerprint?
    }

    /// Selective single-frame anchor for G2 NV12 locality proofs (~1 frame max, allocated only
    /// after an ordinary fuzzy skip and cleared on admission, disable, or segment switch).
    private struct FuzzyAnchor {
        let segmentID: Int64
        let hebrew: Bool
        let pixels: CVReadOnlyPixelBuffer
        let fingerprint: VisualFingerprint
    }

    private var segmentVisuals: [Int64: VisualBaseline] = [:]
    private var fuzzyAnchor: FuzzyAnchor?
    private var appLumaLRU: [String: [(timeMS: Int64, grid: LumaGrid)]] = [:]
    private var windowHebrewState: [String: (lastProbeMS: Int64, confirmedHe: Bool)] = [:]
    private var parentObservations: [String: [TextSource: Observation]] = [:]
    /// Channels (`"\(meetingID):\(channel)"`) that already completed their bounded one-time
    /// retroactive repair pass once all earliest-4 segments finished draining.
    private var repairedMeetingChannels: Set<String> = []
    /// Channels touched by committed auto-mode audio work since the last drain-time repair pass.
    private var dirtyAutoMeetingChannels: Set<MeetingChannel> = []
    /// Per-session guard against retrying a segment whose repair failed transiently.
    private var attemptedRepairSegments: Set<Int64> = []
    private static let maxRepairsPerChannel = 4

    private struct MeetingChannel: Hashable, Sendable {
        let meetingID: Int64
        let channel: String
        var key: String { "\(meetingID):\(channel)" }
    }
    private var enabled = false
    private var picturesEnabled = false
    private var forceDrainPictures = false
    private var forceDrainAudio = false
    private var forcedAudioMeetingID: Int64?
    private var editingScreens = false
    private var picturesActive: Bool { !editingScreens && ((enabled && picturesEnabled) || forceDrainPictures) }
    private var audioActive: Bool { enabled || forcedAudioMeetingID != nil || forceDrainAudio }
    private var audioPriority = false
    private var audioWaiters: [CheckedContinuation<Void, Never>] = []
    private var pictures: Task<Void, Never>?
    private var audio: Task<Void, Never>?
    private var pictureRevision = 0
    private var audioRevision = 0
    private var ocrError: String?
    private var speechError: String?
    var lastError: String? { ocrError ?? speechError }

    init(
        store: DatabaseStore, frames: LiveFrameRing, ocr: any ScreenTextExtracting, speech: any MeetingTranscribing,
        diarizer: any MeetingDiarizing = NoSpeakerDiarizer(),
        briefer: any MeetingBriefing = LocalMeetingBriefer(),
        picturePace: Duration = .zero, pictureStartDelay: Duration = .zero, audioStartDelay: Duration = .zero,
        deduplicatePictures: Bool = false, adaptivePacing: Bool = false, reopenWindowMS: Int64 = 0,
        clockNowMS: @escaping @Sendable () -> Int64 = { Timestamp.now }
    ) {
        self.store = store
        self.frames = frames
        self.ocr = ocr
        self.speech = speech
        self.diarizer = diarizer
        self.briefer = briefer
        self.adaptivePacing = adaptivePacing
        self.dynamicPicturePace = picturePace
        self.reopenWindowMS = reopenWindowMS
        self.clockNowMS = clockNowMS
        self.dynamicAudioPace = picturePace
        self.pictureStartDelay = pictureStartDelay
        self.audioStartDelay = audioStartDelay
        self.deduplicatePictures = deduplicatePictures
    }

    private var hebrewAppBundles: Set<String> = ArchiveIndexer.defaultHebrewBundles

    func setHebrewAppBundles(_ bundles: Set<String>) {
        hebrewAppBundles = bundles
    }

    func setPace(picture: Duration, audio: Duration) {
        guard adaptivePacing else { return }
        dynamicPicturePace = picture
        dynamicAudioPace = audio
    }

    func setEnabled(_ value: Bool, pictures: Bool? = nil) {
        let nextPictures = value && (pictures ?? value)
        guard value != enabled || nextPictures != picturesEnabled else { return }
        let wasEnabled = enabled
        let wasPictures = picturesEnabled
        enabled = value
        picturesEnabled = nextPictures
        if nextPictures {
            schedulePictures()
        } else if wasPictures && !forceDrainPictures {
            self.pictures?.cancel()
            frames.retireVision()
            fuzzyAnchor = nil
            appLumaLRU.removeAll()
            windowHebrewState.removeAll()
            parentObservations.removeAll()
            let pendingPictures = self.pictures
            Task(priority: .background) { [weak self, ocr] in
                await pendingPictures?.value
                if await self?.picturesActive == false { await ocr.releaseMemory() }
            }
        }
        if value {
            scheduleAudio()
        } else if wasEnabled && forcedAudioMeetingID == nil && !forceDrainAudio {
            audio?.cancel()
            setAudioPriority(false)
            let pendingAudio = audio
            Task(priority: .background) { [weak self, speech, diarizer] in
                await pendingAudio?.value
                let isInactive = await self?.audioActive == false
                if isInactive {
                    await speech.releaseMemory()
                    await diarizer.releaseMemory()
                }
            }
        }
    }

    /// Discard any decoded GOPs and OCR baselines before the affected files
    /// change. The archive owns the work queue. Interrupted rows stay pending.
    func suspendScreenIndexing() async {
        editingScreens = true
        pictures?.cancel()
        frames.retireVision()
        await pictures?.value
        decoder = HEVCDecoder()
        segmentVisuals.removeAll()
        fuzzyAnchor = nil
        appLumaLRU.removeAll()
        windowHebrewState.removeAll()
        parentObservations.removeAll()
        await ocr.releaseMemory()
    }

    func resumeScreenIndexing() {
        editingScreens = false
        schedulePictures()
    }

    func schedulePictures() {
        guard picturesActive else { return }
        pictureRevision &+= 1
        if pictures == nil {
            pictures = Task(priority: .utility) { [weak self] in await self?.runPictures() }
        }
    }

    func scheduleAudio() {
        guard audioActive else { return }
        audioRevision &+= 1
        if audio == nil {
            audio = Task(priority: .utility) { [weak self] in await self?.runAudio() }
        }
    }

    /// One-shot user-triggered drain ("Index Now"): runs both OCR and audio transcription until
    /// all currently pending items finish, even while paused by battery saver or Low Power Mode,
    /// then releases model memory automatically when background indexing is off.
    func forceIndexNow() async {
        forceDrainPictures = true
        forceDrainAudio = true
        pictureRevision &+= 1
        audioRevision &+= 1
        if pictures == nil {
            pictures = Task(priority: .userInitiated) { [weak self] in await self?.runPictures() }
        }
        if audio == nil {
            audio = Task(priority: .userInitiated) { [weak self] in await self?.runAudio() }
        }
    }

    /// Runs transcription immediately for a specific meeting, even if background indexing is
    /// currently paused (for example in Low Power Mode). Automatically releases models once
    /// that meeting's audio queue drains.
    func forceTranscribe(meetingID: Int64) async {
        _ = try? await store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE audio_segments SET asr_status='pending'
                    WHERE meeting_id=? AND asr_status='failed' AND status IN ('finalized','recovered')
                      AND ended_at_ms IS NOT NULL
                    """, arguments: [meetingID])
        }
        forcedAudioMeetingID = meetingID
        audioRevision &+= 1
        if audio == nil {
            audio = Task(priority: .userInitiated) { [weak self] in await self?.runAudio() }
        }
    }

    private func setAudioPriority(_ active: Bool) {
        guard audioPriority != active else { return }
        audioPriority = active
        if !active {
            let waiters = audioWaiters
            audioWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    private func waitForAudioPriority() async {
        while audioPriority && picturesActive && !Task.isCancelled {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if audioPriority && picturesActive && !Task.isCancelled {
                        audioWaiters.append(continuation)
                    } else {
                        continuation.resume()
                    }
                }
            } onCancel: {
                Task { await self.wakeAudioWaiters() }
            }
        }
    }

    private func wakeAudioWaiters() {
        let waiters = audioWaiters
        audioWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func waitUntilIdle() async {
        await pictures?.value
        await audio?.value
    }

    private struct ImageJob: Sendable {
        let id: Int64
        let segmentID: Int64
        let chunkID: Int64
        let capturedAtMS: Int64
        let bundleID: String
        let windowTitle: String
        let path: String
        let index: Int
        let sync: HEVCDecoder.SyncPoint?
        let open: Bool
        var hints: OCRHints
    }

    private static let videoCallBundles: Set<String> = [
        "us.zoom.xos", "com.apple.FaceTime", "com.microsoft.teams2", "com.microsoft.teams",
    ]

    /// Video-call and video-player bundles where smooth camera/video motion should only trigger OCR
    /// when sharp text-like edges shift (e.g. slide change or screen share) or cooldown expires.
    private static let motionMediaBundles: Set<String> = [
        "us.zoom.xos", "com.apple.FaceTime", "com.microsoft.teams2", "com.microsoft.teams",
        "com.apple.QuickTimePlayerX", "org.videolan.vlc", "io.iina.iina",
    ]

    /// Default apps whose primary content is routinely Hebrew; callers override via `setHebrewAppBundles`.
    private static let defaultHebrewBundles: Set<String> = [
        "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram", "com.tinyspeck.slackmacgap", "com.apple.MobileSMS",
    ]

    static func imageRows(
        _ db: Database, hebrewReady: Bool, oldest: Int64, limit: Int, chronologicalGOPs: Bool
    ) throws -> [Row] {
        let gopOrder = chronologicalGOPs ? "ASC" : "DESC"
        // Newest movie chunk first; inside each chunk decode strictly forward (frame_index ASC)
        // so HEVCDecoder streams each GOP linearly in O(N) hardware passes.
        return try Row.fetchAll(
            db,
            sql: """
                SELECT f.id,f.segment_id,f.media_chunk_id,f.captured_at_ms,f.frame_index,f.hebrew_hint,
                    a.bundle_id,m.file_rel_path,m.status,s.window_title,ax.body,
                    keyframe.frame_index AS sync_index,keyframe.pts_ns AS sync_pts
                FROM frames f JOIN media_chunks m ON m.id=f.media_chunk_id
                JOIN segments s ON s.id=f.segment_id
                JOIN apps a ON a.id=s.app_id
                LEFT JOIN frames keyframe ON keyframe.media_chunk_id=m.id
                    AND keyframe.frame_index=f.preceding_sync_idx AND keyframe.is_keyframe=1
                LEFT JOIN text_observations ax ON ax.id=4*f.id+1
                WHERE f.ocr_status='pending'
                  AND (? OR f.hebrew_hint=0 OR NOT EXISTS (SELECT 1 FROM text_observations WHERE id=4*f.id))
                  AND (m.status IN ('finalized','recovered')
                  OR (m.status='open' AND f.id>=?))
                ORDER BY f.media_chunk_id DESC, coalesce(f.preceding_sync_idx, 0) \(gopOrder), f.frame_index ASC
                LIMIT ?
                """, arguments: [hebrewReady, oldest, max(1, limit)])
    }

    private func nextImageBatch(hebrewReady: Bool, limit: Int, chronologicalGOPs: Bool = false) async throws
        -> [ImageJob]
    {
        let oldest = frames.newestFirst.last?.id ?? Int64.max
        let configuredHebrewApps = hebrewAppBundles
        return try await store.pool.read { db in
            let rows = try Self.imageRows(
                db, hebrewReady: hebrewReady, oldest: oldest, limit: limit, chronologicalGOPs: chronologicalGOPs)
            return rows.map { row in
                var sync: HEVCDecoder.SyncPoint?
                if let index: Int = row["sync_index"], let pts: Int64 = row["sync_pts"] {
                    sync = HEVCDecoder.SyncPoint(index: index, ptsNS: pts)
                }
                let bundle: String = row["bundle_id"]
                let title: String = row["window_title"] ?? ""
                let hebrewFlag: Bool = row["hebrew_hint"]
                return ImageJob(
                    id: row["id"], segmentID: row["segment_id"], chunkID: row["media_chunk_id"],
                    capturedAtMS: row["captured_at_ms"],
                    bundleID: bundle, windowTitle: title, path: row["file_rel_path"],
                    index: row["frame_index"] ?? 0,
                    sync: sync, open: row["status"] as String == "open",
                    hints: OCRHints(
                        title: title, axText: row["body"] ?? "",
                        hebrewApp: configuredHebrewApps.contains(bundle),
                        alwaysBilingual: hebrewFlag))
            }
        }
    }

    private func hasMajorLiveLumaChange(live: LiveFrameRing.Snapshot, prior: LiveFrameRing.Snapshot?) -> Bool {
        guard let prior, live.pixels.pixelFormatType == prior.pixels.pixelFormatType,
            live.pixels.pixelFormatType.rawValue == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            let lhs = LumaGrid(pixelBuffer: live.pixels),
            let rhs = LumaGrid(pixelBuffer: prior.pixels)
        else { return false }
        return lhs.diff(against: rhs).changedRatio > 0.25
    }

    /// Only retain an ID for a new live segment. The first frame always needs OCR and drawing
    /// the full image just to produce a comparison that may never happen pins large providers.
    private func isDuplicateFrame(_ job: ImageJob, image: CGImage, live: LiveFrameRing.Snapshot?) -> Bool {
        guard deduplicatePictures else {
            fuzzyAnchor = nil
            return false
        }
        let segment = job.segmentID
        let hebrew = job.hints.needsHebrew
        var next = VisualBaseline(frameID: job.id, timeMS: job.capturedAtMS, hebrew: hebrew)
        let previous = segmentVisuals[segment]
        let prior = previous.flatMap { frames.snapshot(id: $0.frameID) }
        // Luma can admit a changed frame. It must never suppress OCR on its own.
        let majorChange = live.map { hasMajorLiveLumaChange(live: $0, prior: prior) } ?? false
        if live == nil || (previous != nil && !majorChange) {
            next.fingerprint = VisualFingerprint(image: image, segmentID: segment, hebrewHint: hebrew)
        }
        if let previous, previous.frameID != job.id, previous.hebrew == hebrew, let current = next.fingerprint {
            // An expired live baseline is a cache miss. Admit the frame instead of guessing.
            let baseline =
                previous.fingerprint
                ?? prior.flatMap { snapshot in
                    autoreleasepool {
                        guard let source = try? snapshot.pixels.cgImage() else { return nil }
                        return VisualFingerprint(image: source, segmentID: segment, hebrewHint: hebrew)
                    }
                }
            if let baseline {
                let ratio = baseline.changedRatio(against: current)
                let dt = abs(job.capturedAtMS - previous.timeMS)
                let isVideoApp = Self.videoCallBundles.contains(job.bundleID)
                if baseline.matches(current) || (ratio < 0.015 && dt < 45_000)
                    || (isVideoApp && dt < 30_000 && ratio < 0.14)
                {
                    segmentVisuals[segment]?.fingerprint = baseline
                    if let live, !isVideoApp, EnergySwitches.current.selectiveNV12Locality,
                        NV12LocalityProof.isEligibleMemory420v(live.pixels)
                    {
                        fuzzyAnchor = FuzzyAnchor(
                            segmentID: segment, hebrew: hebrew, pixels: live.pixels, fingerprint: current)
                    }
                    return true
                }
            }
        }
        if segmentVisuals.count >= 24 && previous == nil,
            let oldest = segmentVisuals.min(by: { $0.value.timeMS < $1.value.timeMS })?.key
        {
            segmentVisuals.removeValue(forKey: oldest)
        }
        segmentVisuals[segment] = next
        // Clear selective anchor on admission so continuous scrolling pays zero locality overhead.
        fuzzyAnchor = nil
        return false
    }

    private func runPictures() async {
        defer {
            pictures = nil
            if Task.isCancelled && picturesActive { schedulePictures() }
        }
        if pictureStartDelay > .zero && !forceDrainPictures {
            // Let Start Capture (SCStream + popover transition) settle before decoding movies and
            // loading Vision/Rivok models so foreground Metal apps never miss a drawable.
            do { try await Task.sleep(for: pictureStartDelay) } catch { return }
        }
        while picturesActive && !Task.isCancelled {
            let version = pictureRevision
            do {
                let hebrewReady = await ocr.hasHebrewModel()
                let fastCatchUp = (adaptivePacing && dynamicPicturePace <= .milliseconds(40)) || forceDrainPictures
                if fastCatchUp, deduplicatePictures, hebrewReady,
                    let decoupled = ocr as? any DecoupledScreenTextExtracting
                {
                    let jobs = try await nextImageBatch(hebrewReady: true, limit: 180, chronologicalGOPs: true)
                    guard !jobs.isEmpty else {
                        if version == pictureRevision {
                            if forceDrainPictures {
                                forceDrainPictures = false
                                if !(enabled && picturesEnabled) { await ocr.releaseMemory() }
                            }
                            break
                        }
                        continue
                    }
                    guard picturesActive && !Task.isCancelled else { break }
                    let movJobs = jobs.filter { !$0.open && $0.path.hasSuffix(".mov") && $0.sync != nil }
                    if !movJobs.isEmpty {
                        try await runFastCatchUpBatch(jobs: movJobs, decoupled: decoupled)
                        if dynamicPicturePace > .zero && !forceDrainPictures {
                            try? await Task.sleep(for: dynamicPicturePace)
                        }
                        continue
                    }
                }
                let batchLimit = fastCatchUp ? 12 : 1
                let jobs = try await nextImageBatch(hebrewReady: hebrewReady, limit: batchLimit)
                guard !jobs.isEmpty else {
                    if version == pictureRevision {
                        if forceDrainPictures {
                            forceDrainPictures = false
                            if !(enabled && picturesEnabled) { await ocr.releaseMemory() }
                        }
                        break
                    }
                    continue
                }
                guard picturesActive && !Task.isCancelled else { break }

                var skipped: [(id: Int64, hebrew: Bool)] = []
                var failedIDs: [Int64] = []
                var readyForOCR: [(job: ImageJob, image: CGImage)] = []
                let maxConcurrentOCR = fastCatchUp ? 2 : 1

                for var job in jobs {
                    guard picturesActive && !Task.isCancelled else { break }
                    let image: CGImage
                    let live = frames.snapshot(id: job.id)
                    // The same batch can mix ring hits and disk decodes. Remember this
                    // snapshot even if the ring advances while we await a different frame.
                    if live != nil && !forceDrainPictures { job.hints.source = .liveRing }
                    let allowReuse =
                        job.hints.source == .liveRing && !Self.videoCallBundles.contains(job.bundleID)
                        && EnergySwitches.current.liveVisionReuse
                    if let live {
                        if allowReuse {
                            live.vision.prepare(.init(segmentID: job.segmentID, chunkID: job.chunkID, hints: job.hints))
                        }
                        EnergyCounters.shared.increment(\.nv12TicksTotal)
                        if deduplicatePictures, let previous = segmentVisuals[job.segmentID],
                            previous.hebrew == job.hints.needsHebrew, previous.frameID != job.id,
                            let prior = frames.snapshot(id: previous.frameID), live.pixels.sameImage(as: prior.pixels)
                        {
                            EnergyCounters.shared.increment(\.nv12ExactSkips)
                            segmentVisuals[job.segmentID]?.frameID = job.id
                            skipped.append((job.id, job.hints.needsHebrew))
                            continue
                        }
                        let switches = EnergySwitches.current
                        if deduplicatePictures, switches.selectiveNV12Locality,
                            !Self.videoCallBundles.contains(job.bundleID),
                            let previous = segmentVisuals[job.segmentID],
                            previous.frameID != job.id,
                            previous.hebrew == job.hints.needsHebrew,
                            let baseline = previous.fingerprint,
                            let anchor = fuzzyAnchor,
                            anchor.segmentID == job.segmentID,
                            anchor.hebrew == job.hints.needsHebrew
                        {
                            let prior = frames.snapshot(id: previous.frameID)
                            if !hasMajorLiveLumaChange(live: live, prior: prior) {
                                EnergyCounters.shared.increment(\.nv12LocalityAttempts)
                                let verdict = NV12LocalityProof.proveDuplicate(
                                    current: live.pixels,
                                    anchorPixels: anchor.pixels,
                                    anchorFingerprint: anchor.fingerprint,
                                    baselineFingerprint: baseline,
                                    ageMS: abs(job.capturedAtMS - previous.timeMS))
                                switch verdict {
                                case .provenStrict, .provenRatio:
                                    EnergyCounters.shared.increment(
                                        verdict == .provenStrict ? \.nv12LocalityProven3 : \.nv12LocalityProven9)
                                    if !switches.selectiveNV12Shadow {
                                        skipped.append((job.id, job.hints.needsHebrew))
                                        continue
                                    }
                                    // Shadow mode: fall through to full RGB and compare outcomes.
                                    let shadowImage = try autoreleasepool { try live.pixels.cgImage() }
                                    let fullDuplicate = isDuplicateFrame(job, image: shadowImage, live: live)
                                    EnergyCounters.shared.increment(
                                        fullDuplicate ? \.nv12ShadowMatches : \.nv12ShadowMismatches)
                                    if fullDuplicate {
                                        skipped.append((job.id, job.hints.needsHebrew))
                                    } else {
                                        readyForOCR.append((job, shadowImage))
                                        if readyForOCR.count >= maxConcurrentOCR { break }
                                    }
                                    continue
                                case .fallback:
                                    EnergyCounters.shared.increment(\.nv12LocalityFallbacks)
                                }
                            }
                        }
                        image = try autoreleasepool { try live.pixels.cgImage() }
                    } else {
                        // An open .mov is only readable from the live ring. Retry on seal.
                        if job.open { continue }
                        let url = try store.paths.mediaFile(job.path)
                        do {
                            if url.pathExtension == "mov" {
                                image = try await decoder.image(
                                    file: url, frameIndex: job.index, resolution: .full, precedingSync: job.sync)
                            } else {
                                image = try StillStore().image(at: url)
                            }
                        } catch is CancellationError {
                            break
                        } catch {
                            failedIDs.append(job.id)
                            ocrError = "ocr_media_unavailable"
                            continue
                        }
                    }
                    if isDuplicateFrame(job, image: image, live: live) {
                        skipped.append((job.id, job.hints.needsHebrew))
                        continue
                    }
                    if let live, allowReuse {
                        job.hints.liveVision = frames.visionReuse(
                            for: live, segmentID: job.segmentID, chunkID: job.chunkID, hints: job.hints)
                    }
                    readyForOCR.append((job, image))
                    if readyForOCR.count >= maxConcurrentOCR { break }
                }

                guard picturesActive && !Task.isCancelled else { break }

                if !skipped.isEmpty || !failedIDs.isEmpty {
                    let skippedBatch = skipped
                    let failedBatch = failedIDs
                    try await store.pool.write { db in
                        for item in skippedBatch {
                            try db.execute(
                                sql:
                                    "UPDATE frames SET ocr_status='skipped',hebrew_hint=? WHERE id=? AND ocr_status='pending'",
                                arguments: [item.hebrew, item.id])
                        }
                        for fid in failedBatch {
                            try db.execute(
                                sql: "UPDATE frames SET ocr_status='failed' WHERE id=? AND ocr_status='pending'",
                                arguments: [fid])
                        }
                    }
                }

                if readyForOCR.isEmpty {
                    if skipped.isEmpty && failedIDs.isEmpty { break }
                    continue
                }

                let workBatch = readyForOCR
                let outcomes: [(job: ImageJob, extraction: OCRExtraction)] = await {
                    await waitForAudioPriority()
                    guard picturesActive && !Task.isCancelled else { return [] }
                    await inferenceGate.enter()
                    defer { inferenceGate.leave() }
                    guard picturesActive && !Task.isCancelled else { return [] }
                    if workBatch.count == 1 {
                        let first = workBatch[0]
                        return [
                            (first.job, await ocr.recognize(first.image, hints: first.job.hints))
                        ]
                    }
                    return await withTaskGroup(
                        of: (Int, ImageJob, OCRExtraction).self
                    ) { group in
                        for (idx, item) in workBatch.enumerated() {
                            group.addTask(priority: .utility) { [ocr] in
                                let ext = await ocr.recognize(item.image, hints: item.job.hints)
                                return (idx, item.job, ext)
                            }
                        }
                        var collected: [(Int, ImageJob, OCRExtraction)] = []
                        for await r in group { collected.append(r) }
                        return collected.sorted { $0.0 < $1.0 }.map { ($0.1, $0.2) }
                    }
                }()

                // A paused/cancelled OCR task must leave the frame pending for the next resume
                // instead of recording a partial or failed status.
                guard picturesActive && !Task.isCancelled else { break }
                let (anyWaiting, anyFailed): (Bool, Bool) = try await store.pool.write { db in
                    var waitingFlag = false
                    var failedFlag = false
                    for outcome in outcomes {
                        let job = outcome.job
                        let extraction = outcome.extraction
                        let waiting =
                            !hebrewReady && job.hints.needsHebrew
                            && extraction.observations.contains { $0.source == .visionOCR }
                            && !extraction.observations.contains { $0.source == .paddleOCRHe }
                        if waiting { waitingFlag = true }
                        if extraction.failed { failedFlag = true }
                        guard
                            try String.fetchOne(
                                db, sql: "SELECT ocr_status FROM frames WHERE id=?",
                                arguments: [job.id]) == "pending"
                        else { continue }
                        var merged = false
                        for observation in extraction.observations where observation.source != .axLite {
                            if try ArchiveIngest.finishCaptureOCR(db, frameID: job.id, observation: observation) {
                                merged = true
                            }
                        }
                        if merged {
                            try ArchiveIngest.upsertFrameSemanticVector(
                                db, frameID: job.id, capturedAtMS: job.capturedAtMS)
                        } else if let bestText = extraction.observations.first(where: { !$0.text.isEmpty })?.text {
                            ArchiveIngest.upsertSemanticVector(
                                in: db, kind: "frame", itemID: job.id, capturedAtMS: job.capturedAtMS, text: bestText)
                        }
                        try db.execute(
                            sql: "UPDATE frames SET ocr_status=?,hebrew_hint=? WHERE id=?",
                            arguments: [
                                waiting ? "pending" : (extraction.failed ? "failed" : "done"),
                                job.hints.needsHebrew, job.id,
                            ])
                    }
                    return (waitingFlag, failedFlag)
                }
                ocrError = anyWaiting ? "rivok_not_provisioned" : (anyFailed ? "ocr_incomplete" : nil)
                if dynamicPicturePace > .zero {
                    try? await Task.sleep(for: dynamicPicturePace)
                }
            } catch is CancellationError {
                break
            } catch {
                ocrError = "ocr_index_failed"
                break
            }
        }
    }

    /// High-throughput 3-stage decoupled AC catch-up pipeline:
    ///   Stage 1: Up to 4 parallel hardware VideoToolbox NV12 GOP decoders -> 5µs LumaGrid dedup,
    ///            16-entry App-LRU, media edge stability, 4.5s burst settling & Dirty-Tile ROI crop.
    ///   Stage 2: Parallel Vision ANE pool (never blocked on Rivok!).
    ///   Stage 3: Parallel Rivok CPU lanes (batchSize=1, maxNRTR=0, window-keyed Hebrew probe).
    /// Commits all skipped, failed, and indexed observations in a single SQLite WAL transaction.
    private func runFastCatchUpBatch(jobs: [ImageJob], decoupled: any DecoupledScreenTextExtracting) async throws {
        await waitForAudioPriority()
        guard picturesActive && !Task.isCancelled else { return }
        await inferenceGate.enter()
        defer { inferenceGate.leave() }
        guard picturesActive && !Task.isCancelled else { return }

        struct GOPKey: Hashable {
            let chunkID: Int64
            let syncIdx: Int
        }
        var chunkOrder: [Int64] = []
        var chunkGOPs: [Int64: [[ImageJob]]] = [:]
        var gopSeen: [GOPKey: Int] = [:]
        for job in jobs {
            guard let sync = job.sync else { continue }
            if chunkGOPs[job.chunkID] == nil { chunkOrder.append(job.chunkID) }
            let gk = GOPKey(chunkID: job.chunkID, syncIdx: sync.index)
            if let idx = gopSeen[gk] {
                chunkGOPs[job.chunkID]![idx].append(job)
            } else {
                let idx = chunkGOPs[job.chunkID, default: []].count
                gopSeen[gk] = idx
                chunkGOPs[job.chunkID, default: []].append([job])
            }
        }
        guard !chunkOrder.isEmpty else { return }

        struct VisionWork: Sendable {
            let job: ImageJob
            let image: CGImage
            let roiRect: CGRect?
            let majorChange: Bool
        }
        struct RivokWork: Sendable {
            let job: ImageJob
            let roiRect: CGRect?
            let visionPass: VisionPassResult
            let forceFull: Bool
        }
        struct CompletedFrame: Sendable {
            let job: ImageJob
            let roiRect: CGRect?
            let observations: [Observation]
            let failed: Bool
        }

        let paths = store.paths
        let lru = Mutex(appLumaLRU)
        let heState = Mutex(windowHebrewState)
        let skipped = Mutex<[(id: Int64, hebrew: Bool)]>([])
        let failedIDs = Mutex<[Int64]>([])
        let completed = Mutex<[CompletedFrame]>([])

        let (visionStream, visionCont) = AsyncStream<VisionWork>.makeStream(bufferingPolicy: .unbounded)
        let (rivokStream, rivokCont) = AsyncStream<RivokWork>.makeStream(bufferingPolicy: .unbounded)
        let nextChunk = Mutex(0)
        let chunks = chunkOrder
        let byChunk = chunkGOPs

        // Stage 1: Up to 4 parallel hardware VideoToolbox NV12 GOP decoders.
        let producer = Task(priority: .utility) {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<min(4, chunks.count) {
                    group.addTask(priority: .utility) {
                        let chunkDecoder = HEVCDecoder()
                        while !Task.isCancelled {
                            let ci = nextChunk.withLock { c -> Int in
                                defer { c += 1 }
                                return c
                            }
                            guard ci < chunks.count else { return }
                            let gopsInChunk = byChunk[chunks[ci]]!
                            let chunkState = Mutex<
                                (
                                    lastBundle: String?, lastOCRGrid: LumaGrid?, lastOCRTime: Int64,
                                    pendingTail: (ImageJob, LumaGrid, CVReadOnlyPixelBuffer)?
                                )
                            >((nil, nil, 0, nil))

                            @Sendable func emit(
                                _ job: ImageJob, _ pb: CVReadOnlyPixelBuffer, roi: CGRect?, major: Bool
                            ) {
                                guard !Task.isCancelled else { return }
                                guard let fullCG = try? autoreleasepool(invoking: { try pb.cgImage() }) else {
                                    failedIDs.withLock { $0.append(job.id) }
                                    return
                                }
                                if let roi {
                                    let px = CGRect(
                                        x: (roi.minX * CGFloat(fullCG.width)).rounded(.down),
                                        y: (roi.minY * CGFloat(fullCG.height)).rounded(.down),
                                        width: max(32, (roi.width * CGFloat(fullCG.width)).rounded()),
                                        height: max(32, (roi.height * CGFloat(fullCG.height)).rounded())
                                    ).intersection(CGRect(x: 0, y: 0, width: fullCG.width, height: fullCG.height))
                                    if let cropped = fullCG.cropping(to: px), px.width >= 32, px.height >= 32 {
                                        let actualROI = CGRect(
                                            x: px.minX / CGFloat(fullCG.width),
                                            y: px.minY / CGFloat(fullCG.height),
                                            width: px.width / CGFloat(fullCG.width),
                                            height: px.height / CGFloat(fullCG.height))
                                        visionCont.yield(
                                            VisionWork(
                                                job: job, image: cropped, roiRect: actualROI, majorChange: false))
                                        return
                                    }
                                }
                                visionCont.yield(
                                    VisionWork(job: job, image: fullCG, roiRect: nil, majorChange: major))
                            }

                            for gop in gopsInChunk {
                                guard !Task.isCancelled else { break }
                                let first = gop[0]
                                guard let url = try? paths.mediaFile(first.path) else {
                                    failedIDs.withLock { $0.append(contentsOf: gop.map(\.id)) }
                                    continue
                                }
                                let byIdx = Dictionary(uniqueKeysWithValues: gop.map { ($0.index, $0) })
                                let targets = Set(gop.map(\.index))
                                let seenIndices = Mutex<Set<Int>>([])
                                do {
                                    try await chunkDecoder.streamGOP(
                                        file: url, targetIndices: targets, precedingSync: first.sync
                                    ) { idx, pb in
                                        guard !Task.isCancelled, let job = byIdx[idx] else { return }
                                        seenIndices.withLock { _ = $0.insert(idx) }
                                        guard let grid = LumaGrid(pixelBuffer: pb) else {
                                            emit(job, pb, roi: nil, major: true)
                                            return
                                        }
                                        enum Action {
                                            case skip(skippedTail: ImageJob?, isTail: Bool)
                                            case emitFull(major: Bool, discardedTail: ImageJob?)
                                            case emitROI(CGRect, discardedTail: ImageJob?)
                                            case flushAndEmitFull(ImageJob, CVReadOnlyPixelBuffer, Bool)
                                            case flushTailOnly(ImageJob, CVReadOnlyPixelBuffer)
                                        }
                                        let action: Action = chunkState.withLock { st in
                                            let sameApp = st.lastBundle == job.bundleID
                                            if sameApp, let prevOCR = st.lastOCRGrid {
                                                let diff = prevOCR.diff(against: grid)
                                                let dt = abs(job.capturedAtMS - st.lastOCRTime)
                                                if diff.changedRatio < 0.020 && dt < 120_000 {
                                                    return .skip(skippedTail: nil, isTail: false)
                                                }
                                                if Self.motionMediaBundles.contains(job.bundleID) {
                                                    let edgeD = prevOCR.textEdgeDiff(against: grid)
                                                    if (diff.changedRatio < 0.28 || edgeD < 0.32) && dt < 60_000 {
                                                        return .skip(skippedTail: nil, isTail: false)
                                                    }
                                                }
                                                if diff.changedRatio < 0.42 && dt < 4_500 {
                                                    let superseded = st.pendingTail?.0
                                                    st.pendingTail = (job, grid, pb)
                                                    return .skip(skippedTail: superseded, isTail: true)
                                                }
                                            }
                                            let lruHit: Bool = lru.withLock { table in
                                                let entries = table[job.bundleID] ?? []
                                                for entry in entries
                                                where abs(job.capturedAtMS - entry.timeMS) < 240_000 {
                                                    let d = entry.grid.diff(against: grid)
                                                    if d.changedRatio < 0.020 { return true }
                                                    if Self.motionMediaBundles.contains(job.bundleID)
                                                        && entry.grid.textEdgeDiff(against: grid) < 0.32
                                                    {
                                                        return true
                                                    }
                                                }
                                                var updated = entries
                                                updated.append((job.capturedAtMS, grid))
                                                if updated.count > 16 { updated.removeFirst(updated.count - 16) }
                                                table[job.bundleID] = updated
                                                return false
                                            }
                                            if lruHit {
                                                let prevTail = st.pendingTail
                                                st.lastBundle = job.bundleID
                                                st.lastOCRGrid = grid
                                                st.lastOCRTime = job.capturedAtMS
                                                st.pendingTail = nil
                                                if let prevTail, prevTail.0.bundleID != job.bundleID {
                                                    return .flushTailOnly(prevTail.0, prevTail.2)
                                                }
                                                return .skip(skippedTail: prevTail?.0, isTail: false)
                                            }

                                            let flushed = st.pendingTail
                                            let prevGrid = st.lastOCRGrid
                                            st.lastBundle = job.bundleID
                                            st.lastOCRGrid = grid
                                            st.lastOCRTime = job.capturedAtMS
                                            st.pendingTail = nil

                                            if sameApp, let prevGrid {
                                                let diff = prevGrid.diff(against: grid)
                                                if diff.dirtyArea <= 0.55 && diff.dirtyArea > 0.001 {
                                                    return .emitROI(diff.dirtyRect, discardedTail: flushed?.0)
                                                }
                                                let major = diff.changedRatio >= 0.35
                                                if let flushed, major {
                                                    return .flushAndEmitFull(flushed.0, flushed.2, true)
                                                }
                                                return .emitFull(major: major, discardedTail: flushed?.0)
                                            }
                                            if let flushed {
                                                return .flushAndEmitFull(flushed.0, flushed.2, true)
                                            }
                                            return .emitFull(major: true, discardedTail: nil)
                                        }

                                        switch action {
                                        case .skip(let superseded, let isTail):
                                            skipped.withLock { list in
                                                if let superseded {
                                                    list.append((superseded.id, superseded.hints.needsHebrew))
                                                }
                                                if !isTail {
                                                    list.append((job.id, job.hints.needsHebrew))
                                                }
                                            }
                                        case .emitFull(let major, let discardedTail):
                                            if let discardedTail {
                                                skipped.withLock {
                                                    $0.append((discardedTail.id, discardedTail.hints.needsHebrew))
                                                }
                                            }
                                            emit(job, pb, roi: nil, major: major)
                                        case .emitROI(let rect, let discardedTail):
                                            if let discardedTail {
                                                skipped.withLock {
                                                    $0.append((discardedTail.id, discardedTail.hints.needsHebrew))
                                                }
                                            }
                                            emit(job, pb, roi: rect, major: false)
                                        case .flushAndEmitFull(let tailJob, let tailPB, let major):
                                            emit(tailJob, tailPB, roi: nil, major: false)
                                            emit(job, pb, roi: nil, major: major)
                                        case .flushTailOnly(let tailJob, let tailPB):
                                            skipped.withLock { $0.append((job.id, job.hints.needsHebrew)) }
                                            emit(tailJob, tailPB, roi: nil, major: false)
                                        }
                                    }
                                    // Any requested target missing from a damaged GOP is marked failed.
                                    let decodedSet = seenIndices.withLock { $0 }
                                    for job in gop where !decodedSet.contains(job.index) {
                                        failedIDs.withLock { $0.append(job.id) }
                                    }
                                } catch is CancellationError {
                                    break
                                } catch {
                                    let decodedSet = seenIndices.withLock { $0 }
                                    failedIDs.withLock { list in
                                        for job in gop where !decodedSet.contains(job.index) {
                                            list.append(job.id)
                                        }
                                    }
                                }
                            }
                            if !Task.isCancelled, let tail = chunkState.withLock({ $0.pendingTail }) {
                                emit(tail.0, tail.2, roi: nil, major: false)
                            }
                        }
                    }
                }
            }
            visionCont.finish()
        }

        // Stage 3 (Decoupled): Parallel Rivok CPU lanes draining Hebrew/probed frames asynchronously.
        let rivokConcurrency = max(1, decoupled.hebrewLaneCount)
        let rivokStage = Task(priority: .utility) {
            await withTaskGroup(of: Void.self) { group in
                var inFlight = 0
                for await rw in rivokStream {
                    if Task.isCancelled { break }
                    if inFlight >= rivokConcurrency {
                        await group.next()
                        inFlight -= 1
                    }
                    inFlight += 1
                    group.addTask(priority: .utility) {
                        let heObs = await decoupled.recognizeHebrew(rw.visionPass, forceFull: rw.forceFull)
                        if Task.isCancelled { return }
                        if rw.roiRect == nil, let heObs {
                            let heKey = rw.job.bundleID + "|" + rw.job.windowTitle
                            let confirmed = BilingualOCRPipeline.hasConfirmedHebrew(heObs)
                            heState.withLock { $0[heKey] = (rw.job.capturedAtMS, confirmed) }
                        }
                        let obs: [Observation] =
                            if let heObs, (!heObs.text.isEmpty || rw.roiRect != nil) {
                                [rw.visionPass.observation, heObs]
                            } else {
                                [rw.visionPass.observation]
                            }
                        completed.withLock {
                            $0.append(
                                CompletedFrame(
                                    job: rw.job, roiRect: rw.roiRect, observations: obs, failed: heObs == nil))
                        }
                    }
                }
                await group.waitForAll()
            }
        }

        // Stage 2 (Decoupled): Parallel Vision ANE pool (never stalled behind Rivok!).
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let visionConcurrency = min(8, max(4, cores / 2))
        await withTaskGroup(of: Void.self) { group in
            var inFlight = 0
            for await item in visionStream {
                if Task.isCancelled || !picturesActive { break }
                if inFlight >= visionConcurrency {
                    await group.next()
                    inFlight -= 1
                }
                inFlight += 1
                group.addTask(priority: .utility) {
                    let forceFull =
                        item.job.hints.hebrewApp || item.job.hints.hebrewKeyboard
                        || item.job.hints.hebrewScript
                    let maxWidth = forceFull ? 2048 : 1920
                    guard let visionPass = await decoupled.recognizeVisionOnly(item.image, maxWidth: maxWidth) else {
                        if !Task.isCancelled {
                            completed.withLock {
                                $0.append(
                                    CompletedFrame(
                                        job: item.job, roiRect: item.roiRect, observations: [], failed: true))
                            }
                        }
                        return
                    }
                    if Task.isCancelled { return }
                    let shouldRunHe: Bool
                    let effectiveForceFull: Bool
                    if forceFull {
                        shouldRunHe = true
                        effectiveForceFull = true
                    } else if !item.job.hints.alwaysBilingual {
                        shouldRunHe = false
                        effectiveForceFull = false
                    } else {
                        let heKey = item.job.bundleID + "|" + item.job.windowTitle
                        if item.roiRect != nil {
                            let confirmed = heState.withLock { $0[heKey]?.confirmedHe == true }
                            shouldRunHe = confirmed
                            effectiveForceFull = confirmed
                        } else {
                            let decision: (run: Bool, full: Bool) = heState.withLock { st in
                                guard let prev = st[heKey] else {
                                    st[heKey] = (item.job.capturedAtMS, false)
                                    return (true, false)
                                }
                                if prev.confirmedHe { return (true, true) }
                                if item.majorChange && abs(item.job.capturedAtMS - prev.lastProbeMS) >= 30_000 {
                                    st[heKey] = (item.job.capturedAtMS, false)
                                    return (true, false)
                                }
                                return (false, false)
                            }
                            shouldRunHe = decision.run
                            effectiveForceFull = decision.full
                        }
                    }
                    if shouldRunHe {
                        rivokCont.yield(
                            RivokWork(
                                job: item.job, roiRect: item.roiRect, visionPass: visionPass,
                                forceFull: effectiveForceFull))
                    } else {
                        completed.withLock {
                            $0.append(
                                CompletedFrame(
                                    job: item.job, roiRect: item.roiRect,
                                    observations: [visionPass.observation], failed: false))
                        }
                    }
                }
            }
            await group.waitForAll()
        }
        rivokCont.finish()
        await producer.value
        await rivokStage.value

        guard picturesActive && !Task.isCancelled else { return }

        // Persist bounded cross-batch caches back onto the actor.
        var nextLRU = lru.withLock { $0 }
        if nextLRU.count > 40 {
            let keepKeys = nextLRU.sorted { ($0.value.last?.timeMS ?? 0) > ($1.value.last?.timeMS ?? 0) }
                .prefix(40).map(\.key)
            nextLRU = nextLRU.filter { keepKeys.contains($0.key) }
        }
        appLumaLRU = nextLRU

        var nextHe = heState.withLock { $0 }
        if nextHe.count > 200 {
            let keepKeys = nextHe.sorted { $0.value.lastProbeMS > $1.value.lastProbeMS }.prefix(200).map(\.key)
            nextHe = nextHe.filter { keepKeys.contains($0.key) }
        }
        windowHebrewState = nextHe

        // Merge Dirty-Tile ROI observations chronologically with cached parent full-screen lines.
        let sortedCompleted = completed.withLock { $0 }.sorted {
            if $0.job.capturedAtMS != $1.job.capturedAtMS { return $0.job.capturedAtMS < $1.job.capturedAtMS }
            return $0.job.id < $1.job.id
        }
        var finalizedOutcomes: [(job: ImageJob, observations: [Observation], failed: Bool)] = []
        finalizedOutcomes.reserveCapacity(sortedCompleted.count)
        for item in sortedCompleted {
            var mergedList: [Observation] = []
            var seenSources: Set<TextSource> = []
            for obs in item.observations {
                seenSources.insert(obs.source)
                let finalObs: Observation
                if let roi = item.roiRect {
                    let parent = parentObservations[item.job.bundleID]?[obs.source]
                    finalObs = Observation.mergingROI(obs, roiRect: roi, into: parent)
                } else {
                    finalObs = obs
                }
                if finalObs.source == .paddleOCRHe && finalObs.text.isEmpty {
                    parentObservations[item.job.bundleID]?.removeValue(forKey: .paddleOCRHe)
                } else {
                    parentObservations[item.job.bundleID, default: [:]][obs.source] = finalObs
                    mergedList.append(finalObs)
                }
            }
            if item.roiRect == nil && !seenSources.contains(.paddleOCRHe) {
                parentObservations[item.job.bundleID]?.removeValue(forKey: .paddleOCRHe)
            }
            finalizedOutcomes.append((item.job, mergedList, item.failed))
        }
        while parentObservations.count > 40, let firstKey = parentObservations.keys.first {
            parentObservations.removeValue(forKey: firstKey)
        }

        let skippedBatch = skipped.withLock { $0 }
        let failedBatch = failedIDs.withLock { $0 }
        let outcomesToWrite = finalizedOutcomes

        let anyFailed: Bool = try await store.pool.write { db in
            var hadFailure = !failedBatch.isEmpty
            for item in skippedBatch {
                try db.execute(
                    sql:
                        "UPDATE frames SET ocr_status='skipped',hebrew_hint=? WHERE id=? AND ocr_status='pending'",
                    arguments: [item.hebrew, item.id])
            }
            for fid in failedBatch {
                try db.execute(
                    sql: "UPDATE frames SET ocr_status='failed' WHERE id=? AND ocr_status='pending'",
                    arguments: [fid])
            }
            for outcome in outcomesToWrite {
                let job = outcome.job
                if outcome.failed { hadFailure = true }
                guard
                    try String.fetchOne(
                        db, sql: "SELECT ocr_status FROM frames WHERE id=?", arguments: [job.id]) == "pending"
                else { continue }
                var merged = false
                for observation in outcome.observations where observation.source != .axLite {
                    if try ArchiveIngest.finishCaptureOCR(db, frameID: job.id, observation: observation) {
                        merged = true
                    }
                }
                if merged {
                    try ArchiveIngest.upsertFrameSemanticVector(db, frameID: job.id, capturedAtMS: job.capturedAtMS)
                } else if let bestText = outcome.observations.first(where: { !$0.text.isEmpty })?.text {
                    ArchiveIngest.upsertSemanticVector(
                        in: db, kind: "frame", itemID: job.id, capturedAtMS: job.capturedAtMS, text: bestText)
                }
                try db.execute(
                    sql: "UPDATE frames SET ocr_status=?,hebrew_hint=? WHERE id=?",
                    arguments: [outcome.failed ? "failed" : "done", job.hints.needsHebrew, job.id])
            }
            return hadFailure
        }
        ocrError = anyFailed ? "ocr_incomplete" : nil
    }

    private struct AudioJob: Sendable {
        let id: Int64
        let meeting: Int64?
        let mode: MeetingLanguageMode
        let chunk: AudioChunk
    }

    private func nextAudio() async throws -> AudioJob? {
        let forced = forcedAudioMeetingID
        return try await store.pool.read { db in
            let row: Row?
            if let forced {
                row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT a.*,coalesce(m.language_mode,'auto') AS mode
                        FROM audio_segments a LEFT JOIN meetings m ON m.id=a.meeting_id
                        WHERE a.meeting_id=? AND a.asr_status='pending' AND a.status IN ('finalized','recovered')
                          AND a.ended_at_ms IS NOT NULL ORDER BY a.started_at_ms ASC, a.id ASC LIMIT 1
                        """, arguments: [forced])
            } else {
                // Prioritize real meetings ahead of orphaned background audio segments.
                row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT a.*,coalesce(m.language_mode,'auto') AS mode
                        FROM audio_segments a LEFT JOIN meetings m ON m.id=a.meeting_id
                        WHERE a.asr_status='pending' AND a.status IN ('finalized','recovered')
                          AND a.ended_at_ms IS NOT NULL
                        ORDER BY (a.meeting_id IS NULL) ASC, a.id DESC LIMIT 1
                        """)
            }
            guard let row else { return nil }
            return AudioJob(
                id: row["id"], meeting: row["meeting_id"],
                mode: MeetingLanguageMode(rawValue: row["mode"]) ?? .auto,
                chunk: AudioChunk(
                    startMS: row["started_at_ms"], endMS: row["ended_at_ms"],
                    channel: row["channel"], path: row["file_rel_path"]))
        }
    }

    private func runAudio() async {
        defer {
            setAudioPriority(false)
            audio = nil
            if Task.isCancelled && audioActive { scheduleAudio() }
        }
        if audioStartDelay > .zero && forcedAudioMeetingID == nil && !forceDrainAudio {
            // Let Start Capture (SCStream, audio tap, popover close) settle before kicking off
            // multi-hundred-MB Whisper CoreML model loading and ANE compilation.
            do { try await Task.sleep(for: audioStartDelay) } catch { return }
        }
        while audioActive && !Task.isCancelled {
            let version = audioRevision
            let wasForced = forcedAudioMeetingID
            let wasForceDrain = forceDrainAudio
            do {
                guard let job = try await nextAudio() else {
                    if wasForced != nil || wasForceDrain {
                        await repairDirtyMeetingChannelsOnDrain()
                        if wasForced != nil { forcedAudioMeetingID = nil }
                        if wasForceDrain { forceDrainAudio = false }
                        await speech.releaseMemory()
                        await diarizePendingMeetings(forced: true)
                        await diarizer.releaseMemory()
                        await finalizeReadyMeetings(forced: true)
                        await generatePendingMeetingBriefs(forced: true)
                        setAudioPriority(false)
                        if enabled { continue }
                        break
                    }
                    if version == audioRevision {
                        // Evaluate bounded channel repairs once pending audio finishes draining
                        // (identical for both newest-first normal queues and oldest-first forced queues),
                        // BEFORE unloading Whisper or running diarization, event publication, and briefs.
                        await repairDirtyMeetingChannelsOnDrain()
                        await speech.releaseMemory()
                        await diarizePendingMeetings()
                        await diarizer.releaseMemory()
                        await finalizeReadyMeetings()
                        await generatePendingMeetingBriefs()
                        setAudioPriority(false)
                        // A seal or meeting close during any of the awaits above sees a running
                        // worker. Consume its notification before relinquishing the worker slot.
                        if version != audioRevision { continue }
                        break
                    }
                    continue
                }
                guard audioActive && !Task.isCancelled else { break }
                // Settle any finished meeting before picking up unrelated non-meeting ambient audio
                // so post-call follow-up events are never delayed behind background audio queues.
                if job.meeting == nil, await hasUnsettledClosedMeeting() {
                    await repairDirtyMeetingChannelsOnDrain()
                    await diarizePendingMeetings()
                    await finalizeReadyMeetings()
                }
                // Prioritize real meeting transcription over OCR so finished calls become searchable
                // promptly, without letting orphaned background audio starve screen OCR.
                let prioritize = job.meeting != nil || forcedAudioMeetingID != nil
                let startingAudioBurst = prioritize && !audioPriority
                setAudioPriority(prioritize)
                let effectiveMode = await resolvedMode(for: job)
                let utterances: [TranscribedUtterance]
                do {
                    await inferenceGate.enter()
                    defer { inferenceGate.leave() }
                    guard audioActive && !Task.isCancelled else { break }
                    if startingAudioBurst { await ocr.releaseMemory() }
                    utterances = try await speech.utterances(job.chunk, mode: effectiveMode)
                } catch is CancellationError {
                    break
                } catch ModelError.notProvisioned, ModelError.invalidTokenizer {
                    // Keep the row pending until local provisioning is complete.
                    speechError = "whisper_not_provisioned"
                    forcedAudioMeetingID = nil
                    forceDrainAudio = false
                    break
                } catch {
                    try await store.pool.write { db in
                        try db.execute(
                            sql: "UPDATE audio_segments SET asr_status='failed' WHERE id=? AND asr_status='pending'",
                            arguments: [job.id])
                    }
                    speechError = "transcription_failed"
                    continue
                }
                guard audioActive && !Task.isCancelled else { break }
                let committed = try await publish(job, utterances: utterances, effectiveMode: effectiveMode)
                if committed, job.mode == .auto, let meeting = job.meeting {
                    let target = MeetingChannel(meetingID: meeting, channel: job.chunk.channel)
                    if !repairedMeetingChannels.contains(target.key) {
                        dirtyAutoMeetingChannels.insert(target)
                    }
                }
                speechError = nil
                if dynamicAudioPace > .zero && forcedAudioMeetingID == nil {
                    try? await Task.sleep(for: dynamicAudioPace)
                }
            } catch is CancellationError {
                break
            } catch {
                speechError = "transcript_index_failed"
                forcedAudioMeetingID = nil
                break
            }
        }
    }

    @discardableResult
    private func publish(
        _ job: AudioJob, utterances: [TranscribedUtterance], effectiveMode: MeetingLanguageMode
    ) async throws -> Bool {
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE audio_segments SET asr_status='done' WHERE id=? AND asr_status='pending'
                      AND status IN ('finalized','recovered')
                    """, arguments: [job.id])
            guard db.changesCount == 1 else { return false }
            let persistAutoConfidence = job.mode == .auto && effectiveMode == .auto
            for fragment in utterances {
                let text = fragment.transcript
                guard fragment.offsetMS >= 0, fragment.durationMS >= 0, !text.text.isEmpty,
                    fragment.offsetMS <= job.chunk.endMS - job.chunk.startMS
                else { continue }
                let start = job.chunk.startMS + fragment.offsetMS
                let end = min(job.chunk.endMS, start + fragment.durationMS)
                // Only true auto-mode detections persist calibrated `confidence`; manual, promoted,
                // and repaired segments store NULL so they can never self-reinforce promotion or
                // re-trigger retroactive repair.
                let storedConfidence: Double? = persistAutoConfidence ? fragment.confidence.map(Double.init) : nil
                try db.execute(
                    sql: """
                        INSERT INTO transcript_chunks(meeting_id,audio_segment_id,audio_offset_ms,started_at_ms,
                            ended_at_ms,published_seq,channel,speaker_label,language,engine,confidence,text,word_timings_blob)
                        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
                        """,
                    arguments: [
                        job.meeting, job.id, fragment.offsetMS, start, end, try ArchiveIngest.nextSequence(db),
                        job.chunk.channel, text.speaker, text.language,
                        text.language == "en" ? "whisperkit_en_turbo" : "whisperkit_ivrit_turbo",
                        storedConfidence, text.text, text.wordTimings,
                    ])
                let chunkID = db.lastInsertedRowID
                ArchiveIngest.upsertSemanticVector(
                    in: db, kind: "transcript", itemID: chunkID, capturedAtMS: start, text: text.text)
            }
            if let meetingID = job.meeting {
                try MeetingEvents.bumpInputVersion(db, meetingID: meetingID)
            }
            return true
        }
    }

    /// Single DB-authoritative, channel-scoped, chronology-safe promotion policy (identical across
    /// live runs, restarts, newest-first normal queues, and oldest-first forced queues):
    /// - Manual `.en` / `.he` modes always bypass promotion.
    /// - In `.auto` mode, promote `job` to `.he` ONLY when:
    ///   1. The SAME `(meeting, channel)` has `>= 2` distinct confirmed auto-detected Hebrew segments
    ///      (`confidence >= 0.50`) strictly EARLIER than `job.chunk.startMS`, AND
    ///   2. That `(meeting, channel)` has `0` confirmed auto-detected English segments (`confidence >= 0.80`).
    /// This ensures unknown channels and earlier unobserved time ranges (e.g. a real English intro
    /// drained last by a newest-first queue) always run `.auto` detection.
    private func resolvedMode(for job: AudioJob) async -> MeetingLanguageMode {
        guard job.mode == .auto, let meeting = job.meeting else { return job.mode }
        let channel = job.chunk.channel
        let startMS = job.chunk.startMS
        let counts: (earlierHebrewSegments: Int, channelConfidentEnglishSegments: Int) =
            (try? await store.pool.read { db in
                let he =
                    try Int.fetchOne(
                        db,
                        sql: """
                            SELECT count(DISTINCT t.audio_segment_id)
                            FROM transcript_chunks t
                            JOIN audio_segments a ON a.id = t.audio_segment_id
                            WHERE t.meeting_id = ? AND t.channel = ?
                              AND a.started_at_ms < ?
                              AND t.language = 'he'
                              AND t.confidence >= ?
                            """,
                        arguments: [
                            meeting, channel, startMS, Double(SpeechLanguageDetector.hebrewConfidentThreshold),
                        ]) ?? 0
                let enOnChannel =
                    try Int.fetchOne(
                        db,
                        sql: """
                            SELECT count(DISTINCT audio_segment_id) FROM transcript_chunks
                            WHERE meeting_id = ? AND channel = ? AND audio_segment_id IS NOT NULL
                              AND language = 'en'
                              AND confidence >= ?
                            """,
                        arguments: [meeting, channel, Double(SpeechLanguageDetector.englishConfidentThreshold)]) ?? 0
                return (he, enOnChannel)
            }) ?? (0, 0)
        return (counts.earlierHebrewSegments >= 2 && counts.channelConfidentEnglishSegments == 0) ? .he : .auto
    }

    private struct OriginalChunkSnapshot: Sendable, Equatable {
        let id: Int64
        let offsetMS: Int64
        let publishedSeq: Int64
        let language: String
        let confidence: Double?
        let speakerLabel: String
        let text: String
    }

    private struct RepairCandidate: Sendable {
        let segmentID: Int64
        let meetingID: Int64
        let chunk: AudioChunk
        let originals: [OriginalChunkSnapshot]
    }

    /// Evaluates dirty `(meetingID, channel)` pairs once pending audio drains (covering both
    /// newest-first normal queues and oldest-first forced queues identically) before releasing
    /// Whisper or generating diarization / meeting briefs.
    /// Retains any interrupted target and every remaining unprocessed target in
    /// `dirtyAutoMeetingChannels` on cancellation so resuming finishes them cleanly.
    private func repairDirtyMeetingChannelsOnDrain() async {
        guard audioActive && !Task.isCancelled else { return }
        // Reconstruct durable repair obligations for closed auto-mode meetings still in
        // `processing` so a restart between ASR commit and repair never drops EN/HE fixes.
        if let recovered = try? await store.pool.read({ db -> [MeetingChannel] in
            guard try db.tableExists("meeting_events") else { return [] }
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT m.id AS meeting_id, a.channel
                    FROM meetings m
                    JOIN audio_segments a ON a.meeting_id = m.id
                    WHERE m.ended_at_ms IS NOT NULL
                      AND m.language_mode = 'auto'
                      AND m.transcript_state = 'processing'
                      AND a.status IN ('finalized', 'recovered')
                      AND a.asr_status = 'done'
                    """)
            return rows.map { MeetingChannel(meetingID: $0["meeting_id"], channel: $0["channel"]) }
        }) {
            for target in recovered where !repairedMeetingChannels.contains(target.key) {
                dirtyAutoMeetingChannels.insert(target)
            }
        }
        guard !dirtyAutoMeetingChannels.isEmpty else { return }
        let pending = dirtyAutoMeetingChannels.sorted {
            ($0.meetingID, $0.channel) < ($1.meetingID, $1.channel)
        }
        for target in pending {
            guard audioActive && !Task.isCancelled else { break }
            let completed = await repairUncertainEnglishSegments(for: target.meetingID, channel: target.channel)
            if completed {
                dirtyAutoMeetingChannels.remove(target)
            } else {
                break
            }
        }
    }

    /// Bounded, idempotent, channel-scoped, cancellation- and retention-safe retroactive repair for
    /// independently uncertain auto-mode English segments (`confidence < 0.80`) within the earliest
    /// `maxRepairsPerChannel` segments of `(meetingID, channel)` once that SAME channel confirms
    /// `>= 2` distinct Hebrew segments and has `0` confident English segments.
    ///
    /// Returns `true` if the channel check completed without cancellation (safe to dequeue from
    /// `dirtyAutoMeetingChannels`), or `false` if interrupted by pause/cancellation.
    @discardableResult
    private func repairUncertainEnglishSegments(for meetingID: Int64, channel: String) async -> Bool {
        guard audioActive && !Task.isCancelled else { return false }
        let channelKey = "\(meetingID):\(channel)"
        guard !repairedMeetingChannels.contains(channelKey) else { return true }

        let (eligible, hasPendingEarliest, candidates): (Bool, Bool, [RepairCandidate]) =
            (try? await store.pool.read { db in
                guard
                    try String.fetchOne(
                        db, sql: "SELECT language_mode FROM meetings WHERE id = ?", arguments: [meetingID])
                        == "auto"
                else { return (false, false, []) }
                let hebrewSegments =
                    try Int.fetchOne(
                        db,
                        sql: """
                            SELECT count(DISTINCT audio_segment_id) FROM transcript_chunks
                            WHERE meeting_id = ? AND channel = ? AND audio_segment_id IS NOT NULL
                              AND language = 'he' AND confidence >= ?
                            """,
                        arguments: [meetingID, channel, Double(SpeechLanguageDetector.hebrewConfidentThreshold)]) ?? 0
                guard hebrewSegments >= 2 else { return (false, true, []) }

                let confidentEnglish =
                    try Int.fetchOne(
                        db,
                        sql: """
                            SELECT count(DISTINCT audio_segment_id) FROM transcript_chunks
                            WHERE meeting_id = ? AND channel = ? AND audio_segment_id IS NOT NULL
                              AND language = 'en' AND confidence >= ?
                            """,
                        arguments: [meetingID, channel, Double(SpeechLanguageDetector.englishConfidentThreshold)]) ?? 0
                guard confidentEnglish == 0 else { return (true, false, []) }

                // Check whether any of the earliest `maxRepairsPerChannel` segments on this channel
                // are still pending or open (e.g. during a live call) before marking the channel done.
                let pendingInEarliest =
                    try Int.fetchOne(
                        db,
                        sql: """
                            WITH earliest AS (
                                SELECT id, status, asr_status FROM audio_segments
                                WHERE meeting_id = ? AND channel = ?
                                ORDER BY started_at_ms ASC, id ASC
                                LIMIT ?
                            )
                            SELECT count(*) FROM earliest
                            WHERE status = 'open' OR asr_status = 'pending'
                            """, arguments: [meetingID, channel, Self.maxRepairsPerChannel]) ?? 0

                // Strictly cap the candidate window to the earliest `maxRepairsPerChannel` segments
                // of `(meetingID, channel)` so rework stays bounded even across restarts.
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        WITH earliest AS (
                            SELECT id FROM audio_segments
                            WHERE meeting_id = ? AND channel = ?
                            ORDER BY started_at_ms ASC, id ASC
                            LIMIT ?
                        )
                        SELECT a.id, a.channel, a.file_rel_path, a.started_at_ms, a.ended_at_ms
                        FROM audio_segments a
                        JOIN earliest e ON e.id = a.id
                        WHERE a.status IN ('finalized', 'recovered')
                          AND a.asr_status = 'done'
                          AND a.ended_at_ms IS NOT NULL
                          AND EXISTS (
                              SELECT 1 FROM transcript_chunks t
                              WHERE t.audio_segment_id = a.id AND t.language = 'en'
                                AND t.confidence IS NOT NULL AND t.confidence < ?
                          )
                          AND NOT EXISTS (
                              SELECT 1 FROM transcript_chunks t
                              WHERE t.audio_segment_id = a.id
                                AND (t.language != 'en' OR t.confidence IS NULL OR t.confidence >= ?)
                          )
                        ORDER BY a.started_at_ms ASC, a.id ASC
                        """,
                    arguments: [
                        meetingID, channel, Self.maxRepairsPerChannel,
                        Double(SpeechLanguageDetector.englishConfidentThreshold),
                        Double(SpeechLanguageDetector.englishConfidentThreshold),
                    ])

                var out: [RepairCandidate] = []
                for row in rows {
                    let segID: Int64 = row["id"]
                    let existing = try Self.fetchChunkSnapshots(db, segmentID: segID)
                    guard !existing.isEmpty else { continue }
                    out.append(
                        RepairCandidate(
                            segmentID: segID,
                            meetingID: meetingID,
                            chunk: AudioChunk(
                                startMS: row["started_at_ms"], endMS: row["ended_at_ms"],
                                channel: row["channel"], path: row["file_rel_path"]),
                            originals: existing))
                }
                return (true, pendingInEarliest > 0, out)
            }) ?? (false, true, [])

        guard eligible else { return true }

        var cancelled = false
        for candidate in candidates {
            guard audioActive && !Task.isCancelled else {
                cancelled = true
                break
            }
            guard !attemptedRepairSegments.contains(candidate.segmentID) else { continue }
            guard let url = try? store.paths.mediaFile(candidate.chunk.path, audio: true),
                FileManager.default.fileExists(atPath: url.path)
            else {
                attemptedRepairSegments.insert(candidate.segmentID)
                try? await clearUncertainConfidenceIfUnchanged(candidate)
                continue
            }

            let repaired: [TranscribedUtterance]
            do {
                await inferenceGate.enter()
                defer { inferenceGate.leave() }
                guard audioActive && !Task.isCancelled else {
                    cancelled = true
                    break
                }
                repaired = try await speech.utterances(candidate.chunk, mode: .he)
            } catch is CancellationError {
                cancelled = true
                break
            } catch {
                // Transient inference failure: preserve originals intact and avoid looping this session.
                attemptedRepairSegments.insert(candidate.segmentID)
                continue
            }

            guard audioActive && !Task.isCancelled else {
                cancelled = true
                break
            }
            attemptedRepairSegments.insert(candidate.segmentID)

            // Require a complete, valid, non-partial replacement:
            // - exact language == "he" and strictly positive duration on every fragment
            // - non-whitespace trimmed text on every fragment
            // - deterministic VAD offset coverage of every original utterance offset
            // - positive Hebrew script evidence (>= 2 Hebrew scalars)
            let chunkDuration = candidate.chunk.endMS - candidate.chunk.startMS
            let originalOffsets = Set(candidate.originals.map(\.offsetMS))
            let repairedOffsets = Set(repaired.map(\.offsetMS))
            let allValid =
                !repaired.isEmpty
                && repaired.count >= candidate.originals.count
                && originalOffsets.isSubset(of: repairedOffsets)
                && repaired.allSatisfy { fragment in
                    let trimmed = fragment.transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return fragment.offsetMS >= 0 && fragment.durationMS > 0
                        && fragment.offsetMS <= chunkDuration
                        && !trimmed.isEmpty
                        && fragment.transcript.language == "he"
                }
            let totalHebrewScalars = repaired.reduce(0) {
                $0 + SpeechLanguageDetector.hebrewScalarCount(in: $1.transcript.text)
            }
            guard allValid && totalHebrewScalars >= 2 else {
                // Preserve original chunks intact and clear uncertain marker so restarts do not retry.
                try? await clearUncertainConfidenceIfUnchanged(candidate)
                continue
            }

            guard audioActive && !Task.isCancelled else {
                cancelled = true
                break
            }

            try? await store.pool.write { db in
                guard !Task.isCancelled else { return }
                // Revalidate mode, channel evidence, retention status, and exact full-row equality
                // (catching in-place text/speaker/confidence edits) inside one atomic write transaction.
                guard
                    try String.fetchOne(
                        db, sql: "SELECT language_mode FROM meetings WHERE id = ?", arguments: [candidate.meetingID])
                        == "auto"
                else { return }
                let heNow =
                    try Int.fetchOne(
                        db,
                        sql: """
                            SELECT count(DISTINCT audio_segment_id) FROM transcript_chunks
                            WHERE meeting_id = ? AND channel = ? AND audio_segment_id IS NOT NULL
                              AND language = 'he' AND confidence >= ?
                            """,
                        arguments: [
                            candidate.meetingID, candidate.chunk.channel,
                            Double(SpeechLanguageDetector.hebrewConfidentThreshold),
                        ]) ?? 0
                let enNow =
                    try Int.fetchOne(
                        db,
                        sql: """
                            SELECT count(DISTINCT audio_segment_id) FROM transcript_chunks
                            WHERE meeting_id = ? AND channel = ? AND audio_segment_id IS NOT NULL
                              AND language = 'en' AND confidence >= ?
                            """,
                        arguments: [
                            candidate.meetingID, candidate.chunk.channel,
                            Double(SpeechLanguageDetector.englishConfidentThreshold),
                        ]) ?? 0
                guard heNow >= 2 && enNow == 0 else { return }

                guard
                    let segRow = try Row.fetchOne(
                        db,
                        sql: "SELECT meeting_id, status, asr_status FROM audio_segments WHERE id = ?",
                        arguments: [candidate.segmentID]),
                    (segRow["meeting_id"] as Int64?) == candidate.meetingID,
                    ["finalized", "recovered"].contains(segRow["status"] as String? ?? ""),
                    (segRow["asr_status"] as String?) == "done"
                else { return }

                let current = try Self.fetchChunkSnapshots(db, segmentID: candidate.segmentID)
                guard current == candidate.originals else { return }

                let labelByOffset = Dictionary(
                    candidate.originals.compactMap { snap -> (Int64, String)? in
                        snap.speakerLabel.isEmpty ? nil : (snap.offsetMS, snap.speakerLabel)
                    }, uniquingKeysWith: { first, _ in first })
                let distinctLabels = Set(candidate.originals.map(\.speakerLabel).filter { !$0.isEmpty })
                let sharedLabel = distinctLabels.count == 1 ? distinctLabels.first : nil

                // Deleting old chunks triggers FTS5 (`trg_transcript_ad`), `semantic_vectors`
                // (`sv_chunk_ad`), and `neural_windows` (`nw_chunk_ad`) cleanup automatically.
                try db.execute(
                    sql: "DELETE FROM transcript_chunks WHERE audio_segment_id = ?",
                    arguments: [candidate.segmentID])

                for fragment in repaired {
                    let text = fragment.transcript
                    let start = candidate.chunk.startMS + fragment.offsetMS
                    let end = min(candidate.chunk.endMS, start + fragment.durationMS)
                    let speaker = labelByOffset[fragment.offsetMS] ?? sharedLabel ?? text.speaker
                    try db.execute(
                        sql: """
                            INSERT INTO transcript_chunks(meeting_id,audio_segment_id,audio_offset_ms,started_at_ms,
                                ended_at_ms,published_seq,channel,speaker_label,language,engine,confidence,text,word_timings_blob)
                            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
                            """,
                        arguments: [
                            candidate.meetingID, candidate.segmentID, fragment.offsetMS, start, end,
                            try ArchiveIngest.nextSequence(db), candidate.chunk.channel, speaker,
                            "he", "whisperkit_ivrit_turbo", nil as Double?, text.text, text.wordTimings,
                        ])
                    let chunkID = db.lastInsertedRowID
                    ArchiveIngest.upsertSemanticVector(
                        in: db, kind: "transcript", itemID: chunkID, capturedAtMS: start, text: text.text)
                }

                // Invalidate stale cached brief & diarization so derived summaries/speakers refresh cleanly.
                try db.execute(sql: "DELETE FROM meeting_briefs WHERE meeting_id = ?", arguments: [candidate.meetingID])
                try db.execute(
                    sql: "UPDATE meetings SET brief_status = 'pending' WHERE id = ? AND brief_status = 'done'",
                    arguments: [candidate.meetingID])
                try db.execute(
                    sql:
                        "UPDATE meetings SET diarization_status = 'pending' WHERE id = ? AND diarization_status = 'done'",
                    arguments: [candidate.meetingID])
                try MeetingEvents.bumpInputVersion(db, meetingID: candidate.meetingID)
                // If this meeting already published a revision, republish once repair settles.
                if try String.fetchOne(
                    db, sql: "SELECT transcript_state FROM meetings WHERE id = ?", arguments: [candidate.meetingID])
                    != MeetingTranscriptState.expired.rawValue
                {
                    try db.execute(
                        sql:
                            "UPDATE meetings SET transcript_state = 'processing' WHERE id = ? AND transcript_revision > 0",
                        arguments: [candidate.meetingID])
                }
            }
        }
        if !cancelled && !hasPendingEarliest {
            repairedMeetingChannels.insert(channelKey)
        }
        return !cancelled
    }

    private static func fetchChunkSnapshots(_ db: Database, segmentID: Int64) throws -> [OriginalChunkSnapshot] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT id, audio_offset_ms, published_seq, language, confidence, speaker_label, text
                FROM transcript_chunks WHERE audio_segment_id = ? ORDER BY id ASC
                """, arguments: [segmentID]
        ).map { row in
            OriginalChunkSnapshot(
                id: row["id"],
                offsetMS: row["audio_offset_ms"],
                publishedSeq: row["published_seq"],
                language: row["language"] ?? "",
                confidence: row["confidence"],
                speakerLabel: row["speaker_label"] ?? "",
                text: row["text"] ?? "")
        }
    }

    /// Clears the uncertain marker on an unrepairable segment (missing media or non-Hebrew output)
    /// while preserving 100% of its original text, language, speaker label, and timings, preventing
    /// repeated retry loops across restarts. Revalidates mode, ownership, status, and exact rows.
    private func clearUncertainConfidenceIfUnchanged(_ candidate: RepairCandidate) async throws {
        guard audioActive && !Task.isCancelled else { return }
        try await store.pool.write { db in
            guard !Task.isCancelled else { return }
            guard
                try String.fetchOne(
                    db, sql: "SELECT language_mode FROM meetings WHERE id = ?", arguments: [candidate.meetingID])
                    == "auto"
            else { return }
            guard
                let segRow = try Row.fetchOne(
                    db, sql: "SELECT meeting_id, status, asr_status FROM audio_segments WHERE id = ?",
                    arguments: [candidate.segmentID]),
                (segRow["meeting_id"] as Int64?) == candidate.meetingID,
                ["finalized", "recovered"].contains(segRow["status"] as String? ?? ""),
                (segRow["asr_status"] as String?) == "done"
            else { return }
            let current = try Self.fetchChunkSnapshots(db, segmentID: candidate.segmentID)
            guard current == candidate.originals else { return }
            try db.execute(
                sql: "UPDATE transcript_chunks SET confidence = NULL WHERE audio_segment_id = ?",
                arguments: [candidate.segmentID])
        }
    }

    // MARK: - Post-call speaker diarization & attribution

    private func nextDiarizationMeeting() async throws -> Int64? {
        try await store.pool.read { db in
            try Int64.fetchOne(
                db,
                sql: """
                    SELECT m.id FROM meetings m
                    WHERE m.ended_at_ms IS NOT NULL
                      AND m.diarization_status = 'pending'
                      AND NOT EXISTS (
                        SELECT 1 FROM audio_segments a
                        WHERE a.meeting_id = m.id AND a.asr_status = 'pending'
                          AND a.status IN ('open','finalized','recovered')
                      )
                    ORDER BY m.id DESC LIMIT 1
                    """)
        }
    }

    static func publishLabels(_ db: Database, _ labels: [Int64: String]) throws {
        // Hint-only attribution stays pending until the model arrives. Avoid
        // rewriting both FTS indexes on each pass when the label is unchanged.
        guard !labels.isEmpty else { return }
        let update = try db.makeStatement(
            sql: "UPDATE transcript_chunks SET speaker_label=?1 WHERE id=?2 AND speaker_label IS NOT ?1")
        for (chunkID, label) in labels {
            try update.execute(arguments: [label, chunkID])
        }
    }

    private func diarizePendingMeetings(forced: Bool = false) async {
        while (enabled || forced) && !Task.isCancelled {
            guard let meetingID = try? await nextDiarizationMeeting() else { break }
            let modelReady = await diarizer.hasModel()
            do {
                let data = try await store.pool.read {
                    db -> (
                        segments: [DiarizationAudioSegment],
                        chunks: [TranscriptSpan],
                        hints: [SpeakerHint],
                        voiceprints: [SavedVoiceprint]
                    ) in
                    let segRows = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT file_rel_path, started_at_ms, ended_at_ms FROM audio_segments
                            WHERE meeting_id = ? AND channel = 'system'
                              AND status IN ('finalized','recovered') AND ended_at_ms IS NOT NULL
                            ORDER BY started_at_ms ASC
                            """, arguments: [meetingID])
                    let segments = segRows.compactMap { row -> DiarizationAudioSegment? in
                        guard let rel: String = row["file_rel_path"],
                            let url = try? store.paths.mediaFile(rel, audio: true)
                        else { return nil }
                        return DiarizationAudioSegment(
                            url: url, startMS: row["started_at_ms"], endMS: row["ended_at_ms"])
                    }
                    let chunkRows = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT id, started_at_ms, ended_at_ms FROM transcript_chunks
                            WHERE meeting_id = ? AND channel = 'system'
                            ORDER BY started_at_ms ASC, id ASC
                            """, arguments: [meetingID])
                    let chunks = chunkRows.map {
                        TranscriptSpan(id: $0["id"], startMS: $0["started_at_ms"], endMS: $0["ended_at_ms"])
                    }
                    let hintRows = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT observed_at_ms, speaker_name, source FROM meeting_speaker_hints
                            WHERE meeting_id = ? ORDER BY observed_at_ms ASC, id ASC
                            """, arguments: [meetingID])
                    let hints = hintRows.map {
                        SpeakerHint(
                            observedAtMS: $0["observed_at_ms"], speakerName: $0["speaker_name"], source: $0["source"])
                    }
                    let vpRows = try Row.fetchAll(
                        db, sql: "SELECT id, display_name, embedding_blob, sample_count FROM speakers")
                    let voiceprints = vpRows.compactMap { row -> SavedVoiceprint? in
                        guard let blob: Data = row["embedding_blob"] else { return nil }
                        let emb = VoiceprintCodec.unpack(blob)
                        guard !emb.isEmpty else { return nil }
                        return SavedVoiceprint(
                            id: row["id"], displayName: row["display_name"], embedding: emb,
                            sampleCount: row["sample_count"])
                    }
                    return (segments, chunks, hints, voiceprints)
                }

                // Nothing remote to diarize: mark skipped so we don't re-scan this meeting.
                guard !data.chunks.isEmpty else {
                    try await store.pool.write { db in
                        try db.execute(
                            sql: "UPDATE meetings SET diarization_status='skipped' WHERE id=?",
                            arguments: [meetingID])
                    }
                    continue
                }

                // If SpeakerKit isn't installed yet and there are no Zoom/Calendar hints, keep pending
                // so installing the 11 MB pack immediately diarizes past meetings.
                guard modelReady || !data.hints.isEmpty else { break }

                let diarization: DiarizationOutput
                if modelReady && !data.segments.isEmpty {
                    await inferenceGate.enter()
                    defer { inferenceGate.leave() }
                    guard enabled && !Task.isCancelled else { break }
                    diarization = try await diarizer.diarize(segments: data.segments)
                } else {
                    diarization = DiarizationOutput(turns: [], centroids: [:])
                }
                guard enabled && !Task.isCancelled else { break }

                let ownerName = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
                let plan = SpeakerAttribution.resolve(
                    turns: diarization.turns, centroids: diarization.centroids, hints: data.hints,
                    voiceprints: data.voiceprints, chunks: data.chunks,
                    ownerNames: ownerName.isEmpty ? [] : [ownerName])
                let nowMS = Timestamp.now
                let nextStatus = modelReady ? "done" : "pending"
                try await store.pool.write { [paths = store.paths] db in
                    try Self.publishLabels(db, plan.chunkLabels)
                    for (label, centroid) in plan.meetingCentroids where !centroid.isEmpty {
                        try db.execute(
                            sql: """
                                INSERT OR REPLACE INTO meeting_speakers(meeting_id, speaker_label, embedding_blob)
                                VALUES(?,?,?)
                                """,
                            arguments: [meetingID, label, VoiceprintCodec.pack(centroid)])
                    }
                    for update in plan.voiceprintUpdates where !update.embedding.isEmpty {
                        if let row = try Row.fetchOne(
                            db,
                            sql:
                                "SELECT id, embedding_blob, sample_count FROM speakers WHERE display_name=? COLLATE NOCASE ORDER BY id LIMIT 1",
                            arguments: [update.name])
                        {
                            let existingID: Int64 = row["id"]
                            let existing = VoiceprintCodec.unpack(row["embedding_blob"])
                            let count: Int = row["sample_count"]
                            let merged = VoiceprintCodec.merge(
                                existing: existing, count: count, incoming: update.embedding)
                            try db.execute(
                                sql: """
                                    UPDATE speakers SET embedding_blob=?, sample_count=?, updated_at_ms=? WHERE id=?
                                    """,
                                arguments: [VoiceprintCodec.pack(merged), count + 1, nowMS, existingID])
                        } else {
                            try db.execute(
                                sql: """
                                    INSERT INTO speakers(display_name, embedding_blob, sample_count, updated_at_ms)
                                    VALUES(?,?,1,?)
                                    """,
                                arguments: [update.name, VoiceprintCodec.pack(update.embedding), nowMS])
                        }
                    }
                    try db.execute(
                        sql: "UPDATE meetings SET diarization_status=? WHERE id=?",
                        arguments: [nextStatus, meetingID])
                    if !plan.chunkLabels.isEmpty {
                        try MeetingEvents.bumpInputVersion(db, meetingID: meetingID)
                        // If a previously published meeting received new speaker attribution (e.g.
                        // after SpeakerKit installation), publish a new transcript_ready revision.
                        if try Int64.fetchOne(
                            db, sql: "SELECT transcript_revision FROM meetings WHERE id=?", arguments: [meetingID])
                            ?? 0 > 0
                        {
                            try MeetingEvents.publishReadyIfChanged(
                                db, paths: paths, meetingID: meetingID, nowMS: nowMS)
                        }
                    }
                }
                if !modelReady { break }
            } catch is CancellationError {
                break
            } catch ModelError.notProvisioned {
                break
            } catch {
                try? await store.pool.write { db in
                    try db.execute(
                        sql: "UPDATE meetings SET diarization_status='failed' WHERE id=?", arguments: [meetingID])
                }
            }
        }
    }

    // MARK: - Meeting event finalization (transcript_ready publication)

    private func hasUnsettledClosedMeeting() async -> Bool {
        let nowMS = clockNowMS()
        return
            (try? await store.pool.read { [reopenWindowMS] db -> Bool in
                guard try db.tableExists("meeting_events") else { return false }
                let cutoff = nowMS - reopenWindowMS
                return try Int.fetchOne(
                    db,
                    sql: """
                        SELECT 1 FROM meetings m
                        WHERE m.ended_at_ms IS NOT NULL
                          AND m.transcript_state = 'processing'
                          AND (m.end_reason IS NULL OR m.end_reason != 'interrupted' OR m.ended_at_ms <= ?)
                          AND NOT EXISTS (
                              SELECT 1 FROM audio_segments a
                              WHERE a.meeting_id = m.id
                                AND (a.status = 'open' OR (a.status IN ('finalized','recovered') AND a.asr_status = 'pending'))
                          )
                        LIMIT 1
                        """, arguments: [cutoff]) != nil
            }) ?? false
    }

    func settleExpiredInterruptedMeetings(nowMS: Int64) async {
        let shouldSchedule =
            (try? await store.pool.write { [paths = store.paths, reopenWindowMS] db -> Bool in
                guard try db.tableExists("meeting_events") else { return false }
                let cutoff = nowMS - reopenWindowMS
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT m.id, m.ended_at_ms FROM meetings m
                        WHERE m.ended_at_ms IS NOT NULL
                          AND m.end_reason = 'interrupted'
                          AND m.ended_at_ms <= ?
                          AND m.transcript_state = 'processing'
                        ORDER BY m.id ASC LIMIT 20
                        """, arguments: [cutoff])
                guard !rows.isEmpty else { return false }
                var needsAudioPass = false
                for row in rows {
                    let id: Int64 = row["id"]
                    let endedAtMS: Int64 = row["ended_at_ms"]
                    try MeetingEvents.emitEndedIfNeeded(db, paths: paths, meetingID: id, atMS: endedAtMS)
                    let unsettled =
                        try Int.fetchOne(
                            db,
                            sql: """
                                SELECT count(*) FROM audio_segments
                                WHERE meeting_id = ?
                                  AND (status = 'open' OR (status IN ('finalized','recovered') AND asr_status = 'pending'))
                                """, arguments: [id]) ?? 0
                    if unsettled == 0 {
                        try MeetingEvents.publishReadyIfChanged(db, paths: paths, meetingID: id, nowMS: nowMS)
                    } else {
                        needsAudioPass = true
                    }
                }
                return needsAudioPass
            }) ?? false
        if shouldSchedule && enabled {
            scheduleAudio()
        }
    }

    private func finalizeReadyMeetings(forced: Bool = false) async {
        let nowMS = clockNowMS()
        let candidates: [Int64] =
            (try? await store.pool.read { [reopenWindowMS] db in
                guard try db.tableExists("meeting_events") else { return [] }
                let cutoff = forced ? Int64.max : (nowMS - reopenWindowMS)
                return try Int64.fetchAll(
                    db,
                    sql: """
                        SELECT m.id FROM meetings m
                        WHERE m.ended_at_ms IS NOT NULL
                          AND m.transcript_state = 'processing'
                          AND (m.end_reason IS NULL OR m.end_reason != 'interrupted' OR m.ended_at_ms <= ?)
                          AND NOT EXISTS (
                              SELECT 1 FROM audio_segments a
                              WHERE a.meeting_id = m.id
                                AND (a.status = 'open' OR (a.status IN ('finalized','recovered') AND a.asr_status = 'pending'))
                          )
                        ORDER BY m.id ASC LIMIT 50
                        """, arguments: [cutoff])
            }) ?? []
        for meetingID in candidates {
            guard !Task.isCancelled else { break }
            _ = try? await store.pool.write { [paths = store.paths] db in
                _ = try MeetingEvents.publishReadyIfChanged(
                    db, paths: paths, meetingID: meetingID, allowLegacyPromotion: forced, nowMS: nowMS)
            }
        }
    }

    // MARK: - Post-call local meeting brief & cross-language semantic vectors

    private func nextBriefMeeting() async throws -> Int64? {
        try await store.pool.read { db in
            try Int64.fetchOne(
                db,
                sql: """
                    SELECT m.id FROM meetings m
                    WHERE m.ended_at_ms IS NOT NULL
                      AND m.brief_status = 'pending'
                      AND NOT EXISTS (
                        SELECT 1 FROM audio_segments a
                        WHERE a.meeting_id = m.id AND a.asr_status = 'pending'
                          AND a.status IN ('open','finalized','recovered')
                      )
                    ORDER BY m.id DESC LIMIT 1
                    """)
        }
    }

    private func generatePendingMeetingBriefs(forced: Bool = false) async {
        while (enabled || forced) && !Task.isCancelled {
            guard let meetingID = try? await nextBriefMeeting() else { break }
            do {
                let payload = try await store.pool.read {
                    db -> (
                        title: String?, startMS: Int64, endMS: Int64, inputVersion: Int64,
                        utterances: [(speaker: String, text: String)], screenTexts: [String]
                    )? in
                    guard let m = try Row.fetchOne(db, sql: "SELECT * FROM meetings WHERE id=?", arguments: [meetingID])
                    else { return nil }
                    let hasV10 = (try? db.tableExists("meeting_events")) ?? false
                    if hasV10, (m["transcript_state"] as String?) == MeetingTranscriptState.expired.rawValue {
                        return nil
                    }
                    let startMS: Int64 = m["started_at_ms"]
                    let endMS: Int64 = m["ended_at_ms"] ?? startMS
                    let inputVersion: Int64 = hasV10 ? (m["input_version"] ?? 0) : 0
                    let chunks = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT channel, speaker_label, text FROM transcript_chunks
                            WHERE meeting_id = ? AND is_final = 1 ORDER BY started_at_ms ASC, id ASC LIMIT 400
                            """, arguments: [meetingID])
                    let utterances = chunks.map { row -> (speaker: String, text: String) in
                        let raw: String = (row["speaker_label"] as String? ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let channel: String = row["channel"] ?? ""
                        let label: String
                        if channel == "mic" {
                            label = (raw.isEmpty || raw == "me") ? "Me" : raw
                        } else {
                            label = (raw.isEmpty || raw == "remote") ? "System" : raw
                        }
                        return (label, row["text"] ?? "")
                    }
                    let screenTexts = try String.fetchAll(
                        db,
                        sql: """
                            SELECT o.body FROM text_observations o
                            JOIN frames r ON r.id = o.frame_id
                            WHERE r.captured_at_ms BETWEEN ? AND ?
                            ORDER BY (r.capture_kind = 'call_window') DESC, o.captured_at_ms DESC LIMIT 20
                            """, arguments: [startMS, max(startMS + 1000, endMS)])
                    return (m["title"], startMS, endMS, inputVersion, utterances, screenTexts)
                }
                guard let payload else { continue }
                guard !payload.utterances.isEmpty else {
                    try await store.pool.write { db in
                        try db.execute(
                            sql: "UPDATE meetings SET brief_status='skipped' WHERE id=?", arguments: [meetingID])
                    }
                    continue
                }
                let brief = await briefer.generate(
                    meetingID: meetingID, title: payload.title, utterances: payload.utterances,
                    onScreenTexts: payload.screenTexts, nowMS: Timestamp.now)
                guard (enabled || forced) && !Task.isCancelled else { break }
                try await store.pool.write { db in
                    if (try? db.tableExists("meeting_events")) == true {
                        guard
                            let cur = try Row.fetchOne(
                                db, sql: "SELECT input_version, transcript_state FROM meetings WHERE id=?",
                                arguments: [meetingID]),
                            (cur["input_version"] as Int64?) == payload.inputVersion,
                            (cur["transcript_state"] as String?) != MeetingTranscriptState.expired.rawValue
                        else { return }
                    }
                    try brief.save(to: db)
                    ArchiveIngest.upsertSemanticVector(
                        in: db, kind: "brief", itemID: meetingID, capturedAtMS: payload.startMS,
                        text: brief.searchableText)
                }
            } catch is CancellationError {
                break
            } catch {
                try? await store.pool.write { db in
                    try db.execute(sql: "UPDATE meetings SET brief_status='failed' WHERE id=?", arguments: [meetingID])
                }
            }
        }
    }
}

/// Compact 32×20 grayscale grid covering the lower 96% of a screen (ignoring the macOS menu bar
/// clock/status strip) to skip redundant OCR on pixel-identical frames in < 0.3 ms.
struct VisualFingerprint: Sendable {
    static let width = 32
    static let height = 20
    let segmentID: Int64
    let hebrewHint: Bool
    let luma: [UInt8]

    init(segmentID: Int64, hebrewHint: Bool, luma: [UInt8]) {
        self.segmentID = segmentID
        self.hebrewHint = hebrewHint
        self.luma = luma
    }

    init?(image: CGImage, segmentID: Int64, hebrewHint: Bool) {
        guard image.width >= 32, image.height >= 32 else { return nil }
        let topTrim = max(0, image.height / 25)  // Ignore top ~4% menu bar clock/indicators.
        let cropRect = CGRect(x: 0, y: topTrim, width: image.width, height: max(1, image.height - topTrim))
        guard let content = image.cropping(to: cropRect) else { return nil }
        var bytes = [UInt8](repeating: 0, count: Self.width * Self.height)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard
                let ctx = CGContext(
                    data: raw.baseAddress, width: Self.width, height: Self.height, bitsPerComponent: 8,
                    bytesPerRow: Self.width, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(content, in: CGRect(x: 0, y: 0, width: Self.width, height: Self.height))
            return true
        }
        guard ok else { return nil }
        self.segmentID = segmentID
        self.hebrewHint = hebrewHint
        self.luma = bytes
    }

    func matches(_ other: VisualFingerprint) -> Bool {
        guard segmentID == other.segmentID, hebrewHint == other.hebrewHint, luma.count == other.luma.count else {
            return false
        }
        var changed = 0
        for i in 0..<luma.count {
            let delta = abs(Int(luma[i]) - Int(other.luma[i]))
            if delta >= 10 {
                changed += 1
                if changed > 3 { return false }
            }
        }
        return true
    }

    /// Fraction (`0...1`) of grid cells whose luminance shifted noticeably (`>= 12`).
    func changedRatio(against other: VisualFingerprint) -> Double {
        guard luma.count == other.luma.count, !luma.isEmpty else { return 1 }
        var changed = 0
        for i in 0..<luma.count where abs(Int(luma[i]) - Int(other.luma[i])) >= 12 {
            changed += 1
        }
        return Double(changed) / Double(luma.count)
    }
}
