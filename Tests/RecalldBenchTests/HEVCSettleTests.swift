import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import RecalldCore
import RecalldUI
import Synchronization
import Testing

@testable import RecalldMedia

// Synthetic moving square, closed GOPs of 12, 30 and 60 frames. See docs/PERFORMANCE.md.
private func movie() throws -> URL {
    let source = try #require(Bundle.module.url(forResource: "hevc-seek", withExtension: "fixture"))
    let directory = RecalldPaths.testScratch()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appending(path: "seek.mov")
    try FileManager.default.copyItem(at: source, to: file)
    return file
}

private func pixels(_ image: CGImage) throws -> Data {
    let data = try #require(image.dataProvider?.data) as Data
    let width = (image.width * image.bitsPerPixel + 7) / 8
    if width == image.bytesPerRow { return data }
    var result = Data()
    for row in 0..<image.height {
        let start = row * image.bytesPerRow
        result.append(data[start..<(start + width)])
    }
    return result
}

/// The restricted CI host refuses VTDecompressionSessionCreate (-12911). For
/// this opt-in benchmark only, decode the same closed GOP from the local
/// fixture in software. Wall time then includes process startup, CPU does not.
private struct SoftwareSession: SampleDecoding {
    let file: URL
    let executable: URL

    nonisolated(nonsending) func decode(_ group: ArraySlice<EncodedSample>) async throws -> CVReadOnlyPixelBuffer {
        guard let first = group.first, first.isSyncSample else { throw VideoError.missingSample }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = [
            "-nostdin", "-loglevel", "error", "-protocol_whitelist", "file,pipe", "-threads", "1",
            "-ss", String(first.presentationTimeStamp.seconds), "-i", file.path,
            "-vf", "select=eq(n\\,\(group.count - 1))", "-frames:v", "1", "-pix_fmt", "bgra",
            "-f", "rawvideo", "pipe:1",
        ]
        process.standardOutput = pipe
        try process.run()
        let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        let width = 1280
        let height = 720
        guard process.terminationStatus == 0, data.count == width * height * 4 else { throw VideoError.missingSample }
        var attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
            size: CVImageSize(width: width, height: height))
        attributes.backing = .memory
        var buffer = try CVMutablePixelBuffer(attributes)
        buffer.accessUnsafeMutableRawPlaneBytes { planes in
            let plane = planes[0]
            data.withUnsafeBytes { input in
                for y in 0..<height {
                    plane.bytes.baseAddress!.advanced(by: y * plane.properties.bytesPerRow).copyMemory(
                        from: input.baseAddress!.advanced(by: y * width * 4), byteCount: width * 4)
                }
            }
        }
        return CVReadOnlyPixelBuffer(buffer)
    }
}

private func backend(_ file: URL) async throws -> DecoderFactory {
    let result = try await VideoSampleReader.read(file: file, initial: [EncodedSample]()) { values, sample in
        values.append(sample)
        return false
    }
    let format = try #require(result.value.first?.formatDescription)
    do {
        _ = try DecodeSession(format: format)
        print("HEVC backend=VideoToolbox")
        return { try DecodeSession(format: $0) }
    } catch VideoError.status(-12911) {
        let path = try #require(
            ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: FileManager.default.isExecutableFile),
            "VideoToolbox unavailable. Install ffmpeg for the opt-in software HEVC benchmark.")
        let executable = URL(filePath: path)
        print("HEVC backend=ffmpeg-software includes-process-launch=true")
        return { _ in SoftwareSession(file: file, executable: executable) }
    }
}

private final class Submissions: Sendable {
    let count = Mutex(0)
    var total: Int { count.withLock { $0 } }

    func decoder(_ factory: @escaping DecoderFactory, cacheBytes: Int) -> HEVCDecoder {
        HEVCDecoder(cacheBytes: cacheBytes) { try CountingSession(decoder: factory($0), probe: self) }
    }
}

