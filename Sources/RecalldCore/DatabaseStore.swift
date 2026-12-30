import Darwin
import Foundation
import GRDB

public enum ArchiveError: String, Error, Sendable, CaseIterable {
    case invalid = "INVALID_ARGUMENT"
    case denied = "SCOPE_DENIED"
    case unavailable = "DB_UNAVAILABLE"
    case missing = "NOT_FOUND"
    case pending = "MEDIA_PENDING"
    case pruned = "MEDIA_PRUNED"
    case damaged = "MEDIA_DAMAGED"
    case expired = "CURSOR_EXPIRED"
    case revisionChanged = "REVISION_CHANGED"
}

public struct RecalldPaths: Sendable {
    public static let production = "com.amirjakoby.recalld"
    public static let development = production + ".dev"
    public let home: URL
    public var database: URL { home.appending(path: "recalld.db") }
    public var media: URL { home.appending(path: "media", directoryHint: .isDirectory) }
    public var thumbnails: URL { media.appending(path: "thumbs.db") }
    public var audit: URL { home.appending(path: "audit.db") }
    /// Written by the app only. Lives in the archive folder, so every home has its own.
    public var settings: URL { home.appending(path: "settings.json") }
    public var spotlightSentinel: URL { home.appending(path: "recalld-spotlight-sentinel.txt") }
    /// In-place wake hint written by `Recalld.app` after meeting event commits (scoped per home).
    public var meetingSignal: URL { home.appending(path: "meetings.signal") }
    /// Optional neural embedding packs live strictly outside `LocalModels.folders` so
    /// `recalld doctor` and core OCR/ASR provisioning remain healthy without them.
    public var neuralModels: URL {
        home.appending(path: "models", directoryHint: .isDirectory)
            .appending(path: "neural", directoryHint: .isDirectory)
    }

    public init(home: URL) { self.home = home }
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleID: String? = nil
    ) throws -> Self {
        if let path = environment["RECALLD_HOME"] {
            guard path.hasPrefix("/"), path != "/" else { throw ArchiveError.invalid }
            return Self(home: URL(filePath: path, directoryHint: .isDirectory))
        }
        let enclosing = Bundle.main.executableURL?.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let id = bundleID ?? enclosing.flatMap { Bundle(url: $0)?.bundleIdentifier } ?? Bundle.main.bundleIdentifier
        let folder = id == production ? "recalld.noindex" : "recalld-dev.noindex"
        return Self(home: URL.applicationSupportDirectory.appending(path: folder, directoryHint: .isDirectory))
    }

    /// Isolated scratch folder for automated tests: honors `RECALLD_HOME` when CI provides one,
    /// otherwise uses the OS temporary directory so local `swift test` never leaks into Application Support.
    public static func testScratch(
        _ component: String = UUID().uuidString,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let path = environment["RECALLD_HOME"], path.hasPrefix("/"), path != "/" {
            return URL(filePath: path, directoryHint: .isDirectory)
                .appending(path: component, directoryHint: .isDirectory)
        }
        return FileManager.default.temporaryDirectory
            .appending(path: "recalld-tests.noindex", directoryHint: .isDirectory)
            .appending(path: component, directoryHint: .isDirectory)
    }

    // SAFETY: open borrows each path synchronously. O_CREAT calls always supply a mode.
    public func prepare() throws {
        for dir in [home, media, media.appending(path: "audio")] {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = unsafe open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0 else { throw ArchiveError.unavailable }
            defer { close(fd) }
            guard fchmod(fd, 0o700) == 0 else { throw ArchiveError.unavailable }
        }
        var excluded = home
        var backupValues = URLResourceValues()
        backupValues.isExcludedFromBackup = true
        try? excluded.setResourceValues(backupValues)
        try Self.privateFile(home.appending(path: ".metadata_never_index"))
        // Use a regular, non-hidden, non-empty file for the read-only helper's
        // mdfind check. An empty hidden file is not a useful indexing probe.
        let fd = unsafe open(spotlightSentinel.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if fd >= 0 {
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try file.write(contentsOf: Data("Recalld indexing check\n".utf8))
            try file.close()
        } else if errno != EEXIST {
            throw ArchiveError.unavailable
        }
    }

    static func privateFile(_ url: URL) throws {
        let fd = unsafe open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ArchiveError.unavailable }
        defer { close(fd) }
        guard fchmod(fd, 0o600) == 0 else { throw ArchiveError.unavailable }
    }

    public func mediaFile(_ relative: String, audio: Bool = false) throws -> URL {
        let root = (audio ? media.appending(path: "audio") : media).resolvingSymlinksInPath()
        let file = root.appending(path: relative).standardizedFileURL.resolvingSymlinksInPath()
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.utf8.contains(0),
            file.path.hasPrefix(root.path + "/"), !file.lastPathComponent.hasPrefix("thumbs.db"),
            !relative.split(separator: "/").contains("..")
        else { throw ArchiveError.damaged }
        return file
    }
}

public struct DatabaseStore: Sendable {
    public let paths: RecalldPaths
    public let pool: DatabasePool
    public let thumbs: ThumbsStore?
    package private(set) var screenCleanupPending = false

