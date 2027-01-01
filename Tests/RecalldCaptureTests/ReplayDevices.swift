import CoreGraphics
import Foundation
import GRDB
import RecalldCore
import Synchronization
import Testing

@testable import RecalldCapture
@testable import RecalldMedia

actor ReplayFeed<Value: Sendable> {
    private var continuation: AsyncStream<Value>.Continuation?
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var cancelledStops = 0
    var active: Bool { continuation != nil }

    func connect() -> AsyncStream<Value> {
        starts += 1
        let pair = AsyncStream<Value>.makeStream()
        continuation = pair.continuation
        return pair.stream
    }

    func send(_ value: Value) { continuation?.yield(value) }
    func stop() {
        stops += 1
        if Task.isCancelled { cancelledStops += 1 }
        continuation?.finish()
        continuation = nil
    }
}

extension ReplayFeed: VisualCapturing where Value == CapturedFrame {
    func start(exclusions: CaptureExclusions) -> AsyncStream<CapturedFrame> { connect() }
    func refresh() {}
}
extension ReplayFeed: AudioCapturing where Value == AudioCaptureEvent {
    func start(exclusions: CaptureExclusions) -> AsyncStream<AudioCaptureEvent> { connect() }
}
extension ReplayFeed: MeetingDetecting where Value == MeetingSignal {
    func start(exclusions: CaptureExclusions) -> AsyncStream<MeetingSignal> { connect() }
}
extension ReplayFeed: CaptureLifecycleObserving where Value == CaptureLifecycleEvent {
    func events() -> AsyncStream<CaptureLifecycleEvent> { connect() }
}

final class ReplayClock: CaptureEnvironment {
    private let time = Mutex<Int64>(10_000)
    let state = Mutex(CaptureConditions(freeBytes: 200 * RetentionWorker.gib, accessibility: true, screenAccess: true))
    var nowMS: Int64 { time.withLock { $0 } }
    var monotonicNS: Int64 { (nowMS - 10_000) * 1_000_000 }
    func advance(_ ms: Int64 = 5000) { time.withLock { $0 += ms } }
    func conditions() -> CaptureConditions { state.withLock { $0 } }
}

final class ReplayAX: AXInspecting {
    let reads = Mutex(0)
    let trusted = Mutex(true)
    let trustOnRead = Mutex<Bool?>(nil)
    var isTrusted: Bool { trusted.withLock { $0 } }
    // A frame can remain queued after send returns. Consume one scripted
    // snapshot per inspection, even if the producer has already moved on.
    let snapshots = Mutex<[AXSnapshot]>([])
    /// Optional scripted replies that can explicitly return `nil` (e.g. AX timeout simulation).
    let scriptedReplies = Mutex<[AXSnapshot?]>([])
    func read(pid: pid_t) async -> AXSnapshot? {
        reads.withLock { $0 += 1 }
        if let next = trustOnRead.withLock({ $0 }) { trusted.withLock { $0 = next } }
        if let reply = scriptedReplies.withLock({ $0.isEmpty ? nil : Optional($0.removeFirst()) }) {
            return reply
        }
        return snapshots.withLock {
            $0.isEmpty ? AXSnapshot(text: "Focused fixture text") : $0.removeFirst()
        }
    }
    func cancel() {}
}

actor ReplayOCR: ScreenTextExtracting {
    private(set) var calls: [Bool] = []
    private(set) var sources: [OCRHints.Source] = []
    private var ready = true
    func setHebrewReady(_ value: Bool) { ready = value }
    func hasHebrewModel() async -> Bool { ready }
    func warmUp() {}
    func recognize(_ image: CGImage, hints: OCRHints) async -> OCRExtraction {
        calls.append(hints.needsHebrew)
        sources.append(hints.source)
        var observations = [Observation(.visionOCR, "Synthetic deployment complete")]
        if hints.needsHebrew && !ready { return OCRExtraction(observations, failed: true) }
        if hints.needsHebrew { observations.append(Observation(.paddleOCRHe, "בדיקת פריסה")) }
        return OCRExtraction(observations)
    }
}

actor ReplaySpeech: MeetingTranscribing {
    private(set) var modes: [MeetingLanguageMode] = []
    private var durationMS: Int64 = 100
    func setUtteranceDuration(_ ms: Int64) { durationMS = ms }
    var unavailable = false
    func setUnavailable(_ value: Bool) { unavailable = value }

    func utterances(_ chunk: AudioChunk, mode: MeetingLanguageMode) async throws -> [TranscribedUtterance] {
        modes.append(mode)
        if unavailable { throw ModelError.notProvisioned("fixture") }
        let words = Data([0, 0, 0, 0, 6, 0, 0, 0, 0, 0, 0, 0, 100, 0, 0, 0])
        return [
            TranscribedUtterance(
                offsetMS: 50, durationMS: durationMS,
                transcript: Transcript(
                    "deploy תקין", language: "he", speaker: chunk.channel == "mic" ? "me" : "remote",
                    wordTimings: words),
                confidence: mode == .auto ? 0.90 : nil)
        ]
    }
}

struct ReplaySession: Sendable {
    let store: DatabaseStore
    let clock = ReplayClock()
    let screens = ReplayFeed<CapturedFrame>()
    let events = ReplayFeed<CaptureLifecycleEvent>()
    let mic = ReplayFeed<AudioCaptureEvent>()
    let system = ReplayFeed<AudioCaptureEvent>()
    let meetings = ReplayFeed<MeetingSignal>()
    let ax = ReplayAX()
    let speech = ReplaySpeech()
    let ocr = ReplayOCR()
    let coordinator: CaptureCoordinator

    init(
        store existing: DatabaseStore? = nil, microphone: (any AudioCapturing)? = nil,
        ocr customOCR: (any ScreenTextExtracting)? = nil,
        diarizer: any MeetingDiarizing = NoSpeakerDiarizer(),
        meetingContext: any MeetingContextObserving = NoMeetingContextObserver(),
        meetingGraceWindow: Duration = .zero,
        callWindow: any CallWindowCapturing = NoCallWindowCapturer(),
        callWindowInterval: Duration = .zero
    ) throws {
        store = try existing ?? captureStore()
        let writer = HEVCChunkWriter(store: store) { _, _ in throw VideoError.status(-12908) }
        coordinator = CaptureCoordinator(
            store: store, environment: clock, lifecycle: events, visual: screens, ax: ax,
            system: system, mic: microphone ?? mic, meetings: meetings, ocr: customOCR ?? ocr, transcriber: speech,
            diarizer: diarizer, meetingContext: meetingContext,
            callWindow: callWindow, callWindowInterval: callWindowInterval,
            meetingGraceWindow: meetingGraceWindow,
            videoWriter: writer,
            audioWriter: AudioChunkWriter(store: store, encoding: .pcm))
    }

    func count(_ sql: String) throws -> Int {
        try store.pool.read { db in try Int.fetchOne(db, sql: sql) ?? -1 }
    }
}

func eventually(_ check: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while try await !check() {
        if ContinuousClock.now >= deadline { throw ReplayError.timeout }
        try Task.checkCancellation()
        await Task.yield()
    }
}

private enum ReplayError: Error { case timeout }
