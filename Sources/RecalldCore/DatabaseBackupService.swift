import Darwin
import Foundation
import GRDB

/// Copies `recalld.db`, and nothing else, through SQLite's Online Backup API. Capture keeps
/// running. The previous backup is replaced only after the new one is complete and checked.
public struct DatabaseBackupService: Sendable {
    public struct Snapshot: Sendable, Equatable {
        public let file: URL
        public let bytes: Int64
        public let completedAtMS: Int64
        /// nil when the volume does not say.
        public let encryptedVolume: Bool?
    }

    public enum Failure: Error, Equatable, Sendable {
        case folderMissing, insideArchive, diskFull, notWritable, damaged
    }

    private let store: DatabaseStore
    private let probe: SystemProbe.Run
    public init(store: DatabaseStore, probe: @escaping SystemProbe.Run = { SystemProbe.run($0, $1) }) {
        self.store = store
        self.probe = probe
    }

    /// Named after the archive folder, so dev and production backups can share a destination.
    public static func fileName(for paths: RecalldPaths) -> String {
        let folder = paths.home.lastPathComponent
        return (folder.hasSuffix(".noindex") ? String(folder.dropLast(8)) : folder) + "-backup.db"
    }

    /// Blocks until the copy is on disk. Call it off the main thread.
    public func run(to folder: URL, nowMS: Int64 = Timestamp.now) throws -> Snapshot {
        // Never create the folder: an unplugged drive would leave a copy on the startup disk.
        guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw Failure.folderMissing
        }
        let root = store.paths.home.resolvingSymlinksInPath().path
        let target = folder.resolvingSymlinksInPath()
        guard target.path != root, !target.path.hasPrefix(root + "/") else { throw Failure.insideArchive }
        let file = target.appending(path: Self.fileName(for: store.paths))
        let partial = target.appending(path: ".\(file.lastPathComponent).\(UUID().uuidString).partial")
        defer {
            // SAFETY: unlink and rename borrow the path strings only for the duration of each call.
            for suffix in ["", "-journal", "-wal", "-shm"] { unsafe unlink(partial.path + suffix) }
        }
        do {
            let clean = "SELECT mutation_gen FROM maintenance_jobs WHERE slot=1 AND phase='complete'"
            guard let generation = try store.pool.read({ try Int64.fetchOne($0, sql: clean) })
            else { throw Failure.notWritable }
            try RecalldPaths.privateFile(partial)
            let copy = try DatabaseQueue(path: partial.path)
            try store.pool.backup(to: copy)
            let (sound, copiedGeneration) = try copy.writeWithoutTransaction { db in
                // The copied header still says WAL. One plain file also opens on a read-only disk.
                let valid =
                    try String.fetchOne(db, sql: "PRAGMA journal_mode=DELETE") == "delete"
                    && String.fetchOne(db, sql: "PRAGMA quick_check") == "ok"
                return (valid, try Int64.fetchOne(db, sql: clean))
            }
            try copy.close()
            guard sound else { throw Failure.damaged }
            guard copiedGeneration == generation else { throw Failure.notWritable }
            // A backup must never export a pending unlink job or install an older
            // view after a screen deletion. Serialize only the final rename.
            try store.pool.writeWithoutTransaction { db in
                guard try Int64.fetchOne(db, sql: clean) == generation else { throw Failure.notWritable }
                // SAFETY: rename borrows these two paths for this call only.
                guard unsafe rename(partial.path, file.path) == 0 else { throw Failure.notWritable }
            }
        } catch let error as DatabaseError {
            switch error.resultCode {
            case .SQLITE_FULL: throw Failure.diskFull
            case .SQLITE_CORRUPT, .SQLITE_NOTADB: throw Failure.damaged
            default: throw Failure.notWritable
            }
        } catch is ArchiveError {
            throw Failure.notWritable
        }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
        return Snapshot(
            file: file, bytes: bytes ?? 0, completedAtMS: nowMS,
            encryptedVolume: SystemProbe.encryptedVolume(target, probe))
    }
}
