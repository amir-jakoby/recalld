import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import RecalldCore
import Synchronization
import VideoToolbox

/// One actor per scrubber. Decoded previews are retained by byte budget; only
/// the current compressed GOP and its decoder state survive a seek.
public actor HEVCDecoder {
    public enum Resolution: Sendable { case quarter, full }

    /// Taken from the persisted preceding_sync_idx and the PTS of that sample.
    /// Keyframes forced at window switches make index / 30 an invalid shortcut.
    public struct SyncPoint: Sendable {
        public let index: Int
        public let ptsNS: Int64
        public init(index: Int, ptsNS: Int64) {
            self.index = index
            self.ptsNS = ptsNS
        }
    }

    /// Paths can outlive an open chunk or be reused by a replacement. Never
    /// satisfy a new request from pixels or samples of an earlier generation.
    private struct Movie: Hashable {
        let url: URL
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified, modifiedNS, changed, changedNS: Int

        init(_ url: URL) throws {
            var info = stat()
            let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return stat(path, &info)
            }
            guard status == 0 else { throw ArchiveError.unavailable }
            self.url = url
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec.tv_sec
            modifiedNS = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changedNS = info.st_ctimespec.tv_nsec
        }
    }

    private struct Key: Hashable {
        let movie: Movie
        let index: Int
    }

    private struct Anchor {
        let index: Int
        let pts: CMTime

        func accepts(_ sync: SyncPoint?) -> Bool {
            guard let sync else { return true }
            return sync.index == index && pts == CMTime(value: sync.ptsNS, timescale: 1_000_000_000)
        }
    }

    private struct CachedFrame {
        let image: CGImage
        let anchor: Anchor
        var stamp: UInt64
        var bytes: Int { image.bytesPerRow * image.height }
    }
    private let byteLimit: Int
    private var previews: [Key: CachedFrame] = [:]
    private var exact: (key: Key, frame: CachedFrame)?
    private var timestamp: UInt64 = 0
    public private(set) var cachedBytes = 0
    public private(set) var cacheHits = 0
    private let gate = OperationGate()
    private var currentMovie: Movie?
    private var firstIndex = 0
    private var samples: [EncodedSample] = []
    private let makeDecoder: DecoderFactory
    private var session: (any SampleDecoding)?
    private var nextIndex = 0

    public init(cacheBytes: Int = 96 << 20) {
        byteLimit = max(0, cacheBytes)
        makeDecoder = { try DecodeSession(format: $0) }
    }

    init(cacheBytes: Int, makeDecoder: @escaping DecoderFactory) {
        byteLimit = max(0, cacheBytes)
        self.makeDecoder = makeDecoder
    }

    public func image(
        file: URL, frameIndex: Int, resolution: Resolution = .quarter,
        precedingSync: SyncPoint? = nil
    ) async throws -> CGImage {
        try await image(
            file: file, frameIndex: frameIndex, resolution: resolution, precedingSync: precedingSync, foreground: true)
    }

    private func image(
        file: URL, frameIndex: Int, resolution: Resolution, precedingSync: SyncPoint?, foreground: Bool
    ) async throws -> CGImage {
        guard file.isFileURL, (0...Int.max - 60).contains(frameIndex) else { throw ArchiveError.invalid }
        if let point = precedingSync {
            guard (0...frameIndex).contains(point.index), point.ptsNS >= 0 else { throw ArchiveError.invalid }
        }
        try Task.checkCancellation()
        // A ready exact frame must not queue behind speculative neighbor decodes.
        let initial = try Key(movie: Movie(file), index: frameIndex)
        if let hit = lookup(initial, resolution, precedingSync) { return hit }
        await gate.enter()
        defer { gate.leave() }
        try Task.checkCancellation()
        let key = try Key(movie: Movie(file), index: frameIndex)
        if let hit = lookup(key, resolution, precedingSync) { return hit }
        try await loadGroup(key, sync: precedingSync)
        let target = frameIndex - firstIndex
        guard let sample = samples.first, let format = sample.formatDescription else { throw ArchiveError.damaged }
        if session == nil || target < nextIndex {
            session = try makeDecoder(format)
            nextIndex = 0
        }
        guard let session else { throw VideoError.missingSample }
        do {
            let pixels = try await session.decode(samples[nextIndex...target])
            try Task.checkCancellation()
            nextIndex = target + 1
            guard try Movie(file) == key.movie else { throw ArchiveError.unavailable }
            let full = try pixels.cgImage()
            if resolution == .full { return full }
            let scaled = try StillStore.resized(full, width: max(1, full.width / 4))
            let anchor = Anchor(index: firstIndex, pts: sample.presentationTimeStamp)
            insert(scaled, exactImage: foreground ? full : nil, for: key, anchor: anchor)
            return scaled
        } catch {
            self.session = nil
            throw error
        }
    }

    private func loadGroup(_ key: Key, sync: SyncPoint?) async throws {
        if currentMovie == key.movie, (firstIndex..<(firstIndex + samples.count)).contains(key.index),
            let first = samples.first, Anchor(index: firstIndex, pts: first.presentationTimeStamp).accepts(sync)
        {
            return
        }
        let group = try await Self.group(file: key.movie.url, target: key.index, sync: sync)
        currentMovie = key.movie
        firstIndex = group.start
        samples = group.samples
        session = nil
    }

    /// Streams an entire GOP through hardware VideoToolbox in one pass, invoking `inspect` on
    /// every requested `frameIndex` directly with its zero-copy `NV12` `CVReadOnlyPixelBuffer`
    /// (zero 31 MB RGBA CGImage allocation for frames that deduplicate cleanly).
    public func streamGOP(
        file: URL, targetIndices: Set<Int>, precedingSync: SyncPoint? = nil,
        inspect: @escaping @Sendable (Int, CVReadOnlyPixelBuffer) -> Void
    ) async throws {
        guard file.isFileURL, let maxTarget = targetIndices.max() else { return }
        await gate.enter()
        defer { gate.leave() }
        try Task.checkCancellation()
        try await loadGroup(Key(movie: Movie(file), index: maxTarget), sync: precedingSync)
        guard let format = samples.first?.formatDescription else { throw ArchiveError.damaged }
        let localTargets = Set(
            targetIndices.compactMap { idx -> Int? in
                let local = idx - firstIndex
                return (0..<samples.count).contains(local) ? local : nil
            })
        guard let maxLocal = localTargets.max() else { return }
        if session == nil || (localTargets.min() ?? 0) < nextIndex {
            session = try makeDecoder(format)
            nextIndex = 0
        }
        guard let session else { throw VideoError.missingSample }
        let startLocal = nextIndex
        let baseIndex = firstIndex
        do {
            let offsets = Set(localTargets.map { $0 - startLocal })
            try await session.decodeStream(samples[startLocal...maxLocal], emitOffsets: offsets) { offset, pixels in
                inspect(baseIndex + startLocal + offset, pixels)
            }
            nextIndex = maxLocal + 1
        } catch {
            self.session = nil
            throw error
        }
    }

    /// A HUD may request an immediate preview first, then prime the rest of
    /// the same GOP in a cancellable task. Yield between images to foreground
    /// seeks, and abandon prefetch when another GOP becomes current.
    public func prefetchGOP(file: URL, frameIndex: Int, precedingSync: SyncPoint? = nil) async throws {
        guard byteLimit > 0 else { return }
        let image = try await image(
            file: file, frameIndex: frameIndex, resolution: .quarter, precedingSync: precedingSync, foreground: false)
        let start = firstIndex
        let count = samples.count
        guard let movie = currentMovie, movie.url == file, (start..<(start + count)).contains(frameIndex) else {
            return
        }
        let remaining = byteLimit - (exact?.frame.bytes ?? 0)
        let budget = min(60, remaining / max(1, image.bytesPerRow * image.height))
        let first = max(start, frameIndex - budget / 2)
        for index in first..<min(start + count, first + budget) where index != frameIndex {
            try Task.checkCancellation()
            guard currentMovie == movie, firstIndex == start else { return }
            _ = try await self.image(
                file: file, frameIndex: index, resolution: .quarter, precedingSync: nil, foreground: false)
            await Task.yield()
        }
    }

    private func lookup(_ key: Key, _ resolution: Resolution, _ sync: SyncPoint?) -> CGImage? {
        if resolution == .full {
            guard let exact, exact.key == key, exact.frame.anchor.accepts(sync) else { return nil }
            cacheHits += 1
            return exact.frame.image
        }
        guard let preview = previews[key], preview.anchor.accepts(sync) else { return nil }
        timestamp &+= 1
        previews[key]?.stamp = timestamp
        cacheHits += 1
        return preview.image
    }

    private func insert(_ image: CGImage, exactImage: CGImage?, for key: Key, anchor: Anchor) {
        timestamp &+= 1
        let entry = CachedFrame(image: image, anchor: anchor, stamp: timestamp)
        guard entry.bytes <= byteLimit else { return }
        if let exactImage {
            // A single foreground settle shares the preview budget. A small
            // budget still gets the preview and the original full decode path.
            cachedBytes -= exact?.frame.bytes ?? 0
            exact = nil
            let full = CachedFrame(image: exactImage, anchor: anchor, stamp: timestamp)
            if full.bytes <= byteLimit - entry.bytes {
                exact = (key, full)
                cachedBytes += full.bytes
            }
        }
        guard entry.bytes <= byteLimit - (exact?.frame.bytes ?? 0) else { return }
        cachedBytes -= previews.removeValue(forKey: key)?.bytes ?? 0
        while cachedBytes > byteLimit - entry.bytes || previews.count >= 60 {
            guard let oldest = previews.min(by: { $0.value.stamp < $1.value.stamp }) else { return }
            cachedBytes -= oldest.value.bytes
            previews[oldest.key] = nil
        }
        cachedBytes += entry.bytes
        previews[key] = entry
    }

    /// Use the stream's actual sync flags. The requested keyframe cadence is not a sample index.
    private static func group(file: URL, target: Int, sync: SyncPoint?) async throws -> (
        start: Int, samples: [EncodedSample]
    ) {
        struct State: Sendable {
            var samples: [EncodedSample] = []
            var first: Int
            var index: Int
        }
        let timeRange = sync.map {
            CMTimeRange(
                start: CMTime(value: $0.ptsNS, timescale: 1_000_000_000),
                duration: .positiveInfinity)
        }
        let initial = State(first: sync?.index ?? 0, index: sync?.index ?? 0)
        let result = try await VideoSampleReader.read(file: file, timeRange: timeRange, initial: initial) {
            state, sample in
            if let sync, state.index == sync.index {
                let expected = CMTime(value: sync.ptsNS, timescale: 1_000_000_000)
                guard sample.isSyncSample, sample.presentationTimeStamp == expected else {
                    throw ArchiveError.damaged
                }
            }
            if sample.isSyncSample {
                if state.index > target { return false }
                state.first = state.index
                state.samples.removeAll(keepingCapacity: true)
            }
            guard state.samples.count < 60 else { throw ArchiveError.damaged }
            state.samples.append(sample)
            state.index += 1
            return true
        }
        guard result.hasVideoTrack else { throw ArchiveError.damaged }
        if let error = result.readError {
            // A torn tail may follow a completely decodable target.
            guard result.value.index > target, !Task.isCancelled else { throw error }
        }
        guard result.value.samples.first?.isSyncSample == true, result.value.index > target else {
            throw ArchiveError.damaged
        }
        return (result.value.first, result.value.samples)
    }
}