    public init(_ paths: RecalldPaths, readOnly: Bool = true) throws {
        self.paths = paths
        if !readOnly {
            try paths.prepare()
            try RecalldPaths.privateFile(paths.database)
        }
        var config = Configuration()
        config.readonly = readOnly
        config.busyMode = .timeout(5)
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA temp_store=MEMORY")
            try db.execute(sql: readOnly ? "PRAGMA cache_size=-4000" : "PRAGMA cache_size=-16000")
            if !readOnly { try db.execute(sql: "PRAGMA synchronous=NORMAL") }
        }
        pool = try DatabasePool(path: paths.database.path, configuration: config)
        if !readOnly {
            try Self.migrator.migrate(pool)
        }
        thumbs = readOnly ? nil : try ThumbsStore(paths, writer: pool)
        if !readOnly {
            do { try ScreenRemovalJournal.recover(in: self) } catch { screenCleanupPending = true }
        }
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { try $0.execute(sql: Schema.v1) }
        migrator.registerMigration("v2") { try $0.execute(sql: Schema.v2) }
        migrator.registerMigration("v3") { try $0.execute(sql: Schema.v3) }
        migrator.registerMigration("v4") { try $0.execute(sql: Schema.v4) }
        migrator.registerMigration("v5") { try $0.execute(sql: Schema.v5) }
        migrator.registerMigration("v6") { try $0.execute(sql: Schema.v6) }
        migrator.registerMigration("v7") { try $0.execute(sql: Schema.v7) }
        migrator.registerMigration("v8") { try $0.execute(sql: Schema.v8) }
        migrator.registerMigration("v8_semantic_retention") { try $0.execute(sql: Schema.v8SemanticRetention) }
        migrator.registerMigration("v9") { try $0.execute(sql: Schema.v9) }
        migrator.registerMigration("v10") { try $0.execute(sql: Schema.v10) }
        migrator.registerMigration("v11") { try $0.execute(sql: Schema.v11) }
        return migrator
    }
}

public struct ThumbsStore: Sendable {
    public let queue: DatabaseQueue
    private let writer: DatabasePool
    init(_ paths: RecalldPaths, writer: DatabasePool) throws {
        self.writer = writer
        try RecalldPaths.privateFile(paths.thumbnails)
        queue = try DatabaseQueue(path: paths.thumbnails.path)
        try queue.write { db in
            try db.execute(
                sql: """
                    CREATE TABLE IF NOT EXISTS thumbnails (
                        frame_id INTEGER PRIMARY KEY, chunk_id INTEGER NOT NULL,
                        width INTEGER NOT NULL, height INTEGER NOT NULL, jpeg_blob BLOB NOT NULL);
                    CREATE INDEX IF NOT EXISTS idx_thumbnails_chunk ON thumbnails(chunk_id)
                    """)
        }
    }

