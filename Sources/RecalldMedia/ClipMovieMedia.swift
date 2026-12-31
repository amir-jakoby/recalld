import AVFoundation
import CoreAudioTypes
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import RecalldCore

/// AVAssetReader's async provider can block. Keep those reads off the
/// cooperative pool, including on low-core Macs. One export interleaves
/// video and audio reads on this executor.
private final class ClipReaderExecutor: TaskExecutor {
    static let shared = ClipReaderExecutor()
    private let queue = DispatchQueue(label: "com.recalld.media.clip-reader", qos: .userInitiated)

    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        queue.async {
            unowned.runSynchronously(on: self.asUnownedTaskExecutor())
        }
    }
}

// MARK: - Bounded-Memory Video Source

/// Decodes stills and HEVC `.mov` frames on demand in timeline order, retaining only the
/// active GOP's compressed samples and rendering sharp aspect-fit frames onto the output canvas.
final class ClipVideoSource {
    private let canvasWidth: Int
    private let canvasHeight: Int
    private let makeDecoder: DecoderFactory
    private let stillStore = StillStore()
    private let colorSpace: CGColorSpace

    private var movie: ClipMovieReader?
    private var decoder: (any SampleDecoding)?
    private(set) var movieOpenCount = 0

    init(canvasWidth: Int, canvasHeight: Int, makeDecoder: @escaping DecoderFactory) {
        self.canvasWidth = canvasWidth
        self.canvasHeight = canvasHeight
        self.makeDecoder = makeDecoder
        self.colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    static func inspectDimensions(of url: URL) async throws -> (width: Int, height: Int) {
        if ClipMovie.isMovieURL(url) {
            let asset = AVURLAsset(url: url)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first else {
                throw ClipMovieError.unreadableVideo(url)
            }
            let naturalSize: CGSize
            let transform: CGAffineTransform
            do {
                naturalSize = try await track.load(.naturalSize)
                transform = try await track.load(.preferredTransform)
            } catch {
                throw ClipMovieError.unreadableVideo(url)
            }
            let transformed = naturalSize.applying(transform)
            let width = Int(abs(transformed.width).rounded())
            let height = Int(abs(transformed.height).rounded())
            guard width > 0, height > 0 else {
                throw ClipMovieError.unreadableVideo(url)
            }
            return (width, height)
        }

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw ClipMovieError.unreadableVideo(url)
        }
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
            let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
            w > 0, h > 0
        {
            let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            if (5...8).contains(orientation) {
                return (h, w)
            }
            return (w, h)
        }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width > 0, image.height > 0 else {
            throw ClipMovieError.unreadableVideo(url)
        }
        return (image.width, image.height)
    }

