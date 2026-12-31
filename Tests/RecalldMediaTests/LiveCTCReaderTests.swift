import Foundation
import RecalldCore
import Testing

@testable import RecalldMedia

struct LiveCTCReaderTests {
    @Test func customRegistrationMayReorderORTImportsOnReload() throws {
        // ModelProto.opset_import with a domain string and a varint version.
        func item(_ domain: String, version: [UInt8] = [1]) -> Data {
            var entry = Data([10, UInt8(domain.utf8.count)])
            entry.append(contentsOf: domain.utf8)
            entry.append(16)
            entry.append(contentsOf: version)
            return Data([66, UInt8(entry.count)]) + entry
        }
        let domains = [
            "", "com.microsoft.experimental", "ai.onnx.ml", "ai.onnx.training", "com.microsoft",
            "ai.onnx.preview", "org.pytorch.aten", "ai.onnx.preview.training", "com.microsoft.nchwc",
        ]
        let metadata = Data([114, 0])
        let original = domains.reduce(Data()) { $0 + item($1) } + metadata
        let concurrent =
            domains.reversed().reduce(item(LiveCTCCompiler.domain, version: [232, 7])) {
                $0 + item($1)
            } + metadata
        let expected = original + item(LiveCTCCompiler.domain)
        #expect(try LiveCTCCompiler.canonicalImports(original) == expected)
        #expect(try LiveCTCCompiler.canonicalImports(concurrent) == expected)
        for bad in [original + item(""), original + item("other"), metadata, Data([66, 127])] {
            #expect(throws: OrtError.self) { try LiveCTCCompiler.canonicalImports(bad) }
        }
    }

    @Test func cacheIsConfinedToManagedModels() throws {
        let paths = RecalldPaths(home: RecalldPaths.testScratch())
        let managed = LocalModels(paths: paths)
        let cache = try #require(managed.liveCTCCache)
        #expect(cache == managed.rivok.appending(path: "server-svtrv2").appending(path: LiveCTCGraph.cacheName))
        #expect(LocalModels(root: managed.root).liveCTCCache == nil)
    }

    @Test func onlySupportedGeometryAndFiniteScores() throws {
        #expect(OCRHints().source == .archive)
        #expect(EnergySwitches.fromEnvironment([:]).liveCTC)
        #expect(!EnergySwitches.fromEnvironment(["RECALLD_ENERGY_LIVE_CTC": "0"]).liveCTC)
        #expect((0...512).filter(LiveCTCGraph.supports(width:)) == Array(stride(from: 32, through: 256, by: 16)))
        let values = Array(repeating: Float(0.5), count: 488)
        try LiveCTCGraph.validate(.init(shape: [1, 4, 122], values: values), width: 32)
        #expect(throws: OrtError.self) {
            try LiveCTCGraph.validate(.init(shape: [2, 2, 122], values: values), width: 32)
        }
        for bad in [Float.nan, .infinity, -.infinity] {
            var invalid = values
            invalid[487] = bad
            #expect(throws: OrtError.self) {
                try LiveCTCGraph.validate(.init(shape: [1, 4, 122], values: invalid), width: 32)
            }
        }
    }

    @Test func failedGroupPublishesNothingAndRetriesAllOnStock() throws {
        let reader = LiveCTCReader(resource: nil)
        let cache = CTCRecognitionCache(byteLimit: 4096)
        let work: [CTCRecognitionCache.Batch] = [(32, [0][...]), (32, [1][...])]
        let crops = [1, 2].map { BGRImage(width: 2, height: 2, data: Array(repeating: UInt8($0), count: 12)) }
        var seen = 0
        let result: [[CTCRecognitionCache.Prediction]]? = try reader.attempt {
            try cache.resolve(work[...], crops: crops, groupLimit: 1, accelerated: true) { _ in
                seen += 1
                if seen == 2 { throw OrtError(description: "Injected failure") }
                return [[("uncommitted", 1)]]
            }
        }
        #expect(seen == 2)
        #expect(result == nil)
        #expect(cache.payloadBytes == 0)
        let stock = try cache.resolve(work[...], crops: crops) { missing in
            #expect(missing.count == 2)
            return missing.map { _ in [("stock", 1)] }
        }
        #expect(stock.flatMap { $0.map(\.text) } == ["stock", "stock"])
    }

    @Test func cancellationCannotFallThroughToStock() throws {
        let reader = LiveCTCReader(resource: nil)
        #expect(throws: CancellationError.self) {
            _ = try reader.attempt { () -> Int? in throw CancellationError() }
        }
        #expect(try reader.attempt { 1 } == 1)
    }
}
