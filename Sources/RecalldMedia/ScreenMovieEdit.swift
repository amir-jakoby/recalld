import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import RecalldCore
import Synchronization

/// Rewrites a sealed HEVC movie chunk after deleting screen frames without re-encoding
/// unaffected GOPs and without collateral loss of kept P-frames whose dependencies were cut.
package enum ScreenMovieEdit {
    package struct Position: Sendable, Equatable {
        package let index: Int
        package let ptsNS: Int64
        package let sync: Int

        package init(index: Int, ptsNS: Int64, sync: Int) {
            self.index = index
            self.ptsNS = ptsNS
            self.sync = sync
        }
    }

    private struct SourceGOP: Sendable {
        let startIndex: Int
        let samples: [EncodedSample]
        let passthroughCount: Int
        let pngOffsets: Set<Int>
    }

    private struct PassthroughEntry: Sendable {
        let originalIndex: Int
        let expectedSync: Bool
        let sample: EncodedSample
    }

    package static func rewrite(
        source: URL,
        keeping: [Int: Int64],
        movie: URL,
        still: @Sendable (Int) -> URL
    ) async throws -> [Int: Position] {
        try await rewrite(
            source: source, keeping: keeping, movie: movie, still: still,
            makeDecoder: { try DecodeSession(format: $0) })
    }

    static func rewrite(
        source: URL,
        keeping: [Int: Int64],
        movie: URL,
        still: @Sendable (Int) -> URL,
        makeDecoder: @escaping DecoderFactory
    ) async throws -> [Int: Position] {
        try Task.checkCancellation()
        guard source.isFileURL, movie.isFileURL else { throw ArchiveError.invalid }
        let sourceKey = source.standardizedFileURL
        let movieKey = movie.standardizedFileURL
        guard sourceKey != movieKey else { throw ArchiveError.invalid }
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { throw ArchiveError.missing }
        guard !fm.fileExists(atPath: movie.path) else { throw ArchiveError.invalid }
        for (index, ptsNS) in keeping {
            guard index >= 0, ptsNS >= 0 else { throw ArchiveError.invalid }
        }
        if keeping.isEmpty { return [:] }

        let plan = try await scanSource(source: source, keeping: keeping)

        // Pre-validate every PNG destination before writing any output artifact.
        var stillURLs: [Int: URL] = [:]
        var usedStillKeys = Set<URL>()
        for gop in plan.gops {
            for offset in gop.pngOffsets.sorted() {
                let originalIndex = gop.startIndex + offset
                let destination = still(originalIndex)
                guard destination.isFileURL else { throw ArchiveError.invalid }
                let destKey = destination.standardizedFileURL
                guard destKey != sourceKey, destKey != movieKey, usedStillKeys.insert(destKey).inserted,
                    !fm.fileExists(atPath: destination.path)
                else { throw ArchiveError.invalid }
                stillURLs[originalIndex] = destination
            }
        }

        var positions: [Int: Position] = [:]
        positions.reserveCapacity(keeping.count)

        // 1. Decode only GOPs with cut dependencies and export kept post-cut P-frames as lossless PNGs.
        //    Decode streams one frame at a time so decoded buffers never accumulate in memory.
        for gop in plan.gops where !gop.pngOffsets.isEmpty {
            try Task.checkCancellation()
            guard let format = gop.samples.first?.formatDescription, let maxOffset = gop.pngOffsets.max() else {
                throw ArchiveError.damaged
            }
            let decoder = try makeDecoder(format)
            let startIndex = gop.startIndex
            let urls = stillURLs
            let writeError = Mutex<(any Error)?>(nil)
            let written = Mutex<Set<Int>>([])
            try await decoder.decodeStream(gop.samples[0...maxOffset], emitOffsets: gop.pngOffsets) { offset, pixels in
                let failed = writeError.withLock { $0 != nil }
                guard !failed else { return }
                let originalIndex = startIndex + offset
                guard let url = urls[originalIndex] else {
                    writeError.withLock { if $0 == nil { $0 = ArchiveError.damaged } }
                    return
                }
                do {
                    let image = try pixels.cgImage()
                    let png = try Self.encodePNG(image)
                    try png.write(to: url, options: .withoutOverwriting)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                    let verified = try StillStore().image(at: url)
                    guard verified.width == image.width, verified.height == image.height,
                        verified.width > 0, verified.height > 0
                    else { throw ArchiveError.damaged }
                    written.withLock { _ = $0.insert(offset) }
                } catch {
                    writeError.withLock { if $0 == nil { $0 = error } }
                }
            }
            if let error = writeError.withLock({ $0 }) { throw error }
            let completed = written.withLock { $0 }
            guard completed == gop.pngOffsets else { throw VideoError.missingSample }
            for offset in gop.pngOffsets {
                positions[startIndex + offset] = Position(index: -1, ptsNS: 0, sync: 0)
            }
        }

        // 2. Remux compressed passthrough samples with intact dependencies into a single clean MOV.
        //    When every surviving frame became a still, omit the movie file entirely.
        if !plan.movieEntries.isEmpty {
            try await writeMovie(entries: plan.movieEntries, to: movie)
            let verified = try await verifyMovie(
                file: movie, entries: plan.movieEntries, makeDecoder: makeDecoder)
            for (originalIndex, position) in verified {
                positions[originalIndex] = position
            }
        }

        guard positions.count == keeping.count, Set(positions.keys) == Set(keeping.keys) else {
            throw ArchiveError.damaged
        }
        return positions
    }

    private struct Plan: Sendable {
        let gops: [SourceGOP]
        let movieEntries: [PassthroughEntry]
    }

    private static func scanSource(source: URL, keeping: [Int: Int64]) async throws -> Plan {
        struct ScanState: Sendable {
            var index = 0
            var lastPTSNS: Int64 = -1
            var matched = 0
            var currentStart = 0
            var currentSamples: [EncodedSample] = []
            var gops: [SourceGOP] = []

            mutating func flush(keeping: [Int: Int64]) {
                guard !currentSamples.isEmpty else { return }
                var passthroughCount = 0
                while passthroughCount < currentSamples.count, keeping[currentStart + passthroughCount] != nil {
                    passthroughCount += 1
                }
                var pngOffsets = Set<Int>()
                if passthroughCount < currentSamples.count {
                    for offset in passthroughCount..<currentSamples.count
                    where keeping[currentStart + offset] != nil {
                        pngOffsets.insert(offset)
                    }
                }
                if passthroughCount > 0 || !pngOffsets.isEmpty {
                    // Only retain samples needed for passthrough or PNG dependency decoding.
                    let neededEnd = max(passthroughCount, (pngOffsets.max().map { $0 + 1 }) ?? 0)
                    gops.append(
                        SourceGOP(
                            startIndex: currentStart,
                            samples: Array(currentSamples.prefix(neededEnd)),
                            passthroughCount: passthroughCount,
                            pngOffsets: pngOffsets))
                }
                currentSamples.removeAll(keepingCapacity: true)
            }
        }

        let result = try await VideoSampleReader.read(file: source, initial: ScanState()) { state, sample in
            let pts = sample.presentationTimeStamp
            guard pts.isNumeric else { throw ArchiveError.damaged }
            let ptsNS = pts.convertScale(1_000_000_000, method: .default).value
            guard ptsNS >= 0, ptsNS > state.lastPTSNS else { throw ArchiveError.damaged }
            if state.index == 0 {
                guard sample.isSyncSample else { throw ArchiveError.damaged }
                state.currentStart = 0
            } else if sample.isSyncSample {
                state.flush(keeping: keeping)
                state.currentStart = state.index
            }
            if let expectedPTS = keeping[state.index] {
                guard expectedPTS == ptsNS else { throw ArchiveError.damaged }
                state.matched += 1
            }
            state.currentSamples.append(sample)
            state.lastPTSNS = ptsNS
            state.index += 1
            return true
        }
        guard result.hasVideoTrack else { throw ArchiveError.damaged }
        if let readError = result.readError { throw readError }

        var state = result.value
        state.flush(keeping: keeping)
        guard state.matched == keeping.count else { throw VideoError.missingSample }

        var movieEntries: [PassthroughEntry] = []
        for gop in state.gops where gop.passthroughCount > 0 {
            for offset in 0..<gop.passthroughCount {
                movieEntries.append(
                    PassthroughEntry(
                        originalIndex: gop.startIndex + offset,
                        expectedSync: offset == 0,
                        sample: gop.samples[offset]))
            }
        }
        return Plan(gops: state.gops, movieEntries: movieEntries)
    }

    private static func writeMovie(entries: [PassthroughEntry], to movie: URL) async throws {
        guard let first = entries.first?.sample, let format = first.formatDescription else {
            throw ArchiveError.damaged
        }
        let writer = try AVAssetWriter(url: movie, fileType: .mov)
        writer.movieFragmentInterval = CMTime(value: 10, timescale: 1)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.mediaTimeScale = HEVCChunkWriter.timescale
        let receiver = writer.inputReceiver(for: input)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: movie.path)
        do {
            for entry in entries {
                try Task.checkCancellation()
                try await receiver.append(entry.sample)
            }
            receiver.finish()
            await writer.finishWriting()
            guard writer.status == .completed else {
                throw writer.error ?? ArchiveError.damaged
            }
        } catch {
            receiver.finish()
            writer.cancelWriting()
            throw error
        }
    }

    private static func verifyMovie(
        file: URL,
        entries: [PassthroughEntry],
        makeDecoder: @escaping DecoderFactory
    ) async throws -> [Int: Position] {
        struct OutputGOP: Sendable {
            let startIndex: Int
            let samples: [EncodedSample]
        }
        struct ReadState: Sendable {
            var index = 0
            var lastPTSNS: Int64 = -1
            var currentSync = 0
            var currentStart = 0
            var currentSamples: [EncodedSample] = []
            var gops: [OutputGOP] = []
            var positions: [Int: Position] = [:]

            mutating func flush() {
                guard !currentSamples.isEmpty else { return }
                gops.append(OutputGOP(startIndex: currentStart, samples: currentSamples))
                currentSamples.removeAll(keepingCapacity: true)
            }
        }

        let result = try await VideoSampleReader.read(file: file, initial: ReadState()) { state, sample in
            guard state.index < entries.count else { throw ArchiveError.damaged }
            let expected = entries[state.index]
            let pts = sample.presentationTimeStamp
            guard pts.isNumeric else { throw ArchiveError.damaged }
            let ptsNS = pts.convertScale(1_000_000_000, method: .default).value
            guard ptsNS >= 0, ptsNS > state.lastPTSNS else { throw ArchiveError.damaged }
            if state.index == 0 || expected.expectedSync {
                guard sample.isSyncSample else { throw ArchiveError.damaged }
            }
            if sample.isSyncSample {
                state.flush()
                state.currentStart = state.index
                state.currentSync = state.index
            }
            state.positions[expected.originalIndex] = Position(
                index: state.index, ptsNS: ptsNS, sync: state.currentSync)
            state.currentSamples.append(sample)
            state.lastPTSNS = ptsNS
            state.index += 1
            return true
        }
        guard result.hasVideoTrack else { throw ArchiveError.damaged }
        if let readError = result.readError { throw readError }

        var state = result.value
        state.flush()
        guard state.index == entries.count else { throw ArchiveError.damaged }

        // Independently decode every output GOP in order without retaining decoded frames.
        for gop in state.gops {
            try Task.checkCancellation()
            guard let format = gop.samples.first?.formatDescription else { throw ArchiveError.damaged }
            let decoder = try makeDecoder(format)
            let expectedOffsets = Set(0..<gop.samples.count)
            let decodedOffsets = Mutex<Set<Int>>([])
            let decodeError = Mutex<(any Error)?>(nil)
            try await decoder.decodeStream(gop.samples[...], emitOffsets: expectedOffsets) { offset, pixels in
                guard pixels.size.width > 0, pixels.size.height > 0 else {
                    decodeError.withLock { if $0 == nil { $0 = ArchiveError.damaged } }
                    return
                }
                decodedOffsets.withLock { _ = $0.insert(offset) }
            }
            if let error = decodeError.withLock({ $0 }) { throw error }
            guard decodedOffsets.withLock({ $0 }) == expectedOffsets else {
                throw VideoError.missingSample
            }
        }
        return state.positions
    }

    private static func encodePNG(_ image: CGImage) throws -> Data {
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil)
        else { throw ArchiveError.damaged }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ArchiveError.damaged }
        return bytes as Data
    }
}