private struct CountingSession: SampleDecoding {
    let decoder: any SampleDecoding
    let probe: Submissions

    nonisolated(nonsending) func decode(_ group: ArraySlice<EncodedSample>) async throws -> CVReadOnlyPixelBuffer {
        probe.count.withLock { $0 += group.count }
        return try await decoder.decode(group)
    }
}

private struct SeekMeasurements {
    var settle = Bench.Times()
    var overall = Bench.Times()
    var submitted = 0

    mutating func measure(_ file: URL, _ factory: @escaping DecoderFactory, first: Int, count: Int, cacheBytes: Int)
        async throws -> [Data]
    {
        let probe = Submissions()
        let decoder = probe.decoder(factory, cacheBytes: cacheBytes)
        let target = first + count - 1
        let sync = HEVCDecoder.SyncPoint(index: first, ptsNS: Int64(first) * 2_000_000_000)
        let start = Bench.Instant()
        let preview = try await decoder.image(file: file, frameIndex: target, precedingSync: sync)
        let prefix = probe.total
        let ready = Bench.Instant()
        let exact = try await decoder.image(file: file, frameIndex: target, resolution: .full, precedingSync: sync)
        settle.record(since: ready)
        overall.record(since: start)
        submitted += probe.total - prefix
        try #require(prefix == count && preview.width == 320 && exact.width == 1_280)
        try #require(await decoder.cachedBytes <= cacheBytes)
        return try [pixels(preview), pixels(exact)]
    }
}

extension PerformanceTests {
    @Test func hevcSettle() async throws {
        defer { Bench.resources("hevcSettle") }
        let file = try movie()
        let factory = try await backend(file)
        for (first, count) in [(0, 12), (12, 30), (42, 60)] {
            var baseline = SeekMeasurements()
            var candidate = SeekMeasurements()
            for i in -3..<21 {
                if i == 0 {
                    baseline = SeekMeasurements()
                    candidate = SeekMeasurements()
                }
                let left: [Data]
                let right: [Data]
                // Both budgets fit a preview. Only the larger one can also retain the full image.
                if i.isMultiple(of: 2) {
                    left = try await baseline.measure(file, factory, first: first, count: count, cacheBytes: 256 << 10)
                    right = try await candidate.measure(file, factory, first: first, count: count, cacheBytes: 96 << 20)
                } else {
                    right = try await candidate.measure(file, factory, first: first, count: count, cacheBytes: 96 << 20)
                    left = try await baseline.measure(file, factory, first: first, count: count, cacheBytes: 256 << 10)
                }
                try #require(left == right, "HEVC preview or full pixels differ")
            }
            print("BENCH hevc-settle-\(count) n=21 before \(baseline.settle.summary) after \(candidate.settle.summary)")
            print(
                "BENCH hevc-total-\(count) n=21 before \(baseline.overall.summary) after \(candidate.overall.summary)")
            try #require(baseline.submitted == count * 21 && candidate.submitted == 0)
            print("SETTLE gop=\(count) submitted before=\(baseline.submitted) after=\(candidate.submitted)")
        }
    }
}

extension PerformanceTests {
    /// Exercise every frame, then reverse direction across randomly chosen GOPs.
    @Test(.enabled(if: Bench.stress)) func seekSweep() async throws {
        defer { Bench.resources("seekSweep") }
        let file = try movie()
        let factory = try await backend(file)
        var old = SeekMeasurements()
        var new = SeekMeasurements()
        var seed: UInt64 = 0x53E7
        for i in -3..<1_000 {
            if i == 0 {
                old = SeekMeasurements()
                new = SeekMeasurements()
            }
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            let target = (0..<102).contains(i) ? i : Int((seed >> 32) % 102)
            let first = target < 12 ? 0 : (target < 42 ? 12 : 42)
            let count = target - first + 1
            let before, after: [Data]
            if i.isMultiple(of: 2) {
                before = try await old.measure(file, factory, first: first, count: count, cacheBytes: 256 << 10)
                after = try await new.measure(file, factory, first: first, count: count, cacheBytes: 96 << 20)
            } else {
                after = try await new.measure(file, factory, first: first, count: count, cacheBytes: 96 << 20)
                before = try await old.measure(file, factory, first: first, count: count, cacheBytes: 256 << 10)
            }
            try #require(before == after, "Seek pixel mismatch, frame \(target)")
        }
        try #require(new.submitted == 0)
        print("BENCH hevc-all-settle n=1000 before \(old.settle.summary) after \(new.settle.summary)")
        print("BENCH hevc-all-total n=1000 before \(old.overall.summary) after \(new.overall.summary)")
        print("SETTLE mixed submitted before=\(old.submitted) after=\(new.submitted)")
    }
}

