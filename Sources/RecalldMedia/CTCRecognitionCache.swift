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

    /// One group per pipeline and live CTC model revision. Each worker publishes
    /// its own completed table by value. No inference or tensor work holds this lock.
    final class Peers: Sendable {
        fileprivate let tables = Mutex<[ObjectIdentifier: [Key: Entry]]>([:])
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
        peers?.tables.withLock { $0[id] = nil }
    }

    private func peerHit(_ key: Key) -> [Prediction]? {
        guard let peers else { return nil }
        let id = ObjectIdentifier(self)
        return peers.tables.withLock { tables in
            for (owner, table) in tables where owner != id {
                if let hit = table[key] { return hit.values }
            }
            return nil
        }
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
        func run(_ work: [Batch]) throws -> [[Prediction]] {
            var values: [[Prediction]] = []
            values.reserveCapacity(work.count)
            for start in stride(from: 0, to: work.count, by: limit) {
                try Task.checkCancellation()
                let group = work[start..<min(start + limit, work.count)]
                inferredBatches += group.count
                values.append(contentsOf: try infer(Array(group)))
            }
            return values
        }
        guard byteLimit > 0, entryLimit > 0 else { return try run(Array(batches)) }
        var resolved = [[Prediction]](repeating: [], count: batches.count)
        var missing: [Batch] = []
        var pending: [Key: Int] = [:]
        var positions: [(slot: Int, key: Key)] = []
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
            } else if let hit = peerHit(key) {
                resolved[offset] = hit
            } else {
                pending[key] = offset
                missing.append(batch)
                positions.append((offset, key))
            }
        }
        let outputs = try run(missing)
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
        if let peers, !missing.isEmpty {
            let id = ObjectIdentifier(self)
            let completed = entries
            peers.tables.withLock { $0[id] = completed }
        }
        for (slot, original) in repeats { resolved[slot] = resolved[original] }
        return resolved
    }
}
