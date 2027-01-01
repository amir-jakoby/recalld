import CoreGraphics
import CoreVideo
import Foundation
import RecalldCore
import Synchronization
import Testing

@testable import RecalldCapture
@testable import RecalldMedia

struct EnergyOptimizationTests {
    @Test func i2ProcessCacheMatchesUncachedInventoryHandlesPIDReuseAndChecksTerminationLate() {
        var cache = MacCallWindowCapturer.ProcessBundleCache()
        var bundleReads: [pid_t: Int] = [:]
        var terminationReads: [pid_t: Int] = [:]

        func probe(
            pid: pid_t, startSec: UInt64?, bundle: String?, terminated: Bool = false
        ) -> MacCallWindowCapturer.RunningAppProbe {
            let token = startSec.map {
                MacCallWindowCapturer.ProcessStartToken(pid: pid, startSec: $0, startUsec: 42)
            }
            return MacCallWindowCapturer.RunningAppProbe(
                pid: pid,
                token: token,
                readBundle: {
                    bundleReads[pid, default: 0] += 1
                    return bundle
                },
                isTerminated: {
                    terminationReads[pid, default: 0] += 1
                    return terminated
                }
            )
        }

        // Round 1: 1 unrelated background app, 1 browser, 1 dedicated meeting app (Zoom), 1 terminated Slack, 1 unverified PID.
        let round1 = [
            probe(pid: 100, startSec: 1000, bundle: "com.apple.Finder"),
            probe(pid: 200, startSec: 2000, bundle: "company.thebrowser.dia"),
            probe(pid: 300, startSec: 3000, bundle: "us.zoom.xos"),
            probe(pid: 400, startSec: 4000, bundle: "com.tinyspeck.slackmacgap", terminated: true),
            probe(pid: 500, startSec: nil, bundle: "com.google.Chrome"),
            probe(pid: 600, startSec: 6000, bundle: ""),
        ]
        var uncached = MacCallWindowCapturer.ProcessBundleCache()
        let baseline1 = MacCallWindowCapturer.collectCandidates(
            frontBundle: "com.apple.Terminal", frontPID: 10, apps: round1, cache: &uncached, cacheEnabled: false)
        bundleReads.removeAll()
        terminationReads.removeAll()

        let cached1 = MacCallWindowCapturer.collectCandidates(
            frontBundle: "com.apple.Terminal", frontPID: 10, apps: round1, cache: &cache, cacheEnabled: true)
        #expect(cached1.bundles == baseline1.bundles)
        #expect(cached1.pidMap == baseline1.pidMap)
        #expect(cached1.pidMap[200] == "company.thebrowser.dia")
        #expect(cached1.pidMap[300] == "us.zoom.xos")
        #expect(cached1.pidMap[400] == nil)  // terminated Slack excluded
        #expect(cached1.pidMap[500] == "com.google.chrome")  // unverified token still resolved uncached
        // Late isTerminated: Finder (100) and empty bundle (600) must never have isTerminated called.
        #expect(terminationReads[100] == nil)
        #expect(terminationReads[600] == nil)
        #expect(terminationReads[200] == 1)
        #expect(terminationReads[300] == 1)
        #expect(terminationReads[400] == 1)

        // Round 2: steady inventory -> verified PIDs hit cache (0 extra bundle reads), unverified PID 500 & empty 600 re-read.
        bundleReads.removeAll()
        terminationReads.removeAll()
        let cached2 = MacCallWindowCapturer.collectCandidates(
            frontBundle: "com.apple.Terminal", frontPID: 10, apps: round1, cache: &cache, cacheEnabled: true)
        #expect(cached2.pidMap == cached1.pidMap)
        #expect(bundleReads[100] == nil)
        #expect(bundleReads[200] == nil)
        #expect(bundleReads[300] == nil)
        #expect(bundleReads[400] == nil)
        #expect(bundleReads[500] == 1)  // unverified identity never cached
        #expect(bundleReads[600] == 1)  // empty bundle never cached

        // Round 3: PID 100 reused by Zoom with a new startSec -> invalidates stale Finder entry and discovers Zoom!
        // Also Zoom (300) becomes frontmost -> excluded as frontmost dedicated app, while new PID 100 Zoom is also frontCanon.
        bundleReads.removeAll()
        let round3 = [
            probe(pid: 100, startSec: 9999, bundle: "com.google.Chrome"),
            probe(pid: 200, startSec: 2000, bundle: "company.thebrowser.dia"),
            probe(pid: 300, startSec: 3000, bundle: "us.zoom.xos"),
        ]
        let cached3 = MacCallWindowCapturer.collectCandidates(
            frontBundle: "us.zoom.xos", frontPID: 300, apps: round3, cache: &cache, cacheEnabled: true)
        #expect(bundleReads[100] == 1)  // PID reuse detected via startSec mismatch
        #expect(bundleReads[200] == nil)  // Dia still cached
        #expect(bundleReads[300] == nil)  // Zoom still cached
        #expect(cached3.pidMap == [100: "com.google.chrome", 200: "company.thebrowser.dia"])
    }

