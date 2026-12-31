import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import RecalldCore

package enum ClipMovieError: Error, Sendable, Equatable {
    case invalidRange
    case emptySelection
    case frameOutOfRange(index: Int, timeMS: Int64)
    case framesNotSorted
    case invalidFrame(index: Int)
    case invalidAudio(index: Int)
    case invalidDestination
    case missingMedia(URL)
    case unreadableVideo(URL)
    case unreadableAudio(URL)
    case encodingFailed(String)
}

/// Renders a selected time range into a self-contained local H.264 MP4 with optional mixed AAC audio.
package enum ClipMovie {
    /// Normal desktop capture cadence in `VisualCaptureAdapter` (0.5 fps = 2 s).
    package static let desktopFrameHoldMS: Int64 = 2_000
    /// Gaps above 3x desktop cadence transition to blackout instead of extending a stale frame.
    package static let desktopBlackoutGapMS: Int64 = 6_000
    /// Normal call-window still cadence in `CaptureCoordinator` (6 s).
    package static let stillFrameHoldMS: Int64 = 6_000
    /// Gaps above 10 s (comfortably above 6 s call-window and 8 s watched-window cadence) black out.
    package static let stillBlackoutGapMS: Int64 = 10_000

    static let defaultCanvasWidth = 1280
    static let defaultCanvasHeight = 720
    static let maxCanvasWidth = 3840
    static let maxCanvasHeight = 2160
    static let leadingSnapMS: Int64 = 34
    static let refreshIntervalMS: Int64 = 2_000
    static let audioSampleRate = 48_000
    static let audioWindowMS: Int64 = 1_000

    package struct Frame: Sendable, Equatable {
        package let file: URL
        package let index: Int
        package let ptsNS: Int64?
        package let timeMS: Int64
        package let isMeetingWindow: Bool?

        package init(
            file: URL,
            index: Int,
            ptsNS: Int64?,
            timeMS: Int64,
            isMeetingWindow: Bool? = nil
        ) {
            self.file = file
            self.index = index
            self.ptsNS = ptsNS
            self.timeMS = timeMS
            self.isMeetingWindow = isMeetingWindow
        }
    }

    package struct Audio: Sendable, Equatable {
        package let file: URL
        package let channel: String
        package let startMS: Int64
        package let endMS: Int64

        package init(file: URL, channel: String, startMS: Int64, endMS: Int64) {
            self.file = file
            self.channel = channel
            self.startMS = startMS
            self.endMS = endMS
        }
    }

    package static func write(
        frames: [Frame],
        audio: [Audio],
        range: Range<Int64>,
        to: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Void {
        try await write(
            frames: frames,
            audio: audio,
            range: range,
            to: to,
            progress: progress,
            makeDecoder: { try DecodeSession(format: $0) }
        )
    }

    static func write(
        frames: [Frame],
        audio: [Audio],
        range: Range<Int64>,
        to: URL,
        progress: @escaping @Sendable (Double) -> Void,
        makeDecoder: @escaping DecoderFactory
    ) async throws -> Void {
        try Task.checkCancellation()
        try validateInputs(frames: frames, audio: audio, range: range, destination: to)

        let durationMS = range.upperBound - range.lowerBound
        var progressTracker = ProgressReporter(emit: progress)
        progressTracker.report(0.0)

        let canvas = try await resolveCanvasSize(frames: frames)
        try Task.checkCancellation()

        let videoEvents = buildVideoTimeline(frames: frames, range: range)
        let audioSlices = buildAudioSlices(audio: audio, range: range)
        guard !frames.isEmpty || !audioSlices.isEmpty else {
            throw ClipMovieError.emptySelection
        }
        let hasAudio = !audioSlices.isEmpty

        let videoSource = ClipVideoSource(
            canvasWidth: canvas.width, canvasHeight: canvas.height, makeDecoder: makeDecoder)
        let blackPixels = try videoSource.makeBlackBuffer()

        let audioMixer: ClipAudioMixer?
        if hasAudio {
            audioMixer = try await ClipAudioMixer(
                slices: audioSlices,
                rangeStartMS: range.lowerBound,
                durationMS: durationMS,
                sampleRate: Self.audioSampleRate
            )
        } else {
            audioMixer = nil
        }

        try Task.checkCancellation()
        progressTracker.report(0.05)

        let writer = try AVAssetWriter(url: to, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let pixelCount = Double(canvas.width * canvas.height)
        let bitRate = max(500_000, min(20_000_000, Int((pixelCount * 4.0).rounded())))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: canvas.width,
            AVVideoHeightKey: canvas.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
                AVVideoAverageBitRateKey: bitRate,
                AVVideoMaxKeyFrameIntervalKey: 30,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.mediaTimeScale = 1000

        var pixelAttributes = CVPixelBufferCreationAttributes(
            pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
            size: CVImageSize(width: canvas.width, height: canvas.height),
            bytesPerRowAlignment: 64
        )
        pixelAttributes.backing = .memory
        let videoReceiver = writer.inputPixelBufferReceiver(
            for: videoInput,
            pixelBufferAttributes: pixelAttributes
        )

        let audioReceiver: AVAssetWriterInput.SampleBufferReceiver?
        if let mixer = audioMixer {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: Double(Self.audioSampleRate),
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 96_000,
            ]
            let audioInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: audioSettings,
                sourceFormatHint: mixer.pcmFormatDescription
            )
            audioReceiver = writer.inputReceiver(for: audioInput)
        } else {
            audioReceiver = nil
        }

        do {
            try writer.start()
        } catch {
            cleanupOutput(at: to)
            throw ClipMovieError.encodingFailed(error.localizedDescription)
        }
        writer.startSession(atSourceTime: .zero)

        do {
            try await feedTracks(
                videoEvents: videoEvents,
                durationMS: durationMS,
                videoSource: videoSource,
                blackPixels: blackPixels,
                videoReceiver: videoReceiver,
                audioMixer: audioMixer,
                audioReceiver: audioReceiver,
                progress: &progressTracker
            )

            try Task.checkCancellation()
            videoReceiver.finish()
            audioReceiver?.finish()
            writer.endSession(atSourceTime: CMTime(value: durationMS, timescale: 1000))
            await writer.finishWriting()
            try Task.checkCancellation()

            guard writer.status == .completed else {
                let reason =
                    writer.error?.localizedDescription ?? "AVAssetWriter finished with status \(writer.status.rawValue)"
                throw ClipMovieError.encodingFailed(reason)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: to.path)
            progressTracker.report(1.0)
        } catch {
            // finishWriting can throw or observe cancellation after the inputs
            // have finished. Never signal end of stream a second time.
            if writer.status == .writing { writer.cancelWriting() }
            cleanupOutput(at: to)
            if error is CancellationError || error is ClipMovieError {
                throw error
            }
            throw ClipMovieError.encodingFailed(error.localizedDescription)
        }
    }

    // MARK: - Validation

    private static func validateInputs(
        frames: [Frame],
        audio: [Audio],
        range: Range<Int64>,
        destination: URL
    ) throws {
        let maxDurationMS = Int64.max / Int64(audioSampleRate)
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound - range.lowerBound <= maxDurationMS else {
            throw ClipMovieError.invalidRange
        }
        guard !frames.isEmpty || !audio.isEmpty else {
            throw ClipMovieError.emptySelection
        }
        guard destination.isFileURL else {
            throw ClipMovieError.invalidDestination
        }
        let fm = FileManager.default
        let destKey = destination.standardizedFileURL
        guard !fm.fileExists(atPath: destination.path) else {
            throw ClipMovieError.invalidDestination
        }

        var previousTime: Int64?
        var previousFile: URL?
        for (i, frame) in frames.enumerated() {
            try Task.checkCancellation()
            guard frame.file.isFileURL, frame.index >= 0 else {
                throw ClipMovieError.invalidFrame(index: i)
            }
            if let ptsNS = frame.ptsNS, ptsNS < 0 {
                throw ClipMovieError.invalidFrame(index: i)
            }
            if !isMovieURL(frame.file), frame.index != 0 {
                throw ClipMovieError.invalidFrame(index: i)
            }
            guard range.contains(frame.timeMS) else {
                throw ClipMovieError.frameOutOfRange(index: i, timeMS: frame.timeMS)
            }
            if let prev = previousTime, frame.timeMS < prev {
                throw ClipMovieError.framesNotSorted
            }
            previousTime = frame.timeMS
            if frame.file != previousFile {
                guard frame.file.standardizedFileURL != destKey else { throw ClipMovieError.invalidDestination }
                guard fm.fileExists(atPath: frame.file.path) else { throw ClipMovieError.missingMedia(frame.file) }
                previousFile = frame.file
            }
        }

        for (i, segment) in audio.enumerated() {
            guard segment.file.isFileURL, segment.startMS >= 0, segment.endMS > segment.startMS,
                segment.endMS - segment.startMS <= maxDurationMS
            else {
                throw ClipMovieError.invalidAudio(index: i)
            }
            guard segment.file.standardizedFileURL != destKey else {
                throw ClipMovieError.invalidDestination
            }
            guard fm.fileExists(atPath: segment.file.path) else {
                throw ClipMovieError.missingMedia(segment.file)
            }
        }
    }

    static func isMovieURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "mov" || ext == "mp4" || ext == "m4v"
    }

    private static func cleanupOutput(at url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Canvas Resolution

    static func fittedCanvasSize(maxWidth: Int, maxHeight: Int) -> (width: Int, height: Int) {
        let rawW = max(2, maxWidth)
        let rawH = max(2, maxHeight)
        let scale: Double
        if rawW > maxCanvasWidth || rawH > maxCanvasHeight {
            scale = min(Double(maxCanvasWidth) / Double(rawW), Double(maxCanvasHeight) / Double(rawH))
        } else {
            scale = 1.0
        }
        let scaledW = Int((Double(rawW) * scale).rounded())
        let scaledH = Int((Double(rawH) * scale).rounded())
        // Round to even dimensions required by H.264 4:2:0 without exceeding max bounds.
        let evenW = min(maxCanvasWidth, max(2, scaledW.isMultiple(of: 2) ? scaledW : scaledW + 1))
        let evenH = min(maxCanvasHeight, max(2, scaledH.isMultiple(of: 2) ? scaledH : scaledH + 1))
        return (evenW, evenH)
    }

    private static func resolveCanvasSize(frames: [Frame]) async throws -> (width: Int, height: Int) {
        guard !frames.isEmpty else {
            return (defaultCanvasWidth, defaultCanvasHeight)
        }
        var maxWidth = 0
        var maxHeight = 0
        var inspected: [URL: (Int, Int)] = [:]
        for frame in frames {
            try Task.checkCancellation()
            let key = frame.file.standardizedFileURL
            let dims: (Int, Int)
            if let cached = inspected[key] {
                dims = cached
            } else {
                dims = try await ClipVideoSource.inspectDimensions(of: frame.file)
                inspected[key] = dims
            }
            maxWidth = max(maxWidth, dims.0)
            maxHeight = max(maxHeight, dims.1)
        }
        guard maxWidth > 0, maxHeight > 0 else {
            throw ClipMovieError.unreadableVideo(frames[0].file)
        }
        return fittedCanvasSize(maxWidth: maxWidth, maxHeight: maxHeight)
    }

    // MARK: - Timeline Planning

    enum VideoTimelineEvent: Sendable, Equatable {
        case black(offsetMS: Int64)
        case frame(offsetMS: Int64, frame: Frame)

        var offsetMS: Int64 {
            switch self {
            case .black(let ms): return ms
            case .frame(let ms, _): return ms
            }
        }
    }

    /// Both the picker and the writer use real capture timestamps, even when
    /// a frame within 34 ms of the cut is presented at time zero.
    package static func blackoutMS(gap: Int64, afterFrame: Bool, window: Bool) -> Int64 {
        guard afterFrame else { return gap < leadingSnapMS ? 0 : gap }
        let threshold = window ? stillBlackoutGapMS : desktopBlackoutGapMS
        return gap > threshold ? gap - (window ? stillFrameHoldMS : desktopFrameHoldMS) : 0
    }

    static func buildVideoTimeline(frames: [Frame], range: Range<Int64>) -> [VideoTimelineEvent] {
        guard !frames.isEmpty else { return [.black(offsetMS: 0)] }
        let defaultWindow = !frames.contains { isMovieURL($0.file) }
        var events: [VideoTimelineEvent] = []
        events.reserveCapacity(frames.count + 2)
        var previous: Frame?

        func markGap(until time: Int64) -> Int64 {
            let length = blackoutMS(
                gap: time - (previous?.timeMS ?? range.lowerBound), afterFrame: previous != nil,
                window: previous?.isMeetingWindow ?? defaultWindow)
            if length > 0 {
                events.append(.black(offsetMS: time - range.lowerBound - length))
            }
            return length
        }

        for (index, frame) in frames.enumerated() {
            // The latest sample at a timestamp wins. MP4 requires increasing PTS.
            if index + 1 < frames.count && frames[index + 1].timeMS == frame.timeMS { continue }
            let gap = markGap(until: frame.timeMS)
            let offset = previous == nil && gap == 0 ? 0 : frame.timeMS - range.lowerBound
            events.append(.frame(offsetMS: offset, frame: frame))
            previous = frame
        }
        _ = markGap(until: range.upperBound)
        return events
    }

    struct AudioSlice: Sendable {
        let file: URL
        let channel: String
        let segmentStartMS: Int64
        let clippedStartMS: Int64
        let clippedEndMS: Int64
    }

    private static func buildAudioSlices(audio: [Audio], range: Range<Int64>) -> [AudioSlice] {
        var slices: [AudioSlice] = []
        slices.reserveCapacity(audio.count)
        for segment in audio {
            let start = max(segment.startMS, range.lowerBound)
            let end = min(segment.endMS, range.upperBound)
            guard end > start else { continue }
            slices.append(
                AudioSlice(
                    file: segment.file,
                    channel: segment.channel,
                    segmentStartMS: segment.startMS,
                    clippedStartMS: start,
                    clippedEndMS: end
                ))
        }
        slices.sort { lhs, rhs in
            if lhs.clippedStartMS != rhs.clippedStartMS {
                return lhs.clippedStartMS < rhs.clippedStartMS
            }
            return lhs.clippedEndMS < rhs.clippedEndMS
        }
        return slices
    }

    // MARK: - Interleaved Track Feeding

    private static func feedTracks(
        videoEvents: [VideoTimelineEvent],
        durationMS: Int64,
        videoSource: ClipVideoSource,
        blackPixels: CVReadOnlyPixelBuffer,
        videoReceiver: AVAssetWriterInput.PixelBufferReceiver,
        audioMixer: ClipAudioMixer?,
        audioReceiver: AVAssetWriterInput.SampleBufferReceiver?,
        progress: inout ProgressReporter
    ) async throws {
        var eventIndex = 0
        var nextAudioMS: Int64 = 0
        let totalSamples = durationMS * Int64(Self.audioSampleRate) / 1000
        var currentBuffer: CVReadOnlyPixelBuffer?
        var lastVideoPTSMS: Int64 = -1

        func emitVideo(_ pixels: CVReadOnlyPixelBuffer, at offsetMS: Int64) async throws {
            guard offsetMS > lastVideoPTSMS, offsetMS < durationMS else { return }
            try await videoReceiver.append(pixels, with: CMTime(value: offsetMS, timescale: 1000))
            lastVideoPTSMS = offsetMS
        }

        func emitAudioUpTo(_ targetMS: Int64) async throws {
            guard let mixer = audioMixer, let receiver = audioReceiver else { return }
            while nextAudioMS < targetMS && nextAudioMS < durationMS {
                try Task.checkCancellation()
                let winEnd = min(durationMS, nextAudioMS + Self.audioWindowMS)
                let startSample = nextAudioMS * Int64(Self.audioSampleRate) / 1000
                let endSample = min(totalSamples, winEnd * Int64(Self.audioSampleRate) / 1000)
                if endSample > startSample {
                    let sampleBuffer = try await mixer.nextWindowSampleBuffer(
                        startSample: startSample,
                        endSample: endSample
                    )
                    try await receiver.append(sampleBuffer)
                }
                nextAudioMS = winEnd
                let fraction = 0.05 + 0.90 * (Double(nextAudioMS) / Double(max(1, durationMS)))
                progress.report(fraction)
            }
        }

        while eventIndex < videoEvents.count {
            try Task.checkCancellation()
            let event = videoEvents[eventIndex]
            let eventMS = event.offsetMS

            // Keep long static/black holds periodically refreshed so scrubbing and seeking stay responsive.
            if let held = currentBuffer, lastVideoPTSMS >= 0 {
                var refreshMS = lastVideoPTSMS + Self.refreshIntervalMS
                while refreshMS < eventMS {
                    try Task.checkCancellation()
                    try await emitAudioUpTo(refreshMS)
                    try await emitVideo(held, at: refreshMS)
                    refreshMS += Self.refreshIntervalMS
                }
            }

            try await emitAudioUpTo(eventMS)

            let pixels: CVReadOnlyPixelBuffer
            switch event {
            case .black:
                pixels = blackPixels
            case .frame(_, let frame):
                pixels = try await videoSource.render(frame: frame)
            }
            try await emitVideo(pixels, at: eventMS)
            currentBuffer = pixels
            eventIndex += 1

            let videoAdvanceMS = eventIndex < videoEvents.count ? videoEvents[eventIndex].offsetMS : durationMS
            let completedMS = audioMixer == nil ? videoAdvanceMS : min(videoAdvanceMS, max(eventMS, nextAudioMS))
            let fraction = 0.05 + 0.90 * (Double(completedMS) / Double(max(1, durationMS)))
            progress.report(fraction)
        }

        // Emit periodic refreshes across the final hold and drain remaining audio through durationMS.
        if let held = currentBuffer, lastVideoPTSMS >= 0 {
            var refreshMS = lastVideoPTSMS + Self.refreshIntervalMS
            while refreshMS < durationMS {
                try Task.checkCancellation()
                try await emitAudioUpTo(refreshMS)
                try await emitVideo(held, at: refreshMS)
                refreshMS += Self.refreshIntervalMS
            }
        }

        try await emitAudioUpTo(durationMS)
        progress.report(0.97)
    }

    private struct ProgressReporter {
        let emit: @Sendable (Double) -> Void
        private var last: Double = -1

        init(emit: @escaping @Sendable (Double) -> Void) {
            self.emit = emit
        }

        mutating func report(_ value: Double) {
            let clamped = min(1.0, max(0.0, value))
            // Bound MainActor work even for hours of audio and thousands of frames.
            guard clamped > last, clamped == 1 || clamped - last >= 0.005 else { return }
            last = clamped
            emit(clamped)
        }
    }
}
