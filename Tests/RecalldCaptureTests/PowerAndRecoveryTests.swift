import Foundation
import GRDB
import RecalldCore
import Testing

@testable import RecalldCapture

struct PowerAndRecoveryTests {
    let gib = RetentionWorker.gib

    @Test func thresholdBoundaries() {
        #expect(CaptureConditions(freeBytes: 20 * gib).profile == .performance)
        #expect(CaptureConditions(freeBytes: 5 * gib).profile == .balanced)
        #expect(CaptureConditions(freeBytes: 5 * gib - 1).pauseReason == "low_disk")
        #expect(CaptureConditions(batteryPercent: 80, freeBytes: 20 * gib).profile == .balanced)
        #expect(CaptureConditions(batteryPercent: 26, freeBytes: 20 * gib).profile == .balanced)
        #expect(CaptureConditions(batteryPercent: 25, freeBytes: 20 * gib).profile == .saver)
        #expect(CaptureConditions(batteryPercent: 11, freeBytes: 20 * gib).profile == .saver)
        #expect(CaptureConditions(batteryPercent: 99, lowPowerMode: true, freeBytes: 20 * gib).profile == .balanced)
        #expect(CaptureConditions(batteryPercent: 25, lowPowerMode: true, freeBytes: 20 * gib).profile == .saver)
        #expect(CaptureConditions(batteryPercent: 10, freeBytes: 20 * gib).pauseReason == "low_battery")
        #expect(CaptureConditions(thermalState: .serious, freeBytes: 20 * gib).profile == .saver)
        #expect(CaptureConditions(thermalState: .critical, freeBytes: 20 * gib).pauseReason == "thermal_critical")
    }