    @Test func i3CoordinatorSharesFreshCapacityAndUsesDedicatedExternalCallProbe() async throws {
        final class CountingEnvironment: CaptureEnvironment {
            let conditionsCount = Mutex(0)
            let externalCallCount = Mutex(0)
            private let time = Mutex<Int64>(20_000)
            var nowMS: Int64 { time.withLock { $0 } }
            var monotonicNS: Int64 { (nowMS - 10_000) * 1_000_000 }
            func advance(_ ms: Int64) { time.withLock { $0 += ms } }

            func conditions() -> CaptureConditions {
                conditionsCount.withLock { $0 += 1 }
                return CaptureConditions(
                    freeBytes: 88 * RetentionWorker.gib, accessibility: true, screenAccess: true,
                    inExternalCall: false)
            }

            func hasExternalCall() -> Bool {
                externalCallCount.withLock { $0 += 1 }
                return false
            }
        }

        let env = CountingEnvironment()
        let store = try captureStore()
        let screens = ReplayFeed<CapturedFrame>()
        let events = ReplayFeed<CaptureLifecycleEvent>()
        let mic = ReplayFeed<AudioCaptureEvent>()
        let system = ReplayFeed<AudioCaptureEvent>()
        let meetings = ReplayFeed<MeetingSignal>()
        let coordinator = CaptureCoordinator(
            store: store, environment: env, lifecycle: events, visual: screens, ax: ReplayAX(),
            system: system, mic: mic, meetings: meetings, ocr: ReplayOCR(), transcriber: ReplaySpeech(),
            videoWriter: HEVCChunkWriter(store: store) { _, _ in throw VideoError.status(-12908) },
            audioWriter: AudioChunkWriter(store: store, encoding: .pcm))

        try await coordinator.start()
        let status = await coordinator.status()
        #expect(status.freeBytes == 88 * RetentionWorker.gib)
        #expect(status.freeBytesUpdatedAtNS == env.monotonicNS)

        let condBeforeMeeting = env.conditionsCount.withLock { $0 }
        let extBeforeMeeting = env.externalCallCount.withLock { $0 }
        await meetings.send(.input(99, bundle: "us.zoom.xos"))
        try await eventually { env.externalCallCount.withLock { $0 } > extBeforeMeeting }
        // Meeting transition must query hasExternalCall() directly instead of full conditions().
        #expect(env.conditionsCount.withLock { $0 } == condBeforeMeeting)
        #expect(env.externalCallCount.withLock { $0 } == extBeforeMeeting + 1)

        try await coordinator.stop()
    }