    public func save(frame: Int64, chunk: Int64, width: Int, height: Int, jpeg: Data) throws {
        // Serialize against the writer's transition to evicting. A replacement should
        // charge only its current size, even if retried after an interrupted write.
        try writer.write { db in
            let valid = try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS(SELECT 1 FROM frames r JOIN media_chunks c ON c.id=r.media_chunk_id
                        WHERE r.id=? AND c.id=? AND c.status IN ('open','finalized','recovered'))
                    """, arguments: [frame, chunk])
            guard valid == true else { throw ArchiveError.pruned }
            let bytes = try queue.write { thumbs in
                try thumbs.execute(
                    sql: "INSERT OR REPLACE INTO thumbnails VALUES(?,?,?,?,?)",
                    arguments: [frame, chunk, width, height, jpeg])
                return try Int64.fetchOne(
                    thumbs, sql: "SELECT sum(length(jpeg_blob)) FROM thumbnails WHERE chunk_id=?", arguments: [chunk])
                    ?? 0
            }
            try db.execute(sql: "UPDATE media_chunks SET thumb_byte_size=? WHERE id=?", arguments: [bytes, chunk])
        }
    }

    func evict(_ chunk: Int64) throws {
        while try queue.write({ db in
            try db.execute(
                sql:
                    "DELETE FROM thumbnails WHERE frame_id IN (SELECT frame_id FROM thumbnails WHERE chunk_id=? LIMIT 2000)",
                arguments: [chunk])
            return db.changesCount
        }) == 2000 {}
    }
}

public struct AuditStore: Sendable {
    public let queue: DatabaseQueue
    private let policy: @Sendable () -> AuditPolicy
    public init(_ paths: RecalldPaths, logQueries: Bool = false, retentionDays: Int = 30) throws {
        guard AuditPolicy.days.contains(retentionDays) else { throw ArchiveError.invalid }
        try self.init(paths) { AuditPolicy(logQueries: logQueries, retentionDays: retentionDays) }
    }

    /// `policy` is asked on every call, so turning query logging off in Settings also stops a
    /// helper that is already running.
    public init(_ paths: RecalldPaths, policy: @escaping @Sendable () -> AuditPolicy) throws {
        self.policy = policy
        try RecalldPaths.privateFile(paths.audit)
        var config = Configuration()
        config.busyMode = .timeout(5)
        queue = try DatabaseQueue(path: paths.audit.path, configuration: config)
        try queue.write { db in
            try db.execute(
                sql: """
                    CREATE TABLE IF NOT EXISTS mcp_audit (
                        id INTEGER PRIMARY KEY AUTOINCREMENT, called_at_ms INTEGER NOT NULL,
                        client_label TEXT NOT NULL, tool_name TEXT NOT NULL, scope_json TEXT NOT NULL,
                        query_text TEXT, returned_ids TEXT NOT NULL, result_count INTEGER NOT NULL,
                        payload_bytes INTEGER NOT NULL, outcome TEXT NOT NULL);
                    CREATE INDEX IF NOT EXISTS idx_mcp_audit_time ON mcp_audit(called_at_ms DESC)
                    """)
        }
    }

    public func record(
        client: String, tool: String, scope: String, query: String?, ids: [Int64],
        count: Int, bytes: Int, outcome: String
    ) throws {
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        let policy = policy()
        let returned = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
        try queue.write { db in
            try db.execute(
                sql: "DELETE FROM mcp_audit WHERE id IN (SELECT id FROM mcp_audit WHERE called_at_ms < ? LIMIT 2000)",
                arguments: [now - Int64(policy.retentionDays) * 86_400_000])
            try db.execute(
                sql: "INSERT INTO mcp_audit VALUES(NULL,?,?,?,?,?,?,?,?,?)",
                arguments: [now, client, tool, scope, policy.logQueries ? query : nil, returned, count, bytes, outcome])
        }
    }
}

public struct IntegrityReport: Sendable, Equatable {
    public let databaseOK: Bool
    public let foreignKeysOK: Bool
    public let fts5Tables: [String]
    public let failedFTS5Tables: [String]
    /// Absent when this archive has no thumbnail cache.
    public let thumbnailsOK: Bool?

    public var isOK: Bool {
        databaseOK && foreignKeysOK && failedFTS5Tables.isEmpty && thumbnailsOK != false
    }
}

extension DatabaseStore {
    /// FTS5 requires an INSERT even for integrity checks. Verify a consistent online
    /// backup so the helper never needs write access to the archive. SQLite owns
    /// the anonymous temporary database and discards it when the queue closes.
    public func verifyIntegrity() throws -> IntegrityReport {
        func intact(_ db: Database) throws -> Bool {
            try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"]
        }

        var thumbnailsOK: Bool?
        if FileManager.default.fileExists(atPath: paths.thumbnails.path) {
            var config = Configuration()
            config.readonly = true
            config.busyMode = .timeout(5)
            do {
                let cache = try DatabaseQueue(path: paths.thumbnails.path, configuration: config)
                thumbnailsOK = try cache.read(intact)
            } catch {
                thumbnailsOK = false
            }
        }

        let snapshot = try DatabaseQueue(path: "")
        try pool.backup(to: snapshot)
        return try snapshot.writeWithoutTransaction { db in
            let databaseOK = try intact(db) && Self.backlogIsConsistent(db)
            let foreignKeysOK = try Row.fetchOne(db, sql: "PRAGMA foreign_key_check") == nil
            let tables = try String.fetchAll(
                db,
                sql: """
                    SELECT name FROM sqlite_master
                    WHERE type='table' AND sql LIKE '%USING fts5%' ORDER BY name
                    """)
            var failed = [String]()
            for name in tables {
                let table = "\"" + name.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
                do {
                    try db.execute(sql: "INSERT INTO \(table)(\(table)) VALUES('integrity-check')")
                    // Also compare external-content indexes against the source rows.
                    try db.execute(sql: "INSERT INTO \(table)(\(table), rank) VALUES('integrity-check', 1)")
                } catch {
                    failed.append(name)
                }
            }
            return IntegrityReport(
                databaseOK: databaseOK, foreignKeysOK: foreignKeysOK, fts5Tables: tables,
                failedFTS5Tables: failed, thumbnailsOK: thumbnailsOK)
        }
    }

    public func quickCheck(nowMS: Int64 = Timestamp.now) throws -> Bool {
        try pool.read { db in
            guard try String.fetchOne(db, sql: "PRAGMA quick_check") == "ok" else { return false }
            // Valid live files belong to the current writer. An old open row
            // remains suspicious even if the restarted app is heartbeating.
            let liveStart =
                try Int64.fetchOne(
                    db,
                    sql: """
                        SELECT started_at_ms FROM runtime_status WHERE capture_paused=0
                          AND heartbeat_at_ms>? AND heartbeat_at_ms<=?
                        """, arguments: [nowMS - 30_000, nowMS]) ?? Int64.max
            for table in ["media_chunks", "audio_segments"] {
                if try Int.fetchOne(
                    db,
                    sql: """
                        SELECT 1 FROM \(table) WHERE status='evicting'
                          OR (status='open' AND started_at_ms<?) LIMIT 1
                        """, arguments: [liveStart]) != nil
                {
                    return false
                }
            }
            return true
        }
    }
}
