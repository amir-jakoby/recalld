import Testing

@testable import RecalldMedia

struct CTCRecognitionCacheTests {
    typealias Batch = CTCRecognitionCache.Batch
    typealias Prediction = CTCRecognitionCache.Prediction

    private func crop(_ value: UInt8) -> BGRImage {
        BGRImage(width: 4, height: 2, data: Array(repeating: value, count: 24))
    }

    @Test func exactPixelsDimensionsTensorWidthAndOrderedBatch() throws {
        let cache = CTCRecognitionCache(byteLimit: 4096)
        var images = [crop(1), crop(2), crop(1)]
        var submitted = 0
        func decode(_ indices: [Int], width: Int = 96) throws -> [Prediction] {
            let batch: Batch = (width, indices[...])
            return try cache.resolve([batch][...], crops: images) { batches in
                submitted += batches.count
                return batches.map { batch in
                    batch.indices.map { ("שלום \($0)", Double($0) / 3) }
                }
            }[0]
        }
        let first = try decode([0, 1])
        let moved = try decode([2, 1])
        #expect(submitted == 1)
        #expect(first.map(\.text) == moved.map(\.text))
        #expect(first.map { $0.confidence.bitPattern } == moved.map { $0.confidence.bitPattern })
        _ = try decode([1, 0])
        _ = try decode([0])
        _ = try decode([0, 1], width: 112)
        images[0].data[23] ^= 1
        _ = try decode([0, 1])
        images[0].data[23] ^= 1
        images[0].width = 2
        images[0].height = 4
        _ = try decode([0, 1])
        #expect(submitted == 6)
    }

    @Test func partialHitsKeepTheirSlotsAndEvictionIsBounded() throws {
        let cache = CTCRecognitionCache(byteLimit: 4096, entryLimit: 2)
        let images = [crop(1), crop(2), crop(3)]
        func run(_ order: [Int]) throws -> [String] {
            let batches: [Batch] = order.map { (96, [$0][...]) }
            return try cache.resolve(batches[...], crops: images) { missing in
                missing.map { [(String($0.indices.first!), Double(1))] }
            }.map { $0[0].text }
        }
        #expect(try run([0, 0, 1]) == ["0", "0", "1"])
        #expect(try run([1, 2, 0]) == ["1", "2", "0"])
        #expect(cache.inferredBatches == 4)
        #expect(try run([0, 2]) == ["0", "2"])
        #expect(cache.inferredBatches == 4)
        #expect(try run([1]) == ["1"])
        #expect(cache.inferredBatches == 5)
        #expect(cache.payloadBytes <= 4096)
        for limit in [0, 12, 48] {
            let small = CTCRecognitionCache(byteLimit: limit)
            let group: [Batch] = [(32, [0][...]), (32, [1][...])]
            for _ in 0..<3 {
                _ = try small.resolve(group[...], crops: images) { missing in missing.map { _ in [("א", 1)] } }
                #expect(small.payloadBytes <= limit)
            }
            if limit < 24 { #expect(small.payloadBytes == 0 && small.inferredBatches == 6) }
        }
    }

    @Test func inferenceFailureNeverPublishesAPartialResult() throws {
        let cache = CTCRecognitionCache(byteLimit: 512)
        let batch: [Batch] = [(64, [0][...])]
        #expect(throws: CancellationError.self) {
            try cache.resolve(batch[...], crops: [crop(1)]) { _ in throw CancellationError() }
        }
        #expect(cache.payloadBytes == 0)
        let output = try cache.resolve(batch[...], crops: [crop(1)]) { _ in [[("retry", 0.75)]] }
        #expect(output[0][0].text == "retry" && cache.inferredBatches == 2)
    }
}
