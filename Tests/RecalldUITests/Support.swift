import AppKit
import CoreGraphics
import Foundation
import RecalldCore
import RecalldMedia
import Synchronization
import Testing

@testable import RecalldUI

enum TestError: Error { case timeout, unavailable }

/// Waits for asynchronous model work. A timeout is reported at the waiting line.
func eventually(
    sourceLocation: SourceLocation = #_sourceLocation, _ check: @MainActor () async throws -> Bool
) async throws {
    let deadline = ContinuousClock.now + .seconds(20)
    while try await !check() {
        if ContinuousClock.now >= deadline {
            Issue.record("condition not met in time", sourceLocation: sourceLocation)
            throw TestError.timeout
        }
        try await Task.sleep(for: .milliseconds(2))
    }
}

func scratchStore() throws -> DatabaseStore {
    let home = RecalldPaths.testScratch()
    return try DatabaseStore(.init(home: home), readOnly: false)
}

/// A solid image whose width identifies it in assertions.
func picture(width: Int, height: Int = 10) -> CGImage {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

/// An in-memory archive whose searches finish only when a test says so, which makes
/// completion order a test input.
final class FakeData: HUDDataSource {
    struct State {
        var held: Set<String> = []
        var waiting: [String: CheckedContinuation<SearchPage, Never>] = [:]
        var pages: [String: SearchPage] = [:]
        var more: [String: SearchPage] = [:]
        var recents: [HUDResult] = []
        var moments: [Moment] = []
        var contexts: [Int64: FrameContext] = [:]
        var meetings: [Int64: MeetingDetail] = [:]
        var thumbnails: [Int64: CGImage] = [:]
        var readText: (@Sendable (CGImage) async -> [FrameText])?
        var detailLanguages: [Bool] = []
        var indexedDetails: [(Int64, FrameText)] = []
        var gaps: [TimelineGap] = []
        var timelineMeetings: [TimelineMeeting] = []
        var windowReads = 0
        var windowsHeld = false
        var windowWaiters: [CheckedContinuation<Void, Never>] = []
        var searchRequests: [SearchRequest] = []
        var recentRanges: [ClosedRange<Int64>?] = []
    }
    let state = Mutex(State())

    func hold(_ query: String) { state.withLock { _ = $0.held.insert(query) } }
    func isWaiting(_ query: String) -> Bool { state.withLock { $0.waiting[query] != nil } }
    func release(_ query: String, _ page: SearchPage) {
        state.withLock { $0.waiting.removeValue(forKey: query) }?.resume(returning: page)
    }

    func search(_ request: SearchRequest, cursor: String?) async throws -> SearchPage {
        state.withLock { $0.searchRequests.append(request) }
        if let cursor { return state.withLock { $0.more[cursor] } ?? SearchPage() }
        if state.withLock({ $0.held.contains(request.query) }) {
            return await withCheckedContinuation { continuation in
                state.withLock { $0.waiting[request.query] = continuation }
            }
        }
        var page = state.withLock { $0.pages[request.query] } ?? SearchPage()
        if let range = request.timeRange {
            page.results = page.results.filter { range.contains($0.timeMS) }
        }
        return page
    }

    /// Window reads wait until released, which makes "the read has not landed yet" a state a test can hold.
    func holdWindows() { state.withLock { $0.windowsHeld = true } }
    func releaseWindows() {
        let waiting = state.withLock { state in
            state.windowsHeld = false
            defer { state.windowWaiters = [] }
            return state.windowWaiters
        }
        for continuation in waiting { continuation.resume() }
    }

    func recent(source: SourceFilter, limit: Int) async throws -> [HUDResult] { state.withLock { $0.recents } }
    func recent(source: SourceFilter, timeRange: ClosedRange<Int64>?, limit: Int) async throws -> [HUDResult] {
        state.withLock {
            $0.recentRanges.append(timeRange)
            guard let timeRange else { return $0.recents }
            return $0.recents.filter { timeRange.contains($0.timeMS) }
        }
    }
    func context(frameID: Int64) async throws -> FrameContext? { state.withLock { $0.contexts[frameID] } }

    func recognizeLiveImage(_ image: CGImage) async -> [FrameText] {
        state.withLock { $0.detailLanguages.append(true) }
        let read = state.withLock { $0.readText }
        return await read?(image) ?? []
    }

    func recognizeTextDetail(_ image: CGImage, source: TextSource) async -> [FrameText] {
        state.withLock { $0.detailLanguages.append(source == .paddleOCRHe) }
        let read = state.withLock { $0.readText }
        return await read?(image) ?? []
    }

    func indexScreenText(_ reading: FrameText, frameID: Int64, timeMS: Int64) async throws -> Bool {
        state.withLock { $0.indexedDetails.append((frameID, reading)) }
        return true
    }

    func moments(around anchor: MomentAnchor, radius: Int) async throws -> MomentWindow {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let held = state.withLock { state in
                state.windowReads += 1
                if state.windowsHeld { state.windowWaiters.append(continuation) }
                return state.windowsHeld
            }
            if !held { continuation.resume() }
        }
        return state.withLock { state in
            let all = state.moments
            var index: Int?
            switch anchor {
            case .latest: index = all.indices.last
            case .frame(let id): index = all.firstIndex { $0.id == id }
            case .time(let time): index = all.lastIndex { $0.timeMS <= time }
            }
            if case .frame = anchor, index == nil { return MomentWindow() }
            let low = max(0, (index ?? -1) - radius)
            let high = min(all.count, (index ?? -1) + radius + 1)
            return MomentWindow(
                moments: Array(all[low..<high]), anchorIndex: index.map { $0 - low }, reachedStart: low == 0,
                reachedEnd: high == all.count)
        }
    }

    func timeline(_ range: ClosedRange<Int64>) async throws -> TimelineData {
        state.withLock { TimelineData(range: range, gaps: $0.gaps, meetings: $0.timelineMeetings) }
    }
    func meeting(id: Int64) async throws -> MeetingDetail? { state.withLock { $0.meetings[id] } }
    func thumbnail(frameID: Int64) async -> CGImage? { state.withLock { $0.thumbnails[frameID] } }
    func adjacentSync(chunkID: Int64, syncIndex: Int, forward: Bool) async -> SyncRef? {
        forward ? SyncRef(frameID: 0, index: syncIndex + 30, ptsNS: Int64(syncIndex + 30) * 2_000_000_000) : nil
    }
}

