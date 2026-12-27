import Foundation
import GRDB
import RecalldCore

public struct CaptureStatus: Sendable {
    public let profile: PowerProfile
    public let pausedReason: String?
    public let meetingID: Int64?
    public let meetingBundle: String?
    public let meetingTitle: String?
    public let meetingStartedAtMS: Int64?
    public let activeSpeaker: String?
    public let hardwareHEVC: Bool?
    public let userIdle: Bool
    public let audioSilent: Bool
    public let lastError: String?
    public let indexingActive: Bool
    public let freeBytes: Int64?
    public let freeBytesUpdatedAtNS: Int64?

    public init(
        profile: PowerProfile, pausedReason: String?, meetingID: Int64?, hardwareHEVC: Bool?, userIdle: Bool,
        audioSilent: Bool, lastError: String?, indexingActive: Bool = false, meetingBundle: String? = nil,
        meetingTitle: String? = nil, meetingStartedAtMS: Int64? = nil, activeSpeaker: String? = nil,
        freeBytes: Int64? = nil, freeBytesUpdatedAtNS: Int64? = nil
    ) {
        self.profile = profile
        self.pausedReason = pausedReason
        self.meetingID = meetingID
        self.meetingBundle = meetingBundle
        self.meetingTitle = meetingTitle
        self.meetingStartedAtMS = meetingStartedAtMS
        self.activeSpeaker = activeSpeaker
        self.hardwareHEVC = hardwareHEVC
        self.userIdle = userIdle
        self.audioSilent = audioSilent
        self.lastError = lastError
        self.indexingActive = indexingActive
        self.freeBytes = freeBytes
        self.freeBytesUpdatedAtNS = freeBytesUpdatedAtNS
    }
}

/// Only opaque error identifiers cross this boundary. No app titles, paths,
/// captured text or framework error descriptions belong in the heartbeat.
struct CaptureRuntime: Sendable {
    let store: DatabaseStore
    let started: Int64
    let pid = ProcessInfo.processInfo.processIdentifier
    let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    let bundle = Bundle.main.bundleIdentifier ?? RecalldPaths.development

    func write(now: Int64, status: CaptureStatus, screen: String, accessibility: Bool, audio: AudioHealth) throws {
        try store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO runtime_status(singleton_id,app_pid,app_version,bundle_id,started_at_ms,heartbeat_at_ms,
                      power_profile,capture_paused,perm_screen_recording,perm_accessibility,perm_system_audio,
                      perm_microphone,hw_hevc_available,ocr_queue_depth,audio_tap_silent_warning,last_error)
                    VALUES(1,?,?,?,?,?,?,?,?,?,?,?,?,(SELECT pictures FROM backlog_counts WHERE state='pending'),?,?)
                    ON CONFLICT(singleton_id) DO UPDATE SET app_pid=excluded.app_pid,app_version=excluded.app_version,
                      bundle_id=excluded.bundle_id,started_at_ms=excluded.started_at_ms,heartbeat_at_ms=excluded.heartbeat_at_ms,
                      power_profile=excluded.power_profile,capture_paused=excluded.capture_paused,
                      perm_screen_recording=excluded.perm_screen_recording,perm_accessibility=excluded.perm_accessibility,
                      perm_system_audio=excluded.perm_system_audio,perm_microphone=excluded.perm_microphone,
                      hw_hevc_available=excluded.hw_hevc_available,ocr_queue_depth=excluded.ocr_queue_depth,
                      audio_tap_silent_warning=excluded.audio_tap_silent_warning,last_error=excluded.last_error
                    """,
                arguments: [
                    pid, appVersion, bundle, started, now, status.profile.rawValue, status.pausedReason != nil,
                    screen, accessibility ? "granted" : "denied", audio.system, audio.mic,
                    status.hardwareHEVC == true, audio.silent, status.lastError,
                ])
        }
    }

    func clear() throws {
        try store.pool.write { db in
            try db.execute(sql: "DELETE FROM runtime_status WHERE singleton_id=1 AND app_pid=?", arguments: [pid])
        }
    }
}
