import Foundation
import RecalldCore
import Testing

@testable import RecalldMedia

// Boundaries, constants, checkerboards, ramps, noisy and near-uniform crops.
private func pixels(_ width: Int, _ kind: Int) -> [Float] {
    var signal = [Float](repeating: 0, count: 3 * 48 * width)
    var state = UInt64(width * 1031 + kind * 917)
    for i in signal.indices {
        let x = i % width, y = i / width % 48, ch = i / (width * 48)
        state = state &* 6364136223846793005 &+ 1442695040888963407
        let noise = Int(state >> 56)
        let value: Int
        switch kind {
        case 0: value = 0
        case 1: value = 255
        case 2: value = 127
        case 3: value = 128
        case 4: value = 128 + noise % 2
        case 5: value = (x + y) % 2 == 0 ? 255 : 0
        case 6: value = (x == width / 2 && y == 24) ? 255 : 0
        case 7: value = x == 0 || x == width - 1 || y == 0 || y == 47 ? 0 : 255
        case 8: value = (x + y * 3 + ch * 47) % 256
        case 9: value = noise
        case 10: value = (noise % 8) + (x % 2) * 245
        case 11: value = ((x * 3 + y * 5 + ch * 7) % 6 == 0 && x < width - 17) ? noise : 255
        case 12: value = 120 + noise % 10
        case 13: value = noise % 3 + 252
        case 14: value = noise % 3
        case 15: value = ch == 0 ? 0 : (ch == 1 ? 255 : noise)
        default: value = x >= width - kind % 30 ? 255 : noise
        }
        signal[i] = (Float(value) / 255 - 0.5) / 0.5
    }
    return signal
}

private let modelPath = ProcessInfo.processInfo.environment["RECALLD_PERF_MODELS"]
private let resourcePath = ProcessInfo.processInfo.environment["RECALLD_LIVE_CTC_MODEL"]

extension PerformanceTests {
    @Test(.enabled(if: modelPath != nil))
    func liveCTCReinstalledPackRejectsLateWorker() throws {
        let root = LocalModels(root: URL(filePath: try #require(modelPath))).rivok
        let scratch = RecalldPaths.testScratch()
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let file = scratch.appending(path: "ctc.int8.onnx")
        let bytes = try Data(contentsOf: root.appending(path: "server-svtrv2/ctc.int8.onnx"))
        let alphabet = try Data(contentsOf: root.appending(path: "charset_v2f.txt"))
        func install() throws -> LiveCTCGraph.Source {
            try bytes.write(to: file, options: .atomic)
            return LiveCTCGraph.Source(
                path: file.path, revision: try #require(LiveCTCModels.Revision(path: file.path)), alphabet: alphabet)
        }
        let runtime = try OrtRuntime()
        let reader = LiveCTCReader(resource: nil, cache: scratch.appending(path: LiveCTCGraph.cacheName))
        let first = try install()
        let prior = try #require(try reader.runner(source: first, runtime: runtime))
        let second = try install()
        try #require(first.revision != second.revision)
        let current = try #require(try reader.runner(source: second, runtime: runtime))
        #expect(prior.session !== current.session)
        #expect(try reader.runner(source: first, runtime: runtime) == nil)
        #expect(try reader.runner(source: second, runtime: runtime)?.session === current.session)
    }

    @Test(.enabled(if: modelPath != nil))
    func liveCTCColdStartsAndExactScores() async throws {
        let root = LocalModels(root: URL(filePath: try #require(modelPath))).rivok
        let resource = resourcePath.map { URL(filePath: $0) }
        let path = root.appending(path: "server-svtrv2/ctc.int8.onnx").path
        let source = LiveCTCGraph.Source(
            path: path, revision: try #require(LiveCTCModels.Revision(path: path)),
            alphabet: try Data(contentsOf: root.appending(path: "charset_v2f.txt")))
        // Race two independent custom session loads, each shared by two lanes,
        // against ordinary file sessions. Exercise concurrent Run on both.
        let readers = [LiveCTCReader(resource: nil), LiveCTCReader(resource: resource)]
        let before = EnergyCounters.shared.snapshot()
        let total = try await withThrowingTaskGroup(of: Int.self) { group in
            for lane in 0..<4 {
                group.addTask {
                    let runtime = try OrtRuntime()
                    let stock = CTCRunner(session: try OrtSession(runtime: runtime, modelPath: path))
                    let fast = try #require(try readers[lane % 2].runner(source: source, runtime: runtime))
                    var count = 0
                    for kind in stride(from: lane, to: 18, by: 4) {
                        for width in stride(from: 32, through: 256, by: 16) {
                            try Task.checkCancellation()
                            let input = OrtInput.float32(pixels(width, kind), shape: [1, 3, 48, Int64(width)])
                            let expected = try stock.run(input)
                            let actual = try WordReaderOperators.withWorkspace { try fast.run(input) }
                            try LiveCTCGraph.validate(actual, width: width)
                            try #require(actual.shape == expected.shape)
                            let identical = expected.values.withUnsafeBytes { lhs in
                                actual.values.withUnsafeBytes { rhs in lhs.elementsEqual(rhs) }
                            }
                            try #require(identical)
                            count += actual.values.count
                        }
                    }
                    return count
                }
            }
            var scores = 0
            for try await count in group { scores += count }
            return scores
        }
        #expect(total == 592_920)
        #expect(EnergyCounters.shared.snapshot().liveCTCLoads - before.liveCTCLoads == 2)
        let altered = LiveCTCGraph.Source(path: path, revision: source.revision, alphabet: Data([0]))
        let runtime = try OrtRuntime()
        // A second app lifetime or model update may start with the custom domain
        // already registered in this process.
        let unwritable = RecalldPaths.testScratch().appending(path: "absent").appending(path: LiveCTCGraph.cacheName)
        let next = try LiveCTCGraph(resource: nil, cache: unwritable, source: source, runtime: runtime)
        #expect(!FileManager.default.fileExists(atPath: unwritable.path))
        #expect(LiveCTCModels.Revision(path: path) == source.revision)
        if let resource {
            let expected = try Data(contentsOf: resource)
            #expect(next.bytes == expected)
        }
        #expect(throws: OrtError.self) {
            try LiveCTCGraph(resource: resource, source: altered, runtime: runtime)
        }
        #expect(throws: OrtError.self) {
            try LiveCTCGraph(resource: nil, cache: resource, source: altered, runtime: runtime)
        }
        #expect(try readers[0].runner(source: altered, runtime: runtime) == nil)
    }
}
