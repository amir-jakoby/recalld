import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import RecalldCore
import Testing

@testable import RecalldMedia

struct ScreenMovieEditTests {
    private func makeScratchDir() throws -> URL {
        let dir = RecalldPaths.testScratch("screen-movie-edit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeFixtureMovie(in dir: URL) async throws -> (
        url: URL, samples: [EncodedSample], ptsByIndex: [Int: Int64], syncIndices: Set<Int>
    ) {
        let url = dir.appending(path: "original.mov")
        try SyntheticMovie.data.write(to: url, options: .withoutOverwriting)
        let samples = try await SyntheticMovie.samples(url)
        var ptsByIndex: [Int: Int64] = [:]
        var syncIndices = Set<Int>()
        for (idx, sample) in samples.enumerated() {
            ptsByIndex[idx] = sample.presentationTimeStamp.convertScale(1_000_000_000, method: .default).value
            if sample.isSyncSample { syncIndices.insert(idx) }
        }
        return (url, samples, ptsByIndex, syncIndices)
    }

    /// Uses real `DecodeSession` on bare-metal Macs; falls back to `ReferenceDecoder`
    /// only on virtualized CI hosts where `VTDecompressionSessionCreate` returns `-12911`.
    private func decoderFactory(for samples: [EncodedSample]) throws -> (factory: DecoderFactory, native: Bool) {
        let format = try #require(samples.first?.formatDescription)
        do {
            _ = try DecodeSession(format: format)
            return ({ try DecodeSession(format: $0) }, true)
        } catch VideoError.status(-12911) {
            return ({ _ in ReferenceDecoder(samples) }, false)
        }
    }

    private func runRewrite(
        source: URL, keeping: [Int: Int64], movie: URL, still: @escaping @Sendable (Int) -> URL,
        samples: [EncodedSample]
    ) async throws -> (positions: [Int: ScreenMovieEdit.Position], factory: DecoderFactory) {
        let (factory, native) = try decoderFactory(for: samples)
        let positions: [Int: ScreenMovieEdit.Position]
        if native {
            positions = try await ScreenMovieEdit.rewrite(
                source: source, keeping: keeping, movie: movie, still: still)
        } else {
            positions = try await ScreenMovieEdit.rewrite(
                source: source, keeping: keeping, movie: movie, still: still, makeDecoder: factory)
        }
        return (positions, factory)
    }

    @Test func mixedGOPMidCutPreservesBothEndsWithoutErasedFramesOrAudio() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (source, samples, pts, syncIndices) = try await writeFixtureMovie(in: dir)
        let originalBytes = try Data(contentsOf: source)
        // Fixture has 18 frames, closed GOP 12 (sync at 0 and 12).
        try #require(pts.count == 18 && syncIndices == [0, 12])

        // Mid-cut GOP 0: keep 0,1,2 (intact prefix -> movie), delete 3,4,5, keep 6,9,11 (post-cut P-frames -> PNGs).
        // Keep GOP 1 intact: 12,13,14,15,16,17 (-> movie, sync preserved).
        let keptMovieBeforeCut = [0, 1, 2]
        let keptPNGs = [6, 9, 11]
        let keptGOP1 = [12, 13, 14, 15, 16, 17]
        let allKept = keptMovieBeforeCut + keptPNGs + keptGOP1
        var keeping: [Int: Int64] = [:]
        for idx in allKept {
            let t: Int64 = try #require(pts[idx])
            keeping[idx] = t
        }

        let movieOut = dir.appending(path: "rewritten.mov")
        let stillDir = dir.appending(path: "stills")
        try FileManager.default.createDirectory(at: stillDir, withIntermediateDirectories: true)

        let (positions, factory) = try await runRewrite(
            source: source,
            keeping: keeping,
            movie: movieOut,
            still: { stillDir.appending(path: "frame-\($0).png") },
            samples: samples)

        #expect(positions.count == allKept.count)
        // Original file must remain byte-for-byte untouched.
        #expect(try Data(contentsOf: source) == originalBytes)

        // Post-cut P-frames became lossless PNGs with sentinel position (-1, 0, 0).
        let stillStore = StillStore()
        for idx in keptPNGs {
            #expect(positions[idx] == ScreenMovieEdit.Position(index: -1, ptsNS: 0, sync: 0))
            let pngURL = stillDir.appending(path: "frame-\(idx).png")
            #expect(FileManager.default.fileExists(atPath: pngURL.path))
            let decoded = try stillStore.image(at: pngURL)
            #expect(decoded.width > 0 && decoded.height > 0)
        }

        // Rewritten movie contains ONLY the 9 passthrough frames (0,1,2,12..17), zero audio tracks,
        // intact sync boundaries at new index 0 (orig 0) and new index 3 (orig 12).
        #expect(FileManager.default.fileExists(atPath: movieOut.path))
        let outAsset = AVURLAsset(url: movieOut)
        let audioTracks = try await outAsset.loadTracks(withMediaType: .audio)
        #expect(audioTracks.isEmpty)
        let outSamples = try await SyntheticMovie.samples(movieOut)
        #expect(outSamples.count == keptMovieBeforeCut.count + keptGOP1.count)

        let expectedMovieOriginals = keptMovieBeforeCut + keptGOP1
        var lastPTS: Int64 = -1
        for (newIdx, origIdx) in expectedMovieOriginals.enumerated() {
            let pos = try #require(positions[origIdx])
            #expect(pos.index == newIdx)
            #expect(pos.ptsNS > lastPTS)
            #expect(pos.sync == (newIdx < 3 ? 0 : 3))
            lastPTS = pos.ptsNS
        }

        // Verify HEVCDecoder can seek and decode every single retained movie frame using returned SyncPoints.
        let decoder = HEVCDecoder(cacheBytes: 0, makeDecoder: factory)
        let sync0 = try #require(positions[0])
        let sync12 = try #require(positions[12])
        for origIdx in expectedMovieOriginals {
            let pos = try #require(positions[origIdx])
            let syncPos = pos.sync == 0 ? sync0 : sync12
            let image = try await decoder.image(
                file: movieOut, frameIndex: pos.index, resolution: .full,
                precedingSync: HEVCDecoder.SyncPoint(index: pos.sync, ptsNS: syncPos.ptsNS))
            #expect(image.width > 0 && image.height > 0)
        }
    }

