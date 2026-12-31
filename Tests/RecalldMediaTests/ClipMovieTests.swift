import AVFAudio
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import RecalldCore
import Synchronization
import Testing

@testable import RecalldMedia

struct ClipMovieTests {
    private func makeScratchDir() throws -> URL {
        let dir = RecalldPaths.testScratch("clip-movie-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeSolidStill(
        to url: URL,
        width: Int,
        height: Int,
        red: Double,
        green: Double,
        blue: Double,
        type: String = "public.png"
    ) throws {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { throw ArchiveError.damaged }
        ctx.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = ctx.makeImage() else { throw ArchiveError.damaged }
        let bytes = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(bytes, type as CFString, 1, nil) else {
            throw ArchiveError.damaged
        }
        let props: CFDictionary? =
            type == "public.jpeg" ? [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary : nil
        CGImageDestinationAddImage(dest, image, props)
        guard CGImageDestinationFinalize(dest) else { throw ArchiveError.damaged }
        try (bytes as Data).write(to: url, options: .withoutOverwriting)
    }

    /// Writes a mono audio file (`.m4a` AAC or `.caf` Float32 PCM) containing pure sine tones
    /// in the specified millisecond bursts `[startMS, endMS)`.
    private func writeToneAudio(
        to url: URL,
        durationMS: Int64,
        sampleRate: Double = 24_000,
        aac: Bool = true,
        bursts: [(range: Range<Int64>, frequency: Double, amplitude: Double)]
    ) throws {
        let settings: [String: Any]
        if aac {
            settings = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 48_000,
            ]
        } else {
            guard let fmt = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
                throw ArchiveError.invalid
            }
            settings = fmt.settings
        }
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let totalFrames = Int((Double(durationMS) / 1000.0 * sampleRate).rounded())
        let block = 4096
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(block)),
            let channel = buffer.floatChannelData?[0]
        else { throw ArchiveError.invalid }