    func makeBlackBuffer() throws -> CVReadOnlyPixelBuffer {
        try makeCanvasBuffer { context in
            context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))
        }
    }

    func render(frame: ClipMovie.Frame) async throws -> CVReadOnlyPixelBuffer {
        try Task.checkCancellation()
        let image: CGImage
        if ClipMovie.isMovieURL(frame.file) {
            image = try await decodeMovieFrame(file: frame.file, index: frame.index, expectedPTSNS: frame.ptsNS)
        } else {
            do {
                image = try stillStore.image(at: frame.file)
            } catch {
                throw ClipMovieError.unreadableVideo(frame.file)
            }
        }
        return try renderAspectFit(image: image)
    }

    private func decodeMovieFrame(file: URL, index: Int, expectedPTSNS: Int64?) async throws -> CGImage {
        do {
            let key = file.standardizedFileURL
            // Frame indices normally advance within one 15-minute file.
            // Clock corrections and interleaved displays can move us back.
            if movie?.file != key || index < (movie?.nextIndex ?? 0) {
                movie = nil
                decoder = nil
                movie = try await ClipMovieReader(file: key)
                movieOpenCount += 1
            }
            guard let movie else { throw ClipMovieError.unreadableVideo(file) }
            let samples = try await movie.advance(through: index)
            guard let first = samples.first, let target = samples.last else {
                throw ClipMovieError.unreadableVideo(file)
            }
            if let expectedPTSNS {
                let actual = target.presentationTimeStamp.convertScale(1_000_000_000, method: .default).value
                guard actual == expectedPTSNS else { throw ClipMovieError.unreadableVideo(file) }
            }
            if decoder == nil {
                guard first.isSyncSample, let format = first.formatDescription else {
                    throw ClipMovieError.unreadableVideo(file)
                }
                decoder = try makeDecoder(format)
            }
            guard let decoder else { throw ClipMovieError.unreadableVideo(file) }
            let pixels = try await decoder.decode(samples[...])
            try Task.checkCancellation()
            return try pixels.cgImage()
        } catch {
            decoder = nil
            movie = nil
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw ClipMovieError.unreadableVideo(file)
        }
    }

    private func renderAspectFit(image: CGImage) throws -> CVReadOnlyPixelBuffer {
        let srcW = Double(image.width)
        let srcH = Double(image.height)
        let dstW = Double(canvasWidth)
        let dstH = Double(canvasHeight)
        guard srcW > 0, srcH > 0 else {
            throw ClipMovieError.encodingFailed("Decoded image had zero dimensions")
        }

        let drawRect: CGRect
        let exact1to1: Bool
        if image.width <= canvasWidth && image.height <= canvasHeight
            && (canvasWidth - image.width) <= 1 && (canvasHeight - image.height) <= 1
        {
            // Odd-dimension frame on rounded-even canvas: center 1:1 without resampling blur.
            let ox = ((dstW - srcW) / 2.0).rounded(.down)
            let oy = ((dstH - srcH) / 2.0).rounded(.down)
            drawRect = CGRect(x: ox, y: oy, width: srcW, height: srcH)
            exact1to1 = true
        } else {
            let scale = min(dstW / srcW, dstH / srcH)
            let drawW = (srcW * scale).rounded()
            let drawH = (srcH * scale).rounded()
            let ox = ((dstW - drawW) / 2.0).rounded()
            let oy = ((dstH - drawH) / 2.0).rounded()
            drawRect = CGRect(x: ox, y: oy, width: drawW, height: drawH)
            exact1to1 = Int(drawW) == image.width && Int(drawH) == image.height
        }

        return try makeCanvasBuffer { context in
            context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))
            context.interpolationQuality = exact1to1 ? .none : .high
            context.draw(image, in: drawRect)
        }
    }

    private func makeCanvasBuffer(_ draw: (CGContext) -> Void) throws -> CVReadOnlyPixelBuffer {
        var attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
            size: CVImageSize(width: canvasWidth, height: canvasHeight),
            bytesPerRowAlignment: 64
        )
        attributes.backing = .memory
        var pixels = try CVMutablePixelBuffer(attributes)
        try pixels.accessUnsafeMutableRawPlaneBytes { planes in
            for plane in planes {
                guard
                    let context = CGContext(
                        data: plane.bytes.baseAddress,
                        width: canvasWidth,
                        height: canvasHeight,
                        bitsPerComponent: 8,
                        bytesPerRow: plane.properties.bytesPerRow,
                        space: colorSpace,
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                            | CGBitmapInfo.byteOrder32Little.rawValue
                    )
                else {
                    throw ClipMovieError.encodingFailed("Could not create CGContext for video frame")
                }
                draw(context)
                return
            }
            throw ClipMovieError.encodingFailed("Pixel buffer had no writable plane")
        }
        let readOnly = CVReadOnlyPixelBuffer(pixels)
        readOnly.withUnsafeBuffer { buffer in
            CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        }
        return readOnly
    }
}

/// One forward-only reader per contiguous stretch of the same movie. A seek
/// into a later group needs compressed samples only from its last sync frame.
private final class ClipMovieReader {
    let file: URL
    private var reader: AVAssetReader?
    private var provider: AVAssetReaderOutput.Provider<EncodedSample>?
    private(set) var nextIndex = 0