/// Measure the real navigation callback, including the default settle deadline.
/// Only the HEVC input is populated. Playback, clipboard and GPU presentation
/// are excluded, and each variant owns one long-lived decoder.
@MainActor
private final class WarmScrubber {
    let engine: ScrubEngine
    var preview = Bench.Times()
    var exact = Bench.Times()

    init(_ factory: @escaping DecoderFactory, bytes: Int) {
        engine = ScrubEngine(
            sources: .init(
                live: { _ in nil }, thumbnail: { _ in nil },
                decoder: HEVCDecoder(cacheBytes: bytes, makeDecoder: factory),
                still: { _ in throw ArchiveError.invalid }, adjacentSync: { _, _, _ in nil }))
    }

    func measure(_ target: Moment, generation: UInt64) async throws -> [Data] {
        let (events, continuation) = AsyncStream<(FrameDisplay, UInt64)>.makeStream()
        engine.onDisplay = { frame, tag in continuation.yield((frame, tag)) }
        defer {
            engine.onDisplay = nil
            continuation.finish()
        }
        let start = Bench.Instant()
        engine.show(target, generation: generation)
        var first: CGImage?
        for await (frame, tag) in events {
            switch frame.fidelity {
            case .preview:
                preview.record(since: start)
                first = frame.image
            case .exact:
                exact.record(since: start)
            case .approximate:
                throw ArchiveError.damaged
            }
            try #require(frame.frameID == target.id && tag == generation)
            if frame.fidelity == .exact {
                return try [pixels(#require(first)), pixels(#require(frame.image))]
            }
        }
        throw CancellationError()
    }
}

extension PerformanceTests {
    @MainActor @Test(.timeLimit(.minutes(1))) func warmedHUDFullSettle() async throws {
        defer { Bench.resources("warmedHUDFullSettle") }
        let file = try movie()
        let factory = try await backend(file)
        let target = Moment(
            id: 42, timeMS: 82_000,
            media: MediaRef(
                chunkID: 1, file: file, isMovie: true, frameIndex: 41, ptsNS: 82_000_000_000,
                sync: SyncRef(frameID: 13, index: 12, ptsNS: 24_000_000_000)))
        let old = WarmScrubber(factory, bytes: 256 << 10)
        let new = WarmScrubber(factory, bytes: 96 << 20)
        defer {
            old.engine.cancel()
            new.engine.cancel()
        }
        for tag: UInt64 in 0..<24 {
            if tag == 3 {
                old.preview = Bench.Times()
                new.preview = Bench.Times()
                old.exact = Bench.Times()
                new.exact = Bench.Times()
            }
            let first = tag.isMultiple(of: 2) ? old : new
            let second = tag.isMultiple(of: 2) ? new : old
            let left = try await first.measure(target, generation: tag)
            let right = try await second.measure(target, generation: tag)
            try #require(left == right, "Scrubber preview or exact pixels differ")
        }
        print("BENCH hud-warm-preview n=21 before \(old.preview.summary) after \(new.preview.summary)")
        print("BENCH hud-warm-settle n=21 before \(old.exact.summary) after \(new.exact.summary)")
    }
}
