import CoreGraphics
import Foundation
import RecalldCapture
import RecalldCore
import RecalldMedia

/// The slice of `HEVCDecoder` the scrubber uses. Tests substitute a recording decoder.
public protocol FrameDecoding: Sendable {
    func image(
        file: URL, frameIndex: Int, resolution: HEVCDecoder.Resolution, precedingSync: HEVCDecoder.SyncPoint?
    ) async throws -> CGImage
    func prefetchGOP(file: URL, frameIndex: Int, precedingSync: HEVCDecoder.SyncPoint?) async throws
}
extension HEVCDecoder: FrameDecoding {}

/// Resolves one moment to pixels in the order `docs/WAVE2.md` prescribes:
/// 1. the live ring, which needs no decode;
/// 2. while seeking, the preceding sync frame's thumbnail, marked approximate;
/// 3. a quarter-resolution decode from the scrubber's single decoder, with the current and the
///    next GOP in scroll direction prefetched;
/// 4. the full-resolution frame once movement settles.
/// Every delivery carries the generation it was requested under. The caller drops stale ones.
@MainActor
public final class ScrubEngine {
    public struct Sources: Sendable {
        public var live: @Sendable (Int64) -> CGImage?
        public var thumbnail: @Sendable (Int64) async -> CGImage?
        public var decoder: any FrameDecoding
        public var still: @Sendable (URL) async throws -> CGImage
        public var adjacentSync: @Sendable (_ chunkID: Int64, _ syncIndex: Int, _ forward: Bool) async -> SyncRef?

        public init(
            live: @escaping @Sendable (Int64) -> CGImage?,
            thumbnail: @escaping @Sendable (Int64) async -> CGImage?,
            decoder: any FrameDecoding,
            still: @escaping @Sendable (URL) async throws -> CGImage,
            adjacentSync: @escaping @Sendable (Int64, Int, Bool) async -> SyncRef?
        ) {
            self.live = live
            self.thumbnail = thumbnail
            self.decoder = decoder
            self.still = still
            self.adjacentSync = adjacentSync
        }

        /// Production wiring: the capture ring, `thumbs.db` and one decoder for this scrubber.
        public init(data: any HUDDataSource, frames: LiveFrameRing?) {
            let reader = MediaArchiveReader()
            self.init(
                live: { id in try? frames?.snapshot(id: id)?.pixels.cgImage() },
                thumbnail: { await data.thumbnail(frameID: $0) },
                decoder: HEVCDecoder(),
                still: { try await reader.image(file: $0, frameIndex: 0) },
                adjacentSync: { await data.adjacentSync(chunkID: $0, syncIndex: $1, forward: $2) })
        }
    }

    private struct PrefetchKey: Equatable {
        let chunk: Int64
        let sync: Int
        let direction: Int
    }

    public var onDisplay: ((FrameDisplay, UInt64) -> Void)?
    private var sources: Sources
    private let settle: Duration
    private var current: Task<Void, Never>?
    private var prefetch: (key: PrefetchKey, task: Task<Void, Never>)?

    public init(sources: Sources, settle: Duration = .milliseconds(100)) {
        self.sources = sources
        self.settle = settle
    }