    init(file: URL) async throws {
        self.file = file
        try await withTaskExecutorPreference(ClipReaderExecutor.shared) {
            let asset = AVURLAsset(url: file)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw ClipMovieError.unreadableVideo(file)
            }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            self.provider = reader.outputProvider(for: output)
            self.reader = reader
            try reader.start()
        }
    }

    deinit { reader?.cancelReading() }

    func advance(through index: Int) async throws -> [EncodedSample] {
        try await withTaskExecutorPreference(ClipReaderExecutor.shared) {
            guard let provider = self.provider else { throw ClipMovieError.unreadableVideo(self.file) }
            var group: [EncodedSample] = []
            while self.nextIndex <= index {
                try Task.checkCancellation()
                guard let sample = try await provider.next() else { throw ClipMovieError.unreadableVideo(self.file) }
                guard sample.contentType == .dataBuffer else { continue }
                if sample.isSyncSample { group.removeAll(keepingCapacity: true) }
                group.append(sample)
                self.nextIndex += 1
            }
            return group
        }
    }
}

// MARK: - Bounded-Memory Windowed Audio Mixer

/// Streams and mixes overlapping mono/stereo audio segments onto a 48 kHz mono Float32
/// timeline in bounded windows, trimming accurately to `[rangeStartMS, rangeStartMS + durationMS)`.
final class ClipAudioMixer {
    private struct ActiveSegment {
        let clipStartSample: Int64
        let clipEndSample: Int64
        let reader: SegmentPCMReader
    }

    let pcmFormatDescription: CMAudioFormatDescription
    private let sampleRate: Int
    private let rangeStartMS: Int64
    private let slices: [ClipMovie.AudioSlice]
    private var nextSliceIndex = 0
    private var active: [ActiveSegment] = []

    init(
        slices: [ClipMovie.AudioSlice],
        rangeStartMS: Int64,
        durationMS: Int64,
        sampleRate: Int
    ) async throws {
        _ = durationMS
        self.slices = slices
        self.rangeStartMS = rangeStartMS
        self.sampleRate = sampleRate

        let asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        do {
            self.pcmFormatDescription = try CMAudioFormatDescription(audioStreamBasicDescription: asbd)
        } catch {
            throw ClipMovieError.encodingFailed("Could not create PCM audio format description: \(error)")
        }

        // Pre-validate every intersecting audio file's audio track before opening the output file.
        for slice in slices {
            try Task.checkCancellation()
            let asset = AVURLAsset(url: slice.file)
            let tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            guard !tracks.isEmpty else {
                throw ClipMovieError.unreadableAudio(slice.file)
            }
        }
    }

