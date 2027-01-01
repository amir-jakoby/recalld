import Foundation
import GRDB
import RecalldCore
import RecalldEmbed
import RecalldMedia
import Synchronization
import os

/// Cumulative diagnostics for the existing five-second heartbeat. Never
/// identify a window, a site, the kind of exclusion, or an individual event.
struct FrameAdmissionCounts: Sendable {
    private static let log = Logger(subsystem: "com.amirjakoby.recalld", category: "FrameAdmission")
    private var ticks = 0
    var received = 0
    var saved = 0
    var withheld = 0
    var unverified = 0
    var focusFailures = 0
    var chromeFailures = 0
    var windowFailures = 0
    var omittedPage = 0
    var failed = 0

    mutating func reject(_ context: AXSnapshot?) {
        unverified += 1
        switch context?.verificationFailure {
        case .focus: focusFailures += 1
        case .chrome: chromeFailures += 1
        case .window: windowFailures += 1
        case nil: break
        }
    }

    mutating func tick() {
        ticks += 1
        if ticks.isMultiple(of: 12) { report() }
    }

    private func report() {
        Self.log.debug(
            """
            received=\(received, privacy: .public) saved=\(saved, privacy: .public) withheld=\(withheld, privacy: .public) \
            unverified=\(unverified, privacy: .public) omitted=\(omittedPage, privacy: .public) failed=\(failed, privacy: .public) \
            focus=\(focusFailures, privacy: .public) chrome=\(chromeFailures, privacy: .public) window=\(windowFailures, privacy: .public)
            """
        )
    }
}

private final class NeuralAllowBox: Sendable {
    let state = Mutex<(locked: Bool, displayAsleep: Bool)>((false, false))
}

