import Foundation
import GRDB

/// The durable publication boundary between SQLite, the thumbnail database and files.
/// A restart before publication discards only new scratch files. A restart afterwards
/// can only finish the already confirmed removals, never rerun a time-range query.
package struct ScreenRemovalJournal: Codable, Sendable {
    package let token: String
    let frameIDs: [Int64]
    let originals: [String]
    let outputs: [String]

    package init(frameIDs: [Int64], originals: [String], outputs: [String]) {
        self.token = UUID().uuidString
        self.frameIDs = frameIDs
        self.originals = originals
        self.outputs = outputs
    }

    package func reserve(in store: DatabaseStore) throws {
        guard store.thumbs != nil else { throw ArchiveError.denied }
        let manifest = try JSONEncoder().encode(self)
        try store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE maintenance_jobs SET token=?, phase='planned', manifest=?
                    WHERE slot=1 AND phase='complete'
                    """, arguments: [token, manifest])
            guard db.changesCount == 1 else { throw ArchiveError.pending }
        }
        try store.pool.write { try advance($0, from: "planned", to: "staging") }
    }

    package func advance(_ db: Database, from: String, to: String) throws {
        try db.execute(
            sql: """
                UPDATE maintenance_jobs SET phase=?, mutation_gen=mutation_gen+?
                WHERE slot=1 AND token=? AND phase=?
                """, arguments: [to, to == "published" ? 1 : 0, token, from])
        guard db.changesCount == 1 else { throw ArchiveError.revisionChanged }
    }

    /// FileManager's recursive deletion is inappropriate here. Only individual,
    /// non-aliased recording files in this archive's media directory are eligible.
    package static func screenFile(_ relative: String, paths: RecalldPaths) throws -> URL {
        let url = try paths.mediaFile(relative)
        guard !relative.contains("/"), relative == url.lastPathComponent,
            ["mov", "heic", "png"].contains(url.pathExtension.lowercased()),
            url.deletingLastPathComponent().path == paths.media.resolvingSymlinksInPath().path
        else { throw ArchiveError.damaged }
        return url
    }

    package static func recover(in store: DatabaseStore) throws {
        guard
            let data = try store.pool.read({ db in
                try Data.fetchOne(db, sql: "SELECT manifest FROM maintenance_jobs WHERE phase!='complete'")
            })
        else { return }
        let job = try JSONDecoder().decode(Self.self, from: data)
        try job.finish(in: store)
    }

    package func finish(in store: DatabaseStore) throws {
        guard let thumbnails = store.thumbs else { throw ArchiveError.denied }
        let committed = try store.pool.write { db -> Bool in
            guard
                let phase = try String.fetchOne(
                    db, sql: "SELECT phase FROM maintenance_jobs WHERE slot=1 AND token=?", arguments: [token])
            else { throw ArchiveError.revisionChanged }
            if phase == "published" { try advance(db, from: phase, to: "cleaning") }
            return phase == "published" || phase == "cleaning"
        }
        if committed {
            // An old reader must keep its original files. Rollback only discards
            // unpublished scratch files, so it never needs this checkpoint.
            try store.pool.writeWithoutTransaction { db in
                let timeout = try Int.fetchOne(db, sql: "PRAGMA busy_timeout") ?? 5000
                try db.execute(sql: "PRAGMA busy_timeout=0")
                defer { try? db.execute(sql: "PRAGMA busy_timeout=\(timeout)") }
                do {
                    let barrier = try db.checkpoint(.truncate)
                    guard barrier.walFrameCount == 0 && barrier.checkpointedFrameCount == 0 else {
                        throw ArchiveError.unavailable
                    }
                } catch let error as DatabaseError where error.resultCode == .SQLITE_BUSY {
                    // A pinned snapshot defers unlinking until the next maintenance pass.
                    throw ArchiveError.unavailable
                }
            }
            for start in stride(from: 0, to: frameIDs.count, by: 500) {
                let batch = frameIDs[start..<min(frameIDs.count, start + 500)]
                try thumbnails.queue.write { db in
                    try Self.withSecureDelete(db) {
                        try db.execute(literal: "DELETE FROM thumbnails WHERE frame_id IN \(batch)")
                    }
                }
            }
        }
        let files = committed ? originals : outputs
        for path in files {
            let url = try Self.screenFile(path, paths: store.paths)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let referenced = try store.pool.read { db in
                try Int.fetchOne(db, sql: "SELECT 1 FROM media_chunks WHERE file_rel_path=?", arguments: [path])
            }
            guard referenced == nil,
                try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular
            else { throw ArchiveError.damaged }
            // SAFETY: unlink borrows the verified regular file's path for this call.
            guard unsafe unlink(url.path) == 0 || errno == ENOENT else { throw ArchiveError.unavailable }
        }
        try store.pool.write { db in
            try db.execute(
                sql: "UPDATE maintenance_jobs SET phase='complete', token=NULL, manifest=NULL WHERE slot=1 AND token=?",
                arguments: [token])
        }
    }

    /// Scope secure deletion to this explicit action. No extra work on ordinary capture.
    package static func withSecureDelete(_ db: Database, _ body: () throws -> Void) throws {
        let prior = try Int.fetchOne(db, sql: "PRAGMA secure_delete") ?? 0
        if prior != 1 { try db.execute(sql: "PRAGMA secure_delete=ON") }
        defer {
            if prior != 1 {
                try? db.execute(sql: prior == 2 ? "PRAGMA secure_delete=FAST" : "PRAGMA secure_delete=OFF")
            }
        }
        try body()
    }
}