    @Test func g1BlankWindowCacheSurvivesActiveFocusSwitchesReconcilesAt60sAndAutoFallsBack() {
        let tokenDia = MacCallWindowCapturer.ProcessStartToken(pid: 200, startSec: 111, startUsec: 1)
        let tokenSlack = MacCallWindowCapturer.ProcessStartToken(pid: 300, startSec: 222, startUsec: 2)
        let candidates: [pid_t: String] = [
            200: "company.thebrowser.dia",
            300: "com.tinyspeck.slackmacgap",
        ]
        let tokens: [pid_t: MacCallWindowCapturer.ProcessStartToken] = [200: tokenDia, 300: tokenSlack]

        func cgWindow(
            id: UInt32, pid: pid_t, title: String?, w: Double = 1200, h: Double = 800,
            layer: Int? = 0, onScreen: Bool = true
        ) -> [String: Any] {
            var dict: [String: Any] = [
                kCGWindowNumber as String: id,
                kCGWindowOwnerPID as String: pid,
                kCGWindowBounds as String: ["X": 0.0, "Y": 0.0, "Width": w, "Height": h],
                kCGWindowIsOnscreen as String: onScreen,
            ]
            if let layer { dict[kCGWindowLayer as String] = layer }
            if let title { dict[kCGWindowName as String] = title }
            return dict
        }

        var cache = MacCallWindowCapturer.BlankWindowResolutionCache()
        let t0: Int64 = 10_000_000_000

        // 1. First poll with blank Dia (10) & blank Slack (20) must run full SCK scan.
        let windows1 = [
            cgWindow(id: 10, pid: 200, title: ""),
            cgWindow(id: 20, pid: 300, title: "   \n"),
            cgWindow(id: 30, pid: 999, title: "Xcode - Editor.swift"),
        ]
        let d1 = cache.evaluate(
            windows: windows1, candidates: candidates, tokensByPID: tokens, frontPID: 999, nowNS: t0,
            cacheEnabled: true, shadowEnabled: false)
        guard case .fullScan(let keys1, let reconcile1, let shadow1) = d1 else {
            Issue.record("Expected initial fullScan, got \(d1)")
            return
        }
        #expect(keys1.count == 2 && !reconcile1 && !shadow1)

        // Record SCK confirming both 10 and 20 are blank and no eligible meeting window exists.
        cache.recordScanResult(
            blankKeys: keys1,
            sckTitlesByWindowID: [10: "", 20: " ", 30: "Xcode - Editor.swift"],
            eligibleCandidateBundles: [],
            wasReconciliation: false,
            wasShadowCheck: false,
            nowNS: t0)

        // 2. Active desktop work: user switches focus to another app (PID 888), reorders windows,
        // changes unrelated titles -> BOTH blank windows remain resolved -> SCK is skipped!
        let windows2 = [
            cgWindow(id: 40, pid: 888, title: "Terminal - swift test"),
            cgWindow(id: 20, pid: 300, title: ""),
            cgWindow(id: 10, pid: 200, title: ""),
        ]
        let d2 = cache.evaluate(
            windows: windows2, candidates: candidates, tokensByPID: tokens, frontPID: 888,
            nowNS: t0 + 6_000_000_000, cacheEnabled: true, shadowEnabled: false)
        #expect(d2 == .skipResolvedBlanks)

        // 3. Missing title key ALWAYS forces full scan even with resolved blanks present.
        let windowsMissingKey = [
            cgWindow(id: 10, pid: 200, title: ""),
            cgWindow(id: 11, pid: 200, title: nil),
        ]
        let dMissing = cache.evaluate(
            windows: windowsMissingKey, candidates: candidates, tokensByPID: tokens, frontPID: 888,
            nowNS: t0 + 12_000_000_000, cacheEnabled: true, shadowEnabled: false)
        if case .fullScan(_, let rec, _) = dMissing {
            #expect(!rec)
        } else {
            Issue.record("Missing title key must force fullScan")
        }

        // 4. Owner of blank window 10 (Dia, PID 200) becomes frontmost -> clears Dia's entries (per A1),
        // forcing a fresh scan when Dia still has a blank window, while Slack (PID 300) stays cached.
        let dFront = cache.evaluate(
            windows: windows2, candidates: candidates, tokensByPID: tokens, frontPID: 200,
            nowNS: t0 + 18_000_000_000, cacheEnabled: true, shadowEnabled: false)
        guard case .fullScan(let keysFront, false, false) = dFront else {
            Issue.record("Frontmost owner transition must invalidate that owner's resolved blanks")
            return
        }
        #expect(cache.resolvedBlanks.allSatisfy { $0.ownerPID == 300 })
        // Re-resolve Dia at t0 + 18s.
        cache.recordScanResult(
            blankKeys: keysFront,
            sckTitlesByWindowID: [10: "", 20: ""],
            eligibleCandidateBundles: [],
            wasReconciliation: false,
            wasShadowCheck: false,
            nowNS: t0 + 18_000_000_000)

        // 5. At >= 60s since last reconciliation (t0 + 18s + 60s), reconciliation triggers.
        let tReconcile = t0 + 78_000_000_000
        let dRec = cache.evaluate(
            windows: windows2, candidates: candidates, tokensByPID: tokens, frontPID: 888,
            nowNS: tReconcile, cacheEnabled: true, shadowEnabled: false)
        guard case .fullScan(let keysRec, true, false) = dRec else {
            Issue.record("Expected 60s reconciliation fullScan, got \(dRec)")
            return
        }

        // Suppose reconciliation discovers a hidden meeting window in Dia -> automatic per-app fallback!
        cache.recordScanResult(
            blankKeys: keysRec,
            sckTitlesByWindowID: [10: "Google Meet - standup", 20: ""],
            eligibleCandidateBundles: ["company.thebrowser.dia"],
            wasReconciliation: true,
            wasShadowCheck: false,
            nowNS: tReconcile)
        #expect(cache.disabledApps.contains("company.thebrowser.dia"))
        #expect(!cache.disabledApps.contains("com.tinyspeck.slackmacgap"))

        // Dia now forces full scans until relaunch, even if CG still claims blank,
        // while a Slack-only blank inventory still skips SCK cleanly.
        let dDiaDisabled = cache.evaluate(
            windows: [cgWindow(id: 10, pid: 200, title: "")], candidates: candidates, tokensByPID: tokens,
            frontPID: 888, nowNS: tReconcile + 6_000_000_000, cacheEnabled: true, shadowEnabled: false)
        if case .fullScan = dDiaDisabled {
            // Expected
        } else {
            Issue.record("Auto-fallback app must keep running full scans")
        }

        let dSlackStillCached = cache.evaluate(
            windows: [cgWindow(id: 20, pid: 300, title: "")], candidates: candidates, tokensByPID: tokens,
            frontPID: 888, nowNS: tReconcile + 6_000_000_000, cacheEnabled: true, shadowEnabled: false)
        #expect(dSlackStillCached == .skipResolvedBlanks)
    }

