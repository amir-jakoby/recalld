import AVFAudio
import AudioToolbox
import Foundation
import GRDB
import RecalldCore

/// Reconcile before any writer opens a new audio file. The non-fragmented
/// AAC container may have no complete packets at all after a crash.
struct AudioRecovery {
    let store: DatabaseStore

    func reconcile(now: Int64) throws {
        guard store.thumbs != nil else { throw ArchiveError.denied }
        let rows = try store.pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT id,started_at_ms,file_rel_path FROM audio_segments WHERE status='open' ORDER BY id
                    """)
        }
        var deferred: (any Error)?
        for row in rows {
            let id: Int64 = row["id"]
            let start: Int64 = row["started_at_ms"]
            let url = try store.paths.mediaFile(row["file_rel_path"], audio: true)
            var bytes = 0
            var frames: Int64 = 0
            var rate: Int64 = 1
            do {
                guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                    throw ArchiveError.unavailable
                }
                bytes = size
                if bytes > 0 {
                    let file = try AVAudioFile(forReading: url)
                    guard (8_000...192_000).contains(file.processingFormat.sampleRate)
                    else { throw ArchiveError.damaged }
                    rate = Int64(file.processingFormat.sampleRate.rounded())
                    while true {
                        let buffer = try file.read(frameCount: 8192)
                        if buffer.frameLength == 0 { break }
                        frames += Int64(buffer.frameLength)
                    }
                }
            } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                bytes = 0
            } catch {
                let code = (error as NSError).code
                guard
                    [kAudioFileEndOfFileError, kAudioFileInvalidFileError, kAudioFileUnsupportedFileTypeError]
                        .contains(OSStatus(clamping: code))
                else {
                    // Leave permission and decoder failures open for a later retry.
                    deferred = error
                    continue
                }
            }
            let end = start + frames * 1000 / rate
            let playable = bytes > 0 && frames > 0
            try store.pool.write { db in
                try db.execute(
                    sql: """
                        UPDATE audio_segments SET status=?,ended_at_ms=?,byte_size=?,asr_status=?
                        WHERE id=? AND status='open'
                        """,
                    arguments: [playable ? "recovered" : "evicting", end, bytes, playable ? "pending" : "skipped", id])
                try db.execute(
                    sql: """
                        UPDATE transcript_chunks SET audio_segment_id=NULL WHERE audio_segment_id=? AND ended_at_ms>?
                        """, arguments: [id, end])
                try db.execute(
                    sql: """
                        INSERT INTO capture_gaps(started_at_ms,ended_at_ms,pipeline,reason)
                        VALUES(?,?,'audio','crash_recovered')
                        """, arguments: [end, max(now, end)])
            }
        }
        try store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE meetings SET ended_at_ms=max(started_at_ms,coalesce(
                        (SELECT max(ended_at_ms) FROM audio_segments WHERE meeting_id=meetings.id),
                        (SELECT heartbeat_at_ms FROM runtime_status WHERE singleton_id=1),?)),
                        end_reason='interrupted'
                    WHERE ended_at_ms IS NULL
                    """, arguments: [now])
        }
        MeetingEventSignal.announceLatest(store)
        if let deferred { throw deferred }
    }
}
