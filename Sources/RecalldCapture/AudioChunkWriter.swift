import AVFAudio
import CoreAudio
import Foundation
import GRDB
import RecalldCore

public enum AudioChannel: String, Sendable, CaseIterable { case system, mic }

public struct PCMBlock: Sendable {
    public let channel: AudioChannel
    public let sampleRate: Int
    public let timeMS: Int64
    public let monotonicNS: Int64
    public let samples: [Float]
    public let discontinuity: Bool

    public init(
        channel: AudioChannel, sampleRate: Int, timeMS: Int64, monotonicNS: Int64,
        samples: [Float], discontinuity: Bool = false
    ) {
        self.channel = channel
        self.sampleRate = sampleRate
        self.timeMS = timeMS
        self.monotonicNS = monotonicNS
        self.samples = samples
        self.discontinuity = discontinuity
    }

    init(channel: AudioChannel, rate: Int, packet: AudioPacket, discontinuity: Bool) {
        let ns = Int64((AVAudioTime.seconds(forHostTime: packet.hostTime) * 1e9).rounded())
        let delay = Int64(DispatchTime.now().uptimeNanoseconds) - ns
        self.init(
            channel: channel, sampleRate: rate, timeMS: Timestamp.now - delay / 1_000_000,
            monotonicNS: ns, samples: packet.mono, discontinuity: discontinuity)
    }
}

public enum AudioCaptureEvent: Sendable {
    case samples(PCMBlock)
    case systemIdle
    case routeChanged
    case unavailable
    case silent(Bool)
}

public protocol AudioCapturing: Sendable {
    func start(exclusions: CaptureExclusions) async throws -> AsyncStream<AudioCaptureEvent>
    func stop() async
}

