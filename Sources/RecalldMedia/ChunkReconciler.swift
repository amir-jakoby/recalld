import AVFoundation
import CoreMedia
import Foundation
import GRDB
import RecalldCore
import VideoToolbox

/// Run before starting any producer. Never infer the number of frames from
/// duration, nominal rate or a fragment header. Preserve already published text.
public struct ChunkReconciler: Sendable {
    private let store: DatabaseStore
    private let makeDecoder: DecoderFactory

    public init(store: DatabaseStore) {
        self.store = store
        makeDecoder = { try DecodeSession(format: $0) }
    }

    init(store: DatabaseStore, makeDecoder: @escaping DecoderFactory) {
        self.store = store
        self.makeDecoder = makeDecoder
    }

    private struct Chunk: Sendable {
        let id: Int64
        let path: String
        let start: Int64
        let movie: Bool
    }

    @discardableResult
    public func reconcile(nowMS: Int64 = Timestamp.now) async throws -> Int {
        guard let thumbs = store.thumbs else { throw ArchiveError.denied }
        let open = try await store.pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT id,file_rel_path,started_at_ms,kind FROM media_chunks WHERE status='open' ORDER BY id
                    """
            ).map { row in
                Chunk(
                    id: row["id"], path: row["file_rel_path"], start: row["started_at_ms"],
                    movie: row["kind"] as String == "hevc_mov")
            }
        }
        var deferred: (any Error)?
        for chunk in open {
            try Task.checkCancellation()
            let file = try store.paths.mediaFile(chunk.path)
            let bytes: Int
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
                guard let size = (attrs[.size] as? NSNumber)?.intValue else {
                    throw ArchiveError.unavailable
                }
                bytes = size
            } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                bytes = 0
            } catch {
                deferred = error
                continue
            }
            let pts: [Int64]
            if bytes == 0 {
                pts = []
            } else if chunk.movie {
                do {
                    pts = try await decodedPrefix(file)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Decoder setup failed. Leave the file and every reference intact for a later retry.
                    deferred = error
                    continue
                }
            } else {
                pts = (try? StillStore().image(at: file)) == nil ? [] : [0]
            }
            try Task.checkCancellation()
            try commit(chunk, pts: pts, bytes: bytes, thumbs: thumbs, nowMS: nowMS)
        }
        try backfillZeroByteSizes()
        if let deferred { throw deferred }
        return open.count
    }

    /// Repair finalized/recovered chunks whose `byte_size` was recorded as 0 by cached URL metadata.
    private func backfillZeroByteSizes() throws {
        let rows = try store.pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT id,file_rel_path FROM media_chunks
                    WHERE status IN ('finalized','recovered') AND byte_size=0
                    """)
        }
        guard !rows.isEmpty else { return }
        var updates: [(Int64, Int64)] = []
        for row in rows {
            let id: Int64 = row["id"]
            let path: String = row["file_rel_path"]
            guard let file = try? store.paths.mediaFile(path),
                let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?
                    .int64Value, size > 0
            else { continue }
            updates.append((id, size))
        }
        guard !updates.isEmpty else { return }
        try store.pool.write { db in
            for (id, size) in updates {
                try db.execute(
                    sql: "UPDATE media_chunks SET byte_size=? WHERE id=? AND byte_size=0",
                    arguments: [size, id])
            }
        }
    }

    private func decodedPrefix(_ file: URL) async throws -> [Int64] {
        let asset = AVURLAsset(url: file)
        var times: [Int64] = []
        do {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [] }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let provider = reader.outputProvider(for: output)
            try reader.start()
            defer { reader.cancelReading() }
            var decoder: (any SampleDecoding)?
            while let sample = try await provider.next() {
                try Task.checkCancellation()
                guard sample.contentType == .dataBuffer else { continue }
                if decoder == nil {
                    guard sample.isSyncSample, let format = sample.formatDescription else { break }
                    decoder = try makeDecoder(format)
                }
                guard let decoder else { break }
                let pts = sample.presentationTimeStamp
                guard pts.isNumeric else { break }
                let ns = pts.convertScale(1_000_000_000, method: .default).value
                guard ns > (times.last ?? -1) else { break }
                _ = try await decoder.decode([sample][...])
                times.append(ns)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch VideoError.status(kVTVideoDecoderBadDataErr), VideoError.missingSample {
            // The prefix preceding this sample was independently decoded.
        } catch let error as VideoError {
            throw error
        } catch {
            // A torn moov/mdat is a file error. Never discard data on permission or service failures.
            let ns = error as NSError
            guard ns.domain == AVFoundationErrorDomain,
                [AVError.fileFormatNotRecognized, .fileFailedToParse, .invalidSourceMedia, .decodeFailed]
                    .contains(AVError.Code(rawValue: ns.code))
            else { throw error }
        }
        return times
    }

    private func commit(_ chunk: Chunk, pts: [Int64], bytes: Int, thumbs: ThumbsStore, nowMS: Int64) throws {
        try store.pool.write { db in
            let frames = try Row.fetchAll(
                db,
                sql: """
                    SELECT id,frame_index,pts_ns,captured_at_ms FROM frames
                    WHERE media_chunk_id=? ORDER BY frame_index,id
                    """, arguments: [chunk.id])
            var count = 0
            for (i, frame) in frames.enumerated() {
                guard pts.indices.contains(i), frame["frame_index"] as Int? == i,
                    frame["pts_ns"] as Int64? == pts[i]
                else { break }
                count += 1
            }
            let lastID: Int64 = count == 0 ? 0 : frames[count - 1]["id"]
            let end = max(chunk.start, count == 0 ? chunk.start : frames[count - 1]["captured_at_ms"] as Int64)
            let gap: Int64 = count < frames.count ? frames[count]["captured_at_ms"] : end
            let thumbBytes = try thumbs.queue.write { cache in
                repeat {
                    try cache.execute(
                        sql: """
                            DELETE FROM thumbnails WHERE frame_id IN
                              (SELECT frame_id FROM thumbnails WHERE chunk_id=? AND frame_id>? LIMIT 2000)
                            """, arguments: [chunk.id, lastID])
                } while cache.changesCount == 2000
                return try Int64.fetchOne(
                    cache,
                    sql: """
                        SELECT coalesce(sum(length(jpeg_blob)),0) FROM thumbnails WHERE chunk_id=?
                        """, arguments: [chunk.id]) ?? 0
            }
            try db.execute(
                sql: """
                    UPDATE frames SET media_chunk_id=NULL,frame_index=NULL,pts_ns=NULL,is_keyframe=0,
                      preceding_sync_idx=NULL,ocr_status=CASE WHEN ocr_status='pending' THEN 'skipped' ELSE ocr_status END
                    WHERE media_chunk_id=? AND id>?
                    """, arguments: [chunk.id, lastID])
            try db.execute(
                sql: """
                    UPDATE media_chunks SET status=?,frame_count=?,ended_at_ms=?,byte_size=?,thumb_byte_size=?,pruned_at_ms=?
                    WHERE id=? AND status='open'
                    """,
                arguments: [
                    bytes == 0 ? "pruned" : "recovered", count, end, bytes, thumbBytes,
                    bytes == 0 ? nowMS : nil, chunk.id,
                ])
            guard db.changesCount == 1 else { throw ArchiveError.damaged }
            try db.execute(
                sql: """
                    INSERT INTO capture_gaps(started_at_ms,ended_at_ms,pipeline,reason)
                    VALUES(?,?,'visual','crash_recovered')
                    """, arguments: [gap, max(gap, nowMS)])
        }
    }
}
