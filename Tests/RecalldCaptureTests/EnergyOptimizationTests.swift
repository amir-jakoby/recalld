import CoreGraphics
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
}
