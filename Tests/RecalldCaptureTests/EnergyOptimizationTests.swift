import Foundation
import RecalldCore
import Testing

@testable import RecalldCapture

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
}
