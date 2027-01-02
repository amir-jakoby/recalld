import Dispatch
import Synchronization

/// Each worker owns its entries. A peer can read completed predictions but
/// never takes ownership of the source pixels. Unloading removes the table.
final class CTCRecognitionCache {
    typealias Batch = (width: Int, indices: ArraySlice<Int>)
    typealias Prediction = (text: String, confidence: Double)

    /// INT8 quantization can depend on the other examples in a batch. A hit
    /// requires the complete ordered batch; never split or repack its crops.
    fileprivate struct Key: Hashable, Sendable {
        let width: Int
        let accelerated: Bool
        let images: [BGRImage]

        // Both the retained cache and the pending map probe this key. Hash the
        // pixels once, but always verify dimensions and all bytes on equality.
        private let fingerprint: Int

        init(width: Int, accelerated: Bool, images: [BGRImage]) {
            self.width = width
            self.accelerated = accelerated
            self.images = images
            var hasher = Hasher()
            hasher.combine(width)
            hasher.combine(accelerated)
            for image in images {
                hasher.combine(image.width)
                hasher.combine(image.height)
                image.data.withUnsafeBytes { hasher.combine(bytes: $0) }
            }
            fingerprint = hasher.finalize()
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.accelerated == rhs.accelerated && lhs.width == rhs.width && lhs.images.count == rhs.images.count
                && zip(lhs.images, rhs.images).allSatisfy {
                    $0.width == $1.width && $0.height == $1.height && $0.data == $1.data
                }
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(fingerprint)
        }
    }

    fileprivate struct Entry: Sendable {
        let values: [Prediction]
        let bytes: Int
        var used: UInt64
    }

    /// One group per pipeline and CTC model revision. Each worker publishes
    /// its own completed table by value. No inference or tensor work holds this lock.
    final class Peers: Sendable {
        fileprivate struct State: Sendable {
            var tables: [ObjectIdentifier: [Key: Entry]] = [:]
            var active: [Key: Claim] = [:]
        }

        fileprivate let state = Mutex(State())
    }

    /// The reader has a fixed input height, so columns count the model input
    /// across all crops in an ordered batch. No image or partial prediction
    /// passes through this state.
    fileprivate struct Progress: Sendable {
        var columns = 0
        var finished = 0
    }

    /// Reservations for a whole pass are atomic. Only an already running, earlier
    /// synchronous pass can be a dependency, never a task waiting to be scheduled.
    /// Overlapping callers keep just its validated predictions alive until they
    /// return, even if the first entries have already left the bounded pixel cache.
    fileprivate final class Pass: Sendable {
        let done = DispatchGroup()
        let completed = Mutex<[[Prediction]]?>(nil)
        let progress = Mutex(Progress())
        init() { done.enter() }
    }

    private static func columns(_ batch: Batch) -> Int { batch.width * batch.indices.count }

    fileprivate struct Claim: Sendable {
        let pass: Pass
        let index: Int
    }

    private typealias Position = (slot: Int, key: Key)
    private typealias Waiter = (position: Position, batch: Batch, claim: Claim)

    private func reserve(
        _ positions: inout [Position], batches: inout [Batch], resolved: inout [[Prediction]],
        pass: Pass, peers: Peers
    ) -> [Waiter] {
        let id = ObjectIdentifier(self)
        var waiting: [Waiter] = []
        var kept = 0
        var columns = 0
        // One critical section for completed hits *and* live claims. A peer cannot
        // finish and remove its reservation between the two lookups.
        peers.state.withLock { state in
            for index in positions.indices {
                let position = positions[index]
                if let hit = state.tables.lazy.compactMap({ owner, table in
                    owner == id ? nil : table[position.key]?.values
                }).first {
                    resolved[position.slot] = hit
                    continue
                }
                columns += Self.columns(batches[index])
                if let owner = state.active[position.key] {
                    waiting.append((position, batches[index], owner))
                } else {
                    state.active[position.key] = Claim(pass: pass, index: kept)
                    positions[kept] = position
                    batches[kept] = batches[index]
                    kept += 1
                }
            }
            // Include earlier dependencies until they succeed or are retried.
            pass.progress.withLock { $0.columns = columns }
        }
        positions.removeLast(positions.count - kept)
        batches.removeLast(batches.count - kept)
        return waiting
    }

    // This synchronous reader can only check task cancellation between
    // waits. A wake-up never triggers duplicate inference.
    static func waitForOwner(
        _ done: DispatchGroup, checkCancellation: () throws -> Void = Task.checkCancellation
    ) rethrows {
        while done.wait(timeout: .now() + .milliseconds(20)) != .success {
            try checkCancellation()
        }
    }

    private func join(
        _ waiting: [Waiter], pass: Pass, positions: inout [Position], resolved: inout [[Prediction]]
    ) throws -> [Batch] {
        var retry: [Batch] = []
        for group in Dictionary(grouping: waiting, by: { ObjectIdentifier($0.claim.pass) }).values {
            guard let owner = group.first?.claim.pass else { continue }
            try Task.checkCancellation()
            let progress = owner.progress.withLock { $0 }
            var shared = 0
            var unfinishedShared = 0
            for waiter in group {
                let columns = Self.columns(waiter.batch)
                shared += columns
                if waiter.claim.index >= progress.finished { unfinishedShared += columns }
            }
            // A tiny frame should not queue behind a large unrelated one.
            // Join when the owner's remaining unrelated work costs no more
            // than redoing our shared batches. Only earlier passes can own
            // claims, so there is no cycle, even with several workers.
            if progress.columns - unfinishedShared <= shared {
                try Self.waitForOwner(owner.done)
            }
            try Task.checkCancellation()
            let completed = owner.completed.withLock { $0 }
            if completed != nil { pass.progress.withLock { $0.columns -= shared } }
            for (position, batch, claim) in group {
                if let completed, completed.indices.contains(claim.index) {
                    resolved[position.slot] = completed[claim.index]
                } else {
                    // The owner failed, was cancelled or has too much other
                    // work. Keep the original ordered batch intact.
                    positions.append(position)
                    retry.append(batch)
                }
            }
        }
        return retry
    }

