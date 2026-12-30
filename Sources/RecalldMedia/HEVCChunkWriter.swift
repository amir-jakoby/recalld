import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import GRDB
import RecalldCore

public struct WrittenFrame: Sendable {
    public let id: Int64
    public let chunkID: Int64
    public let file: URL
    public let frameIndex: Int
    public let ptsNS: Int64
    public let isKeyframe: Bool
    public let thumbnailFailed: Bool
    public var isMovie: Bool { file.pathExtension == "mov" }
}

protocol PictureEncoding {
    func encode(_ pixels: CVReadOnlyPixelBuffer, pts: CMTime, forceKeyFrame: Bool) throws -> EncodedSample
}
extension HEVCEncoder: PictureEncoding {}

/// One serial writer per active display. Elapsed time determines PTS and chunk
/// rotation. Wall time anchors the archive and may step in either direction.
public actor HEVCChunkWriter {
    public static let idleNS: Int64 = 30_000_000_000
    public static let chunkNS: Int64 = 900_000_000_000
    static let timescale: Int32 = 1_000_000
    private let store: DatabaseStore
    private let gate = OperationGate()
    private let createEncoder: @Sendable (Int, Int) throws -> any PictureEncoding
    private let thumbnailScaler = ThumbnailScaler()
    private var cursor = SegmentCursor()
    private var backgroundCursor = SegmentCursor()
    private var lastCaptureNS: Int64?
    private var movie: Movie?
    private var retryAfter: Int64?
    public private(set) var hardwareAvailable: Bool?

    public init(store: DatabaseStore) {
        self.store = store
        createEncoder = { try HEVCEncoder(width: $0, height: $1) }
    }

    init(store: DatabaseStore, createEncoder: @escaping @Sendable (Int, Int) throws -> any PictureEncoding) {
        self.store = store
        self.createEncoder = createEncoder
    }

    public func append(
        frame: Frame, pixels: CVReadOnlyPixelBuffer, displayID: UInt32 = 0, hebrewHint: Bool = false
    ) async throws -> WrittenFrame {
        await gate.enter()
        defer { gate.leave() }
        try Task.checkCancellation()
        guard store.thumbs != nil else { throw ArchiveError.denied }
        guard frame.monotonicNS >= 0, frame.display.width == pixels.size.width,
            frame.display.height == pixels.size.height, frame.display.scale > 0
        else { throw ArchiveError.invalid }
        let exclusions = try CaptureExclusions(store: store)
        guard !exclusions.excludes(bundle: frame.bundle, title: frame.title) else {
            cursor = SegmentCursor()
            throw ArchiveError.denied
        }
        if let lastCaptureNS, frame.monotonicNS - lastCaptureNS >= Self.idleNS {
            try await endSegment()
        } else if let movie, Self.shouldRotate(first: movie.first, last: movie.last, before: frame) {
            try await closeMovie()
        }
        if let retryAfter, frame.monotonicNS < retryAfter {
            return try writeStill(frame, pixels: pixels, displayID: displayID, hebrewHint: hebrewHint)
        }
        let encoder: any PictureEncoding
        let sample: EncodedSample
        do {
            encoder = try movie?.encoder ?? createEncoder(pixels.size.width, pixels.size.height)
            let elapsed = frame.monotonicNS - (movie?.first.monotonicNS ?? frame.monotonicNS)
            let previous = movie?.last
            let force = previous == nil || previous?.bundle != frame.bundle || previous?.window != frame.window
            let pts = CMTime(value: elapsed / 1000, timescale: Self.timescale)
            sample = try encoder.encode(pixels, pts: pts, forceKeyFrame: force)
            guard sample.presentationTimeStamp == pts, movie != nil || sample.isSyncSample else {
                throw VideoError.missingSample
            }
        } catch {
            hardwareAvailable = false
            retryAfter = frame.monotonicNS + Self.idleNS
            try await closeMovie()
            return try writeStill(frame, pixels: pixels, displayID: displayID, hebrewHint: hebrewHint)
        }
        hardwareAvailable = true
        retryAfter = nil
        if movie == nil {
            let handle = try openChunk(frame, displayID: displayID, codec: "hevc")
            do {
                movie = try Movie(handle: handle, first: frame, encoder: encoder, sample: sample)
            } catch {
                try abandonEmpty(handle)
                throw error
            }
        }
        guard let movie else { throw ArchiveError.unavailable }
        do {
            try await movie.receiver.append(sample)
            let ns = sample.presentationTimeStamp.convertScale(1_000_000_000, method: .default).value
            let sync = sample.isSyncSample
            let preceding = sync ? movie.count : movie.lastSync
            let receipt = try record(
                frame, pixels: pixels, handle: movie.handle, index: movie.count, ptsNS: ns,
                sync: sync, preceding: preceding, sealed: false, hebrewHint: hebrewHint)
            movie.count += 1
            movie.lastSync = preceding
            movie.last = frame
            movie.lastPTS = sample.presentationTimeStamp
            return receipt
        } catch {
            // Never append another sample to an index whose previous transaction failed.
            self.movie = nil
            movie.receiver.finish()
            await movie.writer.finishWriting()
            // Keep the open row for a decoder-verified recovery at startup.
            throw error
        }
    }

    /// Records a standalone HEIC snapshot for an occluded/background call or watched window without
    /// interrupting the foreground display's active movie chunk or segment cursor.
    public func appendBackgroundStill(
        frame: Frame, image: CGImage, displayID: UInt32 = 0, hebrewHint: Bool = false,
        kind: String = "call_window", watchedWindowID: Int64? = nil,
        slideChangeScore: Double = 0, isSlideKeyframe: Bool = false
    ) async throws -> WrittenFrame {
        await gate.enter()
        defer { gate.leave() }
        try Task.checkCancellation()
        guard store.thumbs != nil else { throw ArchiveError.denied }
        let exclusions = try CaptureExclusions(store: store)
        guard !exclusions.excludes(bundle: frame.bundle, title: frame.title) else {
            throw ArchiveError.denied
        }
        let stillStore = StillStore()
        let encoded: (codec: String, bytes: Data)
        if let data = try? stillStore.encode(image, type: "public.heic", quality: 0.78) {
            encoded = ("heic", data)
        } else {
            encoded = ("png", try stillStore.encode(image, type: "public.png", quality: 1))
        }
        let handle = try openChunk(frame, displayID: displayID, codec: encoded.codec)
        do {
            try encoded.bytes.write(to: handle.url, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: handle.url.path)
            let size = Self.uncachedFileSize(handle.url)
            let initialCursor = backgroundCursor
            let bgKind = kind == "watched_window" ? "watched_window" : "call_window"
            let (id, proposed): (Int64, SegmentCursor) = try await store.pool.write { db in
                var nextCursor = initialCursor
                let segment = try nextCursor.record(db, frame: frame)
                try db.execute(
                    sql: """
                        INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,
                            frame_index,pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,
                            scale_factor,ocr_status,hebrew_hint,capture_kind)
                        VALUES(?,?,?,?,?,0,0,1,0,?,?,?,'pending',?,'call_window')
                        """,
                    arguments: [
                        frame.timeMS, frame.monotonicNS, segment, handle.display, handle.id,
                        frame.display.width, frame.display.height, frame.display.scale, hebrewHint,
                    ])
                let id = db.lastInsertedRowID
                try db.execute(
                    sql: """
                        INSERT INTO background_captures(frame_id, kind, watched_window_id, slide_change_score, is_slide_keyframe)
                        VALUES(?, ?, ?, ?, ?)
                        """,
                    arguments: [id, bgKind, watchedWindowID, slideChangeScore, isSlideKeyframe ? 1 : 0])
                try db.execute(
                    sql: """
                        UPDATE media_chunks SET frame_count=1,ended_at_ms=max(started_at_ms,?),
                            byte_size=?,status='finalized'
                        WHERE id=? AND status='open'
                        """, arguments: [frame.timeMS, size, handle.id])
                guard db.changesCount == 1 else { throw ArchiveError.damaged }
                return (id, nextCursor)
            }
            backgroundCursor = proposed
            var thumbnailFailed = false
            if let thumbs = store.thumbs {
                do {
                    try ThumbnailWriter(storage: thumbs).save(image, frameID: id, chunkID: handle.id)
                } catch {
                    thumbnailFailed = true
                }
            }
            return WrittenFrame(
                id: id, chunkID: handle.id, file: handle.url, frameIndex: 0, ptsNS: 0,
                isKeyframe: true, thumbnailFailed: thumbnailFailed)
        } catch {
            try abandonEmpty(handle)
            throw error
        }
    }

    public func sealIfIdle(nowNS: Int64) async throws {
        await gate.enter()
        defer { gate.leave() }
        guard let lastCaptureNS, nowNS >= lastCaptureNS, nowNS - lastCaptureNS >= Self.idleNS else { return }
        try await endSegment()
    }

    public func seal() async throws {
        await gate.enter()
        defer { gate.leave() }
        try await endSegment()
    }

    /// A deletion may split or remove either open visit. No later capture may
    /// append to an old segment ID, including the separate watched-window cursor.
    package func sealForScreenRemoval() async throws {
        await gate.enter()
        defer { gate.leave() }
        backgroundCursor = SegmentCursor()
        try await endSegment()
    }

    private func endSegment() async throws {
        cursor = SegmentCursor()
        lastCaptureNS = nil
        try await closeMovie()
    }

    static func shouldRotate(first: Frame, last: Frame, before frame: Frame) -> Bool {
        frame.display.uuid != first.display.uuid || frame.display.width != first.display.width
            || frame.display.height != first.display.height
            || frame.monotonicNS - first.monotonicNS >= chunkNS
            || frame.monotonicNS - last.monotonicNS < 1000
    }

    private static func uncachedFileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    private func closeMovie() async throws {
        guard let movie else { return }
        self.movie = nil
        movie.receiver.finish()
        movie.writer.endSession(atSourceTime: movie.lastPTS + CMTime(value: 1, timescale: 1))
        await movie.writer.finishWriting()
        guard movie.writer.status == .completed else { throw ArchiveError.damaged }
        let size = Self.uncachedFileSize(movie.handle.url)
        let chunkID = movie.handle.id
        try await store.pool.write { db in
            try db.execute(
                sql: "UPDATE media_chunks SET status='finalized',byte_size=? WHERE id=? AND status='open'",
                arguments: [size, chunkID])
        }
    }

    private func openChunk(_ frame: Frame, displayID: UInt32, codec: String) throws -> ChunkHandle {
        let isMovie = codec == "hevc"
        let path = UUID().uuidString + "." + (isMovie ? "mov" : codec)
        let url = try store.paths.mediaFile(path)
        return try store.pool.write { db in
            let display = try ArchiveIngest.displayID(db, frame: frame, cgID: displayID)
            try db.execute(
                sql: """
                    INSERT INTO media_chunks(kind,display_id,file_rel_path,status,codec,timescale,quality,gop_length,
                        pixel_width,pixel_height,started_at_ms)
                    VALUES(?,?,?,'open',?,?,?,?,?,?,?)
                    """,
                arguments: [
                    isMovie ? "hevc_mov" : "heic_still", display, path, codec,
                    isMovie ? Self.timescale : 1, isMovie ? HEVCEncoder.quality : (codec == "png" ? 1.0 : 0.8),
                    isMovie ? HEVCEncoder.gop : 1, frame.display.width, frame.display.height, frame.timeMS,
                ])
            return ChunkHandle(id: db.lastInsertedRowID, display: display, url: url)
        }
    }

    private func abandonEmpty(_ handle: ChunkHandle) throws {
        try store.pool.write { db in
            try db.execute(sql: "DELETE FROM media_chunks WHERE id=? AND frame_count=0", arguments: [handle.id])
        }
        try? FileManager.default.removeItem(at: handle.url)
    }

    private func writeStill(_ frame: Frame, pixels: CVReadOnlyPixelBuffer, displayID: UInt32, hebrewHint: Bool) throws
        -> WrittenFrame
    {
        let image = try pixels.cgImage()
        let store = StillStore()
        // ImageIO's HEIC encoder can depend on the same unavailable VT service.
        // Keep the real codec and file extension when lossless compression is needed.
        let encoded: (codec: String, bytes: Data)
        if let data = try? store.encode(image, type: "public.heic", quality: 0.8) {
            encoded = ("heic", data)
        } else {
            encoded = ("png", try store.encode(image, type: "public.png", quality: 1))
        }
        let handle = try openChunk(frame, displayID: displayID, codec: encoded.codec)
        do {
            try encoded.bytes.write(to: handle.url, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: handle.url.path)
            return try record(
                frame, pixels: pixels, handle: handle, index: 0, ptsNS: 0,
                sync: true, preceding: 0, sealed: true, hebrewHint: hebrewHint)
        } catch {
            try abandonEmpty(handle)
            throw error
        }
    }

    private func record(
        _ frame: Frame, pixels: CVReadOnlyPixelBuffer, handle: ChunkHandle,
        index: Int, ptsNS: Int64, sync: Bool, preceding: Int, sealed: Bool, hebrewHint: Bool
    ) throws -> WrittenFrame {
        let size = Self.uncachedFileSize(handle.url)
        var proposed = cursor
        let id = try store.pool.write { db in
            let segment = try proposed.record(db, frame: frame)
            try db.execute(
                sql: """
                    INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,frame_index,
                        pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor,ocr_status,hebrew_hint)
                    VALUES(?,?,?,?,?,?,?,?,?,?,?,?,'pending',?)
                    """,
                arguments: [
                    frame.timeMS, frame.monotonicNS, segment, handle.display, handle.id, index, ptsNS, sync,
                    preceding, frame.display.width, frame.display.height, frame.display.scale, hebrewHint,
                ])
            let id = db.lastInsertedRowID
            try db.execute(
                sql: """
                    UPDATE media_chunks SET frame_count=?,ended_at_ms=max(started_at_ms,?),byte_size=?,status=?
                    WHERE id=? AND status='open'
                    """, arguments: [index + 1, frame.timeMS, size, sealed ? "finalized" : "open", handle.id])
            guard db.changesCount == 1 else { throw ArchiveError.damaged }
            return id
        }
        cursor = proposed
        lastCaptureNS = frame.monotonicNS
        var thumbnailFailed = false
        if sync, let thumbs = store.thumbs {
            do {
                try ThumbnailWriter(storage: thumbs).save(
                    pixels, scaler: thumbnailScaler, frameID: id, chunkID: handle.id)
            } catch {
                // The independently recoverable thumbnail cache cannot invalidate a committed frame.
                thumbnailFailed = true
            }
        }
        return WrittenFrame(
            id: id, chunkID: handle.id, file: handle.url, frameIndex: index, ptsNS: ptsNS,
            isKeyframe: sync, thumbnailFailed: thumbnailFailed)
    }
}

private struct ChunkHandle: Sendable {
    let id: Int64
    let display: Int64
    let url: URL
}

private final class Movie {
    let handle: ChunkHandle
    let first: Frame
    let encoder: any PictureEncoding
    let writer: AVAssetWriter
    let receiver: AVAssetWriterInput.SampleBufferReceiver
    var count = 0
    var last: Frame
    var lastPTS = CMTime.zero
    var lastSync = 0

    init(handle: ChunkHandle, first: Frame, encoder: any PictureEncoding, sample: EncodedSample) throws {
        self.handle = handle
        self.first = first
        last = first
        self.encoder = encoder
        writer = try AVAssetWriter(url: handle.url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(value: 10, timescale: 1)
        let input = AVAssetWriterInput(
            mediaType: .video, outputSettings: nil, sourceFormatHint: sample.formatDescription)
        input.mediaTimeScale = HEVCChunkWriter.timescale
        receiver = writer.inputReceiver(for: input)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: handle.url.path)
    }

}
