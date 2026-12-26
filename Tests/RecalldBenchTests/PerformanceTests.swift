import Darwin
import Foundation
import GRDB
import Testing

@testable import RecalldCore

/// One serialized suite so benchmarks in different modules do not compete for the CPU.
/// The smaller parity tests live outside this suite and run without an environment switch.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["RECALLD_PERF_BENCH"] == "1"))
struct PerformanceTests {}

enum Bench {
    static let stress = ProcessInfo.processInfo.environment["RECALLD_PERF_STRESS"] == "1"

    /// Process high-water RSS and live allocator counts sampled outside timing.
    /// These describe the entire benchmark process, including both variants.
    static func resources(_ name: String) {
        var reading = rusage()
        guard getrusage(RUSAGE_SELF, &reading) == 0 else { return }
        var heap = malloc_statistics_t()
        malloc_zone_statistics(nil, &heap)
        let process = ProcessInfo.processInfo
        print(
            "RESOURCE \(name) maxrss=\(reading.ru_maxrss) blocks=\(heap.blocks_in_use) heap_inuse=\(heap.size_in_use)"
                + " thermal=\(process.thermalState.rawValue) low_power=\(process.isLowPowerModeEnabled)")
    }

    struct Instant {
        let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let wall = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    struct Times {
        var wall = [UInt64]()
        var cpu = [UInt64]()

        mutating func sample<T>(_ body: () throws -> T) rethrows -> T {
            let start = Instant()
            let result = try body()
            record(since: start)
            return result
        }

        mutating func record(since start: Instant) {
            wall.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start.wall)
            cpu.append(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start.cpu)
        }

        var summary: String {
            let sorted = wall.sorted()
            let n = sorted.count
            let p95 = (95 * n + 99) / 100 - 1
            func median(_ values: [UInt64]) -> UInt64 {
                let lower = values[(n - 1) / 2]
                return lower + (values[n / 2] - lower) / 2
            }
            let tail = n >= 100 ? " p99_ns=\(sorted[(99 * n + 99) / 100 - 1])" : ""
            return "median_ns=\(median(sorted)) p95_ns=\(sorted[p95]) cpu_ns=\(median(cpu.sorted()))\(tail)"
        }
    }

    /// Compare full results outside the timed regions, including all six warm-up calls.
    static func compare<T: Equatable>(
        _ name: String, samples: Int = 21, prepare: (Int) throws -> Void = { _ in },
        before: () throws -> T, after: () throws -> T
    ) throws {
        var old = Times()
        var new = Times()
        for i in -3..<samples {
            try prepare(i + 3)
            if i == 0 {
                old = Times()
                new = Times()
            }
            let lhs: T
            let rhs: T
            if i.isMultiple(of: 2) {
                lhs = try old.sample(before)
                rhs = try new.sample(after)
            } else {
                rhs = try new.sample(after)
                lhs = try old.sample(before)
            }
            try #require(lhs == rhs, "Parity failed for \(name), round \(i)")
        }
        print("BENCH \(name) n=\(samples) before \(old.summary) after \(new.summary)")
        resources(name)
    }
}

enum PerfArchive {
    static func database(v7: Bool = false, seed: (Database) throws -> Void) throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try DatabaseStore.migrator.migrate(queue, upTo: "v7")
        try queue.write { db in
            try db.execute(sql: "PRAGMA temp_store=MEMORY")
            try seed(db)
        }
        if !v7 { try DatabaseStore.migrator.migrate(queue) }
        return queue
    }

    /// F135 by default. Time zero is 2023-11-14 22:13:20 UTC.
    static let epoch: Int64 = 1_700_000_000_000

    static func frames(_ db: Database, count: Int = 135_000, pending: Int = 90_000, perSegment: Int = 90) throws {
        precondition(count > 0 && pending >= 0 && perSegment > 0)
        try db.execute(
            sql: """
                INSERT INTO displays VALUES(1,'synthetic',1,3456,2234,2,0);
                WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<20)
                INSERT INTO apps SELECT i,'app.'||i,'App '||i,0 FROM n;
                WITH RECURSIVE n(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM n WHERE i<\((count-1)/perSegment))
                INSERT INTO segments(id,app_id,window_title,started_at_ms,ended_at_ms,frame_count)
                SELECT i+1,1+i%20,'Visit '||i,\(epoch)+i*\(perSegment)*2000,
                    \(epoch)+(min((i+1)*\(perSegment),\(count))-1)*2000,min(\(perSegment),\(count)-i*\(perSegment)) FROM n;
                WITH RECURSIVE n(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM n WHERE i<\((count-1)/450))
                INSERT INTO media_chunks(id,kind,display_id,file_rel_path,status,codec,timescale,quality,
                    gop_length,pixel_width,pixel_height,started_at_ms,ended_at_ms,frame_count)
                SELECT i+1,'hevc_mov',1,i||'.mov','finalized','hevc',600,0.5,30,3456,2234,
                    \(epoch)+i*900000,\(epoch)+(min((i+1)*450,\(count))-1)*2000,min(450,\(count)-i*450) FROM n;
                WITH RECURSIVE n(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM n WHERE i<\(count-1))
                INSERT INTO frames(id,captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,
                    frame_index,pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor,ocr_status)
                SELECT i+1,\(epoch)+i*2000,i*2000000000,i/\(perSegment)+1,1,i/450+1,
                    i%450,i%450*2000000000,i%30=0,i%450/30*30,3456,2234,2,
                    CASE WHEN i<\(count-pending) THEN 'done' ELSE 'pending' END FROM n;
                """)
    }
}

struct BenchmarkSummaryTests {
    @Test func nearestRankUsesSortedSamplesAndReportsTailsOnlyForLongRuns() {
        let short = Bench.Times(wall: Array((1...21).reversed()), cpu: Array(101...121))
        #expect(short.summary == "median_ns=11 p95_ns=20 cpu_ns=111")
        let long = Bench.Times(wall: Array((1...720).reversed()), cpu: Array(101...820))
        #expect(long.summary == "median_ns=360 p95_ns=684 cpu_ns=460 p99_ns=713")
    }
}