    @Test func lifecycleAndLowResourcesRecordBoundedGaps() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        try await capture.start()
        test.clock.state.withLock { $0.userIdleSeconds = 31 }
        await capture.tick()
        #expect(await capture.status().userIdle)
        #expect(await test.screens.active)
        await test.events.send(.sleep)
        try await eventually { await capture.status().pausedReason == "sleep" }
        await capture.handle(.lock)
        await capture.handle(.wake)
        #expect(await capture.status().pausedReason == "locked")
        #expect(await test.screens.active == false)
        await capture.handle(.unlock)
        #expect(await test.screens.active)
        test.clock.state.withLock { $0.batteryPercent = 10 }
        test.clock.advance()
        await capture.tick()
        await capture.tick()
        #expect(
            try test.count("SELECT count(*) FROM capture_gaps WHERE reason='low_battery' AND ended_at_ms IS NULL") == 1)
        test.clock.state.withLock { $0.batteryPercent = 11 }
        test.clock.advance()
        await capture.tick()
        #expect(await test.screens.active)
        test.clock.state.withLock { $0.thermalState = .critical }
        await capture.tick()
        #expect(await test.screens.active == false)
        test.clock.state.withLock {
            $0.thermalState = .nominal
            $0.freeBytes = 4 * gib
        }
        test.clock.advance()
        await capture.tick()
        #expect(await capture.status().pausedReason == "low_disk")
        test.clock.state.withLock {
            $0.batteryPercent = nil
            $0.freeBytes = 100 * gib
        }
        test.clock.advance()
        await capture.tick()
        #expect(await test.screens.active)
        try await capture.pause()
        #expect(await test.screens.active == false)
        try await capture.stop()
        #expect(try test.count("SELECT count(*) FROM capture_gaps WHERE ended_at_ms IS NULL") == 0)
        #expect(try test.count("SELECT count(*) FROM capture_gaps WHERE reason='low_disk'") == 1)
        #expect(try test.count("SELECT count(DISTINCT reason) FROM capture_gaps") == 6)
        #expect(try test.count("SELECT count(*) FROM capture_gaps WHERE ended_at_ms < started_at_ms") == 0)
    }

    @Test func displayReconnectRecoversOnlyTheMissingStreamAndRespectsAccess() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        try await capture.start()
        try await eventually { await test.system.active }
        let systemStarts = await test.system.starts
        let detectorStarts = await test.meetings.starts
        test.clock.state.withLock { $0.screenAccess = false }
        await test.screens.stop()
        try await eventually {
            try test.count(
                "SELECT count(*) FROM capture_gaps WHERE reason='screen_unavailable' AND ended_at_ms IS NULL") == 1
        }
        // The stream's own end callback must finish teardown in a live task.
        // GRDB checks for cancellation before committing the final movie row.
        #expect(await test.screens.cancelledStops == 0)
        await capture.handle(.displayChanged)
        #expect(await test.screens.starts == 1)
        test.clock.state.withLock { $0.screenAccess = true }
        test.clock.advance(200)
        await capture.handle(.displayChanged)
        await capture.handle(.displayChanged)
        #expect(await test.screens.starts == 2)
        #expect(await test.system.starts == systemStarts)
        #expect(await test.meetings.starts == detectorStarts)
        #expect(
            try test.count(
                "SELECT count(*) FROM capture_gaps WHERE reason='screen_unavailable' AND ended_at_ms IS NULL") == 0)
        try await capture.pause()
        await capture.handle(.displayChanged)
        #expect(await test.screens.active == false)
        try await capture.stop()
    }

    @Test func criticalConditionsStopSourcesEvenIfGapWriteFails() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        try await capture.start()
        try await eventually { await test.system.active }
        try await test.store.pool.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fail_gap BEFORE INSERT ON capture_gaps
                        BEGIN SELECT RAISE(ABORT, 'disk unavailable'); END
                    """)
        }
        test.clock.state.withLock { $0.thermalState = .critical }
        await capture.tick()
        #expect(await test.screens.active == false)
        #expect(await test.system.active == false)
        #expect(await capture.status().profile == .paused)
        try await test.store.pool.write { db in try db.execute(sql: "DROP TRIGGER fail_gap") }
        await capture.tick()
        #expect(try test.count("SELECT count(*) FROM capture_gaps WHERE reason='thermal_critical'") == 1)
        try await capture.stop()
    }

    @Test func hebrewProvisioningResumesWithoutDuplicateVision() async throws {
        let initial = try ReplaySession()
        await initial.ocr.setHebrewReady(false)
        try await initial.coordinator.start()
        await initial.screens.send(captureFrame(1, pixels: try capturePixels(), keyboard: true))
        try await eventually { initial.coordinator.liveFrames.latest != nil }
        await initial.coordinator.tick()
        await initial.coordinator.waitForIndexing()
        #expect(await initial.coordinator.status().lastError == "rivok_not_provisioned")
        #expect(try initial.count("SELECT count(*) FROM frames WHERE ocr_status='pending' AND hebrew_hint=1") == 1)
        let seq = try initial.count("SELECT published_seq FROM text_observations WHERE id=4")
        #expect(seq > 0)
        try await initial.coordinator.stop()

        let next = try ReplaySession(store: initial.store)
        await next.ocr.setHebrewReady(false)
        try await next.coordinator.start()
        await next.coordinator.waitForIndexing()
        #expect(await next.ocr.calls.isEmpty)
        await next.ocr.setHebrewReady(true)
        await next.coordinator.tick()
        await next.coordinator.waitForIndexing()
        #expect(await next.ocr.calls == [true])
        #expect(try next.count("SELECT published_seq FROM text_observations WHERE id=4") == seq)
        #expect(try next.count("SELECT count(*) FROM text_observations WHERE id IN (4,5,6)") == 3)
        #expect(try next.count("SELECT count(*) FROM frames WHERE ocr_status='done'") == 1)
        try await next.coordinator.stop()
    }

    @Test func deferredWorkSurvivesRestart() async throws {
        let initial = try ReplaySession()
        initial.clock.state.withLock { $0.thermalState = .serious }
        try await initial.coordinator.start()
        await initial.screens.send(captureFrame(1, pixels: try capturePixels(), keyboard: true))
        try await eventually { initial.coordinator.liveFrames.latest != nil }
        try await initial.coordinator.stop()
        let writer = AudioChunkWriter(store: initial.store, encoding: .pcm)
        try await writer.append(tone(.system, start: 0), meetingID: nil)
        try await writer.seal()
        let after = try ReplaySession(store: initial.store)
        await after.speech.setUnavailable(true)
        try await after.coordinator.start()
        await after.coordinator.waitForIndexing()
        #expect(await after.ocr.calls == [true])
        #expect(try after.count("SELECT count(*) FROM audio_segments WHERE asr_status='pending'") == 1)
        #expect(await after.coordinator.status().lastError == "whisper_not_provisioned")
        await after.speech.setUnavailable(false)
        await after.coordinator.tick()
        await after.coordinator.waitForIndexing()
        await after.coordinator.tick()
        await after.coordinator.waitForIndexing()
        #expect(try after.count("SELECT count(*) FROM transcript_chunks") == 1)
        #expect(try after.count("SELECT count(*) FROM text_observations") == 3)
        try await after.coordinator.stop()
    }

    @Test func reconcileAudioViaReadablePacketsAndCloseMeeting() async throws {
        let store = try captureStore()
        try await store.pool.write { db in
            try db.execute(sql: "INSERT INTO meetings(started_at_ms) VALUES(10000)")
        }
        let writer = AudioChunkWriter(store: store, encoding: .pcm)
        try await writer.append(tone(.mic, start: 0), meetingID: 1)
        try await writer.seal()
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE audio_segments SET status='open',ended_at_ms=NULL,byte_size=0;
                    INSERT INTO audio_segments(meeting_id,channel,file_rel_path,status,sample_rate_hz,started_at_ms,
                        monotonic_start_ns) VALUES(1,'system','missing.m4a','open',48000,10000,0)
                    """)
        }
        try AudioRecovery(store: store).reconcile(now: 16_000)
        try AudioRecovery(store: store).reconcile(now: 18_000)
        try RetentionWorker(store: store).run(freeBytes: 100 * gib, now: 19_000)
        try await store.pool.read { db throws -> Void in
            #expect(
                try String.fetchAll(db, sql: "SELECT status FROM audio_segments ORDER BY id") == [
                    "recovered", "pruned",
                ])
            #expect(try Int.fetchOne(db, sql: "SELECT ended_at_ms FROM meetings") == 11_000)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM capture_gaps WHERE reason='crash_recovered'") == 2)
        }
    }
}
