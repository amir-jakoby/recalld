import GRDB
import Testing

@testable import RecalldCapture
@testable import RecalldCore

private func jobs(
    _ queue: DatabaseQueue, _ limit: Int, forward: Bool, ready: Bool = true, oldest: Int64 = .max
) throws -> [Row] {
    try queue.read {
        try ArchiveIndexer.imageRows($0, hebrewReady: ready, oldest: oldest, limit: limit, chronologicalGOPs: forward)
    }
}

extension PerformanceTests {
    @Test func ocrDrain() throws {
        func seed(_ db: Database) throws { try PerfArchive.frames(db, count: 4_500, pending: 4_500) }
        let old = try PerfArchive.database(v7: true, seed: seed)
        let new = try PerfArchive.database(seed: seed)
        func drain(_ queue: DatabaseQueue) throws -> [Int64] {
            try queue.writeWithoutTransaction { db in
                var ids: [Int64] = []
                try db.inTransaction {
                    while true {
                        let rows = try ArchiveIndexer.imageRows(
                            db, hebrewReady: true, oldest: .max, limit: 180, chronologicalGOPs: true)
                        guard !rows.isEmpty else { break }
                        let batch: [Int64] = rows.map { $0["id"] }
                        ids += batch
                        try db.execute(literal: "UPDATE frames SET ocr_status='done' WHERE id IN \(batch)")
                    }
                    return .rollback
                }
                return ids
            }
        }
        try Bench.compare("ocr-drain-4500", before: { try drain(old) }, after: { try drain(new) })
    }

    @Test func ocrQueue() throws {
        for pending in (Bench.stress ? [0, 100, 10_000, 90_000, 500_000] : [90_000]) {
            func seed(_ db: Database) throws {
                try PerfArchive.frames(db, count: max(135_000, pending), pending: pending)
            }
            let old = try PerfArchive.database(v7: true, seed: seed)
            let new = try PerfArchive.database(seed: seed)
            for limit in [180, 12, 1] {
                let typical = limit == 180
                for forward in (Bench.stress ? [true, false] : [typical]) {
                    let suffix = pending == 90_000 && forward == typical ? "" : "-q\(pending)-forward-\(forward)"
                    try Bench.compare(
                        "ocr-\(limit)\(suffix)", before: { try jobs(old, limit, forward: forward) },
                        after: { try jobs(new, limit, forward: forward) })
                }
            }
        }
    }
}

struct OCRQueueParityTests {
    @Test func mixedMediaAndHebrewEligibility() throws {
        func seed(_ db: Database) throws {
            try PerfArchive.frames(db, count: 1_355, pending: 953)
            try db.execute(
                sql: """
                    UPDATE media_chunks SET status='recovered' WHERE id=2;
                    UPDATE media_chunks SET status='open' WHERE id=4;
                    UPDATE frames SET hebrew_hint=1 WHERE id=1355;
                    UPDATE frames SET preceding_sync_idx=NULL,frame_index=NULL,pts_ns=NULL WHERE id=1351;
                    UPDATE media_chunks SET kind='heic_still',file_rel_path='still.heic' WHERE id=1;
                    INSERT INTO text_contents VALUES(1,16,0,1,'test',X'52434C3100000000',4);
                    INSERT INTO text_observations
                    SELECT id*4,id,segment_id,16,0,captured_at_ms,1,1,'test','','','App 16' FROM frames WHERE id=1355;
                    """)
        }
        let old = try PerfArchive.database(v7: true, seed: seed)
        let new = try PerfArchive.database(seed: seed)
        for forward in [false, true] {
            for ready in [false, true] {
                for limit in [1, 12, 180, 2_000] {
                    let rows = try jobs(new, limit, forward: forward, ready: ready, oldest: 1353)
                    let expected = try jobs(old, limit, forward: forward, ready: ready, oldest: 1353)
                    #expect(rows == expected)
                    if limit == 2_000 {
                        let ids: [Int] = rows.map { $0["id"] }
                        #expect(ids.contains(1355) == ready)
                        #expect(!ids.contains(1352) && ids.contains(1353) && ids.contains(451))
                    }
                }
            }
        }
    }
}
