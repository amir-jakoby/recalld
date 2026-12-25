import Foundation
import GRDB
import RecalldCore
import RecalldTestKit
import Testing

@testable import RecalldCapture

private struct CaptureState: Codable, Equatable {
    var event = "Init"
    var requested = false, locked = false, sleeping = false, displayAsleep = false
    var lowDisk = false, thermalCritical = false, lowBattery = false
    var ready = false, running = false, audio = false, encoderAvailable = true
    var open = 0, gaps = 0, opened = 0, closed = 0
    var gap = "none"
}

struct DSTCaptureTests {
    @Test func exportCaptureTrace() async throws {
        let replay = try ReplaySession()
        let capture = replay.coordinator
        // A killed writer left an open movie with no decodable prefix and a
        // gap. Exercise the actual startup reconciler before any replay feed.
        try await replay.store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO displays VALUES(1,'test',0,320,180,1,0);
                    INSERT INTO media_chunks(kind,display_id,file_rel_path,status,codec,timescale,quality,gop_length,
                        pixel_width,pixel_height,started_at_ms)
                        VALUES('hevc_mov',1,'missing.mov','open','hevc',1,0.5,1,320,180,1);
                    INSERT INTO capture_gaps(started_at_ms,pipeline,reason) VALUES(1,'all','locked')
                    """)
        }
        var trace = TraceRecorder<CaptureState>()
        var state = CaptureState()
        // The first seven flags are the inputs delivered to the coordinator.
        // Sample all outputs from its adapters, status and committed DB rows.
        for event in [
            "Init", "Prepare", "Start", "Sleep", "Lock", "Wake", "DisplaySleep", "Unlock", "DisplayWake",
            "LowBattery", "Heartbeat", "Critical", "LowDisk", "Cooled", "DiskOK", "Charged",
            "Fallback", "Pause", "Heartbeat", "Start", "Stop",
        ] {
            replay.clock.advance(1_000)
            state.event = event
            switch event {
            case "Init": break
            case "Prepare": try await capture.prepare()
            case "Start": state.requested = true; try await capture.start()
            case "Pause": state.requested = false; try await capture.pause()
            case "Stop": state.requested = false; try await capture.stop()
            case "Sleep", "Wake":
                state.sleeping = event == "Sleep"
                await capture.handle(state.sleeping ? .sleep : .wake)
            case "Lock", "Unlock":
                state.locked = event == "Lock"
                await capture.handle(state.locked ? .lock : .unlock)
            case "DisplaySleep", "DisplayWake":
                state.displayAsleep = event == "DisplaySleep"
                await capture.handle(state.displayAsleep ? .displaySleep : .displayWake)
            case "LowBattery", "Charged", "Critical", "Cooled", "LowDisk", "DiskOK", "Heartbeat":
                replay.clock.state.withLock { power in
                    switch event {
                    case "LowBattery", "Charged": power.batteryPercent = event == "LowBattery" ? 10 : nil
                    case "Critical", "Cooled": power.thermalState = event == "Critical" ? .critical : .nominal
                    case "LowDisk", "DiskOK": power.freeBytes = (event == "LowDisk" ? 4 : 30) * RetentionWorker.gib
                    default: break
                    }
                }
                await capture.tick()
            case "Fallback":
                await replay.screens.send(captureFrame(1, pixels: try capturePixels()))
                try await eventually { capture.liveFrames.latest != nil }
                #expect(try replay.count("SELECT count(*) FROM media_chunks WHERE kind='heic_still'") == 1)
            default: throw ArchiveError.invalid
            }
            let conditions = replay.clock.conditions()
            state.lowDisk = conditions.freeBytes < 5 * RetentionWorker.gib
            state.thermalCritical = conditions.thermalState == .critical
            state.lowBattery = (conditions.batteryPercent ?? 100) <= 10
            state.running = await replay.screens.active
            if state.running { try await eventually { await replay.system.active } }
            state.audio = await replay.system.active
            let status = await capture.status()
            state.encoderAvailable = status.hardwareHEVC ?? true
            state.ready = try replay.count("SELECT count(*) FROM runtime_status") == 1
            state.open = try replay.count("SELECT count(*) FROM media_chunks WHERE status='open'")
            state.opened = try replay.count("SELECT count(*) FROM capture_gaps WHERE pipeline='all'") % 2
            state.closed =
                try replay.count(
                    "SELECT count(*) FROM capture_gaps WHERE pipeline='all' AND ended_at_ms IS NOT NULL") % 2
            let gaps = try await replay.store.pool.read { db in
                try String.fetchAll(
                    db, sql: "SELECT reason FROM capture_gaps WHERE pipeline='all' AND ended_at_ms IS NULL")
            }
            state.gap = gaps.first ?? "none"
            state.gaps = gaps.count
            if state.ready { #expect(state.gap == (status.pausedReason ?? "none")) }
            #expect(state.gaps <= 1 && state.audio == state.running && state.open <= 1)
            trace.record(state)
        }
        #expect(try replay.count("SELECT count(*) FROM capture_gaps WHERE reason='crash_recovered'") == 1)
        #expect(try replay.count("SELECT count(*) FROM capture_gaps WHERE ended_at_ms IS NULL") == 0)
        #expect(trace.states.contains { $0.running && !$0.encoderAvailable })
        let root = ProcessInfo.processInfo.environment["RECALLD_DST_TRACE_DIR"].map { URL(filePath: $0) }
        try trace.export("CaptureCoordinatorLifecycle", to: root ?? replay.store.paths.home)
    }
}
