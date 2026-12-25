import Foundation
import GRDB
import RecalldCore
import Testing

@testable import RecalldTestKit

private let environment = ProcessInfo.processInfo.environment

private func seeds() -> [UInt64] {
    if let value = environment["RECALLD_DST_SEED"] {
        let hex = value.lowercased().hasPrefix("0x")
        guard let seed = UInt64(hex ? String(value.dropFirst(2)) : value, radix: hex ? 16 : 10) else { return [] }
        return [seed]
    }
    guard let count = Int(environment["RECALLD_DST_SEEDS"] ?? "25"), count > 0 else { return [] }
    var rng = SplitMix64(seed: 0xdec2_3202_6)
    return (0..<count).map { _ in rng.next() }
}

private func simulate<T>(_ seed: UInt64, _ run: (SimScheduler) throws -> T) throws -> T {
    let home = URL.temporaryDirectory.appending(path: "dst-\(UUID()).noindex")
    defer { try? FileManager.default.removeItem(at: home) }
    return try run(SimScheduler(seed: seed, home: home))
}

struct DSTTests {
    @Test func seedAndClock() {
        #expect(!seeds().isEmpty, "Expected a UInt64 RECALLD_DST_SEED or positive RECALLD_DST_SEEDS")
        var rng = SplitMix64(seed: 0)
        #expect(rng.next() == 0xe220_a839_7b1d_cdaf)
        #expect(rng.next() == 0x6e78_9e6a_a1b9_65f4)
        var time = VirtualClock()
        let now = time.nowMS
        time.advance(123, wallJump: -234)
        #expect(time.monotonicNS == 123_000_000)
        #expect(time.nowMS == now - 111)
    }

    @Test(arguments: seeds()) func seededArchive(seed: UInt64) throws {
        do {
            try simulate(seed) { sim in
                do {
                    try sim.run(steps: 120)
                    #expect(sim.actions.count == 120)
                } catch let failure as SimFailure {
                    let minimal = shrink(sim.actions) { candidate in
                        do {
                            try simulate(seed) { replay in
                                for step in candidate { try replay.step(step) }
                            }
                        } catch let error as SimFailure { return error == failure } catch { return false }
                        return false
                    }
                    Issue.record(
                        "RECALLD_DST_SEED=0x\(String(seed, radix: 16)) \(failure) at step \(sim.actions.count): \(minimal.map(\.rawValue))"
                    )
                }
            }
        } catch {
            Issue.record("RECALLD_DST_SEED=0x\(String(seed, radix: 16)) \(error)")
        }
    }

    @Test func shrinkInjectedThumbnailLoss() throws {
        func fails(_ actions: [SimAction]) throws -> Bool {
            do {
                try simulate(1) { sim in
                    for step in actions {
                        if step == .sigkill && sim.state.phase == "staging" {
                            try sim.store.thumbs?.queue.write { try $0.execute(sql: "DELETE FROM thumbnails") }
                        }
                        try sim.step(step)
                    }
                }
            } catch SimFailure.lostSurvivor { return true } catch SimFailure.invalidSchedule { return false }
            return false
        }
        let input: [SimAction] = [.search, .reserve, .startOCR, .advance, .search, .sigkill, .restart, .search]
        #expect(try !fails([.sigkill, .restart]))
        #expect(try fails(input))
        let minimal = try shrink(input, reproduces: fails)
        #expect(minimal == [.reserve, .advance, .sigkill])
        #expect(try fails(minimal))
    }

    @Test func identicalSeedsProduceIdenticalSchedulesAndObservations() throws {
        func replay() throws -> ([SimAction], [JournalState]) {
            try simulate(0xCAFE) { sim in
                try sim.run(steps: 40)
                return (sim.actions, sim.trace.states)
            }
        }
        let first = try replay()
        let second = try replay()
        #expect(first.0 == second.0)
        #expect(first.1 == second.1)
    }

    @Test(arguments: [SimAction.enospc, .torn]) func incompleteStagingNeverPublishes(fault: SimAction) throws {
        try simulate(0) { sim in
            try sim.step(.reserve)
            try sim.step(fault)
            #expect(sim.state.file == (fault == .torn ? "torn" : "none"))
            try sim.step(.advance)
            #expect(sim.state.phase == "rolled_back" && sim.state.oldFile && sim.state.victimThumb)
            #expect(!sim.state.checked && sim.state.file == "none")
        }
    }

    @Test(arguments: [SimAction.sigkill, .powerLoss]) func volatileFileAndWAL(fault: SimAction) throws {
        try simulate(0) { sim in
            try sim.step(.reserve)
            try sim.step(.advance)
            try sim.step(fault)
            #expect(sim.state.file == (fault == .sigkill ? "temp" : "none"))
            try sim.step(.restart)
            #expect(sim.state.phase == "rolled_back" && sim.state.file == "none")
        }
        try simulate(0) { sim in
            try sim.step(.reserve)
            try sim.step(.startASR)
            try sim.step(.finishASR)
            for _ in 0..<6 { try sim.step(.advance) }
            #expect(sim.generation == 1 && !sim.state.victim)
            try sim.step(fault)
            try sim.step(.restart)
            #expect(sim.state.victim == (fault == .powerLoss))
            #expect(sim.generation == (fault == .powerLoss ? 0 : 1))
            #expect(sim.state.phase == (fault == .powerLoss ? "rolled_back" : "published"))
        }
    }

