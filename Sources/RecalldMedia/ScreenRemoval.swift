import Foundation
import GRDB
import RecalldCore

/// A short-lived, app-only plan. The confirmation binds the exact frame set in
/// one archive, never a live predicate that can silently grow while a sheet is up.
package struct ScreenRemoval: Sendable {
    package enum Outcome: Sendable { case complete, cleanupPending }
    package let range: Range<Int64>
    package var frameCount: Int { targets.count }
    package var watchedCount: Int { targets.lazy.filter(\.watched).count }
    package func belongs(to writer: DatabaseStore) -> Bool { store.pool === writer.pool }
    private let store: DatabaseStore
    private let targets: [Target]
    private let deadline: ContinuousClock.Instant

    private struct Target: Equatable, Sendable {
        let id: Int64
        let capturedAtMS: Int64
        let segment: Int64
        let chunk: Int64?
        let watched: Bool
    }

    private static func selected(_ db: Database, _ range: Range<Int64>) throws -> [Target] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT f.id, f.captured_at_ms, f.segment_id, f.media_chunk_id, f.capture_kind
                FROM frames f LEFT JOIN background_captures b ON b.frame_id=f.id
                WHERE f.captured_at_ms>=? AND f.captured_at_ms<?
                  AND (f.capture_kind='display' OR b.kind='watched_window')
                  AND coalesce(b.kind,'')!='call_window'
                ORDER BY f.captured_at_ms, f.id
                """, arguments: [range.lowerBound, range.upperBound]
        ).map {
            Target(
                id: $0["id"], capturedAtMS: $0["captured_at_ms"], segment: $0["segment_id"],
                chunk: $0["media_chunk_id"],
                watched: $0["capture_kind"] as String != "display")
        }
    }

    package static func preview(in store: DatabaseStore, range: Range<Int64>) async throws -> Self {
        guard store.thumbs != nil else { throw ArchiveError.denied }
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound - 1 <= Timestamp.now
        else { throw ArchiveError.invalid }
        let targets = try await store.pool.read { db in try selected(db, range) }
        return Self(range: range, store: store, targets: targets, deadline: .now + .seconds(120))
    }

    private struct Kept: Sendable, Equatable {
        let id: Int64
        let index: Int
        let pts: Int64
    }

    private struct Chunk: Sendable, Equatable {
        let id: Int64
        let file: String
        let pruned: Bool
        let survivors: [Kept]
    }

    private func chunks(_ db: Database) throws -> [Chunk] {
        guard try Self.selected(db, range) == targets else { throw ArchiveError.revisionChanged }
        let removed = Set(targets.map(\.id))
        return try Set(targets.compactMap(\.chunk)).sorted().map { id in
            guard
                let row = try Row.fetchOne(
                    db, sql: "SELECT status,kind,file_rel_path FROM media_chunks WHERE id=?", arguments: [id])
            else { throw ArchiveError.damaged }
            let status: String = row["status"]
            guard ["finalized", "recovered", "pruned"].contains(status) else { throw ArchiveError.pending }
            let rows = try Row.fetchAll(
                db, sql: "SELECT id,frame_index,pts_ns FROM frames WHERE media_chunk_id=? ORDER BY frame_index",
                arguments: [id])
            let kept = try rows.compactMap { frame -> Kept? in
                let frameID: Int64 = frame["id"]
                guard !removed.contains(frameID) else { return nil }
                if status == "pruned" { return Kept(id: frameID, index: -1, pts: 0) }
                guard row["kind"] as String == "hevc_mov",
                    let index: Int = frame["frame_index"], let pts: Int64 = frame["pts_ns"]
                else { throw ArchiveError.damaged }
                return Kept(id: frameID, index: index, pts: pts)
            }
            return Chunk(id: id, file: row["file_rel_path"], pruned: status == "pruned", survivors: kept)
        }
    }

    /// The only new files are for mixed chunks. Unaffected movies are never opened.
    private struct Edit: Sendable {
        let chunk: Chunk
        let prefix = UUID().uuidString
        var movie: String { prefix + ".mov" }
        func still(_ index: Int) -> String { "\(prefix)-\(index).png" }
        var mixed: Bool { !chunk.pruned && !chunk.survivors.isEmpty }
        var outputs: [String] { mixed ? [movie] + chunk.survivors.map { still($0.index) } : [] }
    }

    private struct Replacement: Sendable {
        let edit: Edit
        let positions: [Int: ScreenMovieEdit.Position]
        let sizes: [String: Int64]
    }

    private func stage(_ edit: Edit, makeDecoder: @escaping DecoderFactory) async throws -> Replacement {
        let paths = store.paths
        let file = try ScreenRemovalJournal.screenFile(edit.chunk.file, paths: paths)
        guard edit.mixed else { return Replacement(edit: edit, positions: [:], sizes: [:]) }
        var keeping: [Int: Int64] = [:]
        for sample in edit.chunk.survivors {
            guard keeping.updateValue(sample.pts, forKey: sample.index) == nil else { throw ArchiveError.damaged }
        }
        let positions = try await ScreenMovieEdit.rewrite(
            source: file, keeping: keeping, movie: paths.media.appending(path: edit.movie),
            still: { paths.media.appending(path: edit.still($0)) }, makeDecoder: makeDecoder)
        guard Set(positions.keys) == Set(keeping.keys) else { throw ArchiveError.damaged }
        let names = Set(positions.map { index, position in position.index < 0 ? edit.still(index) : edit.movie })
        var sizes: [String: Int64] = [:]
        for name in names {
            let output = try ScreenRemovalJournal.screenFile(name, paths: paths)
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            try handle.synchronize()
            let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
            guard let size = (attributes[.size] as? NSNumber)?.int64Value, size > 0 else { throw ArchiveError.damaged }
            sizes[name] = size
        }
        return Replacement(edit: edit, positions: positions, sizes: sizes)
    }

    @concurrent package func commit() async throws -> Outcome {
        try await commit(makeDecoder: { try DecodeSession(format: $0) })
    }

    func commit(makeDecoder: @escaping DecoderFactory) async throws -> Outcome {
        guard !targets.isEmpty else { throw ArchiveError.missing }
        guard ContinuousClock.now <= deadline else { throw ArchiveError.expired }
        let original = try await store.pool.read { try chunks($0) }
        let edits = original.map { Edit(chunk: $0) }
        let outputs = edits.flatMap(\.outputs)
        for name in outputs {
            guard !FileManager.default.fileExists(atPath: store.paths.media.appending(path: name).path)
            else { throw ArchiveError.damaged }
        }
        let journal = ScreenRemovalJournal(
            frameIDs: targets.map(\.id),
            originals: original.filter { !$0.pruned || $0.survivors.isEmpty }.map(\.file), outputs: outputs)
        try journal.reserve(in: store)
        do {
            var replacements: [Replacement] = []
            for edit in edits {
                try Task.checkCancellation()
                replacements.append(try await stage(edit, makeDecoder: makeDecoder))
            }
            try await store.pool.write { try journal.advance($0, from: "staging", to: "verified") }
            try publish(replacements, journal: journal)
        } catch {
            try? journal.finish(in: store)
            throw error
        }
        do {
            try journal.finish(in: store)
            return .complete
        } catch {
            return .cleanupPending
        }
    }

    private func publish(_ replacements: [Replacement], journal: ScreenRemovalJournal) throws {
        try store.pool.write { db in
            try Task.checkCancellation()
            guard try chunks(db) == replacements.map(\.edit.chunk) else { throw ArchiveError.revisionChanged }
            // Readers see all the original frames or all the replacements. A failure
            // here rolls the media references, index, segments and journal back together.
            try ScreenRemovalJournal.withSecureDelete(db) {
                try db.execute(
                    sql: """
                        INSERT INTO text_words_fts(text_words_fts,rank) VALUES ('secure-delete',1);
                        INSERT INTO text_literal_fts(text_literal_fts,rank) VALUES ('secure-delete',1);
                        """)
                for start in stride(from: 0, to: targets.count, by: 500) {
                    let ids = targets[start..<min(start + 500, targets.count)].map(\.id)
                    try db.execute(literal: "DELETE FROM frames WHERE id IN \(ids)")
                    guard db.changesCount == ids.count else { throw ArchiveError.revisionChanged }
                }
                for replacement in replacements { try replace(db, replacement) }
                for segment in Set(targets.map(\.segment)) { try repair(db, segment: segment) }
                try db.execute(
                    sql: """
                        INSERT INTO text_words_fts(text_words_fts,rank) VALUES ('secure-delete',0);
                        INSERT INTO text_literal_fts(text_literal_fts,rank) VALUES ('secure-delete',0);
                        """)
                if frameCount > watchedCount {
                    try db.execute(
                        sql: """
                            INSERT INTO capture_gaps(started_at_ms,ended_at_ms,pipeline,reason)
                            VALUES(?,?,'visual','screens_deleted')
                            """, arguments: [range.lowerBound, range.upperBound])
                }
                try journal.advance(db, from: "verified", to: "published")
            }
        }
    }

    private func replace(_ db: Database, _ result: Replacement) throws {
        let edit = result.edit
        let id = edit.chunk.id
        if !edit.chunk.survivors.isEmpty && edit.chunk.pruned {
            try db.execute(
                sql: """
                    UPDATE media_chunks SET (started_at_ms,ended_at_ms,frame_count)=
                        (SELECT min(captured_at_ms),max(captured_at_ms),count(*) FROM frames WHERE media_chunk_id=?)
                    WHERE id=?
                    """, arguments: [id, id])
            return
        }
        for retained in edit.chunk.survivors {
            guard let position = result.positions[retained.index] else { throw ArchiveError.damaged }
            if position.index < 0 {
                let file = edit.still(retained.index)
                guard let bytes = result.sizes[file] else { throw ArchiveError.damaged }
                try db.execute(
                    sql: """
                        INSERT INTO media_chunks(kind,display_id,file_rel_path,status,codec,timescale,quality,gop_length,
                            pixel_width,pixel_height,started_at_ms,ended_at_ms,frame_count,byte_size)
                        SELECT 'heic_still',display_id,?,'finalized','png',1,1,1,pixel_width,pixel_height,
                            captured_at_ms,captured_at_ms,1,? FROM frames WHERE id=? AND media_chunk_id=?
                        """, arguments: [file, bytes, retained.id, id])
                guard db.changesCount == 1 else { throw ArchiveError.damaged }
                try db.execute(
                    sql: """
                        UPDATE frames SET media_chunk_id=?,frame_index=0,pts_ns=0,is_keyframe=1,preceding_sync_idx=0
                        WHERE id=?
                        """, arguments: [db.lastInsertedRowID, retained.id])
            } else {
                try db.execute(
                    sql: "UPDATE frames SET frame_index=?,pts_ns=?,is_keyframe=?,preceding_sync_idx=? WHERE id=?",
                    arguments: [
                        position.index, position.ptsNS, position.index == position.sync, position.sync, retained.id,
                    ])
            }
        }
        if let bytes = result.sizes[edit.movie] {
            // Only sync samples have thumbnails. Recalculate the remaining charge
            // before the separate thumbnails database is cleaned at the WAL barrier.
            let kept = Set(edit.chunk.survivors.map(\.id))
            let charge =
                try store.thumbs?.queue.read { db in
                    try Row.fetchAll(
                        db, sql: "SELECT frame_id,length(jpeg_blob) FROM thumbnails WHERE chunk_id=?",
                        arguments: [id]
                    ).reduce(Int64(0)) { sum, row in
                        sum + (kept.contains(row[0]) ? row[1] as Int64 : 0)
                    }
                } ?? 0
            try db.execute(
                sql: """
                    UPDATE media_chunks SET file_rel_path=?,byte_size=?,thumb_byte_size=?,status='finalized',
                        (started_at_ms,ended_at_ms,frame_count)=
                        (SELECT min(captured_at_ms),max(captured_at_ms),count(*) FROM frames WHERE media_chunk_id=?)
                    WHERE id=?
                    """, arguments: [edit.movie, bytes, charge, id, id])
        } else {
            try db.execute(
                sql: "DELETE FROM media_chunks WHERE id=? AND NOT EXISTS (SELECT 1 FROM frames WHERE media_chunk_id=?)",
                arguments: [id, id])
            guard db.changesCount == 1 else { throw ArchiveError.damaged }
        }
    }

    /// A visual duplicate can lose its only indexed neighbor when a visit is
    /// split. Re-read one surviving anchor from its own pixels via the normal
    /// queue. Never copy a reading from a deleted frame or rescan the visit.
    private func requeueFirstDuplicate(_ db: Database, segment: Int64) throws {
        guard
            let first = try Row.fetchOne(
                db,
                sql: """
                    SELECT f.id,f.captured_at_ms,f.ocr_status
                    FROM frames f JOIN media_chunks m ON m.id=f.media_chunk_id
                    LEFT JOIN background_captures b ON b.frame_id=f.id
                    WHERE f.segment_id=? AND f.captured_at_ms>=?
                      AND m.status IN ('finalized','recovered')
                      AND (f.capture_kind='display' OR b.kind='watched_window')
                      AND coalesce(b.kind,'')!='call_window'
                    ORDER BY f.captured_at_ms, f.id LIMIT 1
                    """, arguments: [segment, range.upperBound]),
            first["ocr_status"] as String == "skipped"
        else { return }
        let id: Int64 = first["id"]
        guard try ArchiveIngest.indexableSegment(db, frameID: id, timeMS: first["captured_at_ms"]) == segment
        else { return }
        try db.execute(sql: "UPDATE frames SET ocr_status='pending' WHERE id=?", arguments: [id])
    }

    /// Split a visit that straddled the selection. Never leave an activity bar
    /// or segment-level result claiming the removed minutes still exist.
    private func repair(_ db: Database, segment id: Int64) throws {
        guard let app = try Int64.fetchOne(db, sql: "SELECT app_id FROM segments WHERE id=?", arguments: [id])
        else { throw ArchiveError.damaged }
        let bounds = try Row.fetchOne(
            db, sql: "SELECT min(captured_at_ms) AS low,max(captured_at_ms) AS high FROM frames WHERE segment_id=?",
            arguments: [id])
        guard let low: Int64 = bounds?["low"], let high: Int64 = bounds?["high"] else {
            try db.execute(sql: "DELETE FROM segments WHERE id=?", arguments: [id])
            try db.execute(
                sql: "DELETE FROM apps WHERE id=? AND NOT EXISTS(SELECT 1 FROM segments WHERE app_id=?)",
                arguments: [app, app])
            return
        }
        if high >= range.upperBound { try requeueFirstDuplicate(db, segment: id) }
        if low < range.lowerBound && high >= range.upperBound {
            try db.execute(
                sql: """
                    INSERT INTO segments(app_id,window_id,window_title,url,file_path,started_at_ms,ended_at_ms,frame_count)
                    SELECT s.app_id,s.window_id,s.window_title,s.url,s.file_path,min(f.captured_at_ms),max(f.captured_at_ms),count(*)
                    FROM segments s JOIN frames f ON f.segment_id=s.id WHERE s.id=? AND f.captured_at_ms>=?
                    """, arguments: [id, range.upperBound])
            let right = db.lastInsertedRowID
            try db.execute(
                sql: "UPDATE frames SET segment_id=? WHERE segment_id=? AND captured_at_ms>=?",
                arguments: [right, id, range.upperBound])
            // Contents can be shared by both sides. Copy only rows referenced by
            // survivors, then repoint their immutable observation IDs.
            try db.execute(
                sql: """
                    INSERT INTO text_contents(segment_id,source_code,content_layout_hash,body,layout_blob,byte_count)
                    SELECT ?,c.source_code,c.content_layout_hash,c.body,c.layout_blob,c.byte_count FROM text_contents c
                    WHERE c.segment_id=? AND EXISTS (SELECT 1 FROM text_observations o JOIN frames f ON f.id=o.frame_id
                        WHERE o.text_content_id=c.id AND f.segment_id=?)
                    """, arguments: [right, id, right])
            try db.execute(
                sql: """
                    UPDATE text_observations AS o SET segment_id=?,text_content_id=(
                        SELECT n.id FROM text_contents c JOIN text_contents n ON n.segment_id=? AND
                            c.source_code=n.source_code AND c.content_layout_hash=n.content_layout_hash
                        WHERE c.id=o.text_content_id)
                    WHERE o.segment_id=? AND o.frame_id IN (SELECT id FROM frames WHERE segment_id=?)
                    """, arguments: [right, right, id, right])
        }
        try db.execute(
            sql: """
                UPDATE segments SET (started_at_ms,ended_at_ms,frame_count)=
                    (SELECT min(captured_at_ms),max(captured_at_ms),count(*) FROM frames WHERE segment_id=?) WHERE id=?
                """, arguments: [id, id])
        try db.execute(
            sql: """
                DELETE FROM text_contents WHERE segment_id=? AND NOT EXISTS
                    (SELECT 1 FROM text_observations WHERE text_content_id=text_contents.id)
                """, arguments: [id])
    }
}