/// Records every decode request. Held frames finish only when a test releases them.
final class FakeDecoder: FrameDecoding {
    struct Call: Equatable {
        let index: Int
        let full: Bool
    }
    struct State {
        var calls: [Call] = []
        var prefetched: [Int] = []
        var held: Set<Int> = []
        var waiting: [Int: [CheckedContinuation<Void, Never>]] = [:]
        var failing: Set<Int> = []
    }
    let state = Mutex(State())

    var calls: [Call] { state.withLock { $0.calls } }
    var prefetched: [Int] { state.withLock { $0.prefetched } }
    func hold(_ index: Int) { state.withLock { _ = $0.held.insert(index) } }
    func fail(_ index: Int) { state.withLock { _ = $0.failing.insert(index) } }
    func release(_ index: Int) {
        let waiting = state.withLock { state in
            state.held.remove(index)
            return state.waiting.removeValue(forKey: index) ?? []
        }
        for continuation in waiting { continuation.resume() }
    }

    func image(
        file: URL, frameIndex: Int, resolution: HEVCDecoder.Resolution, precedingSync: HEVCDecoder.SyncPoint?
    ) async throws -> CGImage {
        let full = resolution == .full
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let held = state.withLock { state in
                state.calls.append(Call(index: frameIndex, full: full))
                guard state.held.contains(frameIndex) else { return false }
                state.waiting[frameIndex, default: []].append(continuation)
                return true
            }
            if !held { continuation.resume() }
        }
        if state.withLock({ $0.failing.contains(frameIndex) }) { throw TestError.unavailable }
        // Width encodes the frame, height the fidelity.
        return picture(width: 100 + frameIndex, height: full ? 40 : 10)
    }

    func prefetchGOP(file: URL, frameIndex: Int, precedingSync: HEVCDecoder.SyncPoint?) async throws {
        state.withLock { $0.prefetched.append(frameIndex) }
    }
}

@MainActor
final class FakePlayer: AudioTrackPlayer {
    var duration: TimeInterval
    var currentTime: TimeInterval = 0
    var isPlaying = false
    var rate: Float = 1
    var delays: [TimeInterval] = []
    init(duration: TimeInterval) { self.duration = duration }
    func play(afterDelay delay: TimeInterval) {
        delays.append(delay)
        isPlaying = true
    }
    func pause() { isPlaying = false }
}

/// Frames two seconds apart in one movie chunk with a keyframe every 30.
func movieMoments(_ count: Int, startMS: Int64 = 1_000_000, stepMS: Int64 = 2000) -> [Moment] {
    (0..<count).map { index in
        let sync = index / 30 * 30
        return Moment(
            id: Int64(index + 1), timeMS: startMS + Int64(index) * stepMS, segmentID: 1,
            media: MediaRef(
                chunkID: 1, file: URL(filePath: "/dev/null"), isMovie: true, frameIndex: index,
                ptsNS: Int64(index) * 2_000_000_000,
                sync: SyncRef(frameID: Int64(sync + 1), index: sync, ptsNS: Int64(sync) * 2_000_000_000)))
    }
}

/// Runs `body` with a model over fakes. Copies go to a private named pasteboard that is
/// released afterwards, so no test can touch the general pasteboard.
@MainActor
func withModel<T>(
    _ data: any HUDDataSource, decoder: FakeDecoder = FakeDecoder(), settle: Duration = .milliseconds(5),
    _ body: @MainActor (HUDViewModel) async throws -> T
) async throws -> T {
    let engine = ScrubEngine(
        sources: .init(
            live: { _ in nil }, thumbnail: { await data.thumbnail(frameID: $0) }, decoder: decoder,
            still: { _ in picture(width: 7) },
            adjacentSync: { await data.adjacentSync(chunkID: $0, syncIndex: $1, forward: $2) }),
        settle: settle)
    let model = HUDViewModel(data: data, capture: DetachedCapture(), engine: engine)
    let pasteboard = NSPasteboard.withUniqueName()
    model.pasteboard = pasteboard
    defer {
        model.deactivate()
        pasteboard.releaseGlobally()
    }
    return try await body(model)
}