    @Test func lateFailureCannotPoisonSurvivor() throws {
        try simulate(0) { sim in
            try sim.step(.reserve)
            try sim.step(.startOCR)
            for _ in 0..<6 { try sim.step(.advance) }
            try sim.step(.failOCR)
            #expect(sim.discarded == 1)
            #expect(
                try sim.store.pool.read { try String.fetchOne($0, sql: "SELECT ocr_status FROM frames") } == "pending")
            try sim.step(.startOCR)
            try sim.step(.finishOCR)
            #expect(try sim.store.pool.read { try String.fetchOne($0, sql: "SELECT ocr_status FROM frames") } == "done")
        }
    }

    @Test(arguments: [false, true]) func retentionPowerLossAfterUnlink(audio: Bool) throws {
        try simulate(0) { sim in
            let store = sim.store
            let table = audio ? "audio_segments" : "media_chunks"
            let file = try store.paths.mediaFile(audio ? "source" : "old", audio: audio)
            try Data([1, 2]).write(to: file)
            try store.pool.write { db in
                if audio { try db.execute(sql: "UPDATE media_chunks SET status='open'") }
                try db.execute(
                    sql: """
                        CREATE TRIGGER cut_power BEFORE UPDATE OF status ON \(table)
                        WHEN new.status='pruned' BEGIN SELECT RAISE(ABORT,'after unlink'); END
                        """)
            }
            _ = try store.pool.writeWithoutTransaction { try $0.checkpoint(.truncate) }
            let worker = RetentionWorker(store: store)
            #expect(throws: DatabaseError.self) { try worker.run(freeBytes: 0, now: 100) }
            #expect(!FileManager.default.fileExists(atPath: file.path))

            // No writers are active here. Isolate the checkpointed main file
            // before closing the pool (a clean close would checkpoint the tail).
            let image = store.paths.home.appending(path: "without-wal.db")
            try FileManager.default.copyItem(at: store.paths.database, to: image)
            let durable = try DatabaseQueue(path: image.path)
            let status = try durable.read { try String.fetchOne($0, sql: "SELECT status FROM \(table)") }
            #expect(status == "evicting")
            try store.pool.write { try $0.execute(sql: "DROP TRIGGER cut_power") }
            try worker.run(freeBytes: 30 * RetentionWorker.gib, now: 200)
            #expect(try store.pool.read { try String.fetchOne($0, sql: "SELECT status FROM \(table)") } == "pruned")
        }
    }

    @Test func retentionWaitsForPinnedReaderBeforeEvicting() throws {
        try simulate(0) { sim in
            let store = sim.store
            let file = try store.paths.mediaFile("old")
            try Data([1, 1, 2, 2]).write(to: file)
            let reader = try DatabaseStore(store.paths)
            let worker = RetentionWorker(store: store)
            let cache = try #require(store.thumbs)
            try reader.pool.read { snapshot in
                _ = try String.fetchOne(snapshot, sql: "SELECT status FROM media_chunks")
                #expect(throws: ArchiveError.unavailable) { try worker.run(freeBytes: 0, now: 100) }
                #expect(FileManager.default.fileExists(atPath: file.path))
                #expect(try cache.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM thumbnails") } == 2)
            }
            try worker.run(freeBytes: 30 * RetentionWorker.gib, now: 200)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(try cache.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM thumbnails") } == 0)
        }
    }

    @Test func exportMaintenanceTrace() throws {
        try simulate(42) { sim in
            try sim.step(.reserve)
            try sim.step(.startOCR)
            try sim.step(.startASR)
            for _ in 0..<6 { try sim.step(.advance) }
            #expect(sim.state.phase == "published")
            try sim.step(.finishOCR)
            try sim.step(.finishASR)
            #expect(sim.discarded == 2)
            try sim.step(.sigkill)
            try sim.step(.restart)
            #expect(sim.generation == 1)
            for _ in 0..<3 { try sim.step(.advance) }
            #expect(sim.state.thumb == "new" && sim.state.victimThumb)
            try sim.step(.powerLoss)
            try sim.step(.restart)
            #expect(sim.state.phase == "published" && sim.state.thumb == "new")
            for _ in 0..<4 { try sim.step(.advance) }
            #expect(sim.state.phase == "complete" && !sim.state.victim)
            try sim.step(.startASR)
            try sim.step(.finishASR)
            try sim.step(.search)
            let hits = try SearchService(store: sim.store).call(.search, ["query": .string("freshslice")])
            #expect(hits["items"]?.array?.count == 1)
            try sim.step(.retention)
            try sim.step(.reserve)
            for _ in 0..<6 { try sim.step(.advance) }
            try sim.step(.powerLoss)
            #expect(sim.state.event == "LosePublish")
            try sim.step(.restart)
            #expect(sim.state.phase == "rolled_back")
            try sim.step(.retention)
            for fault in [SimAction.enospc, .torn] {
                try sim.step(.reserve)
                try sim.step(fault)
                try sim.step(.advance)
                try sim.step(.retention)
            }
            // Continue the same trace with randomized work and faults. Finish
            // the last batch so a truncated export cannot look successful.
            try sim.run(steps: 120)
            for _ in 0..<120 where !sim.state.pending.isEmpty { try sim.run(steps: 1) }
            #expect(sim.state.pending.isEmpty)
            #expect(sim.trace.states.contains { $0.event == "Enqueue" })
            let home = environment["RECALLD_DST_TRACE_DIR"].map { URL(filePath: $0) } ?? sim.store.paths.home
            try sim.trace.export("MaintenanceJournal", to: home)
            let dir = home.appending(path: "MaintenanceJournal")
            let bytes = try Data(contentsOf: dir.appending(path: "trace.ndjson"))
            #expect(bytes.split(separator: 10).count == sim.trace.states.count)
            let module = try String(contentsOf: dir.appending(path: "TraceData.tla"), encoding: .utf8)
            #expect(module == (try TraceRecorder<JournalState>.module(from: bytes)))
            #expect(module.contains("event |-> \"LosePublish\""))
        }
    }
}
