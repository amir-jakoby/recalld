/// Owned by one RivokOCR, hence by one model, vocabulary and preprocessing
/// configuration. Never persist pixels or carry them across worker unloads.
final class CTCRecognitionCache {
    typealias Batch = (width: Int, indices: ArraySlice<Int>)
    typealias Prediction = (text: String, confidence: Double)

    /// INT8 quantization can depend on the other examples in a batch. A hit
    /// requires the complete ordered batch; never regroup the misses.
    private struct Key: Hashable {
        let width: Int
        let images: [BGRImage]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.width == rhs.width && lhs.images.count == rhs.images.count
                && zip(lhs.images, rhs.images).allSatisfy {
                    $0.width == $1.width && $0.height == $1.height && $0.data == $1.data
                }
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(width)
            for image in images {
                hasher.combine(image.width)
                hasher.combine(image.height)
                image.data.withUnsafeBytes { hasher.combine(bytes: $0) }
            }
        }
    }

    private struct Entry {
        let values: [Prediction]
        let bytes: Int
        var used: UInt64
    }

    private let byteLimit: Int
    private let entryLimit: Int
    private var entries: [Key: Entry] = [:]
    private var stamp: UInt64 = 0
    private(set) var payloadBytes = 0
    private(set) var inferredBatches = 0

    init(byteLimit: Int, entryLimit: Int = 512) {
        self.byteLimit = byteLimit
        self.entryLimit = entryLimit
    }

    func resolve(
        _ group: ArraySlice<Batch>, crops: [BGRImage],
        infer: ([Batch]) throws -> [[Prediction]]
    ) throws -> [[Prediction]] {
        guard byteLimit > 0, entryLimit > 0 else {
            inferredBatches += group.count
            return try infer(Array(group))
        }
        var missing: [Batch] = []
        var positions: [(Int, Key)] = []
        var resolved = [[Prediction]](repeating: [], count: group.count)
        for (offset, batch) in group.enumerated() {
            let key = Key(width: batch.width, images: batch.indices.map { crops[$0] })
            if let hit = entries[key] {
                stamp &+= 1
                entries[key]?.used = stamp
                resolved[offset] = hit.values
            } else {
                missing.append(batch)
                positions.append((offset, key))
            }
        }
        guard !missing.isEmpty else { return resolved }
        inferredBatches += missing.count
        let outputs = try infer(missing)
        for ((offset, key), values) in zip(positions, outputs) {
            resolved[offset] = values
            // Duplicate crops in the same group can miss together.
            guard entries[key] == nil else { continue }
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
        return resolved
    }
}