    func nextWindowSampleBuffer(
        startSample: Int64,
        endSample: Int64
    ) async throws -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent> {
        let count = Int(endSample - startSample)
        guard count > 0 else {
            throw ClipMovieError.encodingFailed("Empty audio window requested")
        }

        // Open any segments that begin before endSample.
        while nextSliceIndex < slices.count {
            let slice = slices[nextSliceIndex]
            let clipStartSample = (slice.clippedStartMS - rangeStartMS) * Int64(sampleRate) / 1000
            if clipStartSample >= endSample { break }
            let clipEndSample = (slice.clippedEndMS - rangeStartMS) * Int64(sampleRate) / 1000
            nextSliceIndex += 1
            if clipEndSample <= startSample { continue }
            let trimStartMS = slice.clippedStartMS - slice.segmentStartMS
            let trimDurationMS = slice.clippedEndMS - slice.clippedStartMS
            let reader = try await SegmentPCMReader(
                file: slice.file,
                trimStartMS: trimStartMS,
                trimDurationMS: trimDurationMS,
                sampleRate: sampleRate,
                executor: ClipReaderExecutor.shared
            )
            active.append(
                ActiveSegment(
                    clipStartSample: clipStartSample,
                    clipEndSample: clipEndSample,
                    reader: reader
                ))
        }

        var mix = [Float](repeating: 0, count: count)

        for i in active.indices {
            try Task.checkCancellation()
            let seg = active[i]
            let overlapStart = max(startSample, seg.clipStartSample)
            let overlapEnd = min(endSample, seg.clipEndSample)
            guard overlapEnd > overlapStart else { continue }

            let segmentLocalStart = overlapStart - seg.clipStartSample
            let needed = Int(overlapEnd - overlapStart)
            let destOffset = Int(overlapStart - startSample)
            try await seg.reader.mixInto(
                &mix,
                destOffset: destOffset,
                segmentSampleStart: segmentLocalStart,
                count: needed
            )
        }

        active.removeAll { segment in
            if segment.clipEndSample <= endSample {
                segment.reader.close()
                return true
            }
            return false
        }

        // Preserve exact linear sum up to 0.95; smoothly limit peaks above 0.95 so overlapping
        // loud mic + system tracks never wrap or hard-clip.
        for i in mix.indices {
            let sample = mix[i]
            if !sample.isFinite {
                mix[i] = 0
            } else if sample > 0.95 {
                mix[i] = 0.95 + 0.05 * Float(tanh(Double(sample - 0.95) / 0.05))
            } else if sample < -0.95 {
                mix[i] = -0.95 - 0.05 * Float(tanh(Double(-sample - 0.95) / 0.05))
            }
        }

        let rawData = mix.withUnsafeBytes { Data($0) }
        let block = CMReadOnlyDataBlockBuffer(rawData)
        let typed = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(
            audioDataBuffer: block,
            formatDescription: pcmFormatDescription,
            sampleCount: count,
            presentationTimeStamp: CMTime(value: startSample, timescale: CMTimeScale(sampleRate))
        )
        return CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(typed)
    }
}

/// Streams a single audio file trimmed to `[trimStartMS, trimStartMS + trimDurationMS)`
/// as 48 kHz mono Float32 PCM using `AVAssetReader` (which honors M4A/AAC edit lists and priming).
private final class SegmentPCMReader {
    private let file: URL
    private let sampleRate: Int
    private let trimStartSample: Int64
    private let trimEndSample: Int64
    private let executor: any TaskExecutor
    private var reader: AVAssetReader?
    private var provider: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>?

    private var buffered: [Float] = []
    private var bufferedStartLocalSample: Int64 = 0
    private var bufferedReadCursor = 0
    private var nextExpectedLocalSample: Int64 = 0
    private var finished = false