/// The writer serializes file creation, close and publication for both channels.
/// Each compact segment is independently playable and bounds work lost on a crash.
public actor AudioChunkWriter {
    enum Encoding: String { case aac, pcm }
    private let encoding: Encoding
    private let store: DatabaseStore
    private var tracks = [AudioChannel: Track]()
    private let segmentSeconds: Int

    public init(store: DatabaseStore, segmentSeconds: Int = 60) {
        self.init(store: store, encoding: .aac, segmentSeconds: segmentSeconds)
    }

    /// PCM allows replay to exercise the file and timing path on hosts with no AAC codec.
    init(store: DatabaseStore, encoding: Encoding, segmentSeconds: Int = 60) {
        self.encoding = encoding
        self.store = store
        self.segmentSeconds = min(300, max(1, segmentSeconds))
    }

    /// Returns true when a sealed segment is available for the transcription worker.
    @discardableResult
    public func append(_ block: PCMBlock, meetingID: Int64?) throws -> Bool {
        guard store.thumbs != nil else { throw ArchiveError.denied }
        guard !block.samples.isEmpty, (8_000...192_000).contains(block.sampleRate),
            block.monotonicNS >= 0, block.samples.count <= Int(UInt32.max) / MemoryLayout<Float>.stride
        else { throw ArchiveError.invalid }
        var sealed = false
        if let track = tracks[block.channel] {
            let delta = block.monotonicNS - track.expectedNS
            let interrupted =
                block.discontinuity || track.rate != block.sampleRate
                || delta < -50_000_000 || delta > 50_000_000
            if interrupted || track.meeting != meetingID {
                sealed = try seal(block.channel)
                if interrupted {
                    try gap(
                        start: track.endMS, end: block.timeMS,
                        reason: block.discontinuity ? "audio_overrun" : "audio_discontinuity")
                }
            }
        }
        if tracks[block.channel] == nil {
            tracks[block.channel] = try open(block, meetingID: meetingID)
        }
        guard let track = tracks[block.channel] else { throw ArchiveError.unavailable }
        do {
            try track.append(block.samples)
        } catch {
            try? close(track)
            tracks.removeValue(forKey: block.channel)
            throw error
        }
        if track.frames >= Int64(track.rate * segmentSeconds) {
            return try seal(block.channel)
        }
        return sealed
    }

    @discardableResult
    public func seal(_ channel: AudioChannel? = nil) throws -> Bool {
        var closed = false
        var failure: (any Error)?
        for key in AudioChannel.allCases where channel == nil || key == channel {
            guard let track = tracks.removeValue(forKey: key) else { continue }
            do {
                try close(track)
                closed = true
            } catch { failure = error }
        }
        if let failure { throw failure }
        return closed
    }

    private func open(_ block: PCMBlock, meetingID: Int64?) throws -> Track {
        let path = UUID().uuidString + (encoding == .aac ? ".m4a" : ".caf")
        let url = try store.paths.mediaFile(path, audio: true)
        let id = try store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO audio_segments(meeting_id,channel,file_rel_path,codec,status,
                      sample_rate_hz,started_at_ms,monotonic_start_ns)
                    VALUES(?,?,?,?,'open',?,?,?)
                    """,
                arguments: [
                    meetingID, block.channel.rawValue, path, encoding.rawValue, block.sampleRate, block.timeMS,
                    block.monotonicNS,
                ])
            return db.lastInsertedRowID
        }
        do {
            let encodedRate = encoding == .aac ? min(block.sampleRate, 24_000) : block.sampleRate
            let bitrate = encodedRate >= 24_000 ? 24_000 : 16_000
            var settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: Double(encodedRate),
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: bitrate,
            ]
            if encoding == .pcm {
                guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(block.sampleRate), channels: 1)
                else { throw ArchiveError.invalid }
                settings = format.settings
            }
            let file = try AVAudioFile(
                forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return try Track(file: file, url: url, id: id, meeting: meetingID, first: block)
        } catch {
            try store.pool.write { db in
                try db.execute(sql: "DELETE FROM audio_segments WHERE id=? AND status='open'", arguments: [id])
            }
            if FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    private func close(_ track: Track) throws {
        track.file.close()
        let size =
            ((try? FileManager.default.attributesOfItem(atPath: track.url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        guard track.frames > 0 && size > 0 else { throw ArchiveError.damaged }
        let id = track.id
        let end = track.endMS
        try store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE audio_segments SET status='finalized',ended_at_ms=?,byte_size=? WHERE id=? AND status='open'
                    """, arguments: [end, size, id])
            guard db.changesCount == 1 else { throw ArchiveError.damaged }
        }
    }

    private func gap(start: Int64, end: Int64, reason: String) throws {
        try store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO capture_gaps(started_at_ms,ended_at_ms,pipeline,reason) VALUES(?,max(?,?),'audio',?)
                    """, arguments: [start, start, end, reason])
        }
    }

    private final class Track {
        let id: Int64
        let meeting: Int64?
        let file: AVAudioFile
        let url: URL
        let rate: Int
        let startNS: Int64
        let startMS: Int64
        let inputFormat: AVAudioFormat
        let converter: AVAudioConverter?
        // Track is isolated to the writer. Both calls consume the buffers synchronously,
        // and each new track gets fresh storage on a format, route or meeting transition.
        private var converterInput: AVAudioPCMBuffer?
        private var converterOutput: AVAudioPCMBuffer?
        var frames: Int64 = 0
        var expectedNS: Int64 { startNS + frames * 1_000_000_000 / Int64(rate) }
        var endMS: Int64 { startMS + frames * 1000 / Int64(rate) }

        init(file: AVAudioFile, url: URL, id: Int64, meeting: Int64?, first: PCMBlock) throws {
            self.file = file
            self.url = url
            self.id = id
            self.meeting = meeting
            rate = first.sampleRate
            startNS = first.monotonicNS
            startMS = first.timeMS
            guard let source = AVAudioFormat(standardFormatWithSampleRate: Double(first.sampleRate), channels: 1)
            else { throw ArchiveError.invalid }
            inputFormat = source
            if abs(file.processingFormat.sampleRate - source.sampleRate) > 1 {
                guard let resampler = AVAudioConverter(from: source, to: file.processingFormat) else {
                    throw ArchiveError.invalid
                }
                converter = resampler
            } else {
                converter = nil
            }
        }

        func append(_ samples: [Float]) throws {
            if let converter {
                let frames = AVAudioFrameCount(samples.count)
                if converterInput?.frameCapacity != frames {
                    converterInput = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: frames)
                }
                guard let input = converterInput, let channel = input.floatChannelData?[0] else {
                    throw ArchiveError.invalid
                }
                input.frameLength = frames
                samples.withUnsafeBufferPointer { source in
                    guard let base = source.baseAddress else { return }
                    channel.update(from: base, count: samples.count)
                }
                let ratio = file.processingFormat.sampleRate / inputFormat.sampleRate
                let capacity = max(1, AVAudioFrameCount((Double(samples.count) * ratio).rounded(.up)) + 64)
                if converterOutput?.frameCapacity != capacity {
                    converterOutput = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity)
                }
                guard let output = converterOutput else { throw ArchiveError.invalid }
                output.frameLength = 0
                var supplied = false
                var convertError: NSError?
                let status = converter.convert(to: output, error: &convertError) { _, outStatus in
                    if supplied {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    supplied = true
                    outStatus.pointee = .haveData
                    return input
                }
                if let convertError { throw convertError }
                guard status == .haveData || status == .inputRanDry || status == .endOfStream else {
                    throw ArchiveError.damaged
                }
                if output.frameLength > 0 { try file.write(from: output) }
            } else {
                let buffer = try AVReadOnlyAudioPCMBuffer(format: inputFormat, frameCapacity: samples.count) { list in
                    let bytes = samples.count * MemoryLayout<Float>.stride
                    // This initializer starts with an empty list (zero mDataByteSize).
                    // frameCapacity above reserves exactly samples.count mono floats.
                    guard list.pointee.mNumberBuffers == 1, let data = list.pointee.mBuffers.mData
                    else { throw ArchiveError.invalid }
                    samples.withUnsafeBytes { source in
                        data.copyMemory(from: source.baseAddress!, byteCount: bytes)
                    }
                    list.pointee.mBuffers.mDataByteSize = UInt32(bytes)
                }
                try file.write(from: buffer)
            }
            frames += Int64(samples.count)
        }
    }
}
