import Testing

@testable import RecalldMedia

struct WarmHebrewWorkerTests {
    @Test func serialJobsReuseOneWarmWorkerAndParallelJobsSpillToExtraLanes() {
        let pool = BilingualOCRPipeline.HebrewWorkerLeasePool(laneCount: 3)

        // 20 serial Hebrew jobs all reuse lane 0 (1 cold load, 19 warm reuses).
        var serialLanes: [Int] = []
        for _ in 0..<20 {
            let lane = pool.acquire(preferWarm: true)
            serialLanes.append(lane)
            pool.release(lane, loaded: true)
        }
        #expect(Set(serialLanes) == [0])

        // Concurrent overlap spills cleanly across all 3 lanes without serializing.
        let a = pool.acquire(preferWarm: true)
        let b = pool.acquire(preferWarm: true)
        let c = pool.acquire(preferWarm: true)
        #expect([a, b, c] == [0, 1, 2])
        // Fourth concurrent acquisition balances onto the least-loaded lane.
        let d = pool.acquire(preferWarm: true)
        #expect((0..<3).contains(d))
        pool.release(a, loaded: true)
        pool.release(b, loaded: true)
        pool.release(c, loaded: true)
        pool.release(d, loaded: true)

        // After unload, warm state resets cleanly.
        for i in 0..<3 { pool.markUnloaded(i) }
        let afterUnload = pool.acquire(preferWarm: true)
        #expect(afterUnload == 0)
        pool.release(afterUnload, loaded: false)

        // With preferWarm = false, legacy round-robin across all lanes is preserved.
        var rr: [Int] = []
        for _ in 0..<6 {
            let lane = pool.acquire(preferWarm: false)
            rr.append(lane)
            pool.release(lane, loaded: true)
        }
        #expect(rr == [0, 1, 2, 0, 1, 2])
    }
}