    @Test func g1DeterministicMatcherFastNegativeExcludesUnmatchedDedicatedApps() {
        #expect(MacMeetingContextObserver.hasGeneralMeetingTitleMatcher(for: "us.zoom.xos"))
        #expect(MacMeetingContextObserver.hasGeneralMeetingTitleMatcher(for: "com.tinyspeck.slackmacgap"))
        #expect(MacMeetingContextObserver.hasGeneralMeetingTitleMatcher(for: "com.microsoft.teams2"))
        #expect(MacMeetingContextObserver.hasGeneralMeetingTitleMatcher(for: "com.apple.FaceTime"))
        #expect(MacMeetingContextObserver.hasGeneralMeetingTitleMatcher(for: "company.thebrowser.dia"))
        // Webex/Spark have no accepting branch in looksLikeMeetingWindow -> deterministic fast-negative.
        #expect(!MacMeetingContextObserver.hasGeneralMeetingTitleMatcher(for: "com.cisco.webexmeetingsapp"))
        #expect(!MacMeetingContextObserver.hasGeneralMeetingTitleMatcher(for: "cisco-systems.spark"))

        var cache = MacCallWindowCapturer.ProcessBundleCache()
        let probes = [
            MacCallWindowCapturer.RunningAppProbe(
                pid: 700,
                token: .init(pid: 700, startSec: 1, startUsec: 1),
                readBundle: { "com.cisco.webexmeetingsapp" },
                isTerminated: { false }),
            MacCallWindowCapturer.RunningAppProbe(
                pid: 701,
                token: .init(pid: 701, startSec: 1, startUsec: 1),
                readBundle: { "cisco-systems.spark" },
                isTerminated: { false }),
        ]
        let inv = MacCallWindowCapturer.collectCandidates(
            frontBundle: "com.apple.Terminal", frontPID: 10, apps: probes, cache: &cache, cacheEnabled: true)
        #expect(inv.bundles.isEmpty && inv.pidMap.isEmpty)
    }

    @Test func liveVisionComparesAllRowsIncludingChromaAndAttachments() throws {
        let a = try make420vBuffer(width: 128, height: 96)
        let b = try make420vBuffer(width: 128, height: 96)
        let y = try make420vBuffer(width: 128, height: 96) { bytes, stride in
            bytes[stride * 31 + 127] &+= 1
        }
        let uv = try make420vBuffer(
            width: 128, height: 96, mutateUV: { bytes, stride in bytes[stride * 41 + 127] &+= 1 })
        let both = try make420vBuffer(
            width: 128, height: 96, mutateY: { bytes, _ in bytes[0] &+= 1 },
            mutateUV: { bytes, stride in bytes[stride * 47] &+= 1 })
        let matrix = try make420vBuffer(width: 128, height: 96, matrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4)
        #expect(a.visionChangedRows(from: b)?.isEmpty == true)
        #expect(a.visionChangedRows(from: y) == 31..<32)
        #expect(a.visionChangedRows(from: uv) == 82..<84)
        #expect(a.visionChangedRows(from: both) == 0..<96)
        #expect(a.visionChangedRows(from: matrix) == nil)
        #expect(a.visionChangedRows(from: try make420vBuffer(width: 64, height: 96)) == nil)
    }

