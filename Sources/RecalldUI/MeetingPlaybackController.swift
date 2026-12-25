import AVFAudio
import Foundation
import QuartzCore

/// The player surface the controller drives. `AVAudioPlayer` in the app, a recorder in tests.
@MainActor
public protocol AudioTrackPlayer: AnyObject {
    var duration: TimeInterval { get }
    var currentTime: TimeInterval { get set }
    var isPlaying: Bool { get }
    var rate: Float { get set }
    /// Starts after `delay` seconds on the output device clock, so several tracks start together.
    func play(afterDelay delay: TimeInterval)
    func pause()
}

@MainActor
final class AVTrackPlayer: AudioTrackPlayer {
    private let player: AVAudioPlayer

    init(url: URL) throws {
        player = try AVAudioPlayer(contentsOf: url)
        // Rate changes only take effect when enabled before the player is prepared.
        player.enableRate = true
        player.volume = 1.0
        player.prepareToPlay()
    }

    var duration: TimeInterval { player.duration }
    var currentTime: TimeInterval {
        get { player.currentTime }
        set { player.currentTime = newValue }
    }
    var isPlaying: Bool { player.isPlaying }
    var rate: Float {
        get { player.rate }
        set { player.rate = newValue }
    }
    func play(afterDelay delay: TimeInterval) {
        if delay > 0 {
            if !player.play(atTime: player.deviceCurrentTime + delay) {
                player.play()
            }
        } else {
            player.play()
        }
    }
    func pause() { player.pause() }
}

/// Where one transcript word lives on each clock.
public struct SyncTarget: Sendable, Equatable {
    public let audioSegmentID: Int64?
    /// Offset into the audio file: `audio_offset_ms + start_ms`.
    public let fileOffsetMS: Int64
    /// Wall-clock instant. The frame to show is the last one captured at or before it.
    public let wallMS: Int64
}

/// Plays the separate mic and system files of one meeting against a single wall-clock
/// position. A host-time master clock owns the position. Each file is slaved to it and
/// corrected when it drifts, so a track that starts late or ends early never moves the others.
@MainActor
public final class MeetingPlaybackController {
    public static let rates: [Float] = [1, 1.25, 1.5, 2]
    public static let skipMS: Int64 = 10_000
    static let driftLimit: TimeInterval = 0.12

    public let meeting: MeetingDetail
    public private(set) var isPlaying = false
    public private(set) var rate: Float = 1
    public var onTick: ((Int64) -> Void)?
    public var onStateChange: (() -> Void)?

    private let makePlayer: @MainActor (URL) throws -> any AudioTrackPlayer
    private let now: @MainActor () -> TimeInterval
    private var players: [Int64: any AudioTrackPlayer] = [:]
    private var failed: Set<Int64> = []
    private var anchorWallMS: Double
    private var anchorHost: TimeInterval = 0
    private var timer: Timer?

    public init(
        meeting: MeetingDetail,
        makePlayer: (@MainActor (URL) throws -> any AudioTrackPlayer)? = nil,
        now: @escaping @MainActor () -> TimeInterval = { CACurrentMediaTime() }
    ) {
        self.meeting = meeting
        self.makePlayer = makePlayer ?? { try AVTrackPlayer(url: $0) }
        self.now = now
        anchorWallMS = Double(meeting.startMS)
    }

    /// Current wall-clock position inside the meeting.
    public var positionMS: Int64 {
        let live = isPlaying ? anchorWallMS + (now() - anchorHost) * Double(rate) * 1000 : anchorWallMS
        return min(meeting.endMS, max(meeting.startMS, Int64(live.rounded())))
    }

    public var hasAudio: Bool { meeting.tracks.contains { $0.file != nil } }

    /// True if at least one active audio player is currently playing (or scheduled) at `positionMS`.
    public var hasPlayableTrackAtCurrentPosition: Bool {
        players.values.contains { $0.isPlaying }
    }

    // MARK: Word timings

