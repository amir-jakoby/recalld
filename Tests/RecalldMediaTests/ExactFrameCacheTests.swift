import CoreGraphics
import CoreVideo
import Foundation
import RecalldCore
import Synchronization
import Testing

@testable import RecalldMedia

private final class DecoderProbe: Sendable {
    private let submitted = Mutex(0)
    var count: Int { submitted.withLock { $0 } }

    private struct Session: SampleDecoding {
        let probe: DecoderProbe

        nonisolated(nonsending) func decode(_ group: ArraySlice<EncodedSample>) async throws -> CVReadOnlyPixelBuffer {
            probe.submitted.withLock { $0 += group.count }
            let last = try #require(group.last)
            return try syntheticPixels(Int(last.presentationTimeStamp.seconds / 2), width: 128, height: 96)
        }
    }

    func decoder(bytes: Int) -> HEVCDecoder {
        HEVCDecoder(cacheBytes: bytes) { _ in Session(probe: self) }
    }
}

struct ExactFrameCacheTests {
    private let anchor = HEVCDecoder.SyncPoint(index: 12, ptsNS: 24_000_000_000)

    private func movie() throws -> URL {
        let directory = RecalldPaths.testScratch()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "fixture.mov")
        try SyntheticMovie.data.write(to: url)
        return url
    }

    @Test func exactSurvivesAdjacentPrefetchAndRejectsAnIncorrectAnchor() async throws {
        let file = try movie()
        let probe = DecoderProbe()
        let decoder = probe.decoder(bytes: 65_536)
        let quarter = try await decoder.image(file: file, frameIndex: 15, precedingSync: anchor)
        #expect(quarter.width == 32 && probe.count == 4)
        try await decoder.prefetchGOP(file: file, frameIndex: 0)
        let before = probe.count
        let full = try await decoder.image(file: file, frameIndex: 15, resolution: .full, precedingSync: anchor)
        #expect(full.width == 128 && probe.count == before)
        let expected = try syntheticPixels(15, width: 128, height: 96).cgImage()
        #expect(try #require(full.dataProvider?.data) as Data == #require(expected.dataProvider?.data) as Data)
        #expect(await decoder.cachedBytes <= 65_536)
        await #expect(throws: ArchiveError.damaged) {
            try await decoder.image(
                file: file, frameIndex: 15, resolution: .full, precedingSync: .init(index: 12, ptsNS: 26_000_000_000))
        }
        _ = try await decoder.image(file: file, frameIndex: 16, resolution: .full, precedingSync: anchor)
        #expect(probe.count > before)
    }

    @Test func replacingOrRemovingTheMovieInvalidatesPixelsAndSamples() async throws {
        let file = try movie()
        let probe = DecoderProbe()
        let decoder = probe.decoder(bytes: 65_536)
        _ = try await decoder.image(file: file, frameIndex: 15, precedingSync: anchor)
        // An atomic replacement has the same pathname, size, timing and metadata.
        try SyntheticMovie.data.write(to: file, options: .atomic)
        _ = try await decoder.image(file: file, frameIndex: 15, resolution: .full, precedingSync: anchor)
        #expect(probe.count == 8)
        _ = try await decoder.image(file: file, frameIndex: 15, precedingSync: anchor)
        #expect(probe.count == 12)
        try FileManager.default.moveItem(at: file, to: file.appendingPathExtension("moved"))
        for resolution in [HEVCDecoder.Resolution.quarter, .full] {
            await #expect(throws: ArchiveError.unavailable) {
                try await decoder.image(file: file, frameIndex: 15, resolution: resolution, precedingSync: anchor)
            }
        }
    }

    @Test func tinyBudgetsAndCancelledHits() async throws {
        let file = try movie()
        for bytes in [0, 4096, 65_536] {
            let probe = DecoderProbe()
            let decoder = probe.decoder(bytes: bytes)
            _ = try await decoder.image(file: file, frameIndex: 15, precedingSync: anchor)
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await decoder.image(file: file, frameIndex: 15, resolution: .full, precedingSync: anchor)
            }
            await #expect(throws: CancellationError.self) { try await cancelled.value }
            _ = try await decoder.image(file: file, frameIndex: 15, resolution: .full, precedingSync: anchor)
            #expect(probe.count == (bytes == 65_536 ? 4 : 8))
            #expect(await decoder.cachedBytes <= bytes)
        }
    }
}
