import Foundation
import RecalldCore
import Testing

@testable import RecalldMedia

struct CTCRecognitionCacheTests {
    typealias Batch = CTCRecognitionCache.Batch
    typealias Prediction = CTCRecognitionCache.Prediction

    private func crop(_ value: UInt8) -> BGRImage {
        BGRImage(width: 4, height: 2, data: Array(repeating: value, count: 24))
    }

    enum Outcome: CaseIterable, Sendable {
        case succeeds, ownerCancelled, waiterCancelled
    }

    @Test(arguments: Outcome.allCases, [false, true])
    func denseOverlapUsesTheEntirePassOrRetriesIntactBatches(_ outcome: Outcome, accelerated: Bool) async throws {
        // Keep cancellation local to the task that is joining.
        try await Task { try exerciseDenseOverlap(outcome, accelerated: accelerated) }.value
    }

    private func exerciseDenseOverlap(_ outcome: Outcome, accelerated: Bool) throws {
        let peers = CTCRecognitionCache.Peers()
        let ready = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let exited = DispatchGroup()
        let images = (0...240).map { crop(UInt8($0)) }
        let batches: [Batch] = images.indices.map { (96, [$0][...]) }
        exited.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { exited.leave() }
            let owner = CTCRecognitionCache(byteLimit: 4096, entryLimit: 1, peers: peers)
            do {
                _ = try owner.resolve(batches[..<240], crops: images, groupLimit: 12, accelerated: accelerated) {
                    work in
                    // The earlier pass has completed just one group. Its results
                    // will also far exceed the number of retained entries.
                    if work.first?.indices.first == 12 {
                        ready.signal()
                        try #require(finish.wait(timeout: .now() + 5) == .success)
                    }
                    if outcome == .ownerCancelled && work.last?.indices.first == 239 { throw CancellationError() }
                    return work.map { [("owner-\($0.indices.first!)", 1)] }
                }
                #expect(outcome != .ownerCancelled)
            } catch is CancellationError {
                #expect(outcome == .ownerCancelled && owner.payloadBytes == 0)
            } catch { Issue.record(error) }
        }
        defer {
            finish.signal()
            #expect(exited.wait(timeout: .now() + 5) == .success)
        }
        try #require(ready.wait(timeout: .now() + 5) == .success)
        let waiter = CTCRecognitionCache(byteLimit: 4096, peers: peers)
        do {
            let output = try waiter.resolve(batches[...], crops: images, accelerated: accelerated) { work in
                if work.first?.indices.first == 240 {
                    #expect(work.count == 1)
                    if outcome == .waiterCancelled {
                        withUnsafeCurrentTask { $0?.cancel() }
                    } else {
                        finish.signal()
                    }
                }
                return work.map { [("local-\($0.indices.first!)", 1)] }
            }
            #expect(outcome != .waiterCancelled)
            let prefix = outcome == .succeeds ? "owner" : "local"
            #expect(output.map { $0[0].text } == (0..<240).map { "\(prefix)-\($0)" } + ["local-240"])
            #expect(waiter.inferredBatches == (outcome == .succeeds ? 1 : 241))
        } catch is CancellationError {
            #expect(outcome == .waiterCancelled && waiter.inferredBatches == 1 && waiter.payloadBytes == 0)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func oneSharedBatchRespectsRemainingInput(accelerated: Bool, nearEnd: Bool) throws {
        let peers = CTCRecognitionCache.Peers()
        let images = (0..<5).map { crop(UInt8($0)) }
        // Two batches, but far more model input in the first one.
        let batches: [Batch] = [(256, [0, 1, 2][...]), (32, [3][...])]
        let ready = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let exited = DispatchGroup()
        exited.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { exited.leave() }
            let owner = CTCRecognitionCache(byteLimit: 4096, peers: peers)
            do {
                _ = try owner.resolve(batches[...], crops: images, groupLimit: 1, accelerated: accelerated) { work in
                    if work[0].width == (nearEnd ? 32 : 256) {
                        ready.signal()
                        try #require(finish.wait(timeout: .now() + 5) == .success)
                    }
                    return [work[0].indices.map { _ in ("owner", 1) }]
                }
            } catch { Issue.record(error) }
        }
        defer {
            finish.signal()
            #expect(exited.wait(timeout: .now() + 5) == .success)
        }
        try #require(ready.wait(timeout: .now() + 5) == .success)
        let reader = CTCRecognitionCache(byteLimit: 4096, peers: peers)
        let short: [Batch] = [(32, [3][...]), (32, [4][...])]
        let output = try reader.resolve(short[...], crops: images, accelerated: accelerated) { work in
            if nearEnd { finish.signal() }
            return work.map { _ in [("local", 1)] }
        }
        #expect(output.map { $0[0].text } == [nearEnd ? "owner" : "local", "local"])
        #expect(reader.inferredBatches == (nearEnd ? 1 : 2))
    }

    @Test func cancellationInterruptsAnOngoingWait() async throws {
        let done = DispatchGroup()
        done.enter()
        defer { done.leave() }
        let blocked = DispatchSemaphore(value: 0)
        let task = Task.detached {
            do {
                try CTCRecognitionCache.waitForOwner(done) {
                    blocked.signal()
                    try Task.checkCancellation()
                }
                Issue.record("Returned before the owner finished")
            } catch is CancellationError {
                return
            } catch { Issue.record(error) }
        }
        // Only cancel after the first actual wait, with the owner still active.
        let waiting = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: blocked.wait(timeout: .now() + 5) == .success)
            }
        }
        task.cancel()
        try #require(waiting)
        await task.value
    }

    @Test(arguments: [false, true])
    func chainedOwnersNeverPublishPartialPredictions(fail: Bool) throws {
        let peers = CTCRecognitionCache.Peers()
        let images = (0...2).map { crop(UInt8($0)) }
        let batches: [Batch] = images.indices.map { (96, [$0][...]) }
        let ready = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let exited = DispatchGroup()
        defer {
            release.signal()
            #expect(exited.wait(timeout: .now() + 5) == .success)
        }
        // A claims 0. B claims 1 and needs 0 from A. C claims 2 and needs
        // 1 from B. If 0 fails twice C must never see B's intermediate 1.
        for lane in 0...1 {
            DispatchQueue.global(qos: .userInitiated).async(group: exited) {
                let cache = CTCRecognitionCache(byteLimit: 4096, peers: peers)
                do {
                    let result = try cache.resolve(batches[0...lane], crops: images) { group in
                        let index = try #require(group.first?.indices.first)
                        #expect(group.count == 1)
                        if index == lane { ready.signal() }
                        if index == 0 {
                            if lane == 0 { try #require(release.wait(timeout: .now() + 5) == .success) }
                            if fail { throw CancellationError() }
                        }
                        return [[("owner-\(index)", 1)]]
                    }
                    #expect(!fail && result.count == lane + 1 && cache.inferredBatches == 1)
                } catch is CancellationError {
                    #expect(fail && cache.payloadBytes == 0 && cache.inferredBatches == lane + 1)
                } catch { Issue.record(error) }
            }
            try #require(ready.wait(timeout: .now() + 5) == .success)
        }
        let reader = CTCRecognitionCache(byteLimit: 4096, peers: peers)
        let result = try reader.resolve(batches[1...], crops: images) { work in
            release.signal()
            return work.map { _ in [("local", 1)] }
        }
        #expect(result.map { $0[0].text } == [fail ? "local" : "owner-1", "local"])
        #expect(reader.inferredBatches == (fail ? 2 : 1))
    }

    @Test(arguments: [false, true], [1, 512])
    func overlappingPassReusesOnlyFullyValidatedOutputs(failFirstPass: Bool, entryLimit: Int) throws {
        for accelerated in [false, true] {
            try exerciseOverlap(failFirstPass: failFirstPass, entryLimit: entryLimit, accelerated: accelerated)
        }
    }

    private func exerciseOverlap(failFirstPass: Bool, entryLimit: Int, accelerated: Bool) throws {
        let peers = CTCRecognitionCache.Peers()
        let ready = DispatchSemaphore(value: 0)
        let permitFirst = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let exited = DispatchSemaphore(value: 0)
        let images = [crop(1), crop(2), crop(3)]
        DispatchQueue.global(qos: .userInitiated).async {
            // With a one-entry cache the second prediction evicts the first
            // before publication. The overlapping reader still needs both.
            let first = CTCRecognitionCache(byteLimit: 4096, entryLimit: entryLimit, peers: peers)
            defer { exited.signal() }
            do {
                let batches: [Batch] = [(96, [0][...]), (96, [1][...])]
                _ = try first.resolve(batches[...], crops: images, groupLimit: 1, accelerated: accelerated) { work in
                    if work[0].indices.first == 0 {
                        ready.signal()
                        try #require(permitFirst.wait(timeout: .now() + 5) == .success)
                    } else if failFirstPass {
                        throw CancellationError()
                    }
                    return [[("first-\(work[0].indices.first!)", 1)]]
                }
                #expect(!failFirstPass)
            } catch is CancellationError {
                #expect(failFirstPass)
                #expect(first.payloadBytes == 0)
            } catch {
                Issue.record(error)
            }
            withExtendedLifetime(first) { _ = finish.wait(timeout: .now() + 5) }
        }
        defer {
            finish.signal()
            #expect(exited.wait(timeout: .now() + 5) == .success)
        }
        try #require(ready.wait(timeout: .now() + 5) == .success)
        // A matching crop from the other engine must not join the blocked pass.
        let independent = CTCRecognitionCache(byteLimit: 4096, peers: peers)
        let sameCrop: [Batch] = [(96, [1][...])]
        let own = try independent.resolve(sameCrop[...], crops: images, accelerated: !accelerated) { _ in
            [[("independent", 1)]]
        }
        #expect(own.first?.first?.text == "independent")
        let second = CTCRecognitionCache(byteLimit: 4096, peers: peers)
        let mixed: [Batch] = [(96, [1][...]), (96, [2][...]), (96, [0][...]), (96, [1][...])]
        let result = try second.resolve(mixed[...], crops: images, accelerated: accelerated) { work in
            permitFirst.signal()
            return work.map { [("second-\($0.indices.first!)", 1)] }
        }
        let provider = failFirstPass ? "second" : "first"
        #expect(result.map { $0[0].text } == ["\(provider)-1", "second-2", "\(provider)-0", "\(provider)-1"])
        #expect(second.inferredBatches == (failFirstPass ? 3 : 1))
    }

    @Test func samePixelsNeverCrossReadersEvenOnAnotherLane() throws {
        let peers = CTCRecognitionCache.Peers()
        let a = CTCRecognitionCache(byteLimit: 4096, peers: peers)
        let b = CTCRecognitionCache(byteLimit: 4096, peers: peers)
        let work: [Batch] = [(96, [0][...])]
        func read(_ cache: CTCRecognitionCache, fast: Bool, label: String) throws -> String {
            try cache.resolve(work[...], crops: [crop(1)], accelerated: fast) { _ in [[(label, 1)]] }[0][0].text
        }
        #expect(try read(a, fast: true, label: "live") == "live")
        #expect(try read(b, fast: false, label: "video") == "video")
        #expect(try read(a, fast: false, label: "miss") == "video")
        #expect(try read(b, fast: true, label: "miss") == "live")
        #expect(a.inferredBatches == 1 && b.inferredBatches == 1)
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

    @Test func repeatedColdBatchesShareInferenceWithoutRegrouping() throws {
        let cache = CTCRecognitionCache(byteLimit: 4096)
        let images = [crop(1), crop(2), crop(1), crop(2)]
        let group: [Batch] = [
            (96, [0, 1][...]), (96, [1, 0][...]), (96, [2, 3][...]), (112, [2, 3][...]),
        ]
        var submitted: [[Int]] = []
        let results = try cache.resolve(group[...], crops: images) { batches in
            submitted = batches.map { [$0.width] + $0.indices }
            return batches.map { batch in
                batch.indices.map { index in
                    let pixel = images[index].data[0]
                    return ("שלום \(pixel)", Double(pixel) / Double(batch.width))
                }
            }
        }
        #expect(submitted == [[96, 0, 1], [96, 1, 0], [112, 2, 3]])
        #expect(cache.inferredBatches == 3)
        #expect(results.count == group.count)
        for (result, batch) in zip(results, group) {
            #expect(result.map(\.text) == batch.indices.map { "שלום \(images[$0].data[0])" })
            let expected = batch.indices.map {
                (Double(images[$0].data[0]) / Double(batch.width)).bitPattern
            }
            #expect(result.map { $0.confidence.bitPattern } == expected)
        }
    }

    @Test func densePassFindsEveryHitBeforeEviction() throws {
        let cache = CTCRecognitionCache(byteLimit: 4096, entryLimit: 24)
        let images = (0..<36).map { crop(UInt8($0)) }
        let batches: [Batch] = images.indices.map { (96, [$0][...]) }
        var sizes: [Int] = []
        for _ in 0..<3 {
            let result = try cache.resolve(batches[...], crops: images, groupLimit: 12) { missing in
                sizes.append(missing.count)
                return missing.map { [(String($0.indices.first!), 1)] }
            }
            #expect(result.map { $0[0].text } == images.indices.map(String.init))
            #expect(cache.payloadBytes <= 4096)
        }
        #expect(sizes == [12, 12, 12, 12, 12])
        #expect(cache.inferredBatches == 60)
    }

    @Test func peersOnlySeeCompletedExactBatchesWhileTheirOwnerIsLoaded() throws {
        let peers = CTCRecognitionCache.Peers()
        var owner: CTCRecognitionCache? = CTCRecognitionCache(byteLimit: 4096, entryLimit: 1, peers: peers)
        let other = CTCRecognitionCache(byteLimit: 4096, peers: peers)
        let images = [crop(1), crop(2), crop(1)]
        func read(_ cache: CTCRecognitionCache, _ index: Int) throws -> Prediction {
            let batch: Batch = (96, [index][...])
            return try cache.resolve([batch][...], crops: images) { _ in
                [[("שלום \(images[index].data[0])", Double(images[index].data[0]) / 7)]]
            }[0][0]
        }
        let first = try read(#require(owner), 0)
        let hit = try read(other, 2)
        #expect(
            first.text.utf8.elementsEqual(hit.text.utf8) && first.confidence.bitPattern == hit.confidence.bitPattern)
        #expect(other.inferredBatches == 0 && other.payloadBytes == 0)
        let isolated = CTCRecognitionCache(byteLimit: 4096, peers: .init())
        _ = try read(isolated, 0)
        #expect(isolated.inferredBatches == 1)
        _ = try read(#require(owner), 1)
        _ = try read(other, 0)
        #expect(other.inferredBatches == 1)
        _ = try read(other, 1)
        #expect(other.inferredBatches == 1)
        owner = nil
        _ = try read(other, 1)
        #expect(other.inferredBatches == 2)
    }

    @Test func sharingRequiresAStableModelAndTheSameAlphabetBytes() throws {
        let directory = RecalldPaths.testScratch()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = directory.appending(path: "a"), b = directory.appending(path: "b")
        try Data([1]).write(to: a)
        try Data([2]).write(to: b)
        let one = try #require(LiveCTCModels.Revision(path: a.path))
        let two = try #require(LiveCTCModels.Revision(path: b.path))
        let models = LiveCTCModels()
        let peers = try #require(models.peers(before: one, after: one, alphabet: [97]))
        #expect(models.peers(before: one, after: one, alphabet: [97]) === peers)
        #expect(models.peers(before: nil, after: nil, alphabet: [97]) == nil)
        #expect(models.peers(before: one, after: two, alphabet: [97]) == nil)
        let changed = try #require(models.peers(before: one, after: one, alphabet: [98]))
        #expect(changed !== peers)
        #expect(models.peers(before: two, after: two, alphabet: [98]) !== changed)
    }

    @Test(arguments: [false, true])
    func parallelWorkersKeepIndependentLimitsAndOrderedResults(accelerated: Bool) async throws {
        let peers = CTCRecognitionCache.Peers()
        let images = (0..<16).map { crop(UInt8($0)) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for lane in 0..<4 {
                group.addTask {
                    let cache = CTCRecognitionCache(byteLimit: 256, entryLimit: 4, peers: peers)
                    for round in 0..<40 {
                        let order = (0..<18).map { (round + lane + $0) % images.count }
                        let batches: [Batch] = order.map { (96, [$0][...]) }
                        let actual = try cache.resolve(
                            batches[...], crops: images, groupLimit: 3, accelerated: accelerated
                        ) { missing in
                            missing.map { [(String($0.indices.first!), 1)] }
                        }
                        #expect(actual.map { $0[0].text } == order.map(String.init))
                        #expect(cache.payloadBytes <= 256)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    @Test func disabledCacheKeepsAllInputsAndBoundsTheGroupSize() throws {
        let cache = CTCRecognitionCache(byteLimit: 0)
        let group: [Batch] = Array(repeating: (96, [0][...]), count: 5)
        var sizes: [Int] = []
        let result = try cache.resolve(group[...], crops: [crop(1)], groupLimit: 2) { missing in
            sizes.append(missing.count)
            return missing.map { _ in [("א", 1)] }
        }
        #expect(sizes == [2, 2, 1])
        #expect(result.count == 5)
        #expect(cache.inferredBatches == 5 && cache.payloadBytes == 0)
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
        #expect(cache.inferredBatches == 3)
        #expect(try run([0, 2]) == ["0", "2"])
        #expect(cache.inferredBatches == 3)
        #expect(try run([1]) == ["1"])
        #expect(cache.inferredBatches == 4)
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

    @Test func laterGroupFailureDoesNotCachePartialPredictions() throws {
        let cache = CTCRecognitionCache(byteLimit: 4096)
        let images = [crop(1), crop(2)]
        let batches: [Batch] = [(96, [0][...]), (96, [1][...]), (96, [0][...])]
        #expect(throws: CancellationError.self) {
            try cache.resolve(batches[...], crops: images, groupLimit: 1) { missing in
                if missing[0].indices.first == 1 { throw CancellationError() }
                return [[("first", 1)]]
            }
        }
        #expect(cache.payloadBytes == 0)
        let retried = try cache.resolve(batches[...], crops: images) { missing in
            missing.map { [(String($0.indices.first!), 1)] }
        }
        #expect(retried.map { $0[0].text } == ["0", "1", "0"])
        #expect(cache.inferredBatches == 4)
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