        for start in stride(from: 0, to: totalFrames, by: block) {
            let count = min(block, totalFrames - start)
            for i in 0..<count {
                let sampleIdx = start + i
                let ms = Int64((Double(sampleIdx) / sampleRate * 1000.0).rounded(.down))
                var value = 0.0
                for burst in bursts where burst.range.contains(ms) {
                    value += burst.amplitude * sin(2.0 * Double.pi * burst.frequency * Double(sampleIdx) / sampleRate)
                }
                channel[i] = Float(max(-1.0, min(1.0, value)))
            }
            buffer.frameLength = AVAudioFrameCount(count)
            try file.write(from: buffer)
        }
        file.close()
    }

    private func sampleImageRGB(
        _ image: CGImage,
        normX: Double = 0.5,
        normY: Double = 0.5
    ) throws -> (r: Int, g: Int, b: Int, width: Int, height: Int) {
        let w = image.width
        let h = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            let data = ctx.data
        else { throw ArchiveError.damaged }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = min(w - 1, max(0, Int((Double(w) * normX).rounded(.down))))
        let py = min(h - 1, max(0, Int((Double(h) * normY).rounded(.down))))
        let offset = (py * w + px) * 4
        let ptr = data.assumingMemoryBound(to: UInt8.self)
        return (Int(ptr[offset]), Int(ptr[offset + 1]), Int(ptr[offset + 2]), w, h)
    }

    /// Samples the RGB values (0...255) of a rendered MP4 at a given millisecond offset and normalized point.
    private func sampleRGB(
        movie url: URL,
        atMS: Int64,
        normX: Double = 0.5,
        normY: Double = 0.5
    ) async throws -> (r: Int, g: Int, b: Int, width: Int, height: Int) {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.appliesPreferredTrackTransform = true
        let target = CMTime(value: atMS, timescale: 1000)
        let result = try await generator.image(at: target)
        return try sampleImageRGB(result.image, normX: normX, normY: normY)
    }

    /// Decodes the audio track of an exported MP4 to 48 kHz mono Float32 PCM samples.
    private func decodeAudioPCM(from url: URL, sampleRate: Int = 48_000) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            return []
        }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer { reader.cancelReading() }

        var samples: [Float] = []
        while let sample = try await provider.next() {
            guard let block = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(sample)?.content else { continue }
            let bytes = Data(block)
            let count = bytes.count / MemoryLayout<Float>.stride
            guard count > 0 else { continue }
            let startIdx = samples.count
            samples.append(contentsOf: repeatElement(0, count: count))
            samples.withUnsafeMutableBytes { dest in
                bytes.withUnsafeBytes { src in
                    if let s = src.baseAddress, let d = dest.baseAddress {
                        d.advanced(by: startIdx * MemoryLayout<Float>.stride)
                            .copyMemory(from: s, byteCount: count * MemoryLayout<Float>.stride)
                    }
                }
            }
        }
        return samples
    }

    private func rms(_ samples: [Float], sampleRate: Int = 48_000, rangeMS: Range<Int64>) -> Double {
        let start = max(0, Int(rangeMS.lowerBound * Int64(sampleRate) / 1000))
        let end = min(samples.count, Int(rangeMS.upperBound * Int64(sampleRate) / 1000))
        guard end > start else { return 0 }
        var sumSq = 0.0
        for i in start..<end {
            let v = Double(samples[i])
            sumSq += v * v
        }
        return sqrt(sumSq / Double(end - start))
    }

    /// Computes normalized Goertzel magnitude at `frequency` Hz over `rangeMS`.
    private func toneMagnitude(
        _ samples: [Float],
        frequency: Double,
        sampleRate: Int = 48_000,
        rangeMS: Range<Int64>
    ) -> Double {
        let start = max(0, Int(rangeMS.lowerBound * Int64(sampleRate) / 1000))
        let end = min(samples.count, Int(rangeMS.upperBound * Int64(sampleRate) / 1000))
        let n = end - start
        guard n > 0 else { return 0 }
        let omega = 2.0 * Double.pi * frequency / Double(sampleRate)
        let coeff = 2.0 * cos(omega)
        var sPrev = 0.0
        var sPrev2 = 0.0
        for i in start..<end {
            let s = Double(samples[i]) + coeff * sPrev - sPrev2
            sPrev2 = sPrev
            sPrev = s
        }
        let real = sPrev - sPrev2 * cos(omega)
        let imag = sPrev2 * sin(omega)
        return (2.0 / Double(n)) * sqrt(real * real + imag * imag)
    }

    private func fourCC(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ]
        return String(decoding: bytes, as: UTF8.self)
    }

    private func decoderFactory(for samples: [EncodedSample]) throws -> (factory: DecoderFactory, native: Bool) {
        let format = try #require(samples.first?.formatDescription)
        do {
            _ = try DecodeSession(format: format)
            return ({ try DecodeSession(format: $0) }, true)
        } catch VideoError.status(-12911) {
            return ({ _ in ReferenceDecoder(samples) }, false)
        }
    }

    // MARK: - Tests

    @Test func silentStillsFormatTimingColorsAndAspectFit() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Wide landscape PNG (320x180) and taller JPEG (160x240) force a 320x240 even canvas
        // with letterboxing on frame 0 and pillarboxing on frame 1.
        let redPNG = dir.appending(path: "red.png")
        let blueJPG = dir.appending(path: "blue.jpg")
        try writeSolidStill(to: redPNG, width: 320, height: 180, red: 0.95, green: 0.08, blue: 0.08, type: "public.png")
        try writeSolidStill(
            to: blueJPG, width: 160, height: 240, red: 0.08, green: 0.15, blue: 0.95, type: "public.jpeg")

        let base: Int64 = 1_700_000_000_000
        let range = base..<(base + 4_000)
        let frames = [
            ClipMovie.Frame(file: redPNG, index: 0, ptsNS: nil, timeMS: base),
            ClipMovie.Frame(file: blueJPG, index: 0, ptsNS: nil, timeMS: base + 2_000),
        ]
        let out = dir.appending(path: "silent.mp4")

        let progressValues = Mutex<[Double]>([])
        try await ClipMovie.write(frames: frames, audio: [], range: range, to: out) { value in
            progressValues.withLock { $0.append(value) }
        }

        // Verify permissions and MP4 container header.
        let attrs = try FileManager.default.attributesOfItem(atPath: out.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)
        let head = try Data(contentsOf: out).prefix(12)
        #expect(String(decoding: head[4..<8], as: UTF8.self) == "ftyp")

        // Verify H.264 video track, NO audio track, exact dimensions and duration.
        let asset = AVURLAsset(url: out)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(videoTracks.count == 1)
        #expect(audioTracks.isEmpty)

        let vTrack = try #require(videoTracks.first)
        let natural = try await vTrack.load(.naturalSize)
        #expect(Int(natural.width) == 320)
        #expect(Int(natural.height) == 240)
        let formatDescs = try await vTrack.load(.formatDescriptions)
        let vCodec = try #require(formatDescs.first).mediaSubType.rawValue
        #expect(fourCC(vCodec) == "avc1")

        let duration = try await asset.load(.duration)
        #expect(abs(duration.seconds - 4.0) < 0.08)

        // Frame 0 (red 320x180 letterboxed inside 320x240): center is red, top bar is black.
        let f0Center = try await sampleRGB(movie: out, atMS: 500, normX: 0.5, normY: 0.5)
        #expect(f0Center.r > 200 && f0Center.g < 45 && f0Center.b < 45)
        let f0TopBar = try await sampleRGB(movie: out, atMS: 500, normX: 0.5, normY: 0.04)
        #expect(f0TopBar.r < 15 && f0TopBar.g < 15 && f0TopBar.b < 15)

        // Frame 1 (blue 160x240 pillarboxed inside 320x240): center is blue, left bar is black.
        let f1Center = try await sampleRGB(movie: out, atMS: 2_500, normX: 0.5, normY: 0.5)
        #expect(f1Center.b > 200 && f1Center.r < 45 && f1Center.g < 65)
        let f1LeftBar = try await sampleRGB(movie: out, atMS: 2_500, normX: 0.05, normY: 0.5)
        #expect(f1LeftBar.r < 15 && f1LeftBar.g < 15 && f1LeftBar.b < 15)

        // Verify monotonic progress ending at 1.0.
        let reported = progressValues.withLock { $0 }
        #expect(!reported.isEmpty)
        #expect(reported.first == 0.0)
        #expect(reported.last == 1.0)
        for i in 1..<reported.count {
            #expect(reported[i] > reported[i - 1])
        }
    }

    @Test func oddAndOversizedCanvasClampsToEvenH264Envelope() async throws {
        // Pure unit verification of H.264 canvas sizing rules.
        let ultrawide = ClipMovie.fittedCanvasSize(maxWidth: 7680, maxHeight: 3240)
        #expect(ultrawide.width == 3840)
        #expect(ultrawide.height == 1620)
        #expect(ultrawide.width.isMultiple(of: 2) && ultrawide.height.isMultiple(of: 2))

        let odd = ClipMovie.fittedCanvasSize(maxWidth: 301, maxHeight: 201)
        #expect(odd.width == 302)
        #expect(odd.height == 202)

        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let greenPNG = dir.appending(path: "odd.png")
        try writeSolidStill(to: greenPNG, width: 129, height: 97, red: 0.08, green: 0.92, blue: 0.12)

        let out = dir.appending(path: "odd.mp4")
        try await ClipMovie.write(
            frames: [ClipMovie.Frame(file: greenPNG, index: 0, ptsNS: nil, timeMS: 1000)],
            audio: [],
            range: 1000..<2500,
            to: out,
            progress: { _ in }
        )
        let center = try await sampleRGB(movie: out, atMS: 500, normX: 0.5, normY: 0.5)
        #expect(center.width == 130 && center.height == 98)
        #expect(center.g > 190 && center.r < 45 && center.b < 45)
    }

    @Test func audioMixOffsetsHeadTailTrimAndSilentGaps() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let still = dir.appending(path: "frame.png")
        try writeSolidStill(to: still, width: 160, height: 120, red: 0.2, green: 0.5, blue: 0.8)

        let base: Int64 = 100_000
        let range = base..<(base + 6_000)  // 6.0 s clip

        // mic (.m4a): starts 2s BEFORE selection [base-2000, base+3000), 440 Hz tone from 0..5000ms.
        // Inside selection -> plays during [0, 3000) ms.
        let micURL = dir.appending(path: "mic.m4a")
        try writeToneAudio(
            to: micURL,
            durationMS: 5_000,
            sampleRate: 24_000,
            aac: true,
            bursts: [(range: 0..<5_000, frequency: 440.0, amplitude: 0.35)]
        )

        // system1 (.caf PCM): overlaps mic during [1500, 3000) ms with 1000 Hz tone.
        let sys1URL = dir.appending(path: "sys1.caf")
        try writeToneAudio(
            to: sys1URL,
            durationMS: 1_500,
            sampleRate: 16_000,
            aac: false,
            bursts: [(range: 0..<1_500, frequency: 1000.0, amplitude: 0.35)]
        )

        // Silent gap across BOTH channels during [3000, 4500) ms!

        // system2 (.m4a): starts at base+4500 and extends 2s PAST range.upperBound [base+4500, base+8000).
        // Inside selection -> plays during [4500, 6000) ms with 880 Hz tone.
        let sys2URL = dir.appending(path: "sys2.m4a")
        try writeToneAudio(
            to: sys2URL,
            durationMS: 3_500,
            sampleRate: 24_000,
            aac: true,
            bursts: [(range: 0..<3_500, frequency: 880.0, amplitude: 0.35)]
        )

        let out = dir.appending(path: "mixed.mp4")
        try await ClipMovie.write(
            frames: [ClipMovie.Frame(file: still, index: 0, ptsNS: nil, timeMS: base)],
            audio: [
                ClipMovie.Audio(file: micURL, channel: "mic", startMS: base - 2_000, endMS: base + 3_000),
                ClipMovie.Audio(file: sys1URL, channel: "system", startMS: base + 1_500, endMS: base + 3_000),
                ClipMovie.Audio(file: sys2URL, channel: "system", startMS: base + 4_500, endMS: base + 8_000),
            ],
            range: range,
            to: out,
            progress: { _ in }
        )

        // Verify container codecs (H.264 + AAC) and duration (~6.0s).
        let asset = AVURLAsset(url: out)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(audioTracks.count == 1)
        let aTrack = try #require(audioTracks.first)
        let aFormat = try #require(try await aTrack.load(.formatDescriptions).first)
        #expect(aFormat.mediaSubType.rawValue == kAudioFormatMPEG4AAC)
        let duration = try await asset.load(.duration)
        #expect(abs(duration.seconds - 6.0) < 0.12)

        // Decode exported AAC audio and verify exact offsets, mixing, trimming, and silence gap!
        let pcm = try await decodeAudioPCM(from: out)
        #expect(abs(Double(pcm.count) / 48_000.0 - 6.0) < 0.15)

        // Window [50, 350) ms: verifies sub-100ms head-trim precision on AAC .m4a (no priming shift).
        let headTrim_440 = toneMagnitude(pcm, frequency: 440, rangeMS: 50..<350)
        #expect(headTrim_440 > 0.20)

        // Window [300, 1200) ms: mic 440 Hz only (head-trimmed cleanly from base-2000).
        let w1_440 = toneMagnitude(pcm, frequency: 440, rangeMS: 300..<1_200)
        let w1_1000 = toneMagnitude(pcm, frequency: 1000, rangeMS: 300..<1_200)
        #expect(w1_440 > 0.20)
        #expect(w1_1000 < 0.03)

        // Window [1800, 2700) ms: BOTH mic 440 Hz AND system1 1000 Hz mixed together!
        let w2_440 = toneMagnitude(pcm, frequency: 440, rangeMS: 1_800..<2_700)
        let w2_1000 = toneMagnitude(pcm, frequency: 1000, rangeMS: 1_800..<2_700)
        #expect(w2_440 > 0.20)
        #expect(w2_1000 > 0.20)

        // Window [3300, 4200) ms: silent gap between segments -> near-zero RMS.
        let gapRMS = rms(pcm, rangeMS: 3_300..<4_200)
        #expect(gapRMS < 0.005)

        // Window [4800, 5700) ms: system2 880 Hz only (tail-trimmed at 6000 ms).
        let w4_880 = toneMagnitude(pcm, frequency: 880, rangeMS: 4_800..<5_700)
        let w4_440 = toneMagnitude(pcm, frequency: 440, rangeMS: 4_800..<5_700)
        #expect(w4_880 > 0.20)
        #expect(w4_440 < 0.03)
    }

    @Test func loudOverlappingAudioSoftLimitsWithoutWrapOrNaN() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let mic = dir.appending(path: "loud_mic.caf")
        let sys = dir.appending(path: "loud_sys.caf")
        try writeToneAudio(
            to: mic, durationMS: 2_000, sampleRate: 48_000, aac: false,
            bursts: [(range: 0..<2_000, frequency: 440, amplitude: 0.85)])
        try writeToneAudio(
            to: sys, durationMS: 2_000, sampleRate: 48_000, aac: false,
            bursts: [(range: 0..<2_000, frequency: 440, amplitude: 0.85)])

        // Also exercises audio-only blackout MP4 (frames: []).
        let out = dir.appending(path: "loud_audio_only.mp4")
        try await ClipMovie.write(
            frames: [],
            audio: [
                ClipMovie.Audio(file: mic, channel: "mic", startMS: 0, endMS: 2_000),
                ClipMovie.Audio(file: sys, channel: "system", startMS: 0, endMS: 2_000),
            ],
            range: 0..<2_000,
            to: out,
            progress: { _ in }
        )

        let px = try await sampleRGB(movie: out, atMS: 500)
        #expect(px.r < 10 && px.g < 10 && px.b < 10)

        let pcm = try await decodeAudioPCM(from: out)
        #expect(!pcm.isEmpty)
        #expect(pcm.allSatisfy { $0.isFinite && abs($0) <= 1.05 })
        #expect(rms(pcm, rangeMS: 300..<1_700) > 0.45)
    }

    @Test func snappingFirstFrameDoesNotCreateAGapAtTheCadenceBoundary() {
        let file = URL(filePath: "/synthetic/desktop.mov")
        let frames = [Int64(14), 6014].enumerated().map { index, time in
            ClipMovie.Frame(file: file, index: index, ptsNS: nil, timeMS: time, isMeetingWindow: false)
        }
        let events = ClipMovie.buildVideoTimeline(frames: frames, range: 0..<12_014)
        #expect(events == [.frame(offsetMS: 0, frame: frames[0]), .frame(offsetMS: 6014, frame: frames[1])])
        let sparse = ClipMovie.buildVideoTimeline(frames: Array(frames.prefix(1)), range: 0..<30_014)
        #expect(sparse == [.frame(offsetMS: 0, frame: frames[0]), .black(offsetMS: 2014)])
    }

    @Test func blackoutGapsLeadingMidAndTrailingWhilePreservingNormalCadence() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let red = dir.appending(path: "red.png")
        let green = dir.appending(path: "green.png")
        let blue = dir.appending(path: "blue.png")
        try writeSolidStill(to: red, width: 160, height: 120, red: 0.95, green: 0.08, blue: 0.08)
        try writeSolidStill(to: green, width: 160, height: 120, red: 0.08, green: 0.95, blue: 0.10)
        try writeSolidStill(to: blue, width: 160, height: 120, red: 0.08, green: 0.15, blue: 0.95)

        // Still-based timeline (call-window cadence = 6 s, blackout threshold = 10 s):
        //   0..2s    -> leading blackout (first frame at +2s)
        //   2..8s    -> red (normal 6s hold)
        //   8..14s   -> green (normal 6s step from red -> NO blackout between red & green!)
        //   14..22s  -> mid-clip blackout (gap from green@8s to blue@22s is 14s > 10s -> green holds 6s to 14s, then black 14..22s)
        //   22..28s  -> blue (holds 6s to 28s)
        //   28..35s  -> trailing blackout (trailing gap 35-22 = 13s > 10s -> black 28..35s)
        let base: Int64 = 50_000
        let range = base..<(base + 35_000)
        let frames = [
            ClipMovie.Frame(file: red, index: 0, ptsNS: nil, timeMS: base + 2_000),
            ClipMovie.Frame(file: green, index: 0, ptsNS: nil, timeMS: base + 8_000),
            ClipMovie.Frame(file: blue, index: 0, ptsNS: nil, timeMS: base + 22_000),
        ]
        let out = dir.appending(path: "blackout.mp4")
        try await ClipMovie.write(frames: frames, audio: [], range: range, to: out, progress: { _ in })

        // Leading blackout at 0.5 s
        let lead = try await sampleRGB(movie: out, atMS: 500)
        #expect(lead.r < 12 && lead.g < 12 && lead.b < 12)

        // Red active at 3.0 s and still active at 7.5 s (normal 6s call-window continuity!)
        let redStart = try await sampleRGB(movie: out, atMS: 3_000)
        #expect(redStart.r > 200 && redStart.g < 45 && redStart.b < 45)
        let redLate = try await sampleRGB(movie: out, atMS: 7_500)
        #expect(redLate.r > 200 && redLate.g < 45 && redLate.b < 45)

        // Green active at 10.0 s
        let greenMid = try await sampleRGB(movie: out, atMS: 10_000)
        #expect(greenMid.g > 200 && greenMid.r < 45 && greenMid.b < 45)

        // Mid-clip blackout at 16.0 s (after green's 6s hold ended at 14.0 s)
        let midBlack = try await sampleRGB(movie: out, atMS: 16_000)
        #expect(midBlack.r < 12 && midBlack.g < 12 && midBlack.b < 12)

        // Blue active at 24.0 s
        let blueMid = try await sampleRGB(movie: out, atMS: 24_000)
        #expect(blueMid.b > 200 && blueMid.r < 45 && blueMid.g < 65)

        // Trailing blackout at 31.0 s (after blue's 6s hold ended at 28.0 s)
        let tailBlack = try await sampleRGB(movie: out, atMS: 31_000)
        #expect(tailBlack.r < 12 && tailBlack.g < 12 && tailBlack.b < 12)
    }

    @Test func forwardExportReadsEachMovieOnceAcrossKeyframesAndCanSeekBack() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "cursor.mov")
        try SyntheticMovie.data.write(to: file, options: .withoutOverwriting)
        let samples = try await SyntheticMovie.samples(file)
        try #require(samples.count == 18 && samples[12].isSyncSample)
        let source = ClipVideoSource(canvasWidth: 128, canvasHeight: 96) { _ in ReferenceDecoder(samples) }
        func frame(_ index: Int) -> ClipMovie.Frame {
            let pts = samples[index].presentationTimeStamp.convertScale(1_000_000_000, method: .default).value
            return ClipMovie.Frame(file: file, index: index, ptsNS: pts, timeMS: 2000 * Int64(index))
        }
        for i in [3, 4, 7, 13, 14, 17] {
            _ = try await source.render(frame: frame(i))
        }
        #expect(source.movieOpenCount == 1)
        _ = try await source.render(frame: frame(2))
        #expect(source.movieOpenCount == 2)
    }

    @Test func movieFramesAndDesktopBlackoutCadence() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let movURL = dir.appending(path: "source.mov")
        try SyntheticMovie.data.write(to: movURL, options: .withoutOverwriting)
        let samples = try await SyntheticMovie.samples(movURL)
        let (factory, native) = try decoderFactory(for: samples)

        let pts0 = samples[0].presentationTimeStamp.convertScale(1_000_000_000, method: .default).value
        let pts1 = samples[1].presentationTimeStamp.convertScale(1_000_000_000, method: .default).value
        let pts12 = samples[12].presentationTimeStamp.convertScale(1_000_000_000, method: .default).value

        // Desktop .mov cadence: 2s hold, 6s blackout threshold.
        // Frame 0 at 0s, Frame 1 at 2s (continuous), gap 8s -> Frame 12 at 10s (black from 4s..10s!).
        let base: Int64 = 200_000
        let range = base..<(base + 12_000)
        let frames = [
            ClipMovie.Frame(file: movURL, index: 0, ptsNS: pts0, timeMS: base),
            ClipMovie.Frame(file: movURL, index: 1, ptsNS: pts1, timeMS: base + 2_000),
            ClipMovie.Frame(file: movURL, index: 12, ptsNS: pts12, timeMS: base + 10_000),
        ]
        let out = dir.appending(path: "from_mov.mp4")
        if native {
            try await ClipMovie.write(frames: frames, audio: [], range: range, to: out, progress: { _ in })
        } else {
            try await ClipMovie.write(
                frames: frames, audio: [], range: range, to: out, progress: { _ in }, makeDecoder: factory)
        }

        // Verify mid-gap blackout at 6.0 s (after desktop 2s hold of frame 1 ended at 4.0 s).
        let midGap = try await sampleRGB(movie: out, atMS: 6_000)
        #expect(midGap.r < 12 && midGap.g < 12 && midGap.b < 12)

        // Verify movie frame at 0.5 s and 10.5 s are non-black decoded frames.
        let atStart = try await sampleRGB(movie: out, atMS: 500)
        let atEnd = try await sampleRGB(movie: out, atMS: 10_500)
        #expect(atStart.r + atStart.g + atStart.b > 30)
        #expect(atEnd.r + atEnd.g + atEnd.b > 30)

        // Fail closed on wrong PTS or out-of-bounds movie frame index.
        let badPTSOut = dir.appending(path: "bad_pts.mp4")
        await #expect(throws: ClipMovieError.unreadableVideo(movURL)) {
            try await ClipMovie.write(
                frames: [ClipMovie.Frame(file: movURL, index: 1, ptsNS: pts1 + 999, timeMS: base)],
                audio: [],
                range: base..<(base + 2_000),
                to: badPTSOut,
                progress: { _ in },
                makeDecoder: factory
            )
        }
        #expect(!FileManager.default.fileExists(atPath: badPTSOut.path))

        let badIdxOut = dir.appending(path: "bad_idx.mp4")
        await #expect(throws: ClipMovieError.unreadableVideo(movURL)) {
            try await ClipMovie.write(
                frames: [ClipMovie.Frame(file: movURL, index: 999, ptsNS: nil, timeMS: base)],
                audio: [],
                range: base..<(base + 2_000),
                to: badIdxOut,
                progress: { _ in },
                makeDecoder: factory
            )
        }
        #expect(!FileManager.default.fileExists(atPath: badIdxOut.path))
    }

    @Test func boundaryCutsAndStrictValidationFailClosed() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let still = dir.appending(path: "still.png")
        try writeSolidStill(to: still, width: 128, height: 96, red: 0.9, green: 0.9, blue: 0.1)

        // Exact half-open boundaries: lowerBound and upperBound - 1 are valid.
        let okOut = dir.appending(path: "boundary_ok.mp4")
        try await ClipMovie.write(
            frames: [
                ClipMovie.Frame(file: still, index: 0, ptsNS: nil, timeMS: 1000),
                ClipMovie.Frame(file: still, index: 0, ptsNS: nil, timeMS: 1999),
            ],
            audio: [],
            range: 1000..<2000,
            to: okOut,
            progress: { _ in }
        )
        #expect(FileManager.default.fileExists(atPath: okOut.path))

        // Frame at exact upperBound (half-open!) MUST be rejected.
        let upperOut = dir.appending(path: "upper.mp4")
        await #expect(throws: ClipMovieError.frameOutOfRange(index: 0, timeMS: 2000)) {
            try await ClipMovie.write(
                frames: [ClipMovie.Frame(file: still, index: 0, ptsNS: nil, timeMS: 2000)],
                audio: [],
                range: 1000..<2000,
                to: upperOut,
                progress: { _ in }
            )
        }
        #expect(!FileManager.default.fileExists(atPath: upperOut.path))

        // Frame before lowerBound MUST be rejected.
        let lowerOut = dir.appending(path: "lower.mp4")
        await #expect(throws: ClipMovieError.frameOutOfRange(index: 0, timeMS: 999)) {
            try await ClipMovie.write(
                frames: [ClipMovie.Frame(file: still, index: 0, ptsNS: nil, timeMS: 999)],
                audio: [],
                range: 1000..<2000,
                to: lowerOut,
                progress: { _ in }
            )
        }

        // Unsorted frames rejected.
        await #expect(throws: ClipMovieError.framesNotSorted) {
            try await ClipMovie.write(
                frames: [
                    ClipMovie.Frame(file: still, index: 0, ptsNS: nil, timeMS: 1500),
                    ClipMovie.Frame(file: still, index: 0, ptsNS: nil, timeMS: 1200),
                ],
                audio: [],
                range: 1000..<2000,
                to: dir.appending(path: "unsorted.mp4"),
                progress: { _ in }
            )
        }

        // Empty range rejected.
        await #expect(throws: ClipMovieError.invalidRange) {
            try await ClipMovie.write(
                frames: [ClipMovie.Frame(file: still, index: 0, ptsNS: nil, timeMS: 1000)],
                audio: [],
                range: 1000..<1000,
                to: dir.appending(path: "empty_range.mp4"),
                progress: { _ in }
            )
        }

        // Reject a damaged archive before multiplying timestamps by the sample rate.
        let frame = ClipMovie.Frame(file: still, index: 0, ptsNS: nil, timeMS: 1000)
        await #expect(throws: ClipMovieError.invalidRange) {
            try await ClipMovie.write(
                frames: [frame], audio: [], range: 0..<Int64.max,
                to: dir.appending(path: "overflow.mp4"), progress: { _ in })
        }
        await #expect(throws: ClipMovieError.invalidAudio(index: 0)) {
            try await ClipMovie.write(
                frames: [frame], audio: [.init(file: still, channel: "mic", startMS: 0, endMS: Int64.max)],
                range: 1000..<2000, to: dir.appending(path: "long-track.mp4"), progress: { _ in })
        }

        // Empty selection rejected.
        await #expect(throws: ClipMovieError.emptySelection) {
            try await ClipMovie.write(
                frames: [],
                audio: [],
                range: 1000..<2000,
                to: dir.appending(path: "empty_sel.mp4"),
                progress: { _ in }
            )
        }

        // Existing destination refused without overwriting.
        let existing = dir.appending(path: "existing.mp4")
        let sentinel = Data("keep-me".utf8)
        try sentinel.write(to: existing)
        await #expect(throws: ClipMovieError.invalidDestination) {
            try await ClipMovie.write(
                frames: [ClipMovie.Frame(file: still, index: 0, ptsNS: nil, timeMS: 1000)],
                audio: [],
                range: 1000..<2000,
                to: existing,
                progress: { _ in }
            )
        }
        #expect(try Data(contentsOf: existing) == sentinel)

        // Missing file rejected cleanly.
        let missing = dir.appending(path: "nope.png")
        await #expect(throws: ClipMovieError.missingMedia(missing)) {
            try await ClipMovie.write(
                frames: [ClipMovie.Frame(file: missing, index: 0, ptsNS: nil, timeMS: 1000)],
                audio: [],
                range: 1000..<2000,
                to: dir.appending(path: "missing.mp4"),
                progress: { _ in }
            )
        }

        // Non-zero index on still rejected.
        await #expect(throws: ClipMovieError.invalidFrame(index: 0)) {
            try await ClipMovie.write(
                frames: [ClipMovie.Frame(file: still, index: 1, ptsNS: nil, timeMS: 1000)],
                audio: [],
                range: 1000..<2000,
                to: dir.appending(path: "bad_still_idx.mp4"),
                progress: { _ in }
            )
        }
    }

    @Test func cancellationCleansUpPartialOutput() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let still = dir.appending(path: "still.png")
        try writeSolidStill(to: still, width: 320, height: 240, red: 0.4, green: 0.6, blue: 0.8)

        // 1. Pre-cancelled task never writes output.
        let preOut = dir.appending(path: "pre_cancel.mp4")
        let preTask = Task {
            try await ClipMovie.write(
                frames: [ClipMovie.Frame(file: still, index: 0, ptsNS: nil, timeMS: 1000)],
                audio: [],
                range: 1000..<3000,
                to: preOut,
                progress: { _ in }
            )
        }
        preTask.cancel()
        do {
            try await preTask.value
            Issue.record("Expected CancellationError for pre-cancelled export")
        } catch is CancellationError {
            // expected
        }
        #expect(!FileManager.default.fileExists(atPath: preOut.path))

        // 2. Mid-render cancellation cleans up any partial file on disk.
        let midOut = dir.appending(path: "mid_cancel.mp4")
        var manyFrames: [ClipMovie.Frame] = []
        for i in 0..<25 {
            manyFrames.append(ClipMovie.Frame(file: still, index: 0, ptsNS: nil, timeMS: 10_000 + Int64(i) * 1_000))
        }
        let handleBox = Mutex<Task<Void, Error>?>(nil)
        let midTask = Task {
            try await ClipMovie.write(
                frames: manyFrames,
                audio: [],
                range: 10_000..<35_000,
                to: midOut,
                progress: { value in
                    if value > 0.1 {
                        handleBox.withLock { $0?.cancel() }
                    }
                }
            )
        }
        handleBox.withLock { $0 = midTask }
        do {
            try await midTask.value
            Issue.record("Expected CancellationError for mid-render cancel")
        } catch is CancellationError {
            // expected
        }
        #expect(!FileManager.default.fileExists(atPath: midOut.path))
    }

    private func makeSolidPixels(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> CVReadOnlyPixelBuffer
    {
        var attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
            size: CVImageSize(width: width, height: height),
            bytesPerRowAlignment: 64
        )
        attributes.backing = .memory
        var pixels = try CVMutablePixelBuffer(attributes)
        try pixels.accessUnsafeMutableRawPlaneBytes { planes in
            for plane in planes {
                guard let base = plane.bytes.baseAddress else { throw ArchiveError.damaged }
                let rowBytes = plane.properties.bytesPerRow
                for y in 0..<height {
                    let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
                    for x in 0..<width {
                        row[x * 4 + 0] = b
                        row[x * 4 + 1] = g
                        row[x * 4 + 2] = r
                        row[x * 4 + 3] = 255
                    }
                }
                return
            }
            throw ArchiveError.damaged
        }
        let readOnly = CVReadOnlyPixelBuffer(pixels)
        readOnly.withUnsafeBuffer { buffer in
            CVBufferSetAttachment(
                buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(
                buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(
                buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        }
        return readOnly
    }

    @Test func recordedHEVCMovieWithMixedPostTrimStillAndMuxedAudio() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Record a real HEVC .mov chunk using Recalld's own HEVCEncoder + AVAssetWriter,
        // or fall back to SyntheticMovie on virtualized CI hosts without hardware HEVC encoding.
        let movURL = dir.appending(path: "recorded.mov")
        let base: Int64 = 500_000
        let movieFrames: [ClipMovie.Frame]
        let usedRealEncoder: Bool
        let customFactory: DecoderFactory?

        if let encoder = try? HEVCEncoder(width: 256, height: 192) {
            let writer = try AVAssetWriter(url: movURL, fileType: .mov)
            writer.movieFragmentInterval = CMTime(value: 10, timescale: 1)
            let p0 = try makeSolidPixels(width: 256, height: 192, r: 235, g: 25, b: 25)
            let p1 = try makeSolidPixels(width: 256, height: 192, r: 25, g: 225, b: 35)
            let p2 = try makeSolidPixels(width: 256, height: 192, r: 25, g: 45, b: 235)
            let s0 = try encoder.encode(p0, pts: CMTime(value: 0, timescale: 1_000_000), forceKeyFrame: true)
            let s1 = try encoder.encode(p1, pts: CMTime(value: 2_000_000, timescale: 1_000_000), forceKeyFrame: false)
            let s2 = try encoder.encode(p2, pts: CMTime(value: 4_000_000, timescale: 1_000_000), forceKeyFrame: false)
            let input = AVAssetWriterInput(
                mediaType: .video, outputSettings: nil, sourceFormatHint: s0.formatDescription)
            input.mediaTimeScale = 1_000_000
            let receiver = writer.inputReceiver(for: input)
            try writer.start()
            writer.startSession(atSourceTime: .zero)
            try await receiver.append(s0)
            try await receiver.append(s1)
            try await receiver.append(s2)
            receiver.finish()
            writer.endSession(atSourceTime: CMTime(value: 5_000_000, timescale: 1_000_000))
            await writer.finishWriting()
            try #require(writer.status == .completed)

            movieFrames = [
                ClipMovie.Frame(file: movURL, index: 0, ptsNS: 0, timeMS: base),
                ClipMovie.Frame(file: movURL, index: 1, ptsNS: 2_000_000_000, timeMS: base + 2_000),
                ClipMovie.Frame(file: movURL, index: 2, ptsNS: 4_000_000_000, timeMS: base + 4_000),
            ]
            usedRealEncoder = true
            customFactory = nil
        } else {
            try SyntheticMovie.data.write(to: movURL, options: .withoutOverwriting)
            let samples = try await SyntheticMovie.samples(movURL)
            let (factory, native) = try decoderFactory(for: samples)
            let pts0 = samples[0].presentationTimeStamp.convertScale(1_000_000_000, method: .default).value
            let pts1 = samples[1].presentationTimeStamp.convertScale(1_000_000_000, method: .default).value
            let pts2 = samples[2].presentationTimeStamp.convertScale(1_000_000_000, method: .default).value
            movieFrames = [
                ClipMovie.Frame(file: movURL, index: 0, ptsNS: pts0, timeMS: base),
                ClipMovie.Frame(file: movURL, index: 1, ptsNS: pts1, timeMS: base + 2_000),
                ClipMovie.Frame(file: movURL, index: 2, ptsNS: pts2, timeMS: base + 4_000),
            ]
            usedRealEncoder = false
            customFactory = native ? nil : factory
        }

        // Add a post-screen-trim PNG still (with ptsNS: 0, as ClipArchive provides from frames.pts_ns)
        // after an 8s removed interval (4s..12s -> holds 2s to 6s, blackouts 6s..12s, shows yellow at 12s).
        let trimmedPNG = dir.appending(path: "trimmed.png")
        try writeSolidStill(to: trimmedPNG, width: 256, height: 192, red: 0.95, green: 0.90, blue: 0.10)
        let allFrames =
            movieFrames + [
                ClipMovie.Frame(file: trimmedPNG, index: 0, ptsNS: 0, timeMS: base + 12_000)
            ]

        // Mux real .m4a mic + system audio across the same 14s range.
        let micURL = dir.appending(path: "call_mic.m4a")
        let sysURL = dir.appending(path: "call_sys.m4a")
        try writeToneAudio(
            to: micURL, durationMS: 8_000, sampleRate: 24_000, aac: true,
            bursts: [(range: 0..<8_000, frequency: 520, amplitude: 0.30)])
        try writeToneAudio(
            to: sysURL, durationMS: 8_000, sampleRate: 24_000, aac: true,
            bursts: [(range: 0..<8_000, frequency: 900, amplitude: 0.30)])

        let out = dir.appending(path: "recorded_hevc_muxed.mp4")
        let range = base..<(base + 14_000)
        let audio = [
            ClipMovie.Audio(file: micURL, channel: "mic", startMS: base - 1_000, endMS: base + 7_000),
            ClipMovie.Audio(file: sysURL, channel: "system", startMS: base + 6_000, endMS: base + 14_000),
        ]

        if let customFactory {
            try await ClipMovie.write(
                frames: allFrames, audio: audio, range: range, to: out, progress: { _ in }, makeDecoder: customFactory)
        } else {
            try await ClipMovie.write(frames: allFrames, audio: audio, range: range, to: out, progress: { _ in })
        }

        // Verify both H.264 video and AAC audio tracks exist and span ~14s.
        let asset = AVURLAsset(url: out)
        let vTracks = try await asset.loadTracks(withMediaType: .video)
        let aTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(vTracks.count == 1)
        #expect(aTracks.count == 1)
        let duration = try await asset.load(.duration)
        #expect(abs(duration.seconds - 14.0) < 0.15)

        if usedRealEncoder {
            // Compare exported H.264 MP4 frames directly against the decoded HEVC source from
            // MediaArchiveReader to confirm color metadata & pixel conversion stay faithful.
            let reader = MediaArchiveReader()
            for (idx, sampleMS) in [(0, Int64(500)), (1, Int64(2_500)), (2, Int64(4_500))] {
                let srcImage = try await reader.image(
                    file: movURL, frameIndex: idx, ptsNS: movieFrames[idx].ptsNS)
                let expected = try sampleImageRGB(srcImage)
                let actual = try await sampleRGB(movie: out, atMS: sampleMS)
                #expect(abs(actual.r - expected.r) <= 18)
                #expect(abs(actual.g - expected.g) <= 18)
                #expect(abs(actual.b - expected.b) <= 18)
            }
        }
        // Desktop blackout during removed 6s..12s gap, then yellow post-trim PNG at 12.5s.
        let gapPx = try await sampleRGB(movie: out, atMS: 8_500)
        #expect(gapPx.r < 12 && gapPx.g < 12 && gapPx.b < 12)
        let yellowPx = try await sampleRGB(movie: out, atMS: 12_500)
        #expect(yellowPx.r > 190 && yellowPx.g > 180 && yellowPx.b < 60)

        // Verify muxed AAC audio across mic-only (2s), overlap (6.2s..6.8s), and system-only (10s).
        let pcm = try await decodeAudioPCM(from: out)
        #expect(toneMagnitude(pcm, frequency: 520, rangeMS: 1_500..<2_500) > 0.18)
        #expect(toneMagnitude(pcm, frequency: 900, rangeMS: 1_500..<2_500) < 0.03)
        #expect(toneMagnitude(pcm, frequency: 520, rangeMS: 6_150..<6_850) > 0.18)
        #expect(toneMagnitude(pcm, frequency: 900, rangeMS: 6_150..<6_850) > 0.18)
        #expect(toneMagnitude(pcm, frequency: 900, rangeMS: 10_000..<11_000) > 0.18)
        #expect(toneMagnitude(pcm, frequency: 520, rangeMS: 10_000..<11_000) < 0.03)
    }

    @Test func silentPostTrimDesktopStillsBlackoutEightSecondRemovedGap() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Simulate a silent desktop clip whose surviving frames after screen removal are
        // PNG/HEIC stills at 2 s cadence with an 8 s deleted gap (4s..12s).
        let f0 = dir.appending(path: "d0.png")
        let f1 = dir.appending(path: "d1.heic")
        let f2 = dir.appending(path: "d2.png")
        let f3 = dir.appending(path: "d3.png")
        try writeSolidStill(to: f0, width: 160, height: 120, red: 0.95, green: 0.10, blue: 0.10, type: "public.png")
        if (try? writeSolidStill(
            to: f1, width: 160, height: 120, red: 0.10, green: 0.92, blue: 0.12, type: "public.heic")) == nil
        {
            try writeSolidStill(to: f1, width: 160, height: 120, red: 0.10, green: 0.92, blue: 0.12, type: "public.png")
        }
        try writeSolidStill(to: f2, width: 160, height: 120, red: 0.10, green: 0.18, blue: 0.95, type: "public.png")
        try writeSolidStill(to: f3, width: 160, height: 120, red: 0.95, green: 0.90, blue: 0.10, type: "public.png")

        let base: Int64 = 80_000
        let range = base..<(base + 16_000)
        let desktopFrames = [
            ClipMovie.Frame(file: f0, index: 0, ptsNS: 0, timeMS: base, isMeetingWindow: false),
            ClipMovie.Frame(file: f1, index: 0, ptsNS: 0, timeMS: base + 2_000, isMeetingWindow: false),
            ClipMovie.Frame(file: f2, index: 0, ptsNS: 0, timeMS: base + 4_000, isMeetingWindow: false),
            // 8 s deleted gap: 4s..12s (holds blue 2s to 6s, then blackout 6s..12s for desktop!)
            ClipMovie.Frame(file: f3, index: 0, ptsNS: 0, timeMS: base + 12_000, isMeetingWindow: false),
            ClipMovie.Frame(file: f3, index: 0, ptsNS: 0, timeMS: base + 14_000, isMeetingWindow: false),
        ]
        let out = dir.appending(path: "post_trim_desktop.mp4")
        try await ClipMovie.write(frames: desktopFrames, audio: [], range: range, to: out, progress: { _ in })

        let greenPx = try await sampleRGB(movie: out, atMS: 2_500)
        #expect(greenPx.g > 190 && greenPx.r < 45 && greenPx.b < 45)
        let bluePx = try await sampleRGB(movie: out, atMS: 4_500)
        #expect(bluePx.b > 190 && bluePx.r < 45 && bluePx.g < 65)
        let gapPx = try await sampleRGB(movie: out, atMS: 8_000)
        #expect(gapPx.r < 12 && gapPx.g < 12 && gapPx.b < 12)
        let yellowPx = try await sampleRGB(movie: out, atMS: 12_500)
        #expect(yellowPx.r > 190 && yellowPx.g > 180 && yellowPx.b < 60)

        // Same 8 s gap marked as meeting call window (`isMeetingWindow: true`) must NOT blackout
        // because 8 s is within the 10 s call/watched-window continuity window.
        let callFrames = desktopFrames.map {
            ClipMovie.Frame(file: $0.file, index: $0.index, ptsNS: $0.ptsNS, timeMS: $0.timeMS, isMeetingWindow: true)
        }
        let callOut = dir.appending(path: "call_window_no_false_blackout.mp4")
        try await ClipMovie.write(frames: callFrames, audio: [], range: range, to: callOut, progress: { _ in })
        let heldBlue = try await sampleRGB(movie: callOut, atMS: 8_000)
        #expect(heldBlue.b > 190 && heldBlue.r < 45 && heldBlue.g < 65)
    }
}