    @Test func liveVisionScopeAndRingLifetime() throws {
        let pixels = try make420vBuffer(width: 128, height: 96)
        let alternate = try make420vBuffer(width: 128, height: 96, yFill: 90)
        let stream = UUID()
        let ring = LiveFrameRing()
        let size = CGSize(width: 128, height: 96)
        var live = OCRHints()
        live.source = .liveRing
        var otherLanguage = live
        otherLanguage.hebrewScript = true
        func sample(_ id: Int64, pixels: CVReadOnlyPixelBuffer) -> CapturedFrame {
            let frame = Frame(
                timeMS: 2000 * id, monotonicNS: 2_000_000_000 * id,
                display: Display(uuid: "unit", width: 128, height: 96, scale: 2),
                bundle: "app.example", app: "Sample", title: "Café", window: 17)
            var f = CapturedFrame(frame: frame, displayID: 5, pid: 8, pixels: pixels)
            f.visionStream = stream
            return f
        }
        let payload = VisionCoverage(
            observation: Observation(.visionOCR, "Local only"), latinRegions: [], latinWords: [], strictASCII: [],
            size: size, maxWidth: 1920, rows: [:])
        func ticket(_ id: Int64, _ hints: OCRHints, segment: Int64 = 1, chunk: Int64 = 1) throws -> LiveVisionReuse? {
            let snap = try #require(ring.snapshot(id: id))
            return ring.visionReuse(for: snap, segmentID: segment, chunkID: chunk, hints: hints)
        }
        ring.insert(sample(1, pixels: pixels), id: 1)
        #expect(try ticket(1, OCRHints()) == nil)
        let first = try #require(try ticket(1, live))
        first.save(payload)
        ring.insert(sample(2, pixels: alternate), id: 2)
        let second = try #require(try ticket(2, live))
        #expect(second.previous(size: size, maxWidth: 1920) == nil)
        #expect(!second.recordsRows)
        second.save(payload)
        ring.insert(sample(3, pixels: pixels), id: 3)
        let third = try #require(try ticket(3, live))
        #expect(third.changedRows.isEmpty)
        #expect(third.recordsRows)
        #expect(third.previous(size: size, maxWidth: 1920)?.observation.text == "Local only")
        #expect(third.previous(size: size, maxWidth: 2048) == nil)
        #expect(third.previous(size: .zero, maxWidth: 1920) == nil)
        #expect(try ticket(3, otherLanguage)?.previous(size: size, maxWidth: 1920) == nil)
        #expect(try ticket(3, live, segment: 2)?.previous(size: size, maxWidth: 1920) == nil)
        #expect(try ticket(3, live, chunk: 2)?.previous(size: size, maxWidth: 1920) == nil)
        ring.discard(in: 4000..<4001)
        first.save(payload)
        #expect(third.previous(size: size, maxWidth: 1920) == nil)
        #expect(try ticket(3, live)?.previous(size: size, maxWidth: 1920) == nil)
        let mutations: [(inout CapturedFrame) -> Void] = [
            { $0.visionStream = nil }, { $0.visionStream = UUID() }, { $0.frame.window += 1 },
            { $0.frame.display.scale = 1 }, { $0.frame.title = "Cafe\u{301}" }, { $0.frame.url = "example.test" },
            { $0.frame.bundle = "app.other" }, { $0.frame.monotonicNS = 12_000_000_000 },
            { $0.frame.monotonicNS = 1 },
        ]
        for change in mutations {
            ring.clear()
            ring.insert(sample(1, pixels: pixels), id: 1)
            try #require(try ticket(1, live)).save(payload)
            var next = sample(2, pixels: pixels)
            change(&next)
            ring.insert(next, id: 2)
            #expect(try ticket(2, live)?.previous(size: size, maxWidth: 1920) == nil)
        }
        ring.clear()
        ring.insert(sample(1, pixels: pixels), id: 1)
        let pending = try #require(try ticket(1, live))
        pending.save(payload)
        ring.insert(sample(2, pixels: pixels), id: 2)
        let identical = try #require(try ticket(2, live))
        #expect(identical.previous(size: size, maxWidth: 1920) != nil)
        for id in 3...4 { ring.insert(sample(Int64(id), pixels: pixels), id: Int64(id)) }
        pending.save(payload)
        #expect(identical.previous(size: size, maxWidth: 1920) == nil)
        ring.clear()
        #expect(ring.latest == nil)
        // A skipped duplicate or an unfinished sibling can be crossed only
        // after it was admitted to this exact context. Never infer a match.
        ring.insert(sample(1, pixels: pixels), id: 1)
        try #require(try ticket(1, live)).save(payload)
        ring.insert(sample(2, pixels: alternate), id: 2)
        let middle = try #require(ring.latest)
        ring.insert(sample(3, pixels: pixels), id: 3)
        #expect(try ticket(3, live)?.previous(size: size, maxWidth: 1920) == nil)
        middle.vision.prepare(.init(segmentID: 1, chunkID: 1, hints: live))
        let acrossGap = try #require(try ticket(3, live))
        #expect(acrossGap.previous(size: size, maxWidth: 1920) != nil)
        middle.vision.prepare(.init(segmentID: 1, chunkID: 2, hints: live))
        #expect(try ticket(3, live)?.previous(size: size, maxWidth: 1920) == nil)
        ring.retireVision()
        #expect(acrossGap.previous(size: size, maxWidth: 1920) == nil)
        #expect(ring.latest?.id == 3)
    }

