import Foundation
import GRDB
import RecalldCore
import RecalldReplay

package struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    package init(seed: UInt64) { state = seed }
    package mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}

package struct VirtualClock: RecalldCore.Clock {
    package private(set) var nowMS: Int64 = 1_700_000_000_000
    package private(set) var monotonicNS: Int64 = 0
    package init() {}
    package mutating func advance(_ ms: Int64 = 1_000, wallJump: Int64 = 0) {
        precondition(ms >= 0)
        monotonicNS += ms * 1_000_000
        nowMS += ms + wallJump
    }
}

package enum SimAction: String, Sendable {
    case reserve, advance, checkpoint, retention, search, restart
    case startOCR, startVictimOCR, finishOCR, failOCR, startASR, finishASR
    case enospc, torn, sigkill, powerLoss
}

/// Delta debugging. Try deleting contiguous partitions before single actions.
/// Always replay from an empty archive; the result is 1-minimal, not necessarily shortest.
package func shrink(_ actions: [SimAction], reproduces: ([SimAction]) throws -> Bool) rethrows -> [SimAction] {
    var result = actions
    var size = max(1, actions.count / 2)
    while size > 0 {
        var start = 0
        while start < result.count {
            var candidate = result
            candidate.removeSubrange(start..<min(start + size, result.count))
            if try reproduces(candidate) {
                result = candidate
                start = 0
            } else {
                start += size
            }
        }
        size /= 2
    }
    return result
}

package enum SimFailure: Error, Equatable {
    case integrity, references, sequence, resurrection, lostSurvivor, invalidSchedule
}

/// Model F_FULLFSYNC and directory sync separately from the database checkpoint.
/// Only the main database loses its WAL tail. thumbs.db commits independently.
package struct FaultyArchiveFS {
    package private(set) var files: [String: Data] = [:]
    package private(set) var durable: [String: Data] = [:]
    private let wal: DatabaseQueue

    package init() throws { wal = try DatabaseQueue() }

    package mutating func write(_ name: String, _ bytes: Data, fault: SimAction? = nil) throws {
        if fault == .enospc { throw POSIXError(.ENOSPC) }
        files[name] = fault == .torn ? bytes.prefix(bytes.count / 2) : bytes
    }

    package mutating func fullSync(_ names: String...) {
        for name in names { durable[name] = files[name] }
    }
    package mutating func rename(_ source: String, _ target: String) {
        files[target] = files.removeValue(forKey: source)
    }
    package mutating func unlink(_ name: String) {
        files[name] = nil
        durable[name] = nil
    }

    package func checkpoint(_ store: DatabaseStore) throws { try store.pool.backup(to: wal) }
    package mutating func crash(_ fault: SimAction, store: DatabaseStore) throws {
        if fault == .powerLoss {
            files = durable
            try wal.backup(to: store.pool)
        }
    }
}

package struct JournalState: Codable, Equatable {
    var event = "Init"
    var pending = ["forget", "thin"]
    var owner = "none"
    var up = true
    var crashes = 0
    var phase = "idle", ref = "old", victim = true
    var stablePhase = "idle", stableRef = "old", stableVictim = true
    var thumb = "old", victimThumb = true, oldFile = true
    var file = "none", synced = "none", checked = false
}