    init(
        file: URL,
        trimStartMS: Int64,
        trimDurationMS: Int64,
        sampleRate: Int,
        executor: any TaskExecutor
    ) async throws {
        self.file = file
        self.sampleRate = sampleRate
        self.trimStartSample = trimStartMS * Int64(sampleRate) / 1000
        self.trimEndSample = (trimStartMS + trimDurationMS) * Int64(sampleRate) / 1000
        self.executor = executor

        try await withTaskExecutorPreference(executor) {
            let asset = AVURLAsset(url: file)
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
                throw ClipMovieError.unreadableAudio(file)
            }
            let assetReader: AVAssetReader
            do {
                assetReader = try AVAssetReader(asset: asset)
            } catch {
                throw ClipMovieError.unreadableAudio(file)
            }
            assetReader.timeRange = CMTimeRange(
                start: CMTime(value: trimStartMS, timescale: 1000),
                duration: CMTime(value: trimDurationMS, timescale: 1000)
            )
            let outputSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: Double(sampleRate),
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
            let outputProvider = assetReader.outputProvider(for: output)
            do {
                try assetReader.start()
            } catch {
                throw ClipMovieError.unreadableAudio(file)
            }
            self.reader = assetReader
            self.provider = outputProvider
        }
    }

    deinit {
        reader?.cancelReading()
    }

    func close() {
        finished = true
        buffered.removeAll(keepingCapacity: false)
        reader?.cancelReading()
        reader = nil
        provider = nil
    }

    func mixInto(
        _ destination: inout [Float],
        destOffset: Int,
        segmentSampleStart: Int64,
        count: Int
    ) async throws {
        var remaining = count
        var currentLocal = segmentSampleStart
        var currentDest = destOffset

        while remaining > 0 {
            if bufferedReadCursor < buffered.count {
                let bufLocalStart = bufferedStartLocalSample + Int64(bufferedReadCursor)
                let bufLocalEnd = bufferedStartLocalSample + Int64(buffered.count)

                if bufLocalEnd <= currentLocal {
                    bufferedReadCursor = buffered.count
                    continue
                }
                if bufLocalStart > currentLocal {
                    // Gap before buffered chunk: leave destination zero-filled and advance.
                    let gap = Int(min(Int64(remaining), bufLocalStart - currentLocal))
                    currentLocal += Int64(gap)
                    currentDest += gap
                    remaining -= gap
                    continue
                }
                if bufLocalStart < currentLocal {
                    let skip = Int(currentLocal - bufLocalStart)
                    bufferedReadCursor += skip
                    continue
                }

                let available = buffered.count - bufferedReadCursor
                let toCopy = min(remaining, available)
                for j in 0..<toCopy {
                    destination[currentDest + j] += buffered[bufferedReadCursor + j]
                }
                bufferedReadCursor += toCopy
                currentLocal += Int64(toCopy)
                currentDest += toCopy
                remaining -= toCopy
                continue
            }

            if finished { break }
            try await refillBuffer()
        }
    }

    private func refillBuffer() async throws {
        guard let provider else {
            finished = true
            return
        }
        let targetRate = sampleRate
        let trimStart = trimStartSample
        let trimEnd = trimEndSample
        let fileURL = file

        while true {
            try Task.checkCancellation()
            let sample: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>?
            do {
                sample = try await withTaskExecutorPreference(executor) {
                    try await provider.next()
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ClipMovieError.unreadableAudio(fileURL)
            }
            guard let sample else {
                finished = true
                return
            }
            guard let block = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(sample)?.content else {
                continue
            }
            let bytes = Data(block)
            let sampleCount = bytes.count / MemoryLayout<Float>.stride
            guard sampleCount > 0 else { continue }

            let pts = sample.presentationTimeStamp
            let chunkAbsStart: Int64
            if pts.isNumeric {
                chunkAbsStart = pts.convertScale(CMTimeScale(targetRate), method: .default).value
            } else {
                chunkAbsStart = trimStart + nextExpectedLocalSample
            }
            let chunkAbsEnd = chunkAbsStart + Int64(sampleCount)

            // Clip decoded chunk strictly to [trimStart, trimEnd).
            let keepAbsStart = max(chunkAbsStart, trimStart)
            let keepAbsEnd = min(chunkAbsEnd, trimEnd)
            guard keepAbsEnd > keepAbsStart else {
                if chunkAbsStart >= trimEnd {
                    finished = true
                    return
                }
                continue
            }

            let leadingDrop = Int(keepAbsStart - chunkAbsStart)
            let keepCount = Int(keepAbsEnd - keepAbsStart)
            var floats = [Float](repeating: 0, count: keepCount)
            floats.withUnsafeMutableBytes { dest in
                bytes.withUnsafeBytes { src in
                    let byteOffset = leadingDrop * MemoryLayout<Float>.stride
                    let byteCount = keepCount * MemoryLayout<Float>.stride
                    if let srcBase = src.baseAddress, let dstBase = dest.baseAddress {
                        dstBase.copyMemory(from: srcBase.advanced(by: byteOffset), byteCount: byteCount)
                    }
                }
            }

            buffered = floats
            bufferedStartLocalSample = keepAbsStart - trimStart
            bufferedReadCursor = 0
            nextExpectedLocalSample = keepAbsEnd - trimStart
            return
        }
    }
}