    @Test(arguments: [false, true])
    func liveVisionIndexerAdmitsReturnAndCrossesOnlyVerifiedSkippedFrames(forceStills: Bool) async throws {
        actor Probe: ScreenTextExtracting {
            var outcomes: [String] = []
            func warmUp() async {}
            func recognize(_ image: CGImage, hints: OCRHints) async -> OCRExtraction {
                let size = CGSize(width: image.width, height: image.height)
                let result = Observation(.visionOCR, "Synthetic text")
                guard let ticket = hints.liveVision else {
                    outcomes.append("off")
                    return OCRExtraction([result])
                }
                if ticket.previous(size: size, maxWidth: 1920) != nil {
                    outcomes.append(ticket.changedRows.isEmpty ? "exact" : "band")
                } else {
                    outcomes.append("new")
                }
                ticket.save(
                    VisionCoverage(
                        observation: result, latinRegions: [], latinWords: [], strictASCII: [], size: size,
                        maxWidth: 1920, rows: [:]))
                return OCRExtraction([result])
            }
        }
        let store = try captureStore()
        let frames = LiveFrameRing()
        let probe = Probe()
        let indexer = ArchiveIndexer(
            store: store, frames: frames, ocr: probe, speech: ReplaySpeech(), deduplicatePictures: true)
        let writer =
            forceStills
            ? HEVCChunkWriter(store: store) { _, _ in throw VideoError.status(-12908) }
            : HEVCChunkWriter(store: store)
        var chunks: [Int64] = []
        let a = try make420vBuffer(width: 640, height: 360, yFill: 80)
        let b = try make420vBuffer(width: 640, height: 360, yFill: 180)
        let c = try make420vBuffer(width: 640, height: 360, yFill: 80) { bytes, stride in
            for i in (140 * stride)..<(220 * stride) { bytes[i] = 200 }
        }
        let stream = UUID()
        for (index, pixels) in [a, b, a, a, c, b].enumerated() {
            var input = captureFrame(Int64(index), pixels: pixels, bundle: index == 5 ? "us.zoom.xos" : "app.test")
            input.visionStream = stream
            let written = try await writer.append(frame: input.frame, pixels: pixels, hebrewHint: false)
            chunks.append(written.chunkID)
            frames.insert(input, id: written.id)
            // Enabling starts the initial scan. Publish the first ring entry
            // before that scan can race ahead and read the finalized still from disk.
            if index == 0 {
                await indexer.setEnabled(true)
            } else {
                await indexer.schedulePictures()
            }
            await indexer.waitUntilIdle()
        }
        await indexer.setEnabled(false)
        try await writer.seal()
        var expected = ["new", "new", "exact", "band", "off"]
        if forceStills { #expect(Set(chunks).count == 6) }
        if chunks[0] != chunks[2] { expected[2] = "new" }
        if chunks[2] != chunks[4] { expected[3] = "new" }
        if !EnergySwitches.current.liveVisionReuse { expected = Array(repeating: "off", count: 5) }
        let actual = await probe.outcomes
        #expect(actual == expected)
    }

    private func make420vBuffer(
        width: Int = 1920, height: Int = 1200, yFill: UInt8 = 128, cbFill: UInt8 = 128, crFill: UInt8 = 128,
        matrix: CFString? = kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        mutateY: ((UnsafeMutableRawBufferPointer, Int) -> Void)? = nil,
        mutateUV: ((UnsafeMutableRawBufferPointer, Int) -> Void)? = nil
    ) throws -> CVReadOnlyPixelBuffer {
        var attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: .init(rawValue: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            size: CVImageSize(width: width, height: height),
            bytesPerRowAlignment: 64)
        attributes.backing = .memory
        var mutable = try CVMutablePixelBuffer(attributes)
        mutable.accessUnsafeMutableRawPlaneBytes { planes in
            let yPlane = planes[0]
            yPlane.bytes.initializeMemory(as: UInt8.self, repeating: yFill)
            mutateY?(yPlane.bytes, yPlane.properties.bytesPerRow)

            let uvPlane = planes[1]
            let stride = uvPlane.properties.bytesPerRow
            for row in 0..<uvPlane.properties.size.height {
                let rowBase = row * stride
                for col in 0..<uvPlane.properties.size.width {
                    uvPlane.bytes[rowBase + col * 2] = cbFill
                    uvPlane.bytes[rowBase + col * 2 + 1] = crFill
                }
            }
            mutateUV?(uvPlane.bytes, stride)
        }
        let readOnly = CVReadOnlyPixelBuffer(mutable)
        if let matrix {
            readOnly.withUnsafeBuffer { pb in
                CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
            }
        }
        return readOnly
    }

    @Test func g2LocalityProofGuardsColorMatrixChromaEditsAndAnchorBaselineDrift() throws {
        let baseBuf = try make420vBuffer(
            yFill: 128, cbFill: 16, crFill: 16, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let baseImage = try baseBuf.cgImage()
        let baseFP = try #require(VisualFingerprint(image: baseImage, segmentID: 1, hebrewHint: false))

        // 1. Color-matrix mismatch (601 vs 709) with IDENTICAL bytes must fall back!
        let buf601 = try make420vBuffer(
            yFill: 128, cbFill: 16, crFill: 16, matrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4)
        #expect(
            NV12LocalityProof.proveDuplicate(
                current: buf601, anchorPixels: baseBuf, anchorFingerprint: baseFP,
                baselineFingerprint: baseFP, ageMS: 2_000) == .fallback)

        // 2. Small single-pixel edit in the interior proves strict/ratio safely (and agrees with full RGB).
        let smallEdit = try make420vBuffer(
            yFill: 128, cbFill: 16, crFill: 16, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            mutateY: { bytes, stride in
                bytes[600 * stride + 960] = 200
            })
        let smallVerdict = NV12LocalityProof.proveDuplicate(
            current: smallEdit, anchorPixels: baseBuf, anchorFingerprint: baseFP,
            baselineFingerprint: baseFP, ageMS: 2_000)
        #expect(smallVerdict == .provenStrict || smallVerdict == .provenRatio)
        let smallFP = try #require(VisualFingerprint(image: try smallEdit.cgImage(), segmentID: 1, hebrewHint: false))
        #expect(baseFP.matches(smallFP) || baseFP.changedRatio(against: smallFP) < 0.015)

        // 3. Large chroma-only edit (identical Y plane!) must be detected and fall back.
        let bigChromaEdit = try make420vBuffer(
            yFill: 128, cbFill: 16, crFill: 16, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            mutateUV: { bytes, stride in
                for row in 100..<480 {
                    for col in 100..<800 {
                        bytes[row * stride + col * 2] = 240
                        bytes[row * stride + col * 2 + 1] = 240
                    }
                }
            })
        #expect(
            NV12LocalityProof.proveDuplicate(
                current: bigChromaEdit, anchorPixels: baseBuf, anchorFingerprint: baseFP,
                baselineFingerprint: baseFP, ageMS: 2_000) == .fallback)

        // 4. Outside-difference Uq bound: anchor A already differs from baseline B in 3 cells (>= 12),
        // and a new edit touches an outside region at age >= 45,000 ms -> U10 > 3 -> MUST fall back!
        var driftedLuma = baseFP.luma
        driftedLuma[0] = driftedLuma[0] >= 128 ? driftedLuma[0] - 40 : driftedLuma[0] + 40
        driftedLuma[1] = driftedLuma[1] >= 128 ? driftedLuma[1] - 40 : driftedLuma[1] + 40
        driftedLuma[2] = driftedLuma[2] >= 128 ? driftedLuma[2] - 40 : driftedLuma[2] + 40
        let driftedAnchorFP = VisualFingerprint(segmentID: 1, hebrewHint: false, luma: driftedLuma)

        // Age 45,000 ms disables the ratio rule (age < 45,000), leaving only U10 <= 3.
        // Because base10 is already 3 and smallEdit touches outside cells around (320, 200), U10 > 3 -> fallback!
        #expect(
            NV12LocalityProof.proveDuplicate(
                current: smallEdit, anchorPixels: baseBuf, anchorFingerprint: driftedAnchorFP,
                baselineFingerprint: baseFP, ageMS: 45_000) == .fallback)