/// One single-writer event loop. Async reads and completions are independent
/// actions. Only the not-yet-shipped Phase 2 transitions use test-only SQL.
package final class SimScheduler {
    private struct Read {
        let id, generation: Int64
    }

    private let replacement = Data([2, 2])
    private var rng: SplitMix64
    private var clock = VirtualClock()
    private var fs: FaultyArchiveFS
    private var ocr, asr: Read?
    private var victim: Int64 = 0, survivor: Int64 = 0, old: Int64 = 0
    private var seq: Int64 = 0, durableSeq: Int64 = 0, durableGen: Int64 = 0
    private var thumbs: ThumbsStore { store.thumbs! }
    package private(set) var store: DatabaseStore
    package private(set) var generation: Int64 = 0
    package private(set) var discarded = 0
    package private(set) var actions: [SimAction] = []
    package private(set) var state = JournalState()
    package private(set) var trace = TraceRecorder<JournalState>()

    package init(seed: UInt64, home: URL) throws {
        // Fixture teardown is destructive. Never open an existing archive.
        guard !FileManager.default.fileExists(atPath: home.path) else { throw ArchiveError.denied }
        rng = SplitMix64(seed: seed)
        fs = try FaultyArchiveFS()
        store = try DatabaseStore(RecalldPaths(home: home), readOnly: false)
        try store.pool.write { db in
            try db.execute(
                sql: """
                    CREATE TABLE dst(phase TEXT, owner TEXT, old_chunk INTEGER, mutation_gen INTEGER);
                    INSERT INTO dst VALUES('idle','none',0,0)
                    """)
        }
        try fixture()
        try observe("Init")
    }

    /// A two-frame chunk and a boundary audio segment. Each new reservation
    /// gets distinct AUTOINCREMENT IDs, even after the previous one is pruned.
    private func fixture() throws {
        try fs.write("old", Data([1, 1, 2, 2]))
        try fs.write("audio/source", Data([1, 2]))
        fs.fullSync("old", "audio/source")
        let now = clock.nowMS
        let ids = try ReplayDriver(store: store).ingest(
            Fixtures.sample("victimmarker", at: now) + [
                .frame(
                    frame: Frame(
                        timeMS: now + 1, monotonicNS: clock.monotonicNS + 2,
                        display: Display(uuid: "test", width: 1280, height: 720, scale: 2),
                        bundle: "test.Terminal", app: "Terminal", window: 2)),
                .observation(frame: 1, value: Observation(.axLite, "survivormarker")),
            ])
        victim = ids[0]
        survivor = ids[1]
        old = try store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO media_chunks(kind,display_id,file_rel_path,status,codec,timescale,quality,gop_length,
                        pixel_width,pixel_height,started_at_ms,ended_at_ms,frame_count,byte_size)
                    SELECT 'hevc_mov',display_id,'old','finalized','hevc',1,0.5,1,1280,720,?,?,2,4 FROM frames LIMIT 1
                    """, arguments: [now, now + 1])
            let chunk = db.lastInsertedRowID
            try db.execute(
                sql: """
                    UPDATE frames SET media_chunk_id=?,ocr_status='pending',is_keyframe=1,
                        frame_index=id-?,preceding_sync_idx=id-?,pts_ns=id-?
                    """, arguments: [chunk, victim, victim, victim])
            try db.execute(
                sql: """
                    INSERT INTO audio_segments(channel,file_rel_path,status,sample_rate_hz,started_at_ms,ended_at_ms,
                        monotonic_start_ns,byte_size) VALUES('mic','source','finalized',48000,?,?,?,2)
                    """, arguments: [now, now + 2, clock.monotonicNS])
            return chunk
        }
        for id in ids { try save(id, old) }
    }

    private func save(_ id: Int64, _ chunk: Int64) throws {
        try thumbs.save(frame: id, chunk: chunk, width: 1, height: 1, jpeg: Data([id == victim ? 1 : 2]))
    }

    package func run(steps: Int) throws {
        for _ in 0..<steps {
            let choices: [SimAction]
            if !state.up {
                choices = [.restart]
            } else if state.phase == "idle" {
                choices = [.reserve]
            } else if ["complete", "rolled_back"].contains(state.phase) {
                choices = [.retention]
            } else {
                var available: [SimAction] = [
                    .advance, .advance, .advance, .advance, .search,
                    ocr == nil ? .startOCR : .finishOCR, asr == nil ? .startASR : .finishASR,
                ]
                if ocr != nil { available.append(.failOCR) } else if state.victim { available.append(.startVictimOCR) }
                if state.phase != state.stablePhase { available.append(.checkpoint) }
                if state.phase == "planned" { available += [.torn, .enospc] }
                if state.crashes < 2 && rng.next() % 3 == 0 { available += [.sigkill, .powerLoss] }
                choices = available
            }
            try step(choices[Int(rng.next() % UInt64(choices.count))])
        }
    }

    package func step(_ action: SimAction) throws {
        actions.append(action)
        clock.advance()
        guard state.up == (action != .restart) else { throw SimFailure.invalidSchedule }
        var event: String?
        switch action {
        case .reserve:
            guard state.phase == "idle" else { throw SimFailure.invalidSchedule }
            if state.pending.isEmpty {
                state.pending = ["forget", "thin"]
                try observe("Enqueue")
            }
            try store.pool.write {
                try $0.execute(
                    sql: "UPDATE dst SET phase='planned',owner=?,old_chunk=?", arguments: [state.pending[0], old])
            }
            event = "Reserve"
        case .advance, .enospc, .torn:
            guard action == .advance || state.phase == "planned" else { throw SimFailure.invalidSchedule }
            event = try advance(action)
        case .checkpoint:
            guard state.phase != state.stablePhase else { throw SimFailure.invalidSchedule }
            event = "Checkpoint"
        case .retention:
            try evict()
            event = "Release"
        case .search: try canaries()
        case .startOCR, .startVictimOCR:
            ocr = Read(id: action == .startOCR ? survivor : victim, generation: generation)
        case .startASR:
            if let id = try store.pool.read({ try Int64.fetchOne($0, sql: "SELECT id FROM audio_segments") }) {
                asr = Read(id: id, generation: generation)
            }
        case .finishASR:
            try finish(asr, action)
            asr = nil
        case .finishOCR, .failOCR:
            try finish(ocr, action)
            ocr = nil
        case .sigkill, .powerLoss:
            guard state.crashes < 2, !["idle", "complete", "rolled_back"].contains(state.phase) else {
                throw SimFailure.invalidSchedule
            }
            event = action == .sigkill ? "SIGKILL" : (state.ref != state.stableRef ? "LosePublish" : "PowerLoss")
            state.up = false
            state.crashes += 1
            ocr = nil
            asr = nil
            try fs.crash(action, store: store)
        case .restart:
            try store.pool.close()
            try thumbs.queue.close()
            store = try DatabaseStore(store.paths, readOnly: false)
            guard let job = try store.pool.read({ try Row.fetchOne($0, sql: "SELECT * FROM dst") }) else {
                throw SimFailure.references
            }
            old = job["old_chunk"]
            state.up = true
            if ["planned", "staging", "verified"].contains(job["phase"] as String) {
                try rollback()
                event = "Rollback"
            } else {
                let owner = try thumbs.queue.read {
                    try Int64.fetchOne(
                        $0, sql: "SELECT chunk_id FROM thumbnails WHERE frame_id=?", arguments: [survivor])
                }
                if owner != old { try save(survivor, currentChunk()) }
                event = "Resume"
            }
        }
        try observe(event, loss: action == .powerLoss)
    }

    private func finish(_ read: Read?, _ action: SimAction) throws {
        guard let read else { return }
        try store.pool.write { db in
            guard try Int64.fetchOne(db, sql: "SELECT mutation_gen FROM dst") == read.generation else {
                discarded += 1
                return
            }
            if action == .finishASR {
                try db.execute(
                    sql: "UPDATE audio_segments SET asr_status='done' WHERE id=? AND asr_status='pending'",
                    arguments: [read.id])
                guard db.changesCount == 1 else { return }
                try db.execute(
                    sql: """
                        INSERT INTO transcript_chunks(audio_segment_id,started_at_ms,ended_at_ms,published_seq,channel,
                            language,engine,text)
                        SELECT id,started_at_ms,ended_at_ms,?,channel,'en','whisperkit_en_turbo',
                            CASE file_rel_path WHEN 'source' THEN 'victimmarker' ELSE 'freshslice' END
                        FROM audio_segments WHERE id=?
                        """, arguments: [try ArchiveIngest.nextSequence(db), read.id])
            } else if action == .failOCR {
                try db.execute(
                    sql: "UPDATE frames SET ocr_status='failed' WHERE id=? AND ocr_status='pending'",
                    arguments: [read.id])
            } else if try String.fetchOne(db, sql: "SELECT ocr_status FROM frames WHERE id=?", arguments: [read.id])
                == "pending"
            {
                let text = read.id == victim ? "victimmarker" : "survivormarker"
                try ArchiveIngest.publish(db, frameID: read.id, observation: Observation(.visionOCR, text))
            }
        }
    }

    private func phase(_ value: String) throws {
        try store.pool.write { try $0.execute(sql: "UPDATE dst SET phase=?", arguments: [value]) }
    }

    private func rollback() throws {
        for file in ["temp", "live", "audio/slice"] { fs.unlink(file) }
        try phase("rolled_back")
    }

    private func advance(_ action: SimAction) throws -> String {
        switch state.phase {
        case "planned":
            try phase("staging")
            do { try fs.write("temp", replacement, fault: action) } catch POSIXError.ENOSPC { return "ENOSPC" }
            return action == .torn ? "Torn" : "Stage"
        case "staging":
            guard fs.files["temp"] == replacement else { try rollback(); return "Abort" }
            if fs.durable["temp"] == nil { fs.fullSync("temp"); return "Fsync" }
            state.checked = true
            try phase("verified")
            return "Verify"
        case "verified":
            if fs.files["temp"] != nil {
                fs.rename("temp", "live")
                if state.owner == "forget" { try fs.write("audio/slice", Data([2])) }
                return "Rename"
            }
            if fs.durable["live"] == nil { fs.fullSync("temp", "live", "audio/slice"); return "SyncRename" }
            try publish()
            return "Publish"
        case "published":
            if state.stableRef != "new" { return "Checkpoint" }
            try phase("cleaning")
            return "Clean"
        case "cleaning":
            if state.thumb == "old" { try save(survivor, currentChunk()); return "Repair" }
            if state.victimThumb {
                try thumbs.queue.write {
                    try $0.execute(sql: "DELETE FROM thumbnails WHERE chunk_id=?", arguments: [old])
                }
                return "Purge"
            }
            if state.oldFile {
                fs.unlink("old")
                if state.owner == "forget" { fs.unlink("audio/source") }
                return "Unlink"
            }
            try phase("complete")
            return "Complete"
        default: throw SimFailure.invalidSchedule
        }
    }

    private func publish() throws {
        try store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO media_chunks(kind,display_id,file_rel_path,status,codec,timescale,quality,gop_length,
                        pixel_width,pixel_height,started_at_ms,ended_at_ms,frame_count,byte_size)
                    SELECT kind,display_id,'live','finalized',codec,timescale,quality,gop_length,
                        pixel_width,pixel_height,ended_at_ms,ended_at_ms,1,2 FROM media_chunks WHERE id=?
                    """, arguments: [old])
            try db.execute(
                sql: """
                    UPDATE frames SET media_chunk_id=?,frame_index=0,preceding_sync_idx=0 WHERE id=?
                    """, arguments: [db.lastInsertedRowID, survivor])
            if state.owner == "forget" {
                try db.execute(
                    sql: """
                        DELETE FROM frames WHERE id=?;
                        DELETE FROM text_contents WHERE segment_id NOT IN (SELECT segment_id FROM frames);
                        DELETE FROM segments WHERE id NOT IN (SELECT segment_id FROM frames);
                        DELETE FROM transcript_chunks;
                        INSERT INTO audio_segments(channel,file_rel_path,status,sample_rate_hz,started_at_ms,ended_at_ms,
                            monotonic_start_ns,byte_size)
                        SELECT channel,'slice','finalized',sample_rate_hz,started_at_ms+1,ended_at_ms,
                            monotonic_start_ns+1000000,1 FROM audio_segments WHERE file_rel_path='source';
                        DELETE FROM audio_segments WHERE file_rel_path='source';
                        UPDATE dst SET mutation_gen=mutation_gen+1
                        """, arguments: [victim])
            } else {
                try db.execute(
                    sql: """
                        UPDATE frames SET media_chunk_id=NULL,frame_index=NULL,preceding_sync_idx=NULL,
                            pts_ns=NULL,is_keyframe=0,ocr_status='skipped' WHERE id=?
                        """, arguments: [victim])
            }
            try db.execute(
                sql: "DELETE FROM media_chunks WHERE id=?; UPDATE dst SET phase='published'", arguments: [old])
        }
    }

    private func evict() throws {
        guard ["complete", "rolled_back"].contains(state.phase) else { throw SimFailure.invalidSchedule }
        // Materialize the surviving files for RetentionWorker's real unlink path.
        for (name, bytes) in fs.files { try bytes.write(to: store.paths.mediaFile(name)) }
        try RetentionWorker(store: store).run(freeBytes: 0, now: clock.nowMS, recordDiskGap: false)
        for name in fs.files.keys {
            guard !FileManager.default.fileExists(atPath: try store.paths.mediaFile(name).path) else {
                throw SimFailure.references
            }
            fs.unlink(name)
        }
        guard try thumbs.queue.read({ try Int.fetchOne($0, sql: "SELECT count(*) FROM thumbnails") }) == 0 else {
            throw SimFailure.references
        }
        try canaries()
        try store.pool.write { db in
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM media_chunks WHERE status!='pruned'") == 0,
                try Int.fetchOne(db, sql: "SELECT count(*) FROM audio_segments WHERE status!='pruned'") == 0
            else { throw SimFailure.references }
            try db.execute(
                sql: """
                    DELETE FROM frames; DELETE FROM text_contents; DELETE FROM segments; DELETE FROM media_chunks;
                    DELETE FROM transcript_chunks; DELETE FROM audio_segments; UPDATE dst SET phase='idle',owner='none'
                    """)
        }
        ocr = nil
        asr = nil
        state = JournalState(pending: Array(state.pending.dropFirst()))
        try fixture()
    }

    private func currentChunk() throws -> Int64 {
        try store.pool.read {
            try Int64.fetchOne(
                $0, sql: "SELECT media_chunk_id FROM frames WHERE id=?",
                arguments: [survivor]) ?? 0
        }
    }

    private func canaries() throws {
        let search = SearchService(store: store, clock: clock)
        func visible(_ marker: String) throws -> Bool {
            try search.call(.search, ["query": .string(marker)])["items"]?.array?.isEmpty == false
        }
        guard try visible("survivormarker") else { throw SimFailure.lostSurvivor }
        guard try visible("victimmarker") == state.victim else { throw SimFailure.resurrection }
    }

    /// Sample the actual databases and file images after every transition.
    /// Before cleanup, the journal still owns both old thumbnails and files.
    private func observe(_ event: String?, loss: Bool = false) throws {
        let report = try store.verifyIntegrity()
        guard report.isOK, report.thumbnailsOK == true, report.fts5Tables.count >= 4 else {
            throw SimFailure.integrity
        }
        let chunk = try currentChunk()
        let row = try store.pool.read { db -> Row in
            let paths = try Row.fetchAll(
                db,
                sql: """
                    SELECT file_rel_path AS path,byte_size FROM media_chunks WHERE status!='pruned'
                    UNION ALL SELECT 'audio/'||file_rel_path,byte_size FROM audio_segments WHERE status!='pruned'
                    """)
            guard paths.count == 2, paths.allSatisfy({ fs.files[$0["path"]]?.count == $0["byte_size"] as Int }),
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        WITH publications AS (SELECT published_seq FROM text_observations
                            UNION ALL SELECT published_seq FROM transcript_chunks)
                        SELECT phase,owner,mutation_gen,last_seq,EXISTS(SELECT 1 FROM frames WHERE id=?) AS victim,
                            (SELECT thumb_byte_size FROM media_chunks) AS bytes,
                            (SELECT count(*)=count(DISTINCT published_seq) FROM publications) AS uniqueSeq,
                            (SELECT max(published_seq) FROM publications) AS high
                        FROM dst,publication_counter
                        """, arguments: [victim])
            else { throw SimFailure.references }
            return row
        }
        let newSeq: Int64 = row["last_seq"]
        let newGen: Int64 = row["mutation_gen"]
        let forgot = event == "Publish" && state.owner == "forget"
        let expectedVictim = loss ? state.stableVictim : state.victim && !forgot
        guard row["victim"] as Bool == expectedVictim else { throw SimFailure.resurrection }
        guard row["uniqueSeq"] as Bool, newSeq >= (row["high"] as Int64? ?? 0), newSeq >= durableSeq,
            newGen == (loss ? durableGen : generation + (forgot ? 1 : 0)),
            loss ? newSeq == durableSeq : newSeq >= seq
        else { throw SimFailure.sequence }
        seq = newSeq
        generation = newGen
        state.owner = row["owner"]
        state.phase = row["phase"]
        state.victim = row["victim"]
        state.ref = chunk == old ? "old" : "new"
        state.oldFile = fs.files["old"] != nil
        func image(_ files: [String: Data]) -> String {
            if let temp = files["temp"] { return temp == replacement ? "temp" : "torn" }
            return files["live"] == nil ? "none" : "live"
        }
        state.file = image(fs.files)
        state.synced = image(fs.durable)
        let cache = try thumbs.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM thumbnails") }
        let pending = ["published", "cleaning"].contains(state.phase)
        let bytes = cache.filter { $0["chunk_id"] as Int64 == chunk }.reduce(0) { $0 + ($1["jpeg_blob"] as Data).count }
        guard chunk > 0,
            cache.allSatisfy({ entry in
                let frame: Int64 = entry["frame_id"], owner: Int64 = entry["chunk_id"]
                return (frame == survivor && owner == chunk)
                    || ((frame == victim || frame == survivor) && owner == old && (chunk == old || pending))
            })
        else { throw SimFailure.references }
        guard let kept = cache.first(where: { $0["frame_id"] as Int64 == survivor }),
            kept["jpeg_blob"] as Data == Data([2])
        else { throw SimFailure.lostSurvivor }
        guard !state.up || bytes == row["bytes"] as Int else { throw SimFailure.references }
        state.thumb = kept["chunk_id"] as Int64 == old ? "old" : "new"
        state.victimThumb = cache.contains { $0["frame_id"] as Int64 == victim }
        if let event {
            if ["Init", "Reserve", "Checkpoint", "Complete", "Release", "Abort", "Rollback"].contains(event) {
                try fs.checkpoint(store)
                durableSeq = seq
                durableGen = generation
                state.stablePhase = state.phase
                state.stableRef = state.ref
                state.stableVictim = state.victim
            }
            state.event = event
            trace.record(state)
        }
        guard state.stableRef == "old" ? fs.durable["old"] != nil : fs.durable["live"] == replacement,
            state.ref == "old" || state.checked,
            state.stableVictim || !state.victim,
            state.phase != "complete" || (!state.oldFile && !state.victimThumb),
            !["complete", "rolled_back"].contains(state.phase) || fs.files.count == 2
        else { throw SimFailure.references }
        if !state.victim || loss || event == "Init" { try canaries() }
    }
}