typealias DecoderFactory = @Sendable (CMVideoFormatDescription) throws -> any SampleDecoding

protocol SampleDecoding {
    nonisolated(nonsending) func decode(_ group: ArraySlice<EncodedSample>) async throws -> CVReadOnlyPixelBuffer
    nonisolated(nonsending) func decodeStream(
        _ group: ArraySlice<EncodedSample>, emitOffsets: Set<Int>,
        onFrame: @escaping @Sendable (Int, CVReadOnlyPixelBuffer) -> Void
    ) async throws
}

extension SampleDecoding {
    nonisolated(nonsending) func decodeStream(
        _ group: ArraySlice<EncodedSample>, emitOffsets: Set<Int>,
        onFrame: @escaping @Sendable (Int, CVReadOnlyPixelBuffer) -> Void
    ) async throws {
        for offset in emitOffsets.sorted() {
            let end = group.startIndex + offset
            guard end < group.endIndex else { continue }
            let pixels = try await decode(group[group.startIndex...end])
            onFrame(offset, pixels)
        }
    }
}

final class DecodeSession: SampleDecoding {
    let session: VTDecompressionSession

    init(format: CMVideoFormatDescription) throws {
        var created: VTDecompressionSession?
        let attributes =
            [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ] as CFDictionary
        try VideoError.check(
            VTDecompressionSessionCreate(
                allocator: nil, formatDescription: format, decoderSpecification: nil,
                imageBufferAttributes: attributes, decompressionSessionOut: &created))
        guard let created else { throw VideoError.missingSample }
        session = created
    }

