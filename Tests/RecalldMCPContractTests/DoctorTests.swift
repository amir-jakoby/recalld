import Foundation
import GRDB
import RecalldCore
import RecalldMedia
import Testing

@testable import RecalldTool

struct DoctorTests {
    let store: DatabaseStore
    init() throws {
        let path = try RecalldPaths.resolve().home.appending(path: UUID().uuidString + ".noindex")
        store = try DatabaseStore(RecalldPaths(home: path), readOnly: false)
    }

    @Test func probeResultsAndHeadroom() throws {
        let paths = store.paths
        let report = try Doctor.run(
            paths, scope: Scope(),
            inspect: { tool, args in
                switch tool {
                case "/usr/bin/fdesetup":
                    #expect(args == ["status"])
                    return "FileVault is On."
                case "/usr/bin/tmutil":
                    #expect(args == ["isexcluded", paths.home.path])
                    return "[Included] archive"
                case "/usr/bin/mdfind":
                    #expect(args.count == 1)
                    #expect(args.last?.contains(paths.spotlightSentinel.lastPathComponent) == true)
                    return ""
                default: return nil
                }
            }, available: 19 * RetentionWorker.gib)
        let details = try #require(report["diagnostics"]?.object)
        #expect(details["filevault"] == .bool(true))
        #expect(details["time_machine_excluded"] == .bool(false))
        #expect(details["spotlight_sentinel_indexed"] == .bool(false))
        #expect(details["spotlight_isolated"] == .bool(true))
        #expect(details["disk_policy"] == .string("stop_growing"))
        #expect(details["model_paths_present"] == .bool(false))
        #expect(details["local_models"]?.object?.count == 5)
        #expect(details["heartbeat_fresh"] == .bool(false))
        #expect(details["backup_warning"]?.string != nil)
        #expect(report["healthy"] == .bool(false))

        let failed = try Doctor.run(paths, scope: Scope(), inspect: { _, _ in nil }, available: 0)
        let unknown = try #require(failed["diagnostics"]?.object)
        #expect(unknown["filevault"] == .null)
        #expect(unknown["time_machine_excluded"] == .null)
        #expect(unknown["spotlight_isolated"] == .null)
        #expect(unknown["disk_policy"] == .string("pause_capture"))
    }

    /// Measured on macOS 27.0: `mdfind -onlyin` names a file in a `.noindex` folder that the
    /// index does not hold, so every archive looked indexed. The index is asked without a folder,
    /// and only this archive's own sentinel counts.
    @Test func spotlightIsJudgedByTheIndexAndOnlyForThisArchive() throws {
        let paths = store.paths
        func details(_ found: String) throws -> Object {
            let report = try Doctor.run(
                paths, scope: Scope(),
                inspect: { tool, args in
                    guard tool == "/usr/bin/mdfind" else { return nil }
                    #expect(!args.contains("-onlyin"))
                    return found
                }, available: 0)
            return try #require(report["diagnostics"]?.object)
        }
        let name = paths.spotlightSentinel.lastPathComponent
        // The sentinel of some other archive is indexed. This one is not.
        let other = try details("/Users/someone/Library/Application Support/recalld-dev.noindex/\(name)\n")
        #expect(other["spotlight_sentinel_indexed"] == .bool(false))
        #expect(other["spotlight_isolated"] == .bool(true))
        // Spotlight prints the real path, which for a temporary folder begins with /private.
        let real = try #require(realpath(paths.spotlightSentinel.path, nil))
        defer { free(real) }
        let own = try details("/Applications/Safari.app\n" + String(cString: real) + "\n")
        #expect(own["spotlight_sentinel_indexed"] == .bool(true))
        #expect(own["spotlight_isolated"] == .bool(false))
    }

    @Test func freshnessAndOpenWriter() throws {
        let now = Timestamp.now
        try store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO runtime_status(singleton_id,app_pid,app_version,bundle_id,started_at_ms,heartbeat_at_ms,
                      power_profile,perm_screen_recording,perm_accessibility,perm_system_audio,perm_microphone,hw_hevc_available)
                    VALUES(1,1,'dev','dev.test',?,?,'performance','granted','granted','granted','not_configured',1)
                    """, arguments: [now - 5000, now])
            try db.execute(
                sql: """
                    INSERT INTO audio_segments(channel,file_rel_path,status,sample_rate_hz,started_at_ms,monotonic_start_ns)
                    VALUES('system','synthetic.m4a','open',48000,?,1000)
                    """, arguments: [now - 1])
        }
        #expect(try store.quickCheck(nowMS: now))
        #expect(try !store.quickCheck(nowMS: now + 30_000))
        let report = try Doctor.run(
            store.paths, scope: Scope(), inspect: { _, _ in nil }, available: 20 * RetentionWorker.gib)
        let details = try #require(report["diagnostics"]?.object)
        #expect(details["heartbeat_fresh"] == .bool(true))
        #expect(details["db_and_chunks_ok"] == .bool(true))
        #expect(details["disk_policy"] == .string("normal"))
        try store.pool.write { db in
            try db.execute(sql: "UPDATE audio_segments SET started_at_ms=0")
        }
        #expect(try !store.quickCheck(nowMS: now))
    }

    @Test func backupWarningFollowsTheSavedBackup() throws {
        func warning(_ settings: String) throws -> Object {
            try Data(settings.utf8).write(to: store.paths.settings)
            let report = try Doctor.run(store.paths, scope: Scope(), inspect: { _, _ in nil }, available: 0)
            return try #require(report["diagnostics"]?.object)
        }
        // Choosing a folder is not a backup yet.
        let chosen = try warning(#"{"backupDestinationPath":"/Volumes/Backup"}"#)
        #expect(chosen["backup_warning"]?.string != nil && chosen["last_backup_iso"] == .null)
        let safe = try warning(#"{"lastBackupAtMS":1700000002000,"lastBackupEncrypted":true}"#)
        #expect(safe["backup_warning"] == .null && safe["last_backup_iso"] == .string("2023-11-14T22:13:22.000Z"))
        let open = try warning(#"{"lastBackupAtMS":1700000002000,"lastBackupEncrypted":false}"#)
        #expect(open["backup_warning"]?.string?.contains("unencrypted") == true)
    }
}

extension ContractTests {
    @Test func doctorVerifiesOnlyOnRequestAndReportsDrift() throws {
        let paths = store.paths
        let quick = try Doctor.run(paths, scope: Scope(), inspect: { _, _ in nil })
        #expect(quick["integrity"] == nil)

        // A synthetic archive lacks a running daemon. Its data can still be sound.
        let output = try process(["doctor", "--verify", "--json"], expectedExit: 1)
        let report = try JSONDecoder().decode(Object.self, from: output)
        let checks = try #require(report["integrity"]?.object)
        #expect(checks["ok"] == .bool(true))
        #expect(checks["fts5_checked"] == .int(4) && checks["fts5_failed"] == .int(0))
        #expect(checks["thumbs_ok"] == .bool(true))
        try store.pool.write { db in
            try db.execute(sql: "INSERT INTO transcript_literal_fts(transcript_literal_fts) VALUES('delete-all')")
        }
        let failure = try Doctor.run(paths, scope: Scope(), verify: true, inspect: { _, _ in nil })
        #expect(failure["integrity"]?.object?["ok"] == .bool(false))
        #expect(failure["integrity"]?.object?["fts5_failed"] == .int(1))
        #expect(failure["diagnostics"]?.object?["db_and_chunks_ok"] == .bool(false))
    }
}