        // At age 44,999 ms, ratio rule U12 <= 9 is active (3 outside + small local halo <= 9) -> provenRatio!
        #expect(
            NV12LocalityProof.proveDuplicate(
                current: smallEdit, anchorPixels: baseBuf, anchorFingerprint: driftedAnchorFP,
                baselineFingerprint: baseFP, ageMS: 44_999) == .provenRatio)
    }

    @Test func g2SelectiveAnchorProvesSmallEditsAndMakesZeroAttemptsDuringScrolling() async throws {
        EnergyCounters.shared.reset()
        let store = try captureStore()
        let frames = LiveFrameRing()
        let ocr = ReplayOCR()
        let indexer = ArchiveIndexer(
            store: store, frames: frames, ocr: ocr, speech: ReplaySpeech(), deduplicatePictures: true)
        let writer = HEVCChunkWriter(store: store) { _, _ in throw VideoError.status(-12908) }
        await indexer.setEnabled(true)

        // Frame 0: initial baseline (admitted to OCR).
        let buf0 = try make420vBuffer(yFill: 100)
        // Frame 1: tiny 4x4 caret edit -> ordinary full-RGB fuzzy skip activates selective fuzzyAnchor!
        let buf1 = try make420vBuffer(
            yFill: 100,
            mutateY: { bytes, stride in
                for y in 600..<604 {
                    for x in 960..<964 { bytes[y * stride + x] = 220 }
                }
            })
        // Frame 2: another tiny 4x4 caret edit -> proven directly by G2 NV12 locality proof!
        let buf2 = try make420vBuffer(
            yFill: 100,
            mutateY: { bytes, stride in
                for y in 600..<604 {
                    for x in 964..<968 { bytes[y * stride + x] = 220 }
                }
            })
        // Frame 3: full-screen scroll (new content) -> falls back, admits to OCR, and clears fuzzyAnchor!
        let buf3 = try make420vBuffer(yFill: 180)
        // Frame 4: another full-screen scroll -> fuzzyAnchor is nil -> ZERO locality attempts!
        let buf4 = try make420vBuffer(yFill: 50)

        let buffers = [buf0, buf1, buf2, buf3, buf4]
        var attemptsAfterFrame3: Int64 = 0
        for (idx, buf) in buffers.enumerated() {
            let input = captureFrame(Int64(idx), pixels: buf, bundle: "dev.editor")
            let written = try await writer.append(frame: input.frame, pixels: buf, hebrewHint: false)
            frames.insert(input, id: written.id)
            await indexer.schedulePictures()
            await indexer.waitUntilIdle()
            if idx == 3 {
                attemptsAfterFrame3 = EnergyCounters.shared.snapshot().nv12LocalityAttempts
            }
        }
        try await writer.seal()
        await indexer.setEnabled(false)

        let snap = EnergyCounters.shared.snapshot()
        // Frames 0, 3, 4 admitted to OCR; Frames 1 (fuzzy skip) & 2 (G2 locality proven) skipped!
        #expect(await ocr.calls.count == 3)
        #expect(snap.nv12LocalityProven3 + snap.nv12LocalityProven9 >= 1)
        // Frame 4 (scrolling after admission cleared anchor) must make 0 locality attempts.
        #expect(snap.nv12LocalityAttempts == attemptsAfterFrame3)
    }
}
