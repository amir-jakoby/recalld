import Foundation
import RecalldCore
import RecalldMedia

enum Doctor {
    typealias Probe = (String, [String]) -> String?

    private static func json(_ value: Bool?) -> JSON { value.map(JSON.bool) ?? .null }

    static func run(
        _ paths: RecalldPaths, scope: Scope, verify: Bool = false, inspect: Probe = SystemProbe.run,
        available: Int64? = nil
    )
        throws
        -> Object
    {
        let manager = FileManager.default
        let store = try? DatabaseStore(paths)
        var report: Object =
            (try? store.map { try SearchService(store: $0, scope: scope).call(.status) })
            ?? ["error": .string("DB_UNAVAILABLE")]
        let app = Bundle.main.executableURL?.resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bundle = app.flatMap { $0.pathExtension == "app" ? $0 : nil }
        let signed =
            bundle.flatMap { inspect("/usr/bin/codesign", ["--verify", "--deep", "--strict", $0.path]) } != nil
        let designated =
            bundle.flatMap { inspect("/usr/bin/codesign", ["-dr", "-", $0.path]) }?.contains("designated") == true
        let vault = json(SystemProbe.fileVault(inspect))
        let excluded = json(
            SystemProbe.setting(
                inspect("/usr/bin/tmutil", ["isexcluded", paths.home.path]), on: "[Excluded]", off: "[Included]"))
        let sentinel = paths.spotlightSentinel
        let marker = manager.fileExists(atPath: paths.home.appending(path: ".metadata_never_index").path)
        let hasSuffix = paths.home.pathExtension == "noindex"
        let present = (try? sentinel.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0
        // Measured on macOS 27.0: a search limited to the archive folder with `-onlyin` names the
        // sentinel although the index does not hold it. Asked without a folder, only the index can
        // answer. Every archive has a sentinel of this name, so only this one's own path counts.
        let own = sentinel.resolvingSymlinksInPath().path
        let indexed =
            present > 0
            ? inspect("/usr/bin/mdfind", ["kMDItemFSName == '\(sentinel.lastPathComponent)'"]).map { found in
                found.split(separator: "\n").contains {
                    URL(filePath: String($0)).resolvingSymlinksInPath().path == own
                }
            }
            : nil
        let isolated: JSON =
            !hasSuffix || !marker || present == 0 ? .bool(false) : indexed.map { .bool(!$0) } ?? .null

        let free =
            available
            ?? (try? manager.attributesOfFileSystem(forPath: paths.home.path)[.systemFreeSize] as? NSNumber)?.int64Value
        let disk = free.map { bytes in
            switch RetentionWorker.policy(freeBytes: bytes) {
            case .normal: "normal"
            case .stopGrowing: "stop_growing"
            case .pauseVisual: "pause_capture"
            }
        }
        var valid = (try? store?.quickCheck()) == true
        if verify {
            if let integrity = try? store?.verifyIntegrity() {
                report["integrity"] = .object([
                    "ok": .bool(integrity.isOK), "database_ok": .bool(integrity.databaseOK),
                    "foreign_keys_ok": .bool(integrity.foreignKeysOK), "thumbs_ok": json(integrity.thumbnailsOK),
                    "fts5_checked": .int(Int64(integrity.fts5Tables.count)),
                    "fts5_failed": .int(Int64(integrity.failedFTS5Tables.count)),
                ])
                valid = valid && integrity.isOK
            } else {
                report["integrity"] = .object(["ok": .bool(false), "error": .string(ArchiveError.unavailable.rawValue)])
                valid = false
            }
        }
        let wal =
            (try? URL(filePath: paths.database.path + "-wal").resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let saved = HelperSettings.load(paths)
        let lastBackup: JSON = saved.lastBackupAtMS.map { .string(Timestamp.iso($0)) } ?? .null
        let backupWarning: JSON =
            if saved.lastBackupAtMS == nil {
                .string("No encrypted database backup configured")
            } else if saved.lastBackupEncrypted == false {
                .string("The last database backup is on an unencrypted volume")
            } else {
                .null
            }
        let models = LocalModels(paths: paths)
        let readiness = models.folders.reduce(into: Object()) { $0[$1.name] = .bool($1.ready) }
        let provisioned = readiness.values.allSatisfy { $0 == .bool(true) }
        let heartbeat = report["daemon_running"] == .bool(true)
        let capture = report["capture_state"]?.object
        let healthy =
            heartbeat && signed && designated && vault == .bool(true) && excluded == .bool(true)
            && isolated == .bool(true) && valid && provisioned && disk == "normal"
            && capture?["hw_hevc_available"] == .bool(true) && capture?["degraded"] == .bool(false)
            && capture?["audio_tap_silent_warning"] == .bool(false)
            && report["permissions"]?.object?["screen_recording"] == .string("granted")
        report["healthy"] = .bool(healthy)
        report["diagnostics"] = .object([
            "signed": .bool(signed), "designated_requirement": .bool(designated),
            "filevault": vault, "time_machine_excluded": excluded, "spotlight_isolated": isolated,
            "noindex_suffix": .bool(hasSuffix), "metadata_never_index": .bool(marker),
            "spotlight_sentinel_present": .bool(present > 0),
            "spotlight_sentinel_indexed": indexed.map(JSON.bool) ?? .null,
            "wal_bytes": .int(Int64(wal)), "db_and_chunks_ok": .bool(valid), "free_bytes": free.map(JSON.int) ?? .null,
            "disk_policy": disk.map(JSON.string) ?? .null,
            "stop_growth_below_bytes": .int(20 * RetentionWorker.gib),
            "pause_below_bytes": .int(5 * RetentionWorker.gib),
            "model_paths_present": .bool(provisioned), "local_models": .object(readiness),
            "heartbeat_fresh": .bool(heartbeat), "heartbeat_age_ms": report["heartbeat_age_ms"] ?? .null,
            "heartbeat_interval_ms": .int(5_000), "stale_after_ms": .int(30_000),
            "backup_warning": backupWarning, "last_backup_iso": lastBackup,
        ])
        return report
    }
}
