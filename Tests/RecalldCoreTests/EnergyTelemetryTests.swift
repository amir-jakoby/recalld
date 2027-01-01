import Foundation
import Testing

@testable import RecalldCore

struct EnergyTelemetryTests {
    @Test func switchesParseEnvironmentFlagsAndDefaultSafely() {
        let defaults = EnergySwitches.fromEnvironment([:])
        #expect(defaults.processLookupCache)
        #expect(defaults.closedMenuOptimization)
        #expect(defaults.warmHebrewWorker)
        #expect(defaults.liveVisionReuse)
        #expect(defaults.blankWindowCache)
        #expect(!defaults.blankWindowShadow)
        #expect(defaults.selectiveNV12Locality)
        #expect(!defaults.selectiveNV12Shadow)

        let custom = EnergySwitches.fromEnvironment([
            "RECALLD_ENERGY_I2": "0",
            "RECALLD_ENERGY_I3": "false",
            "RECALLD_ENERGY_I4": "off",
            "RECALLD_ENERGY_LIVE_VISION": "off",
            "RECALLD_ENERGY_G1": "no",
            "RECALLD_ENERGY_G1_SHADOW": "1",
            "RECALLD_ENERGY_G2": "0",
            "RECALLD_ENERGY_G2_SHADOW": "true",
        ])
        #expect(!custom.processLookupCache)
        #expect(!custom.closedMenuOptimization)
        #expect(!custom.warmHebrewWorker)
        #expect(!custom.liveVisionReuse)
        #expect(!custom.blankWindowCache)
        #expect(custom.blankWindowShadow)
        #expect(!custom.selectiveNV12Locality)
        #expect(custom.selectiveNV12Shadow)

        // Unknown values fall back to safe defaults.
        let garbage = EnergySwitches.fromEnvironment(["RECALLD_ENERGY_G1": "maybe"])
        #expect(garbage.blankWindowCache)
    }

    @Test func countersIncrementSnapshotAndResetCleanly() {
        let counters = EnergyCounters()
        counters.increment(\.meetingPollTotal, by: 3)
        counters.increment(\.meetingPollSkippedBlankCache)
        counters.increment(\.nv12LocalityProven3, by: 2)
        counters.increment(\.liveCTCLoads)
        counters.increment(\.liveCTCBatches, by: 7)
        counters.increment(\.liveCTCFallbacks)
        counters.increment(\.stockCTCBatches, by: 4)
        let snap = counters.snapshot()
        #expect(snap.meetingPollTotal == 3)
        #expect(snap.meetingPollSkippedBlankCache == 1)
        #expect(snap.nv12LocalityProven3 == 2)
        #expect(snap.dictionary["meeting_poll_total"] == 3)
        #expect(snap.dictionary["nv12_locality_proven_3"] == 2)
        #expect(snap.dictionary["live_ctc_loads"] == 1)
        #expect(snap.dictionary["live_ctc_batches"] == 7)
        #expect(snap.dictionary["live_ctc_fallbacks"] == 1)
        #expect(snap.dictionary["stock_ctc_batches"] == 4)

        counters.reset()
        #expect(counters.snapshot() == EnergyCounters.Snapshot())
    }
}