    /// Unpacks `word_timings_blob`: 16-byte records of four little-endian `UInt32` values,
    /// `[utf8_start, utf8_len, start_ms, end_ms]`. Records that do not address whole scalars of
    /// `text`, or that end before they start, are dropped. A trailing partial record is ignored.
    public nonisolated static func decodeWordTimings(_ blob: Data, text: String) -> [WordTiming] {
        var words: [WordTiming] = []
        blob.withUnsafeBytes { bytes in
            for offset in stride(from: 0, through: bytes.count - 16, by: 16) {
                func field(_ index: Int) -> Int {
                    Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 4 * index, as: UInt32.self)))
                }
                let word = WordTiming(
                    utf8Start: field(0), utf8Length: field(1), startMS: Int64(field(2)), endMS: Int64(field(3)))
                guard word.utf8Length > 0, word.endMS >= word.startMS, text.utf8Slice(word.utf8Range) != nil
                else { continue }
                words.append(word)
            }
        }
        return words
    }

    /// The inverse of `decodeWordTimings`, for fixtures.
    public nonisolated static func encodeWordTimings(_ words: [WordTiming]) -> Data {
        var blob = Data(capacity: words.count * 16)
        for word in words {
            for field in [word.utf8Start, word.utf8Length, Int(word.startMS), Int(word.endMS)] {
                withUnsafeBytes(of: UInt32(clamping: field).littleEndian) { blob.append(contentsOf: $0) }
            }
        }
        return blob
    }

    public nonisolated static func syncTarget(chunk: TranscriptChunk, word: WordTiming) -> SyncTarget {
        SyncTarget(
            audioSegmentID: chunk.audioSegmentID, fileOffsetMS: chunk.audioOffsetMS + word.startMS,
            wallMS: chunk.startMS + word.startMS)
    }

    /// The word spoken at a wall-clock instant, for the transcript highlight.
    public func word(at wallMS: Int64) -> (chunk: Int, word: Int)? {
        for (index, chunk) in meeting.chunks.enumerated() where chunk.startMS <= wallMS && wallMS <= chunk.endMS {
            let local = wallMS - chunk.startMS
            if let word = chunk.words.lastIndex(where: { $0.startMS <= local }) { return (index, word) }
        }
        return nil
    }

    // MARK: Transport

    public func play() {
        guard !isPlaying else { return }
        if positionMS >= meeting.endMS { anchorWallMS = Double(meeting.startMS) }
        // A short lead lets every in-range file start on the same device tick. The files are
        // seated where the clock will be at that tick, not where it is now.
        let lead = 0.03
        anchorHost = now() + lead
        isPlaying = true
        reconcile(at: anchorWallMS, lead: lead)
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        onStateChange?()
    }

    public func pause() {
        guard isPlaying else { return }
        anchorWallMS = Double(positionMS)
        isPlaying = false
        timer?.invalidate()
        timer = nil
        for player in players.values where player.isPlaying { player.pause() }
        onStateChange?()
    }

    public func toggle() { isPlaying ? pause() : play() }

    public func seek(toWallMS wallMS: Int64) {
        anchorWallMS = Double(min(meeting.endMS, max(meeting.startMS, wallMS)))
        anchorHost = now()
        if isPlaying {
            for player in players.values where player.isPlaying { player.pause() }
            reconcile(at: Double(positionMS), lead: 0)
        }
        onTick?(positionMS)
    }

    @discardableResult
    public func seek(to word: WordTiming, in chunk: TranscriptChunk) -> SyncTarget {
        let target = Self.syncTarget(chunk: chunk, word: word)
        seek(toWallMS: target.wallMS)
        return target
    }

    public func skip(byMS delta: Int64) { seek(toWallMS: positionMS + delta) }

    public func setRate(_ value: Float) {
        guard Self.rates.contains(value), value != rate else { return }
        anchorWallMS = Double(positionMS)
        anchorHost = now()
        rate = value
        for player in players.values { player.rate = value }
        onStateChange?()
    }

    /// Advances the master clock. The app calls it from a 30 Hz timer; tests call it directly.
    public func tick() {
        guard isPlaying else { return }
        let position = positionMS
        if position >= meeting.endMS {
            pause()
            anchorWallMS = Double(meeting.endMS)
        } else {
            reconcile(at: Double(position), lead: 0)
        }
        onTick?(position)
    }

    public func stop() {
        pause()
        players.removeAll()
        failed.removeAll()
    }

    /// Starts, stops or re-seats each file so it matches the master position.
    private func reconcile(at position: Double, lead: TimeInterval) {
        for track in meeting.tracks {
            guard let file = track.file, !failed.contains(track.id) else { continue }
            let offset = max(0, (position - Double(track.startMS)) / 1000)
            let inside = position >= Double(track.startMS) && position < Double(track.endMS)
            guard inside else {
                if let player = players[track.id], player.isPlaying { player.pause() }
                continue
            }
            // Players are created on first use, so opening a transcript never touches audio hardware.
            let player: any AudioTrackPlayer
            if let existing = players[track.id] {
                player = existing
            } else {
                do { player = try makePlayer(file) } catch {
                    failed.insert(track.id)
                    continue
                }
                players[track.id] = player
            }
            guard offset < player.duration else {
                if player.isPlaying { player.pause() }
                continue
            }
            if !player.isPlaying {
                player.rate = rate
                player.currentTime = offset
                player.play(afterDelay: lead)
            } else if abs(player.currentTime - offset) > Self.driftLimit {
                player.currentTime = offset
            }
        }
    }
}
