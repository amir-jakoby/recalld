import Foundation
import GRDB
import RecalldCore

public enum CaptureEvent: Sendable, Codable {
    case frame(frame: Frame, heic: Data? = nil)
    // Index into the input stream's frames. Allows out-of-order extraction and excluded frames.
    case observation(frame: Int, value: Observation)
    case meeting(start: Int64, end: Int64, title: String, bundle: String)
    case audio(chunk: AudioChunk)
    case transcript(value: Transcript)
}

public struct ReplayDriver: Sendable {
    public let store: DatabaseStore
    public init(store: DatabaseStore) { self.store = store }

    @discardableResult
    public func ingest(_ events: [CaptureEvent]) throws -> [Int64] {
        var created: [URL] = []
        var committed = false
        defer {
            if !committed {
                for url in created { try? FileManager.default.removeItem(at: url) }
            }
        }
        let ids = try store.pool.write { db in
            var frames: [Int64?] = []
            var meeting: Int64?
            var audio: Int64?
            var cursor = SegmentCursor()
            let exclusions = try CaptureExclusions.load(db)
            for event in events {
                switch event {
                case .frame(let frame, let data):
                    if exclusions.excludes(bundle: frame.bundle, title: frame.title) {
                        frames.append(nil)
                        cursor = SegmentCursor()
                        continue
                    }
                    let display = frame.display
                    let displayID = try ArchiveIngest.displayID(db, frame: frame)
                    let segment = try cursor.record(db, frame: frame)
                    var chunk: Int64?
                    if var path = frame.still {
                        if data != nil,
                            try Bool.fetchOne(
                                db, sql: "SELECT EXISTS(SELECT 1 FROM media_chunks WHERE file_rel_path=?)",
                                arguments: [path]) == true
                        {
                            let next =
                                try Int64.fetchOne(db, sql: "SELECT coalesce(max(id),0)+1 FROM media_chunks") ?? 1
                            path = "replay-\(next).heic"
                        }
                        let file = try store.paths.mediaFile(path)
                        if let data {
                            try data.write(to: file, options: .withoutOverwriting)
                            created.append(file)
                            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                        }
                        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
                        try db.execute(
                            sql: """
                                INSERT INTO media_chunks(kind,display_id,file_rel_path,status,codec,timescale,quality,gop_length,
                                  pixel_width,pixel_height,started_at_ms,ended_at_ms,frame_count,byte_size)
                                VALUES('heic_still',?,?,'finalized','heic',1,0.8,1,?,?,?,?,1,?)
                                """,
                            arguments: [
                                displayID, path, display.width, display.height, frame.timeMS, frame.timeMS, size,
                            ])
                        chunk = db.lastInsertedRowID
                    }
                    try db.execute(
                        sql: """
                            INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,frame_index,
                                pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor,ocr_status)
                            VALUES(?,?,?,?,?,0,0,1,0,?,?,?,'skipped')
                            """,
                        arguments: [
                            frame.timeMS, frame.monotonicNS, segment, displayID, chunk, display.width, display.height,
                            display.scale,
                        ])
                    frames.append(db.lastInsertedRowID)
                case .observation(let index, let value):
                    guard frames.indices.contains(index) else { throw ArchiveError.invalid }
                    if let id = frames[index] { try ArchiveIngest.publish(db, frameID: id, observation: value) }
                case .meeting(let start, let end, let title, let bundle):
                    audio = nil
                    meeting = nil
                    if exclusions.excludes(bundle: bundle, title: title) { continue }
                    try db.execute(
                        sql: "INSERT INTO meetings(started_at_ms,ended_at_ms,title,source_bundle_id) VALUES(?,?,?,?)",
                        arguments: [start, end, title, bundle])
                    meeting = db.lastInsertedRowID
                case .audio(let chunk):
                    guard let meeting else { continue }
                    let path = try store.paths.mediaFile(chunk.path, audio: true)
                    let bytes = try? path.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    try db.execute(
                        sql: """
                            INSERT INTO audio_segments(meeting_id,channel,file_rel_path,status,sample_rate_hz,
                                started_at_ms,ended_at_ms,monotonic_start_ns,byte_size,asr_status)
                            VALUES(?,?,?,?,48000,?,?,0,?,'done')
                            """,
                        arguments: [
                            meeting, chunk.channel, chunk.path, bytes == nil ? "pruned" : "finalized",
                            chunk.startMS, chunk.endMS, bytes ?? 0,
                        ])
                    audio = db.lastInsertedRowID
                case .transcript(let value):
                    guard meeting != nil else { continue }
                    guard let audio else { throw ArchiveError.invalid }
                    let engine = value.language == "en" ? "whisperkit_en_turbo" : "whisperkit_ivrit_turbo"
                    try db.execute(
                        sql: """
                            INSERT INTO transcript_chunks(meeting_id,audio_segment_id,started_at_ms,ended_at_ms,published_seq,
                                channel,speaker_label,language,engine,text,word_timings_blob)
                            SELECT meeting_id,id,started_at_ms,ended_at_ms,?,channel,?,?,?,?,? FROM audio_segments WHERE id=?
                            """,
                        arguments: [
                            try ArchiveIngest.nextSequence(db), value.speaker, value.language, engine, value.text,
                            value.wordTimings,
                            audio,
                        ])
                }
            }
            return frames.compactMap { $0 }
        }
        committed = true
        return ids
    }

    public func publish(frameID: Int64, _ observation: Observation) throws {
        try store.pool.write { try ArchiveIngest.publish($0, frameID: frameID, observation: observation) }
    }
}
