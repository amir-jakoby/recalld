import CoreGraphics
import Foundation
import GRDB
import RecalldCore
import RecalldMedia
import Testing

@testable import RecalldCapture

struct CaptureCoordinatorTests {
    @Test func deleteScreenSelectionEvictsLivePixelsAndCaptureContinuesDuringAMeeting() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        let pixels = try capturePixels()
        try await capture.start()
        try await capture.setManualMicrophone(true)
        try await eventually { await capture.status().meetingID == 1 }
        for index: Int64 in 1...2 {
            test.clock.advance(2000)
            await test.screens.send(captureFrame(index, pixels: pixels))
            try await eventually { capture.liveFrames.latest?.id == index }
        }
        let plan = try await ScreenRemoval.preview(in: test.store, range: 14_000..<14_001)
        #expect(plan.frameCount == 1)
        let other = try ReplaySession()
        await #expect(throws: ArchiveError.denied) { try await other.coordinator.deleteScreens(plan) }
        #expect(try await capture.deleteScreens(plan) == .complete)
        #expect(capture.liveFrames.snapshot(id: 2) == nil)
        #expect(capture.liveFrames.latest?.id == 1)
        #expect(await capture.status().meetingID == 1)
        #expect(await test.screens.active)
        test.clock.advance(2000)
        await test.screens.send(captureFrame(3, pixels: pixels))
        try await eventually { capture.liveFrames.latest?.id == 3 }
        #expect(try test.count("SELECT count(*) FROM segments") == 2)
        #expect(try test.count("SELECT count(*) FROM frames") == 2)
        #expect(try test.count("SELECT count(*) FROM text_observations WHERE frame_id=2") == 0)
        #expect(try test.count("SELECT count(*) FROM meetings WHERE ended_at_ms IS NULL") == 1)
        try await capture.setManualMicrophone(false)
        try await capture.stop()
    }

    @Test func cancellingPendingMicCannotRestartAnEndedMeeting() async throws {
        let permission = PendingPermissionMic()
        let test = try ReplaySession(microphone: permission)
        let capture = test.coordinator
        try await capture.start()
        try await capture.setManualMicrophone(true)
        try await eventually { await permission.waiting }
        #expect(await capture.status().meetingID == 1)
        try await capture.setManualMicrophone(false)
        #expect(await permission.cancelled)
        await permission.grant()
        await capture.tick()
        #expect(await permission.opened == false)
        #expect(await capture.status().meetingID == nil)
        #expect(try test.count("SELECT count(*) FROM meetings WHERE ended_at_ms IS NULL") == 0)
        #expect(try test.count("SELECT count(*) FROM audio_segments WHERE channel='mic'") == 0)
        try await capture.stop()
    }

    @Test func privateBrowsingExclusionSkipsDiaChromeAndSafariIncognitoWindows() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        try await capture.start()
        let pixels = try capturePixels()

        // Chrome and Safari are excluded by title before any AX reads.
        // Only Dia reaches AX. Its private and public frames share a PID.
        test.ax.snapshots.withLock {
            $0 = [
                AXSnapshot(title: "Gmail", text: "secret", isPrivateWindow: true),
                AXSnapshot(title: "GitHub — recalld", text: "public code"),
                AXSnapshot(title: "Gmail", text: "allowed", isPrivateWindow: true),
            ]
        }
        await test.screens.send(
            captureFrame(1, pixels: pixels, bundle: "com.google.Chrome", title: "Bank - Google Chrome - Incognito"))
        await test.screens.send(
            captureFrame(2, pixels: pixels, bundle: "com.apple.Safari", title: "Private Browsing — Start Page"))
        await test.screens.send(captureFrame(3, pixels: pixels, bundle: "company.thebrowser.dia", title: "Gmail"))
        let ordinary = captureFrame(4, pixels: pixels, bundle: "company.thebrowser.dia", title: "GitHub — recalld")
        await test.screens.send(ordinary)
        try await eventually { capture.liveFrames.latest?.id == 1 }
        #expect(test.ax.reads.withLock { $0 } == 2)
        #expect(try test.count("SELECT count(*) FROM frames") == 1)

        // Explicit opt-out allows the next private frame.
        try await capture.setExcludePrivateBrowsing(false)
        let allowed = captureFrame(5, pixels: pixels, bundle: "company.thebrowser.dia", title: "Gmail")
        await test.screens.send(allowed)
        try await eventually { capture.liveFrames.latest?.id == 2 }
        #expect(test.ax.reads.withLock { $0 } == 3)
        #expect(try test.count("SELECT count(*) FROM frames") == 2)
        try await capture.stop()
        let recorded = try await test.store.pool.read { db in
            try Int64.fetchAll(db, sql: "SELECT captured_at_ms FROM frames ORDER BY id")
        }
        #expect(recorded == [ordinary.frame.timeMS, allowed.frame.timeMS])
    }

    @Test func privateBrowsingFailsClosedWhenBrowserAXTimesOutOrIncomplete() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        try await capture.start()
        let pixels = try capturePixels()

        // 1. Dia AX timeout (nil) -> fail closed (dropped).
        // 2. Dia incomplete private check (privateCheckComplete: false) -> fail closed (dropped).
        // 3. Dia confirmed normal window -> captured.
        // 4. Non-browser AX timeout (nil) -> still captured normally.
        test.ax.scriptedReplies.withLock {
            $0 = [
                nil,
                AXSnapshot(title: "New Tab", isPrivateWindow: false, privateCheckComplete: false),
                AXSnapshot(
                    title: "GitHub — recalld", text: "public", isPrivateWindow: false, privateCheckComplete: true),
                nil,
            ]
        }
        await test.screens.send(captureFrame(1, pixels: pixels, bundle: "company.thebrowser.dia", title: "New Tab"))
        await test.screens.send(captureFrame(2, pixels: pixels, bundle: "company.thebrowser.dia", title: "New Tab"))
        let normalDia = captureFrame(3, pixels: pixels, bundle: "company.thebrowser.dia", title: "GitHub — recalld")
        await test.screens.send(normalDia)
        let terminal = captureFrame(4, pixels: pixels, bundle: "com.apple.Terminal", title: "zsh")
        await test.screens.send(terminal)
        try await eventually { capture.liveFrames.latest?.id == 2 }
        #expect(test.ax.reads.withLock { $0 } == 4)
        #expect(try test.count("SELECT count(*) FROM frames") == 2)
        try await capture.stop()
        let recorded = try await test.store.pool.read { db in
            try Int64.fetchAll(db, sql: "SELECT captured_at_ms FROM frames ORDER BY id")
        }
        #expect(recorded == [normalDia.frame.timeMS, terminal.frame.timeMS])
    }

    @Test func browserProofCannotSurvivePermissionLossDuringRead() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        test.ax.trustOnRead.withLock { $0 = false }
        try await capture.start()
        let pixels = try capturePixels()
        await test.screens.send(captureFrame(1, pixels: pixels, bundle: "com.apple.Safari"))
        try await eventually { await capture.admission.unverified == 1 }
        #expect(capture.liveFrames.latest == nil)
        #expect(try test.count("SELECT count(*) FROM frames") == 0)
        test.ax.trustOnRead.withLock { $0 = true }
        test.ax.scriptedReplies.withLock { $0 = [nil] }
        await test.screens.send(captureFrame(2, pixels: pixels, bundle: "com.apple.Safari"))
        try await eventually { await capture.admission.unverified == 2 }
        await test.screens.send(captureFrame(3, pixels: pixels, bundle: "com.apple.Safari"))
        try await eventually { await capture.admission.saved == 1 }
        #expect(try test.count("SELECT count(*) FROM frames") == 1)
        try await capture.stop()
    }

    @Test func browserKeepsKnownPrivateWindowBlockedDuringPermissionLoss() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        test.ax.scriptedReplies.withLock { $0 = [AXSnapshot(isPrivateWindow: true), nil, AXSnapshot(title: "Notes")] }
        try await capture.start()
        let pixels = try capturePixels()
        await test.screens.send(captureFrame(1, pixels: pixels, bundle: "company.thebrowser.dia"))
        try await eventually { await capture.admission.withheld == 1 }
        test.ax.trusted.withLock { $0 = false }
        await test.screens.send(captureFrame(2, pixels: pixels, bundle: "company.thebrowser.dia"))
        try await eventually { await capture.admission.unverified == 1 }
        #expect(capture.liveFrames.latest == nil)
        test.ax.trusted.withLock { $0 = true }
        await test.screens.send(captureFrame(3, pixels: pixels, bundle: "company.thebrowser.dia"))
        try await eventually { await capture.admission.saved == 1 }
        #expect(try test.count("SELECT count(*) FROM frames") == 1)
        try await capture.stop()
    }

    @Test func browserRecoveryDoesNotBackfillOrIndexWithheldFrames() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        try await test.store.pool.write { db in
            try db.execute(
                sql: "INSERT INTO capture_exclusions(rule_type,pattern) VALUES ('window_title_regex','^Blocked')")
        }
        try await capture.start()
        let pixels = try capturePixels()
        let focus = BrowserInspection.Focus(
            window: 7, title: "Notes", bounds: CGRect(x: 1, y: 2, width: 800, height: 600), isPrivate: false)
        let pageTimedOut = BrowserInspection.read(
            focus: { focus }, chrome: { _ in (false, true) }, enrichment: { _ in nil }, confirm: { _ in true })
        test.ax.scriptedReplies.withLock {
            $0 = [
                AXSnapshot(title: "Notes", text: "one"),
                AXSnapshot(title: "Notes", text: "withheld", isPrivateWindow: true),
                nil, AXSnapshot(text: "withheld", privateCheckComplete: false),
                AXSnapshot(title: "Blocked by rule", text: "withheld"),
                pageTimedOut, AXSnapshot(title: "Notes", text: "two"),
            ]
        }
        for index: Int64 in [1, 2, 3, 150, 300, 301, 302] {
            await test.screens.send(
                captureFrame(index, pixels: pixels, bundle: "company.thebrowser.dia", title: "Notes"))
        }
        try await eventually { await capture.admission.saved == 3 }
        let counts = await capture.admission
        #expect(counts.received == 7 && counts.withheld == 2 && counts.unverified == 2)
        #expect(counts.omittedPage == 1 && counts.failed == 0)
        #expect(await test.screens.starts == 1)
        try await capture.stop()
        let times = try await test.store.pool.read { db in
            try Int64.fetchAll(db, sql: "SELECT captured_at_ms FROM frames ORDER BY id")
        }
        #expect(times == [12_000, 612_000, 614_000])
        #expect(try test.count("SELECT count(*) FROM text_observations WHERE source_code=1") == 2)
        #expect(try test.count("SELECT count(*) FROM text_observations WHERE body='withheld'") == 0)
    }

    @Test func replayVisualDeferredBilingualAndSearch() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        test.clock.state.withLock { $0.batteryPercent = 20 }
        try await test.store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO capture_exclusions(rule_type,pattern) VALUES ('window_title_regex','^Private'),('bundle_id','blocked')
                    """)
        }
        try await capture.prepare()
        #expect(await test.screens.starts == 0)
        #expect(await test.system.starts == 0)
        try await capture.start()
        let pixels = try capturePixels()
        await test.screens.send(captureFrame(1, pixels: pixels, bundle: RecalldPaths.development))
        await test.screens.send(captureFrame(2, pixels: pixels, title: "Private example"))
        await test.screens.send(captureFrame(3, pixels: pixels, bundle: "blocked"))
        await test.screens.send(captureFrame(4, pixels: pixels))
        await test.screens.send(captureFrame(5, pixels: pixels, keyboard: true))
        try await eventually { capture.liveFrames.latest?.id == 2 }
        test.clock.advance(10_500)
        await capture.tick()
        #expect(test.ax.reads.withLock { $0 } == 2)
        #expect(await capture.status().profile == .saver)
        #expect(await test.ocr.calls.isEmpty)
        #expect(try test.count("SELECT count(*) FROM frames WHERE ocr_status='pending'") == 2)
        #expect(try test.count("SELECT count(*) FROM text_observations WHERE source_code=1") == 2)
        #expect(try test.count("SELECT heartbeat_at_ms FROM runtime_status") == test.clock.nowMS)
        #expect(try test.count("SELECT ocr_queue_depth FROM runtime_status") == 2)
        test.clock.state.withLock { $0.batteryPercent = nil }
        await capture.tick()
        await capture.waitForIndexing()
        #expect(await test.ocr.calls == [true, false])
        let ids = try await test.store.pool.read { db in
            try Int.fetchAll(db, sql: "SELECT id FROM text_observations ORDER BY published_seq")
        }
        #expect(ids == [5, 9, 8, 10, 4])
        let api = SearchService(store: test.store, media: MediaArchiveReader(), clock: test.clock)
        let hits = try api.call(.search, ["query": .string("פריסה")])
        #expect(hits["items"]?.array?.count == 1)
        let image = try await api.callAsync(.screenshot, ["frame_id": .int(2), "max_width": .int(320)])
        #expect(image["mime_type"] == .string("image/jpeg"))
        #expect((image["image_base64"]?.string?.count ?? 0) > 100)
        try await capture.stop()
        #expect(try test.count("SELECT count(*) FROM runtime_status") == 0)
        #expect(capture.liveFrames.latest == nil)
    }

    @Test func replayMeetingLifecycleAndTranscription() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        try await capture.start()
        try await eventually { await test.system.active }
        #expect(await test.mic.starts == 0)
        try await capture.setMeetingLanguage(.he)
        await test.meetings.send(.input(510, bundle: "dev.call"))
        try await eventually { await test.mic.active }
        #expect(await capture.status().meetingID == 1)
        await test.system.send(.samples(tone(.system, start: 0)))
        await test.mic.send(.samples(tone(.mic, start: 120)))
        await test.system.send(.silent(true))
        try await eventually { try test.count("SELECT count(*) FROM audio_segments WHERE status='open'") == 2 }
        try await eventually { await capture.status().audioSilent }
        test.clock.advance()
        await capture.tick()
        #expect(try test.count("SELECT audio_tap_silent_warning FROM runtime_status") == 1)
        await test.meetings.send(.idle)
        try await eventually { try test.count("SELECT count(*) FROM meetings WHERE ended_at_ms IS NOT NULL") == 1 }
        await capture.waitForIndexing()
        #expect(await test.mic.active == false)
        #expect(await test.system.active)
        #expect(await test.speech.modes == [.he, .he])
        #expect(try test.count("SELECT count(*) FROM audio_segments WHERE asr_status='done' AND meeting_id=1") == 2)
        #expect(
            try test.count(
                "SELECT count(*) FROM transcript_chunks WHERE audio_offset_ms=50 AND length(word_timings_blob)=16") == 2
        )
        let service = SearchService(store: test.store, clock: test.clock)
        let transcript = try service.call(.transcript, ["meeting_id": .int(1)])
        #expect(transcript["items"]?.array?.count == 2)
        let hits = try service.call(.search, ["query": .string("תקין"), "group_by": .string("none")])
        #expect(hits["items"]?.array?.count == 2)
        try await capture.setManualMicrophone(true)
        try await eventually { await test.mic.starts == 2 }
        try await capture.setMeetingLanguage(.en)
        try await capture.setManualMicrophone(false)
        #expect(
            try test.count("SELECT count(*) FROM meetings WHERE language_mode='en' AND ended_at_ms IS NOT NULL") == 1)
        try await capture.stop()
        #expect(await test.system.active == false)
        #expect(try test.count("SELECT count(*) FROM pragma_foreign_key_check") == 0)
    }

    @Test func pausingCancelsInFlightOCRAndReleasesMemory() async throws {
        let blocker = BlockingOCR()
        let test = try ReplaySession(ocr: blocker)
        let capture = test.coordinator
        try await capture.start()
        await test.screens.send(captureFrame(1, pixels: try capturePixels()))
        try await eventually { await blocker.started }
        try await capture.pause()
        try await eventually { await blocker.released }
        #expect(await blocker.wasCancelled)
        // Frame must remain pending (not failed) so resuming indexes it cleanly.
        #expect(try test.count("SELECT count(*) FROM frames WHERE ocr_status='pending'") == 1)
        try await capture.stop()
    }

    @Test func visualFingerprintIgnoresMenuBarAndDetectsContentChange() throws {
        func render(menuGray: CGFloat, contentRect: CGRect?) throws -> CGImage {
            let ctx = try StillStore.canvas(width: 640, height: 400)
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
            // Top menu bar strip (CoreGraphics origin is bottom-left; CGImage.cropping uses top-left).
            ctx.setFillColor(gray: menuGray, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 386, width: 640, height: 14))
            if let rect = contentRect {
                ctx.setFillColor(gray: 0, alpha: 1)
                ctx.fill(rect)
            }
            return try #require(ctx.makeImage())
        }
        let base = try #require(
            VisualFingerprint(image: try render(menuGray: 0.9, contentRect: nil), segmentID: 1, hebrewHint: false))
        let clockTick = try #require(
            VisualFingerprint(image: try render(menuGray: 0.2, contentRect: nil), segmentID: 1, hebrewHint: false))
        let newText = try #require(
            VisualFingerprint(
                image: try render(menuGray: 0.9, contentRect: CGRect(x: 40, y: 120, width: 280, height: 60)),
                segmentID: 1, hebrewHint: false))
        let otherSegment = try #require(
            VisualFingerprint(image: try render(menuGray: 0.9, contentRect: nil), segmentID: 2, hebrewHint: false))
        #expect(base.matches(clockTick))
        #expect(!base.matches(newText))
        #expect(!base.matches(otherSegment))
    }

    @Test func meetingAutoModeSticksToHebrewAfterTwoHebrewUtterances() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        try await capture.start()
        try await eventually { await test.system.active }
        await test.meetings.send(.input(510, bundle: "us.zoom.xos"))
        try await eventually { await test.mic.active }
        // Send 3 separate audio segments chronologically on the same channel in .auto mode;
        // once 2 earlier confirmed Hebrew segments publish, the 3rd later segment receives .he directly.
        for i in 0..<3 {
            let t = Int64(i * 3000)
            await test.mic.send(.samples(tone(.mic, start: t)))
            await test.mic.send(.routeChanged)
            try await eventually {
                try test.count("SELECT count(*) FROM audio_segments WHERE asr_status='done'") >= i + 1
            }
        }
        await test.meetings.send(.idle)
        await capture.waitForIndexing()
        let modes = await test.speech.modes
        #expect(modes.prefix(3) == [.auto, .auto, .he])
        try await capture.stop()
    }

    @Test func indexingWhilePausedDrainsBacklogWithoutCapturingAndHonorsSafetyGuards() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        test.clock.state.withLock { $0.batteryPercent = 20 }
        try await capture.start()
        await test.screens.send(captureFrame(1, pixels: try capturePixels()))
        try await eventually { try test.count("SELECT count(*) FROM frames WHERE ocr_status='pending'") == 1 }
        try await capture.pause()
        #expect(await test.screens.active == false)
        #expect(await test.system.active == false)
        #expect(await capture.status().pausedReason == "user_paused")
        #expect(await capture.status().indexingActive == false)

        // Restoring normal power does not index while indexWhilePaused is off.
        test.clock.state.withLock { $0.batteryPercent = nil }
        await capture.tick()
        #expect(await capture.status().indexingActive == false)
        #expect(try test.count("SELECT count(*) FROM frames WHERE ocr_status='pending'") == 1)

        // Enabling indexWhilePaused drains the backlog while keeping all live capture sources stopped.
        try await capture.setIndexWhilePaused(true)
        await capture.waitForIndexing()
        #expect(await test.screens.active == false)
        #expect(await test.system.active == false)
        #expect(await capture.status().pausedReason == "user_paused")
        #expect(await capture.status().indexingActive == true)
        #expect(try test.count("SELECT count(*) FROM frames WHERE ocr_status='done'") == 1)

        // Safety guards still stop background indexing even when indexWhilePaused is enabled.
        await capture.handle(.lock)
        #expect(await capture.status().indexingActive == false)
        await capture.handle(.unlock)
        #expect(await capture.status().indexingActive == true)
        test.clock.state.withLock { $0.thermalState = .critical }
        await capture.tick()
        #expect(await capture.status().indexingActive == false)
        test.clock.state.withLock { $0.thermalState = .nominal }
        await capture.tick()
        #expect(await capture.status().indexingActive == true)
        try await capture.stop()
    }

    @Test func disablingIndexWhilePausedCancelsInFlightOCRAndReleasesMemory() async throws {
        let blocker = BlockingOCR()
        let test = try ReplaySession(ocr: blocker)
        let capture = test.coordinator
        test.clock.state.withLock { $0.batteryPercent = 20 }
        try await capture.start()
        await test.screens.send(captureFrame(1, pixels: try capturePixels()))
        try await eventually { try test.count("SELECT count(*) FROM frames WHERE ocr_status='pending'") == 1 }
        try await capture.pause()
        test.clock.state.withLock { $0.batteryPercent = nil }
        try await capture.setIndexWhilePaused(true)
        try await eventually { await blocker.started }
        try await capture.setIndexWhilePaused(false)
        try await eventually { await blocker.released }
        #expect(await blocker.wasCancelled)
        #expect(await capture.status().indexingActive == false)
        #expect(try test.count("SELECT count(*) FROM frames WHERE ocr_status='pending'") == 1)
        try await capture.stop()
    }

    @Test func audioPriorityDrainsPendingMeetingAndReleasesOCRBeforeSpeech() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        test.clock.state.withLock { $0.batteryPercent = 20 }
        try await capture.start()
        await test.screens.send(captureFrame(1, pixels: try capturePixels()))
        await test.meetings.send(.input(510, bundle: "us.zoom.xos"))
        try await eventually { await test.mic.active }
        await test.mic.send(.samples(tone(.mic, start: 0)))
        await test.meetings.send(.idle)
        try await eventually { try test.count("SELECT count(*) FROM audio_segments WHERE asr_status='pending'") == 1 }
        try await eventually { try test.count("SELECT count(*) FROM frames WHERE ocr_status='pending'") == 1 }
        // Re-enable indexing while paused: both audio and OCR must drain completely without deadlock.
        try await capture.pause()
        test.clock.state.withLock { $0.batteryPercent = nil }
        try await capture.setIndexWhilePaused(true)
        await capture.waitForIndexing()
        #expect(try test.count("SELECT count(*) FROM audio_segments WHERE asr_status='done'") == 1)
        #expect(try test.count("SELECT count(*) FROM frames WHERE ocr_status='done'") == 1)
        try await capture.stop()
    }

    @Test func zoomSpeakerParserExtractsRemoteNamesAndFiltersUIControls() {
        #expect(MacMeetingContextObserver.parseActiveSpeaker(from: "Talking: Daniel Cohen") == "Daniel Cohen")
        #expect(MacMeetingContextObserver.parseActiveSpeaker(from: "Noa Levi (Host) is talking") == "Noa Levi")
        #expect(MacMeetingContextObserver.parseActiveSpeaker(from: "Yael, active speaker, muted") == "Yael")
        #expect(MacMeetingContextObserver.parseActiveSpeaker(from: "Talking: You") == nil)
        #expect(MacMeetingContextObserver.parseActiveSpeaker(from: "Mute") == nil)
    }

    @Test func onlyPositiveZoomSpeakerStatusesCountAsEvidence() {
        for token in [
            "inactive speaker", "not an active speaker", "not currently speaking", "show active speaker",
            "active speaker view", "switch to active speaker", "not talking",
        ] {
            #expect(MacMeetingContextObserver.parseActiveSpeaker(from: "Lee Avery, \(token), video on") == nil)
        }
        for token in ["talking", "speaking", "active speaker", "currently speaking", "is the active speaker"] {
            #expect(MacMeetingContextObserver.parseActiveSpeaker(from: "Lee Avery, \(token), video on") == "Lee Avery")
        }
    }

    @Test func callAppDetectionCoversZoomTeamsSlackAndGoogleMeet() {
        // Canonical helper-to-main bundle resolution
        #expect(
            MacMeetingContextObserver.canonicalAppBundle(for: "com.tinyspeck.slackmacgap.helper")
                == "com.tinyspeck.slackmacgap")
        #expect(
            MacMeetingContextObserver.canonicalAppBundle(for: "com.google.Chrome.helper.renderer")
                == "com.google.Chrome")
        #expect(
            MacMeetingContextObserver.canonicalAppBundle(for: "company.thebrowser.dia.helper")
                == "company.thebrowser.dia")
        #expect(
            MacMeetingContextObserver.canonicalAppBundle(for: "com.microsoft.teams2.helper")
                == "com.microsoft.teams2")

        // Supported call apps
        for bundle in [
            "us.zoom.xos", "com.microsoft.teams2", "com.microsoft.teams",
            "com.tinyspeck.slackmacgap", "com.tinyspeck.slackmacgap.helper",
            "com.google.Chrome", "company.thebrowser.dia", "company.thebrowser.Browser", "com.apple.Safari",
        ] {
            #expect(MacMeetingContextObserver.isSupportedCallApp(bundle))
        }

        // Window recognition & exit-banner filtering
        #expect(MacMeetingContextObserver.looksLikeMeetingWindow(title: "Zoom Meeting", bundle: "us.zoom.xos"))
        #expect(
            MacMeetingContextObserver.looksLikeMeetingWindow(
                title: "Huddle in #eng - Slack", bundle: "com.tinyspeck.slackmacgap.helper"))
        #expect(
            MacMeetingContextObserver.looksLikeMeetingWindow(
                title: "Q4 Review Meeting | Microsoft Teams", bundle: "com.microsoft.teams2"))
        #expect(
            MacMeetingContextObserver.looksLikeMeetingWindow(
                title: "Meet - abc-defg-hij - Google Chrome", bundle: "com.google.Chrome"))
        #expect(
            MacMeetingContextObserver.looksLikeMeetingWindow(
                title: "Daily Standup - Google Meet - Dia", bundle: "company.thebrowser.dia"))
        #expect(
            !MacMeetingContextObserver.looksLikeMeetingWindow(
                title: "Here's a recap of your meeting", bundle: "us.zoom.xos"))
        #expect(
            !MacMeetingContextObserver.looksLikeMeetingWindow(
                title: "You have left this meeting.", bundle: "us.zoom.xos"))
        #expect(
            !MacMeetingContextObserver.looksLikeMeetingWindow(
                title: "Zoom Workplace", bundle: "us.zoom.xos"))
        #expect(
            !MacMeetingContextObserver.looksLikeMeetingWindow(
                title: "Chat | Acme Integration | Personal | alex@example.test", bundle: "com.microsoft.teams2"))
        #expect(
            !MacMeetingContextObserver.looksLikeMeetingWindow(
                title: "FaceTime", bundle: "com.apple.FaceTime"))
        #expect(
            MacMeetingContextObserver.preferredTitle(calendar: nil, ax: "Daily Standup - Google Meet - Dia")
                == "Daily Standup - Google Meet")
    }

    @Test(arguments: [false, true])
    func callContinuityAndVoiceLearningRequireSeparateZoomObservations(corroborated: Bool) async throws {
        let context = StubMeetingContext(
            snapshot: MeetingContextSnapshot(
                title: "Architecture Sync", activeSpeaker: "Daniel Cohen", calendarUID: "cal-1",
                calendarAttendees: ["Daniel Cohen"], callWindowOpen: true))
        let diarizer = StubSpeakerDiarizer(
            output: DiarizationOutput(
                turns: [SpeakerTurn(speakerID: 0, startMS: 0, endMS: 50_000)],
                centroids: [0: [1, 0, 0, 0]]))
        let test = try ReplaySession(
            diarizer: diarizer, meetingContext: context, meetingGraceWindow: .seconds(10))
        await test.speech.setUtteranceDuration(1900)
        let capture = test.coordinator
        try await capture.start()
        try await eventually { await test.system.active }
        await test.meetings.send(.input(510, bundle: "us.zoom.xos"))
        try await eventually { await test.mic.active }
        try await eventually { await capture.status().activeSpeaker == "Daniel Cohen" }
        #expect(await capture.status().meetingTitle == "Architecture Sync")
        #expect(await capture.status().meetingBundle == "us.zoom.xos")

        // Brief idle drop (e.g. AirPods / display audio switch while moving screens) must keep the SAME meeting_id.
        await test.meetings.send(.idle)
        await test.meetings.send(.input(510, bundle: "us.zoom.xos"))
        await test.system.send(.samples(tone(.system, start: 0, ms: 2000)))
        await test.mic.send(.samples(tone(.mic, start: 100, ms: 2000)))
        try await eventually { try test.count("SELECT count(*) FROM audio_segments WHERE status='open'") == 2 }
        #expect(await capture.status().meetingID == 1)
        #expect(try test.count("SELECT count(*) FROM meetings") == 1)

        try await eventually {
            try test.count("SELECT count(*) FROM meeting_speaker_hints WHERE source='zoom_ax'") == 1
        }
        if corroborated {
            // A route change finalizes the first recording. A later poll is evidence for
            // another remote turn, independent of the first poll and the invitation.
            test.clock.advance(6000)
            await test.system.send(.samples(tone(.system, start: 6000, rate: 44_100, ms: 2000)))
            try await eventually {
                try test.count("SELECT count(*) FROM audio_segments WHERE meeting_id=1 AND channel='system'") == 2
                    && test.count(
                        "SELECT count(DISTINCT observed_at_ms) FROM meeting_speaker_hints WHERE source='zoom_ax'") == 2
            }
        }

        // End the call cleanly (closing via pause + indexWhilePaused drains transcription + diarization).
        try await capture.setIndexWhilePaused(true)
        try await capture.pause()
        await capture.waitForIndexing()

        #expect(try test.count("SELECT count(*) FROM meetings WHERE id=1 AND diarization_status='done'") == 1)
        let labels = try await test.store.pool.read { db in
            try String.fetchAll(
                db, sql: "SELECT speaker_label FROM transcript_chunks WHERE meeting_id=1 AND channel='system'")
        }
        #expect(labels == (corroborated ? ["Daniel Cohen", "Daniel Cohen"] : ["Speaker 1"]))
        if corroborated {
            #expect(try test.count("SELECT count(*) FROM speakers WHERE display_name='Daniel Cohen'") == 1)
            #expect(
                try test.count(
                    "SELECT count(*) FROM meeting_speakers WHERE meeting_id=1 AND speaker_label='Daniel Cohen'") == 1)
        } else {
            #expect(try test.count("SELECT count(*) FROM speakers") == 0)
            #expect(
                try test.count("SELECT count(*) FROM meeting_speakers WHERE meeting_id=1 AND speaker_label='Speaker 1'")
                    == 1)
        }
        // Post-call local brief and semantic vectors are also generated automatically once transcription drains.
        #expect(try test.count("SELECT count(*) FROM meetings WHERE id=1 AND brief_status='done'") == 1)
        #expect(try test.count("SELECT count(*) FROM meeting_briefs WHERE meeting_id=1") == 1)
        #expect(try test.count("SELECT count(*) FROM semantic_vectors WHERE item_kind='brief' AND item_id=1") == 1)
        try await capture.stop()
    }

    @Test func rewindWrapsWithoutChangingSampleOrderOrPacketPhase() {
        var ring = LiveRewindBuffer(maxSeconds: 2)
        var expected: [Float] = []
        for (size, rate) in [(31_999, 16_000), (512, 48_000), (800, 44_100), (9_000, 8_000), (100_001, 48_000)] {
            let samples = (0..<size).map { Float($0) }
            let ratio = Double(rate) / 16_000
            expected += (0..<Int(Double(size) / ratio)).map { samples[Int(Double($0) * ratio)] }
            ring.append(samples: samples, sampleRate: rate)
            #expect(ring.snapshot(lastSeconds: 2) == Array(expected.suffix(32_000)))
            #expect(ring.snapshot(lastSeconds: 1) == Array(expected.suffix(16_000)))
        }
        ring.clear()
        ring.append(samples: [3, 2, 1], sampleRate: 16_000)
        #expect(ring.snapshot(lastSeconds: 1) == [3, 2, 1])
    }

    @Test func liveRewindBufferMaintainsBoundedWindowAndResamplesCleanly() {
        var buffer = LiveRewindBuffer(maxSeconds: 2)
        // 48 kHz -> 16 kHz (3:1 decimation): 3 seconds of 48 kHz = 144,000 samples -> capped to 2s = 32,000 samples.
        let chunk = [Float](repeating: 0.25, count: 48_000)
        buffer.append(samples: chunk, sampleRate: 48_000)
        buffer.append(samples: chunk, sampleRate: 48_000)
        buffer.append(samples: chunk, sampleRate: 48_000)
        #expect(buffer.snapshot(lastSeconds: 10).count == 32_000)
        #expect(buffer.snapshot(lastSeconds: 1).count == 16_000)
        buffer.clear()
        #expect(buffer.snapshot(lastSeconds: 10).isEmpty)
    }

    @Test func zoom6TopicAndGalleryTileSpeakerParsing() {
        #expect(
            MacMeetingContextObserver.parseZoomMeetingTopic(from: "Jordan Lee's Zoom Meeting")
                == "Jordan Lee's Zoom Meeting")
        #expect(MacMeetingContextObserver.parseZoomMeetingTopic(from: "Zoom Meeting") == nil)
        #expect(MacMeetingContextObserver.parseZoomMeetingTopic(from: "Mute my audio") == nil)
        #expect(
            MacMeetingContextObserver.parseActiveSpeaker(from: "Daniel Cohen, Computer audio unmuted, talking")
                == "Daniel Cohen")
        #expect(
            MacMeetingContextObserver.parseActiveSpeaker(from: "Jordan Lee (Me), Computer audio unmuted, talking")
                == nil)
        #expect(
            MacMeetingContextObserver.parseZoomGalleryParticipant(
                from: "Alex Rivera, Computer audio unmuted, Video on", localUserLower: "jordan lee") == "Alex Rivera")
        #expect(
            MacMeetingContextObserver.parseZoomGalleryParticipant(
                from: "Jordan Lee, Computer audio unmuted, Video on", localUserLower: "jordan lee") == nil)
        #expect(
            MacMeetingContextObserver.parseZoomGalleryParticipant(
                from: "\u{041E}tt\u{0435}r Notetaker, Computer audio muted, Video off", localUserLower: "jordan lee")
                == nil)
        #expect(
            MacMeetingContextObserver.parseActiveSpeaker(
                from: "Talking: Jordan Lee", localUserLower: "jordan lee") == nil)
        #expect(
            MacMeetingContextObserver.parseActiveSpeaker(
                from: "\u{041E}tt\u{0435}r Notetaker is talking", localUserLower: "jordan lee") == nil)
        #expect(
            MacMeetingContextObserver.parseActiveSpeaker(
                from: "Conference Room West is speaking") == nil)
    }

    @Test func backgroundMeetingPollerCapturesOpenMeetingAppWithoutActiveAudioMeeting() async throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(
            CGContext(
                data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 320 * 4,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 0.1, green: 0.3, blue: 0.6, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        let img = try #require(ctx.makeImage())
        let snap = BackgroundWindowSnapshot(
            image: img, windowID: 4242, bundleID: "us.zoom.xos", appName: "Zoom",
            title: "Zoom Meeting", scale: 1.0, watchedWindowID: nil, slideChangeScore: 1.0, isSlideKeyframe: true)
        let capturer = StubCallWindowCapturer(snapshot: snap)
        let test = try ReplaySession(callWindow: capturer, callWindowInterval: .milliseconds(30))
        try await test.coordinator.start()
        try await eventually {
            try test.count("SELECT count(*) FROM frames WHERE capture_kind='call_window'") >= 1
        }
        let appBundle = try await test.store.pool.read { db in
            try String.fetchOne(
                db,
                sql: """
                    SELECT a.bundle_id FROM frames f
                    JOIN segments s ON s.id=f.segment_id JOIN apps a ON a.id=s.app_id
                    WHERE f.capture_kind='call_window' LIMIT 1
                    """)
        }
        #expect(appBundle == "us.zoom.xos")
        try await test.coordinator.stop()
    }

    @Test func blankInteriorGuardRejectsZombieWindowAndAcceptsRealContent() throws {
        let cs = CGColorSpaceCreateDeviceRGB()
        let blankCtx = try #require(
            CGContext(
                data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 320 * 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        blankCtx.setFillColor(red: 0.16, green: 0.16, blue: 0.16, alpha: 1)
        blankCtx.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        // Draw tiny traffic-light dots in top-left titlebar — should STILL be detected as blank interior!
        blankCtx.setFillColor(red: 1, green: 0.3, blue: 0.3, alpha: 1)
        blankCtx.fill(CGRect(x: 10, y: 186, width: 10, height: 10))
        let blankImg = try #require(blankCtx.makeImage())
        #expect(MacCallWindowCapturer.isBlankInterior(blankImg))

        let realCtx = try #require(
            CGContext(
                data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 320 * 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        realCtx.setFillColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 1)
        realCtx.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        realCtx.setFillColor(red: 0.9, green: 0.92, blue: 0.96, alpha: 1)
        realCtx.fill(CGRect(x: 40, y: 40, width: 220, height: 100))
        let realImg = try #require(realCtx.makeImage())
        #expect(!MacCallWindowCapturer.isBlankInterior(realImg))
    }

    @Test func autoTranscribeDuringCallsToggleControlsLiveCallAudioIndexing() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        try await capture.start()
        try await eventually { await test.system.active }

        // Start a live call and verify: with autoTranscribeDuringCalls = false, audio indexing stays deferred.
        try await capture.setAutoTranscribeDuringCalls(false)
        await test.meetings.send(.input(510, bundle: "us.zoom.xos"))
        try await eventually { await test.mic.active }
        let file = try test.store.paths.mediaFile("seg-live.wav", audio: true)
        try Data(repeating: 0, count: 64).write(to: file)
        try await test.store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO audio_segments(meeting_id,channel,file_rel_path,started_at_ms,ended_at_ms,
                        monotonic_start_ns,sample_rate_hz,byte_size,status,asr_status)
                    VALUES(1,'system','seg-live.wav',1000,61000,1000000,16000,64,'finalized','pending')
                    """)
        }
        await capture.tick()
        await capture.waitForIndexing()
        #expect(try test.count("SELECT count(*) FROM audio_segments WHERE asr_status='pending'") == 1)

        // Turning autoTranscribeDuringCalls ON immediately transcribes the finalized segment while the call is still live!
        try await capture.setAutoTranscribeDuringCalls(true)
        try await eventually {
            try test.count("SELECT count(*) FROM audio_segments WHERE asr_status='done'") == 1
        }
        #expect(await capture.status().meetingID == 1)
        try await capture.stop()
    }

    @Test func callWindowPollerStopsAfterMeetingEndsViaGraceWindowAndIgnoresIdleWindows() async throws {
        #expect(MacCallWindowCapturer.isIdleMeetingAppWindow(title: "Zoom Workplace", bundle: "us.zoom.xos"))
        #expect(
            MacCallWindowCapturer.isIdleMeetingAppWindow(
                title: "Chat | Acme Integration | Personal | alex@example.test", bundle: "com.microsoft.teams2"))
        #expect(!MacCallWindowCapturer.isIdleMeetingAppWindow(title: "Zoom Meeting", bundle: "us.zoom.xos"))
        #expect(
            !MacCallWindowCapturer.isIdleMeetingAppWindow(
                title: "Q4 Sync Meeting | Microsoft Teams", bundle: "com.microsoft.teams2"))

        let counter = CountingCallWindowCapturer()
        let test = try ReplaySession(
            meetingGraceWindow: .milliseconds(40),
            callWindow: counter, callWindowInterval: .milliseconds(25))
        try await test.coordinator.start()
        try await eventually { await test.system.active }
        await test.meetings.send(.input(510, bundle: "us.zoom.xos"))
        try await eventually { await counter.callCount >= 1 }
        // Meeting ends via grace window (no second detector signal after grace expires).
        await test.meetings.send(.idle)
        try await eventually { try test.count("SELECT count(*) FROM meetings WHERE ended_at_ms IS NOT NULL") == 1 }
        await test.coordinator.tick()
        let afterEnd = await counter.callCount
        // Polling must stop cleanly once the meeting ends.
        try await eventually { await counter.resetCount >= 1 }
        await test.coordinator.tick()
        #expect(await counter.callCount <= afterEnd + 1)
        try await test.coordinator.stop()
    }

    @Test func indexNowDrainsPendingFramesEvenWhenPausedWithIndexWhilePausedOff() async throws {
        let test = try ReplaySession()
        let capture = test.coordinator
        try await capture.setIndexWhilePaused(false)
        try await capture.start()
        try await eventually { await test.screens.active }
        try await capture.pause()

        // Write a finalized pending frame while paused so normal indexing stays off.
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(
            CGContext(
                data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 120 * 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        let img = try #require(ctx.makeImage())
        let writer = HEVCChunkWriter(store: test.store)
        let frame = Frame(
            timeMS: 2_000, monotonicNS: 2_000_000,
            display: Display(uuid: "paused-still", width: 120, height: 80, scale: 1),
            bundle: "com.apple.Terminal", app: "Terminal", title: "build", window: 1)
        _ = try await writer.appendBackgroundStill(frame: frame, image: img, hebrewHint: false)
        await capture.tick()
        #expect(try test.count("SELECT count(*) FROM frames WHERE ocr_status='pending'") == 1)

        // One-shot indexNow drains the pending frame immediately even while paused!
        await capture.indexNow()
        try await eventually {
            try test.count("SELECT count(*) FROM frames WHERE ocr_status='pending'") == 0
        }
        try await capture.stop()
    }
}

private actor CountingCallWindowCapturer: CallWindowCapturing {
    private(set) var callCount = 0
    private(set) var resetCount = 0
    func captureIfBackground(callBundle: String, exclusions: CaptureExclusions) async -> BackgroundWindowSnapshot? {
        callCount += 1
        return nil
    }
    func reset() async { resetCount += 1 }
}

private actor StubCallWindowCapturer: CallWindowCapturing {
    private var snapshot: BackgroundWindowSnapshot?
    init(snapshot: BackgroundWindowSnapshot) { self.snapshot = snapshot }
    func captureIfBackground(callBundle: String, exclusions: CaptureExclusions) async -> BackgroundWindowSnapshot? {
        nil
    }
    func captureAnyBackgroundMeetingWindow(exclusions: CaptureExclusions) async -> BackgroundWindowSnapshot? {
        defer { snapshot = nil }
        return snapshot
    }
    func reset() async {}
}

private struct StubMeetingContext: MeetingContextObserving {
    let snapshot: MeetingContextSnapshot
    func observe(pid: pid_t, bundle: String, at nowMS: Int64) async -> MeetingContextSnapshot? { snapshot }
}

private struct StubSpeakerDiarizer: MeetingDiarizing {
    let output: DiarizationOutput
    func hasModel() async -> Bool { true }
    func diarize(segments: [DiarizationAudioSegment]) async throws -> DiarizationOutput { output }
    func releaseMemory() async {}
}

private actor BlockingOCR: ScreenTextExtracting {
    private(set) var started = false
    private(set) var wasCancelled = false
    private(set) var released = false
    private var waiting: CheckedContinuation<Void, Never>?

    func warmUp() async {}
    func releaseMemory() async { released = true }

    private func unblock() {
        wasCancelled = true
        waiting?.resume()
        waiting = nil
    }

    func recognize(_ image: CGImage, hints: OCRHints) async -> OCRExtraction {
        started = true
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    wasCancelled = true
                    continuation.resume()
                } else {
                    waiting = continuation
                }
            }
        } onCancel: {
            Task { await self.unblock() }
        }
        return OCRExtraction([], failed: false)
    }
}

private actor PendingPermissionMic: AudioCapturing {
    private let answers = AsyncStream<Bool>.makeStream()
    private(set) var waiting = false
    private(set) var cancelled = false
    private(set) var opened = false

    func grant() {
        answers.continuation.yield(true)
        answers.continuation.finish()
    }

    func start(exclusions: CaptureExclusions) async throws -> AsyncStream<AudioCaptureEvent> {
        waiting = true
        var iterator = answers.stream.makeAsyncIterator()
        _ = await iterator.next()
        cancelled = Task.isCancelled
        try Task.checkCancellation()
        opened = true
        return AsyncStream { $0.finish() }
    }

    func stop() {}
}