/// The app's single capture owner. The lifecycle gate keeps asynchronous
/// stop/restart transitions atomic with respect to new frames. Audio drains
/// and both indexers run independently and never acquire that gate.
public actor CaptureCoordinator {
    public nonisolated let liveFrames = LiveFrameRing()
    private let store: DatabaseStore
    private let environment: any CaptureEnvironment
    private let lifecycle: any CaptureLifecycleObserving
    private let visual: any VisualCapturing
    private let ax: any AXInspecting
    private let meetings: any MeetingDetecting
    private let callWindow: any CallWindowCapturing
    private let video: HEVCChunkWriter
    private let audio: MeetingRecorder
    private let ocr: any ScreenTextExtracting
    private let transcriber: any MeetingTranscribing
    private let indexer: ArchiveIndexer
    private let neuralIndexer: NeuralIndexer?
    private let neuralIdleThreshold: TimeInterval
    private let meetingReopenWindowMS: Int64
    private let neuralAllowState = NeuralAllowBox()
    private let gaps: CaptureGaps
    private let gate = OperationGate()
    private var runtime: CaptureRuntime?
    private var observers: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var screens: Task<Void, Never>?
    private var detector: Task<Void, Never>?
    private var callWindowPoller: Task<Void, Never>?
    private var backgroundMeetingPoller: Task<Void, Never>?
    private var watchedWindowPoller: Task<Void, Never>?
    private var callWindowInterval: Duration
    private var warmup: Task<Void, Never>?
    private var maintenance: Task<Bool, Never>?
    private var editingScreens = false
    private var screenCleanupPending: Bool
    private var lastRetentionNS: Int64?
    private var lastPolicy: RetentionWorker.Guard?
    private var exclusions = CaptureExclusions()
    private var requested = false
    private var active = false
    private var sleeping = false
    private var displayAsleep = false
    private var locked = false
    private var session: UInt64 = 0
    private var generation: UInt64 = 0
    private var pauseReason: String?
    private var profile = PowerProfile.paused
    private var userIdle = false
    private var visualFailed = false
    private var lastError: String?
    private var alwaysBilingual = false
    private var hebrewApps: Set<String> = []
    private var indexWhilePaused = false
    private var autoTranscribeDuringCalls = true
    private var neuralIndexingEnabled = false
    private struct PrivateWindowKey: Hashable {
        let pid: pid_t
        let windowID: Int
    }
    private var excludePrivateBrowsing = true
    private var privateWindows: Set<PrivateWindowKey> = []
    private(set) var admission = FrameAdmissionCounts()
    private var indexingActive = false
    private var lastFreeBytes: Int64?
    private var lastFreeBytesNS: Int64?

    public init(store: DatabaseStore) {
        let neuralBackend: (any NeuralEmbeddingBackend)? =
            BekkoPackLoader.readManifest(in: store.paths.neuralModels).map { manifest in
                BekkoNeuralBackend(
                    packDirectory: store.paths.neuralModels, generation: manifest.generation,
                    dimension: manifest.dimension)
            }
        self.init(
            store: store, environment: MacCaptureEnvironment(paths: store.paths),
            lifecycle: MacCaptureLifecycle(), visual: VisualCaptureAdapter(), ax: AXLiteAdapter(),
            system: SystemAudioTapAdapter(), mic: MicCaptureAdapter(), meetings: MeetingDetector(),
            ocr: BilingualOCRPipeline(models: LocalModels(paths: store.paths)),
            transcriber: BilingualWhisperTranscriber(paths: store.paths),
            diarizer: CoreMLSpeakerDiarizer(paths: store.paths),
            meetingContext: MacMeetingContextObserver(),
            callWindow: MacCallWindowCapturer(),
            callWindowInterval: .seconds(6),
            meetingGraceWindow: .seconds(20),
            meetingReopenWindow: .seconds(600),
            picturePace: .milliseconds(40), pictureStartDelay: .milliseconds(800), audioStartDelay: .seconds(4),
            deduplicatePictures: true, adaptivePacing: true, neuralBackend: neuralBackend,
            // Pace only the optional idle-on-AC embedding backlog. Keep the per-window
            // eligibility checks, full search coverage and normal OCR/ASR cadence.
            neuralPolicy: NeuralIndexingPolicy(interWindowPause: .milliseconds(40)))
    }

    public init(
        store: DatabaseStore, environment: any CaptureEnvironment, lifecycle: any CaptureLifecycleObserving,
        visual: any VisualCapturing, ax: any AXInspecting, system: any AudioCapturing, mic: any AudioCapturing,
        meetings: any MeetingDetecting, ocr: any ScreenTextExtracting, transcriber: any MeetingTranscribing,
        diarizer: any MeetingDiarizing = NoSpeakerDiarizer(),
        meetingContext: any MeetingContextObserving = NoMeetingContextObserver(),
        callWindow: any CallWindowCapturing = NoCallWindowCapturer(),
        callWindowInterval: Duration = .zero,
        meetingGraceWindow: Duration = .zero,
        meetingReopenWindow: Duration = .zero,
        videoWriter: HEVCChunkWriter? = nil, audioWriter: AudioChunkWriter? = nil,
        picturePace: Duration = .zero, pictureStartDelay: Duration = .zero, audioStartDelay: Duration = .zero,
        deduplicatePictures: Bool = false, adaptivePacing: Bool = false,
        neuralBackend: (any NeuralEmbeddingBackend)? = nil,
        neuralPolicy: NeuralIndexingPolicy = NeuralIndexingPolicy()
    ) {
        self.store = store
        self.screenCleanupPending = store.screenCleanupPending
        self.environment = environment
        self.lifecycle = lifecycle
        self.visual = visual
        self.ax = ax
        self.meetings = meetings
        self.callWindow = callWindow
        self.callWindowInterval = callWindowInterval
        self.ocr = ocr
        self.transcriber = transcriber
        self.video = videoWriter ?? HEVCChunkWriter(store: store)
        self.gaps = CaptureGaps(store: store)
        let reopenMS: Int64 =
            meetingReopenWindow > .zero
            ? Int64(meetingReopenWindow.components.seconds) * 1000
                + Int64(meetingReopenWindow.components.attoseconds / 1_000_000_000_000_000)
            : 0
        self.meetingReopenWindowMS = reopenMS
        let indexer = ArchiveIndexer(
            store: store, frames: liveFrames, ocr: ocr, speech: transcriber, diarizer: diarizer,
            picturePace: picturePace, pictureStartDelay: pictureStartDelay, audioStartDelay: audioStartDelay,
            deduplicatePictures: deduplicatePictures, adaptivePacing: adaptivePacing,
            reopenWindowMS: reopenMS, clockNowMS: { [environment] in environment.nowMS })
        self.indexer = indexer
        self.neuralIdleThreshold = neuralPolicy.idleThresholdSeconds
        if let neuralBackend {
            let allowState = neuralAllowState
            self.neuralIndexer = NeuralIndexer(
                store: store, backend: neuralBackend, policy: neuralPolicy,
                shouldContinue: { [environment] in
                    let state = allowState.state.withLock { $0 }
                    return environment.isOnACPower()
                        && (state.locked || state.displayAsleep
                            || environment.userIdleSeconds() >= neuralPolicy.idleThresholdSeconds)
                })
        } else {
            self.neuralIndexer = nil
        }
        self.audio = MeetingRecorder(
            store: store, clock: environment,
            writer: audioWriter ?? AudioChunkWriter(store: store), indexer: indexer, system: system, microphone: mic,
            contextObserver: meetingContext, graceWindow: meetingGraceWindow, reopenWindow: meetingReopenWindow)
    }

    /// Recover and start health reporting. No live capture or permission request.
    public func prepare() async throws {
        await gate.enter()
        defer { gate.leave() }
        guard runtime == nil else { return }
        try await setup()
        try await evaluate()
    }

    public func start() async throws {
        await gate.enter()
        defer { gate.leave() }
        if runtime == nil { try await setup() }
        requested = true
        try await evaluate()
    }

    public func pause() async throws {
        ax.cancel()
        await gate.enter()
        defer { gate.leave() }
        requested = false
        privateWindows.removeAll()
        try await evaluate()
    }

    public func setBilingual(always: Bool, appBundles: Set<String> = []) async {
        alwaysBilingual = always
        hebrewApps = appBundles
        await indexer.setHebrewAppBundles(appBundles)
    }

    public func setMeetingLanguage(_ mode: MeetingLanguageMode) async throws {
        await gate.enter()
        defer { gate.leave() }
        try await audio.setMode(mode)
    }

    /// The menu bar's single stream of confirmed meeting audio transitions.
    public func meetingRecordingUpdates() async -> AsyncStream<Bool> {
        await audio.recordingUpdates()
    }

    public func setManualMicrophone(_ enabled: Bool) async throws {
        await gate.enter()
        defer { gate.leave() }
        try await audio.setManual(enabled)
    }

    public func setIndexWhilePaused(_ enabled: Bool) async throws {
        await gate.enter()
        defer { gate.leave() }
        guard indexWhilePaused != enabled else { return }
        indexWhilePaused = enabled
        try await evaluate()
    }

    public func setAutoTranscribeDuringCalls(_ enabled: Bool) async throws {
        await gate.enter()
        defer { gate.leave() }
        guard autoTranscribeDuringCalls != enabled else { return }
        autoTranscribeDuringCalls = enabled
        try await evaluate()
    }

    public func setExcludePrivateBrowsing(_ enabled: Bool) async throws {
        await gate.enter()
        defer { gate.leave() }
        guard excludePrivateBrowsing != enabled else { return }
        excludePrivateBrowsing = enabled
        if runtime != nil { try await evaluate() }
    }

    public func setNeuralIndexingEnabled(_ enabled: Bool) async throws {
        await gate.enter()
        defer { gate.leave() }
        guard neuralIndexingEnabled != enabled else { return }
        neuralIndexingEnabled = enabled
        if runtime != nil { try await evaluate() }
    }

    /// New models on disk. What waited for them is read now instead of at the next heartbeat.
    public func modelsInstalled() async {
        await indexer.schedulePictures()
        await indexer.scheduleAudio()
    }

    /// Triggers immediate local transcription for one meeting, even when background indexing is
    /// deferred (for example in Low Power Mode).
    public func transcribeMeetingNow(_ meetingID: Int64) async throws {
        await indexer.forceTranscribe(meetingID: meetingID)
    }

    /// Triggers an immediate one-shot drain of all pending OCR frames and audio segments
    /// (e.g. when the user clicks the "to read" stat tile while on battery saver).
    public func indexNow() async {
        await indexer.forceIndexNow()
    }

    public func status() async -> CaptureStatus {
        let health = await audio.health
        let indexing = await indexer.lastError
        let visualError = (await visual.telemetry).throttled ? "visual_stream_restart_storm" : nil
        return CaptureStatus(
            profile: profile, pausedReason: pauseReason, meetingID: health.meetingID,
            hardwareHEVC: await video.hardwareAvailable, userIdle: userIdle, audioSilent: health.silent,
            lastError: lastError ?? visualError ?? health.error ?? indexing, indexingActive: indexingActive,
            meetingBundle: health.meetingBundle, meetingTitle: health.meetingTitle,
            meetingStartedAtMS: health.meetingStartedAtMS, activeSpeaker: health.activeSpeaker,
            freeBytes: lastFreeBytes, freeBytesUpdatedAtNS: lastFreeBytesNS)
    }

    public func stop() async throws {
        ax.cancel()
        await gate.enter()
        defer { gate.leave() }
        guard let runtime else { return }
        requested = false
        session &+= 1
        timer?.cancel()
        timer = nil
        observers?.cancel()
        observers = nil
        warmup?.cancel()
        warmup = nil
        await lifecycle.stop()
        indexingActive = false
        await indexer.setEnabled(false)
        await neuralIndexer?.setEnabled(false)
        await suspendSources()
        try await audio.setManual(false)
        await indexer.waitUntilIdle()
        await neuralIndexer?.waitUntilIdle()
        _ = await maintenance?.value
        maintenance = nil
        lastRetentionNS = nil
        if let pauseReason { try gaps.end("all", pauseReason, at: environment.nowMS) }
        self.pauseReason = nil
        profile = .paused
        sleeping = false
        displayAsleep = false
        locked = false
        userIdle = false
        try runtime.clear()
        self.runtime = nil
    }

    private func setup() async throws {
        guard store.thumbs != nil else { throw ArchiveError.denied }
        let now = environment.nowMS
        lastError = nil
        do { try await ChunkReconciler(store: store).reconcile(nowMS: now) } catch is CancellationError {
            throw CancellationError()
        } catch { lastError = "visual_recovery_deferred" }
        do { try AudioRecovery(store: store).reconcile(now: now) } catch { lastError = "audio_recovery_deferred" }
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE capture_gaps SET ended_at_ms=max(?,started_at_ms) WHERE ended_at_ms IS NULL
                    """, arguments: [now])
        }
        exclusions = try CaptureExclusions(store: store, excludePrivateBrowsing: excludePrivateBrowsing)
        runtime = CaptureRuntime(store: store, started: now)
        session &+= 1
        let token = session
        let events = await lifecycle.events()
        observers = Task { [weak self, ax] in
            for await event in events {
                guard !Task.isCancelled else { break }
                ax.cancel()
                await self?.handle(event, token: token)
            }
        }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { break }
                await self?.tick(token: token)
            }
        }
        warmup = Task.detached(priority: .background) { [ocr] in await ocr.warmUp() }
    }

    private func handle(_ event: CaptureLifecycleEvent, token: UInt64) async {
        await gate.enter()
        defer { gate.leave() }
        guard token == session && runtime != nil else { return }
        switch event {
        case .sleep: sleeping = true
        case .wake:
            sleeping = false
            await callWindow.invalidateBlankWindowCache()
        case .lock: locked = true
        case .unlock:
            locked = false
            await callWindow.invalidateBlankWindowCache()
        case .displaySleep: displayAsleep = true
        case .displayWake:
            displayAsleep = false
            await callWindow.invalidateBlankWindowCache()
        case .focusChanged:
            if active { await refreshVisual() }
            return
        case .displayChanged:
            await callWindow.invalidateBlankWindowCache()
            guard active else { return }
            if screens != nil {
                await refreshVisual()
                return
            }
        // A removed display may have ended its stream first. Recheck permissions,
        // exclusions and pause conditions now instead of waiting for the next tick.
        case .powerChanged: break
        }
        do { try await evaluate() } catch { lastError = "lifecycle_failed" }
    }

    private func tick(token: UInt64) async {
        await gate.enter()
        defer { gate.leave() }
        guard token == session && runtime != nil else { return }
        if active { admission.tick() }
        do { try await evaluate() } catch { lastError = "heartbeat_failed" }
    }

    /// Immediate, deterministic equivalents of the timer and workspace events for replay.
    func tick() async { await tick(token: session) }
    func handle(_ event: CaptureLifecycleEvent) async {
        ax.cancel()
        await handle(event, token: session)
    }
    func waitForIndexing() async {
        await indexer.waitUntilIdle()
        await neuralIndexer?.waitUntilIdle()
    }

    private func evaluate() async throws {
        guard let runtime else { return }
        let conditions = environment.conditions()
        lastFreeBytes = conditions.freeBytes < Int64.max ? conditions.freeBytes : nil
        lastFreeBytesNS = environment.monotonicNS
        let now = environment.nowMS
        // Passive viewing can change the screen without any keyboard or mouse activity.
        // Only a lack of new pictures seals the movie. User idle is advisory.
        userIdle = conditions.userIdleSeconds >= 30
        let isLocked = locked || conditions.screenLocked
        let reason: String?
        if !requested {
            reason = "user_paused"
        } else if isLocked {
            reason = "locked"
        } else if sleeping || displayAsleep {
            reason = "sleep"
        } else {
            reason = conditions.pauseReason
        }
        profile = reason == nil ? conditions.profile : .paused
        // Stop the live sources even if the disk is too full to persist the gap.
        let isInterruption = isLocked || sleeping || displayAsleep
        if reason != nil { await suspendSources(interrupted: isInterruption) }
        await indexer.settleExpiredInterruptedMeetings(nowMS: now)
        if reason != pauseReason {
            if let previous = pauseReason { try gaps.end("all", previous, at: now) }
            if let reason { try gaps.start("all", reason, at: now) }
            pauseReason = reason
        }
        // Background indexing keeps draining queued OCR and audio while recording (or while
        // user-paused with indexWhilePaused), honoring sleep, lock, disk, thermal, and low-battery
        // guards. During a live call, defer picture and neural indexing. Audio indexing
        // follows the user's separate transcription preference.
        let onAC = conditions.batteryPercent == nil
        let meetingHealth = await audio.health
        if meetingHealth.meetingID == nil, callWindowPoller != nil {
            callWindowPoller?.cancel()
            callWindowPoller = nil
            await callWindow.reset()
        }
        let inLiveCall = (meetingHealth.meetingID != nil) || conditions.inExternalCall
        let canIndex =
            (reason == nil || (reason == "user_paused" && indexWhilePaused))
            && !isLocked && !sleeping && !displayAsleep && conditions.pauseReason == nil
            && (conditions.profile == .performance || conditions.profile == .balanced)
        let (picPace, audPace): (Duration, Duration) =
            if onAC && !conditions.lowPowerMode && conditions.thermalState == .nominal {
                (.milliseconds(10), .zero)
            } else if onAC {
                (.milliseconds(35), .milliseconds(20))
            } else if conditions.lowPowerMode {
                (.milliseconds(380), .milliseconds(300))
            } else {
                (.milliseconds(140), .milliseconds(90))
            }
        await indexer.setPace(picture: picPace, audio: audPace)
        let audioEnabled = canIndex && (!inLiveCall || autoTranscribeDuringCalls)
        let picturesEnabled = canIndex && !inLiveCall
        indexingActive = canIndex
        await indexer.setEnabled(audioEnabled, pictures: picturesEnabled)

        // Idle-on-AC neural indexing is explicitly decoupled from `displayAsleep`/`isLocked`
        // so an unattended Mac plugged into AC can backfill neural windows while respecting
        // full system sleep, disk, thermal, low-power, live-call, and user-activity guards.
        let neuralReasonAllowed =
            reason == nil || reason == "locked" || (reason == "sleep" && displayAsleep && !sleeping)
            || (reason == "user_paused" && indexWhilePaused)
        let neuralIdle = isLocked || displayAsleep || conditions.userIdleSeconds >= neuralIdleThreshold
        neuralAllowState.state.withLock { $0 = (locked: isLocked, displayAsleep: displayAsleep) }
        let canNeuralIndex =
            neuralIndexingEnabled && !editingScreens && onAC && !conditions.lowPowerMode
            && (conditions.thermalState == .nominal || conditions.thermalState == .fair)
            && !sleeping && conditions.pauseReason == nil && !inLiveCall
            && neuralReasonAllowed && neuralIdle
        await neuralIndexer?.setEnabled(canNeuralIndex)
        if canNeuralIndex { await neuralIndexer?.scheduleIfNeeded() }

        if reason == nil {
            let next: CaptureExclusions
            do { next = try CaptureExclusions(store: store, excludePrivateBrowsing: excludePrivateBrowsing) } catch {
                await suspendSources()
                throw error
            }
            if next != exclusions {
                await suspendSources()
                await callWindow.invalidateBlankWindowCache()
            }
            exclusions = next
            if !active {
                await resumeSources()
            } else if screens == nil && conditions.screenAccess {
                await startVisual()
            } else if exclusions.hasWindowFilters {
                await refreshVisual()
            }
            await audio.retryUnavailableDevices()
            do { try await video.sealIfIdle(nowNS: environment.monotonicNS) } catch { lastError = "video_seal_failed" }
        }
        if picturesEnabled {
            await indexer.schedulePictures()
        }
        if audioEnabled {
            await indexer.scheduleAudio()
        }
        await maintain(free: conditions.freeBytes, now: now)
        let screen = screens != nil || conditions.screenAccess ? "granted" : (visualFailed ? "denied" : "unknown")
        try runtime.write(
            now: environment.nowMS, status: await status(), screen: screen,
            accessibility: conditions.accessibility, audio: await audio.health)
    }

    /// Only the app writer can accept a confirmation. Serialize the seal with
    /// capture, then release the input gate while editing sealed media. Audio,
    /// new screen frames, meeting events and transcription can keep flowing.
    package func deleteScreens(_ plan: ScreenRemoval) async throws -> ScreenRemoval.Outcome {
        guard plan.belongs(to: store) else { throw ArchiveError.denied }
        guard !editingScreens else { throw ArchiveError.pending }
        editingScreens = true
        defer { editingScreens = false }
        _ = await maintenance?.value
        if screenCleanupPending {
            try ScreenRemovalJournal.recover(in: store)
            screenCleanupPending = false
        }
        try Task.checkCancellation()
        try await sealForScreenRemoval()
        await neuralIndexer?.setEnabled(false)
        await indexer.suspendScreenIndexing()
        await neuralIndexer?.waitUntilIdle()
        do {
            let outcome = try await plan.commit()
            liveFrames.discard(in: plan.range)
            screenCleanupPending = outcome == .cleanupPending
            await indexer.resumeScreenIndexing()
            return outcome
        } catch {
            screenCleanupPending = true
            await indexer.resumeScreenIndexing()
            throw error
        }
    }

    private func sealForScreenRemoval() async throws {
        await gate.enter()
        defer { gate.leave() }
        try await video.sealForScreenRemoval()
    }

    private func maintain(free: Int64, now: Int64) async {
        guard !editingScreens else { return }
        let policy = RetentionWorker.policy(freeBytes: free)
        let ns = environment.monotonicNS
        if let lastRetentionNS, ns - lastRetentionNS < 60_000_000_000, policy == lastPolicy { return }
        if let maintenance {
            if await maintenance.value {
                if lastError == "retention_failed" { lastError = nil }
            } else {
                lastError = "retention_failed"
            }
        }
        guard !editingScreens else { return }
        lastPolicy = policy
        lastRetentionNS = ns
        let retry = screenCleanupPending
        maintenance = Task.detached(priority: .background) { [weak self, store] in
            do {
                if retry {
                    try ScreenRemovalJournal.recover(in: store)
                    await self?.finishedScreenCleanup()
                }
                try RetentionWorker(store: store).run(freeBytes: free, now: now, recordDiskGap: false)
                return true
            } catch ArchiveError.unavailable {
                // A concurrent HUD/menu reader briefly pinned the WAL; defer cleanly to the next pass.
                return true
            } catch { return false }
        }
    }

    private func finishedScreenCleanup() { screenCleanupPending = false }

    private func resumeSources() async {
        generation &+= 1
        active = true
        await startVisual()
        do { try await audio.start(exclusions: exclusions) } catch { lastError = "audio_start_failed" }
        do {
            let signals = try await meetings.start(exclusions: exclusions)
            let token = generation
            detector = Task { [weak self] in
                for await signal in signals {
                    guard !Task.isCancelled else { return }
                    await self?.meetingChanged(signal, token: token)
                }
            }
        } catch { lastError = "meeting_detection_unavailable" }
        startBackgroundMeetingPoller(token: generation)
        startWatchedWindowPoller(token: generation)
    }

    private func startVisual() async {
        let token = generation
        do {
            let frames = try await visual.start(exclusions: exclusions)
            visualFailed = false
            if lastError == "screen_unavailable" { lastError = nil }
            screens = Task { [weak self] in
                for await frame in frames {
                    guard !Task.isCancelled else { return }
                    await self?.receive(frame, token: token)
                }
                if !Task.isCancelled { await self?.streamEnded(token: token) }
            }
            try gaps.end("visual", "screen_unavailable", at: environment.nowMS)
        } catch {
            visualFailed = true
            try? gaps.start("visual", "screen_unavailable", at: environment.nowMS)
            lastError = "screen_unavailable"
        }
    }

    private func streamEnded(token: UInt64) async {
        await gate.enter()
        defer { gate.leave() }
        guard active, generation == token, !Task.isCancelled else { return }
        await failVisual()
    }

    private func refreshVisual() async {
        guard screens != nil else { return }
        do {
            try await visual.refresh()
        } catch {
            screens?.cancel()
            await failVisual()
        }
    }

    private func failVisual() async {
        // A natural stream end runs on the consumer itself. Cancelling it here
        // aborts the async database commit that finalizes the outgoing movie.
        screens = nil
        visualFailed = true
        await visual.stop()
        try? await video.seal()
        try? gaps.start("visual", "screen_unavailable", at: environment.nowMS)
        lastError = "screen_unavailable"
    }

    private func suspendSources(interrupted: Bool = false) async {
        guard active else { return }
        active = false
        generation &+= 1
        screens?.cancel()
        screens = nil
        detector?.cancel()
        detector = nil
        callWindowPoller?.cancel()
        callWindowPoller = nil
        backgroundMeetingPoller?.cancel()
        backgroundMeetingPoller = nil
        watchedWindowPoller?.cancel()
        watchedWindowPoller = nil
        await callWindow.reset()
        ax.cancel()
        liveFrames.clear()
        do { try await video.seal() } catch { lastError = "video_seal_failed" }
        await visual.stop()
        await meetings.stop()
        do { try await audio.stop(interrupted: interrupted) } catch { lastError = "audio_stop_failed" }
        try? gaps.end("visual", "screen_unavailable", at: environment.nowMS)
        try? gaps.end("visual", "frame_write_failed", at: environment.nowMS)
    }

    private func meetingChanged(_ signal: MeetingSignal, token: UInt64) async {
        await gate.enter()
        defer { gate.leave() }
        guard generation == token && active else { return }
        do {
            try await audio.detect(signal)
            await callWindow.invalidateBlankWindowCache()
            let health = await audio.health
            let inExternalCall = environment.hasExternalCall()
            let inLiveCall = (health.meetingID != nil) || inExternalCall
            let audioEnabled = indexingActive && (!inLiveCall || autoTranscribeDuringCalls)
            let picturesEnabled = indexingActive && !inLiveCall
            await indexer.setEnabled(audioEnabled, pictures: picturesEnabled)
            if health.meetingID != nil, let bundle = health.meetingBundle, !bundle.isEmpty {
                startCallWindowPoller(bundle: bundle, token: token)
            } else {
                callWindowPoller?.cancel()
                callWindowPoller = nil
                await callWindow.reset()
            }
        } catch { lastError = "meeting_transition_failed" }
    }

    private func isRecordingLiveCall() async -> Bool {
        await audio.health.meetingID != nil
    }

    private func stopCallWindowPoller() async {
        callWindowPoller?.cancel()
        callWindowPoller = nil
        await callWindow.reset()
    }

    private func startCallWindowPoller(bundle: String, token: UInt64) {
        guard callWindowInterval > .zero else { return }
        callWindowPoller?.cancel()
        let interval = callWindowInterval
        let exclusions = self.exclusions
        callWindowPoller = Task(priority: .utility) { [weak self, callWindow] in
            // Grab an initial background snapshot quickly, then poll gently while the call is live.
            while !Task.isCancelled {
                guard let self else { return }
                guard await self.isRecordingLiveCall() else {
                    await self.stopCallWindowPoller()
                    return
                }
                if let snap = await callWindow.captureIfBackground(callBundle: bundle, exclusions: exclusions) {
                    await self.recordCallWindow(snap, token: token)
                }
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    private func startBackgroundMeetingPoller(token: UInt64) {
        guard callWindowInterval > .zero else { return }
        backgroundMeetingPoller?.cancel()
        let interval = callWindowInterval
        backgroundMeetingPoller = Task(priority: .utility) { [weak self, callWindow] in
            while !Task.isCancelled {
                guard let self else { return }
                let hasDedicatedCallPoller = await self.hasDedicatedCallWindowPoller()
                if !hasDedicatedCallPoller {
                    let exclusions = await self.currentExclusions()
                    if let snap = await callWindow.captureAnyBackgroundMeetingWindow(exclusions: exclusions) {
                        await self.recordCallWindow(snap, token: token)
                    }
                }
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    private func hasDedicatedCallWindowPoller() -> Bool { callWindowPoller != nil }

    private func startWatchedWindowPoller(token: UInt64) {
        guard callWindowInterval > .zero else { return }
        watchedWindowPoller?.cancel()
        let interval = max(callWindowInterval, .seconds(8))
        watchedWindowPoller = Task(priority: .utility) { [weak self, callWindow, store] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                let targets = (try? await store.pool.read { try WatchedWindowRecord.listEnabled(from: $0) }) ?? []
                guard !targets.isEmpty else { continue }
                let exclusions = await self?.currentExclusions() ?? CaptureExclusions()
                let shots = await callWindow.captureWatchedWindows(targets: targets, exclusions: exclusions)
                for snap in shots {
                    await self?.recordCallWindow(snap, token: token)
                }
            }
        }
    }

    private func currentExclusions() -> CaptureExclusions { exclusions }

    public func listAvailableWindows() async -> [AvailableWindowInfo] {
        await callWindow.listAvailableWindows()
    }

    public func watchedWindows() async -> [WatchedWindowRecord] {
        (try? await store.pool.read { try WatchedWindowRecord.listAll(from: $0) }) ?? []
    }

    @discardableResult
    public func pinWatchedWindow(_ info: AvailableWindowInfo) async throws -> Int64 {
        let now = environment.nowMS
        return try await store.pool.write { db in
            try WatchedWindowRecord.pin(
                in: db, bundleID: info.bundleID, appName: info.appName, windowTitle: info.title,
                windowID: info.windowID, nowMS: now)
        }
    }

    public func unpinWatchedWindow(id: Int64) async throws {
        try await store.pool.write { db in
            try WatchedWindowRecord.unpin(in: db, id: id)
        }
    }

    /// On-demand "What did they just say?" — snapshots the last N seconds of live system audio
    /// from the rolling PCM ring buffer and transcribes directly in memory on ANE.
    public func instantRewind(seconds: Int = 45) async throws -> InstantRewindResult {
        let snap = await audio.snapshotSystemRewind(seconds: seconds)
        guard snap.samples.count >= LiveRewindBuffer.targetRate / 2 else {
            throw ArchiveError.missing
        }
        let duration = Double(snap.samples.count) / Double(LiveRewindBuffer.targetRate)
        let utterances = try await transcriber.transcribeSamples(snap.samples, mode: snap.mode)
        let text = utterances.map { $0.transcript.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        let languages = Set(utterances.map(\.transcript.language))
        let lang = languages.count == 1 ? (languages.first ?? "he-en") : "he-en"
        return InstantRewindResult(text: text, speaker: snap.speaker, language: lang, durationSeconds: duration)
    }

    private func recordCallWindow(_ snap: BackgroundWindowSnapshot, token: UInt64) async {
        await gate.enter()
        defer { gate.leave() }
        guard generation == token && active && !Task.isCancelled else { return }
        guard !exclusions.excludes(bundle: snap.bundleID, title: snap.title) else { return }
        let kind = snap.watchedWindowID != nil ? "watched_window" : "call_window"
        let display = Display(
            uuid: "\(kind)-\(snap.windowID)", width: snap.image.width, height: snap.image.height,
            scale: max(1, snap.scale))
        let frame = Frame(
            timeMS: environment.nowMS, monotonicNS: environment.monotonicNS, display: display,
            bundle: snap.bundleID, app: snap.appName, title: snap.title, window: Int(snap.windowID))
        let hints = OCRHints(
            title: snap.title, hebrewApp: hebrewApps.contains(snap.bundleID), alwaysBilingual: alwaysBilingual)
        let written = try? await video.appendBackgroundStill(
            frame: frame, image: snap.image, hebrewHint: hints.needsHebrew, kind: kind,
            watchedWindowID: snap.watchedWindowID, slideChangeScore: snap.slideChangeScore,
            isSlideKeyframe: snap.isSlideKeyframe)
        if written != nil, await audio.health.meetingID == nil {
            await indexer.schedulePictures()
        }
    }

    private func receive(_ captured: CapturedFrame, token: UInt64) async {
        await gate.enter()
        defer { gate.leave() }
        guard generation == token && active && !Task.isCancelled else { return }
        var input = captured
        admission.received += 1
        guard !exclusions.excludes(bundle: input.frame.bundle, title: input.frame.title) else {
            admission.withheld += 1
            return
        }
        let isKnownBrowser = PrivateBrowsingDetector.isKnownBrowser(bundleID: input.frame.bundle)
        let windowKey = input.frame.window > 0 ? PrivateWindowKey(pid: input.pid, windowID: input.frame.window) : nil
        let requireProof = exclusions.excludePrivateBrowsing && isKnownBrowser && ax.isTrusted
        let context = await ax.read(pid: input.pid, frame: input.frame)
        if let title = context?.title { input.frame.title = title }
        if let url = context?.url { input.frame.url = url }
        if exclusions.excludePrivateBrowsing {
            if context?.isPrivateWindow == true {
                admission.withheld += 1
                if let windowKey { privateWindows.insert(windowKey) }
                return
            }
            if isKnownBrowser {
                if let windowKey, privateWindows.contains(windowKey), context?.privateCheckComplete != true {
                    admission.reject(context)
                    return
                }
                // Fail closed when Accessibility is trusted but a known browser's AX check timed out
                // or could not inspect the window (e.g. page-load stall or new Incognito tab transition).
                let trusted = ax.isTrusted
                if requireProof || trusted, !trusted || context?.privateCheckComplete != true {
                    admission.reject(context)
                    return
                }
                if let windowKey, context?.privateCheckComplete == true {
                    privateWindows.remove(windowKey)
                }
            }
        }
        guard !exclusions.excludes(bundle: input.frame.bundle, title: input.frame.title) else {
            admission.withheld += 1
            return
        }
        let hints = OCRHints(
            title: input.frame.title, axText: context?.text ?? "",
            hebrewKeyboard: input.hebrewKeyboard, hebrewApp: hebrewApps.contains(input.frame.bundle),
            alwaysBilingual: alwaysBilingual)
        do {
            let written = try await video.append(
                frame: input.frame, pixels: input.pixels,
                displayID: input.displayID, hebrewHint: hints.needsHebrew)
            liveFrames.insert(input, id: written.id)
            admission.saved += 1
            if context?.omittedPage == true { admission.omittedPage += 1 }
            if lastError == "frame_write_failed" || lastError == "thumbnail_failed" { lastError = nil }
            if written.thumbnailFailed { lastError = "thumbnail_failed" }
            try? gaps.end("visual", "frame_write_failed", at: input.frame.timeMS)
            if let text = context?.text, !text.isEmpty {
                do {
                    try await store.pool.write { db in
                        try ArchiveIngest.publish(db, frameID: written.id, observation: Observation(.axLite, text))
                    }
                } catch { lastError = "ax_index_failed" }
            }
            await indexer.schedulePictures()
        } catch ArchiveError.denied {
            // A newly enabled exclusion can arrive before the next stream refresh.
            admission.withheld += 1
        } catch {
            admission.failed += 1
            lastError = "frame_write_failed"
            try? gaps.start("visual", "frame_write_failed", at: input.frame.timeMS)
        }
    }
}