    /// `direction` is the sign of travel along the timeline, or 0 for a jump.
    public func show(_ moment: Moment, generation: UInt64, direction: Int = 0) {
        current?.cancel()
        current = nil
        if let image = sources.live(moment.id) {
            cancelPrefetch()
            onDisplay?(FrameDisplay(frameID: moment.id, image: image, fidelity: .exact), generation)
            return
        }
        guard let media = moment.media else {
            cancelPrefetch()
            onDisplay?(FrameDisplay(frameID: moment.id, image: nil, fidelity: .exact, note: .unavailable), generation)
            return
        }
        let key = PrefetchKey(chunk: media.chunkID, sync: media.sync?.index ?? 0, direction: direction.signum())
        if !media.isMovie || prefetch?.key != key { cancelPrefetch() }
        let sources = sources
        let deadline = ContinuousClock.now.advanced(by: settle)
        current = Task { [weak self] in
            let deliver = { (image: CGImage?, fidelity: FrameFidelity, note: FrameDisplay.Note?) in
                guard !Task.isCancelled, let self else { return }
                self.onDisplay?(
                    FrameDisplay(frameID: moment.id, image: image, fidelity: fidelity, note: note), generation)
            }
            // A cached preview returns before the thumbnail read does. Showing the dimmed
            // approximation first would strobe on every step inside a prefetched GOP.
            let owner = media.sync?.frameID ?? moment.id
            var sharp = false
            await withTaskGroup(of: (preview: Bool, image: CGImage?).self) { group in
                if media.isMovie {
                    group.addTask {
                        let image = try? await sources.decoder.image(
                            file: media.file, frameIndex: media.frameIndex, resolution: .quarter,
                            precedingSync: media.syncPoint)
                        return (true, image)
                    }
                }
                group.addTask { (false, await sources.thumbnail(owner)) }
                for await stage in group {
                    // Start speculation after the foreground request has had the
                    // chance to retain its exact frame, even when a thumbnail won.
                    if stage.preview && !Task.isCancelled { self?.schedulePrefetch(media, key: key) }
                    guard let image = stage.image, !sharp else { continue }
                    if stage.preview {
                        sharp = true
                        deliver(image, .preview, nil)
                    } else if owner == moment.id {
                        sharp = true
                        deliver(image, .preview, nil)
                    } else {
                        deliver(image, .approximate, .seeking)
                    }
                }
            }
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
                let full =
                    media.isMovie
                    ? try await sources.decoder.image(
                        file: media.file, frameIndex: media.frameIndex, resolution: .full,
                        precedingSync: media.syncPoint)
                    : try await sources.still(media.file)
                deliver(full, .exact, nil)
            } catch is CancellationError {
            } catch {
                // An open chunk may not expose its newest fragment yet. Say so, keep the preview.
                if !sharp { deliver(nil, .approximate, media.sealed ? .unavailable : .recording) }
            }
        }
    }

    /// The exact frame for an explicit action such as copying the image.
    public func exactImage(_ moment: Moment) async -> CGImage? {
        if let image = sources.live(moment.id) { return image }
        guard let media = moment.media else { return nil }
        if !media.isMovie { return try? await sources.still(media.file) }
        return try? await sources.decoder.image(
            file: media.file, frameIndex: media.frameIndex, resolution: .full, precedingSync: media.syncPoint)
    }

    func purgeDecodedScreens() {
        cancel()
        if sources.decoder is HEVCDecoder { sources.decoder = HEVCDecoder() }
    }

    public func cancel() {
        current?.cancel()
        current = nil
        cancelPrefetch()
    }

    private func cancelPrefetch() {
        prefetch?.task.cancel()
        prefetch = nil
    }

    /// One prefetch per (chunk, GOP, direction). A change of any of them cancels the stale one.
    private func schedulePrefetch(_ media: MediaRef, key: PrefetchKey) {
        let direction = key.direction
        guard prefetch?.key != key else { return }
        prefetch?.task.cancel()
        let sources = sources
        let task = Task(priority: .utility) {
            try? await sources.decoder.prefetchGOP(
                file: media.file, frameIndex: media.frameIndex, precedingSync: media.syncPoint)
            guard !Task.isCancelled, direction != 0,
                let next = await sources.adjacentSync(media.chunkID, key.sync, direction > 0),
                !Task.isCancelled
            else { return }
            // Enter the neighbor at the edge the playhead will cross first.
            let entry = direction > 0 ? next.index : max(next.index, key.sync - 1)
            try? await sources.decoder.prefetchGOP(
                file: media.file, frameIndex: entry,
                precedingSync: HEVCDecoder.SyncPoint(index: next.index, ptsNS: next.ptsNS))
        }
        prefetch = (key, task)
    }
}