    deinit {
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        VTDecompressionSessionInvalidate(session)
    }

    nonisolated(nonsending) func decode(_ group: ArraySlice<EncodedSample>) async throws -> CVReadOnlyPixelBuffer {
        let (stream, output) = AsyncThrowingStream<CVReadOnlyPixelBuffer, Error>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        defer { output.finish() }
        for index in group.indices {
            try Task.checkCancellation()
            let target = index == group.endIndex - 1
            var flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
            if !target { flags.insert(._DoNotOutputFrame) }
            let status = group[index].withUnsafeSampleBuffer { sample in
                VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: flags, infoFlagsOut: nil) {
                    status, _, buffer, _, _ in
                    guard status == noErr else {
                        output.finish(throwing: VideoError.status(status))
                        return
                    }
                    guard target else { return }
                    guard let buffer else {
                        output.finish(throwing: VideoError.missingSample)
                        return
                    }
                    // The decoder retains its pool reference but does not mutate a handed-out image.
                    // SAFETY: This callback is the sole adopter and publishes a read-only reference.
                    nonisolated(unsafe) let owned = buffer
                    output.yield(CVReadOnlyPixelBuffer(unsafeBuffer: owned))
                    output.finish()
                }
            }
            try VideoError.check(status)
        }
        for try await pixels in stream { return pixels }
        try Task.checkCancellation()
        throw VideoError.missingSample
    }

    nonisolated(nonsending) func decodeStream(
        _ group: ArraySlice<EncodedSample>, emitOffsets: Set<Int>,
        onFrame: @escaping @Sendable (Int, CVReadOnlyPixelBuffer) -> Void
    ) async throws {
        let base = group.startIndex
        let firstError = Mutex<Error?>(nil)
        for index in group.indices {
            try Task.checkCancellation()
            let offset = index - base
            let emit = emitOffsets.contains(offset)
            var flags: VTDecodeFrameFlags = []
            if !emit { flags.insert(._DoNotOutputFrame) }
            let status = group[index].withUnsafeSampleBuffer { sample in
                VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: flags, infoFlagsOut: nil) {
                    status, _, buffer, _, _ in
                    guard status == noErr else {
                        firstError.withLock { if $0 == nil { $0 = VideoError.status(status) } }
                        return
                    }
                    guard emit, let buffer else { return }
                    // SAFETY: Synchronous decode delivers this unique read-only buffer in frame order.
                    nonisolated(unsafe) let owned = buffer
                    onFrame(offset, CVReadOnlyPixelBuffer(unsafeBuffer: owned))
                }
            }
            try VideoError.check(status)
            if let err = firstError.withLock({ $0 }) { throw err }
        }
    }
}