    @Test func deletingFirstGOPPreservesSecondGOPWithNonZeroPTSAndDecoderSeek() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (source, samples, pts, _) = try await writeFixtureMovie(in: dir)

        // Delete entire GOP 0 (0..11) and keep GOP 1 prefix (12, 13, 14) with non-zero original PTS.
        let kept = [12, 13, 14]
        var keeping: [Int: Int64] = [:]
        for idx in kept {
            let t: Int64 = try #require(pts[idx])
            keeping[idx] = t
        }

        let movieOut = dir.appending(path: "gop1-only.mov")
        let (positions, factory) = try await runRewrite(
            source: source,
            keeping: keeping,
            movie: movieOut,
            still: { dir.appending(path: "unused-\($0).png") },
            samples: samples)

        #expect(positions.count == 3)
        let syncPos = try #require(positions[12])
        #expect(syncPos.index == 0 && syncPos.sync == 0 && syncPos.ptsNS >= 0)
        let decoder = HEVCDecoder(cacheBytes: 0, makeDecoder: factory)
        for (expectedNewIdx, origIdx) in kept.enumerated() {
            let pos = try #require(positions[origIdx])
            #expect(pos.index == expectedNewIdx && pos.sync == 0)
            let img = try await decoder.image(
                file: movieOut, frameIndex: pos.index, resolution: .full,
                precedingSync: HEVCDecoder.SyncPoint(index: pos.sync, ptsNS: syncPos.ptsNS))
            #expect(img.width > 0 && img.height > 0)
        }
    }

    @Test func allPNGPathCreatesNoMovieAndExportsLosslessStills() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (source, samples, pts, _) = try await writeFixtureMovie(in: dir)

        // Delete both keyframes (0 and 12), keeping only P-frames 2, 7, and 15.
        let kept = [2, 7, 15]
        var keeping: [Int: Int64] = [:]
        for idx in kept {
            let t: Int64 = try #require(pts[idx])
            keeping[idx] = t
        }

        let movieOut = dir.appending(path: "should-not-exist.mov")
        let (positions, _) = try await runRewrite(
            source: source,
            keeping: keeping,
            movie: movieOut,
            still: { dir.appending(path: "still-\($0).png") },
            samples: samples)

        // No movie file should be created when every surviving frame is a PNG still.
        #expect(!FileManager.default.fileExists(atPath: movieOut.path))
        #expect(positions.count == kept.count)
        let stillStore = StillStore()
        for idx in kept {
            #expect(positions[idx] == ScreenMovieEdit.Position(index: -1, ptsNS: 0, sync: 0))
            let url = dir.appending(path: "still-\(idx).png")
            #expect(FileManager.default.fileExists(atPath: url.path))
            let image = try stillStore.image(at: url)
            #expect(image.width > 0 && image.height > 0)
        }
    }

    @Test func failClosedOnMissingSampleMismatchedPTSAndSourceOverwrite() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (source, _, pts, _) = try await writeFixtureMovie(in: dir)
        let originalBytes = try Data(contentsOf: source)
        let pts0: Int64 = try #require(pts[0])
        let pts2: Int64 = try #require(pts[2])

        // 1. Missing sample index beyond EOF fails closed with VideoError.missingSample.
        await #expect(throws: VideoError.missingSample) {
            _ = try await ScreenMovieEdit.rewrite(
                source: source,
                keeping: [0: pts0, 99: 198_000_000_000],
                movie: dir.appending(path: "missing.mov"),
                still: { dir.appending(path: "missing-\($0).png") })
        }

        // 2. Mismatched PTS for an existing frame fails closed with ArchiveError.damaged.
        await #expect(throws: ArchiveError.damaged) {
            _ = try await ScreenMovieEdit.rewrite(
                source: source,
                keeping: [0: pts0 + 123_456],
                movie: dir.appending(path: "bad-pts.mov"),
                still: { dir.appending(path: "bad-pts-\($0).png") })
        }

        // 3. Refuses to overwrite source as movie or still destination.
        await #expect(throws: ArchiveError.invalid) {
            _ = try await ScreenMovieEdit.rewrite(
                source: source,
                keeping: [0: pts0],
                movie: source,
                still: { dir.appending(path: "same-movie-\($0).png") })
        }
        await #expect(throws: ArchiveError.invalid) {
            _ = try await ScreenMovieEdit.rewrite(
                source: source,
                keeping: [2: pts2],
                movie: dir.appending(path: "same-still.mov"),
                still: { _ in source })
        }

        // Original remains completely untouched after all failure modes.
        #expect(try Data(contentsOf: source) == originalBytes)
    }
}