    private let peers: Peers?
    private let byteLimit: Int
    private let entryLimit: Int
    private var entries: [Key: Entry] = [:]
    private var stamp: UInt64 = 0
    private(set) var payloadBytes = 0
    private(set) var inferredBatches = 0

    init(byteLimit: Int, entryLimit: Int = 512, peers: Peers? = nil) {
        self.peers = peers
        self.byteLimit = byteLimit
        self.entryLimit = entryLimit
    }

    deinit {
        let id = ObjectIdentifier(self)
        peers?.state.withLock { $0.tables[id] = nil }
    }

    /// Look up the entire pass before inserting anything. Otherwise a few misses
    /// at the front of a dense screen can evict every later hit on that screen.
    /// Only the lightweight plan spans the pass. Tensor preparation stays bounded.
    func resolve(
        _ batches: ArraySlice<Batch>, crops: [BGRImage], groupLimit: Int = .max, accelerated: Bool = false,
        infer: ([Batch]) throws -> [[Prediction]]
    ) throws -> [[Prediction]] {
        guard !batches.isEmpty else { return [] }
        let limit = min(batches.count, max(1, groupLimit))
        func run(_ work: [Batch], pass: Pass? = nil) throws -> [[Prediction]] {
            var values: [[Prediction]] = []
            values.reserveCapacity(work.count)
            for start in stride(from: 0, to: work.count, by: limit) {
                try Task.checkCancellation()
                let group = work[start..<min(start + limit, work.count)]
                inferredBatches += group.count
                values.append(contentsOf: try infer(Array(group)))
                if let pass {
                    let columns = group.reduce(0) { $0 + Self.columns($1) }
                    pass.progress.withLock {
                        $0.columns -= columns
                        $0.finished += group.count
                    }
                }
            }
            return values
        }
        guard byteLimit > 0, entryLimit > 0 else { return try run(Array(batches)) }
        var resolved = [[Prediction]](repeating: [], count: batches.count)
        var missing: [Batch] = []
        var pending: [Key: Int] = [:]
        var positions: [Position] = []
        var repeats: [(slot: Int, original: Int)] = []
        for (offset, batch) in batches.enumerated() {
            if offset.isMultiple(of: limit) { try Task.checkCancellation() }
            let key = Key(width: batch.width, accelerated: accelerated, images: batch.indices.map { crops[$0] })
            if let index = entries.index(forKey: key) {
                stamp &+= 1
                entries.values[index].used = stamp
                resolved[offset] = entries.values[index].values
            } else if let original = pending[key] {
                repeats.append((offset, original))
            } else {
                pending[key] = offset
                missing.append(batch)
                positions.append((offset, key))
            }
        }
        // An overlapping frame can arrive before the first worker publishes its results.
        // Do independent work first. Never wait under a lock or share a partial/failed pass.
        // Video catch-up can also run several workers on overlapping frames.
        // The reader flag is part of Key, so stock and live never join each other.
        let pass = !positions.isEmpty && peers != nil ? Pass() : nil
        var waiting: [Waiter] = []
        if let peers, let pass {
            waiting = reserve(&positions, batches: &missing, resolved: &resolved, pass: pass, peers: peers)
        }
        let claimed = positions.count
        defer {
            if let pass, let peers {
                peers.state.withLock { state in
                    for position in positions.prefix(claimed) { state.active.removeValue(forKey: position.key) }
                }
                pass.done.leave()
            }
        }

        var outputs = try run(missing, pass: pass)
        if !waiting.isEmpty, let pass {
            let retry = try join(waiting, pass: pass, positions: &positions, resolved: &resolved)
            outputs.append(contentsOf: try run(retry, pass: pass))
        }
        try Task.checkCancellation()
        for ((offset, key), values) in zip(positions, outputs) {
            resolved[offset] = values
            let bytes =
                key.images.reduce(0) { $0 + $1.data.capacity }
                + values.reduce(0) { $0 + $1.text.utf8.count + MemoryLayout<Double>.size }
            guard bytes <= byteLimit else { continue }
            while payloadBytes > byteLimit - bytes || entries.count >= entryLimit {
                guard let oldest = entries.min(by: { $0.value.used < $1.value.used }) else { break }
                payloadBytes -= oldest.value.bytes
                entries.removeValue(forKey: oldest.key)
            }
            stamp &+= 1
            entries[key] = Entry(values: values, bytes: bytes, used: stamp)
            payloadBytes += bytes
        }
        // Publish only after every group succeeded. Swift shares the table's
        // storage until the owner next mutates it. The peer owns no extra image cache.
        if let peers, !positions.isEmpty {
            let id = ObjectIdentifier(self)
            let completed = entries
            peers.state.withLock { $0.tables[id] = completed }
            if let pass, claimed > 0, outputs.count == positions.count {
                let predictions = outputs
                pass.completed.withLock { $0 = predictions }
            }
        }
        for (slot, original) in repeats { resolved[slot] = resolved[original] }
        return resolved
    }
}
