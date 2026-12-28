import Darwin
import Dispatch
import Foundation
import GRDB
import RecalldCore
import Synchronization

enum WatchExit: Error {
    case timedOut
    case brokenPipe
}

/// Strictly read-only local event streamer (`recalld watch`) powered by `$RECALLD_HOME/meetings.signal`
/// + `DispatchSourceFileSystemObject` with zero steady-state SQLite polling.
enum MeetingWatcher {
    struct Config: Sendable {
        let paths: RecalldPaths
        let scope: Scope
        let after: String
        let events: [String]?
        let minSpeechMS: Int64?
        let once: Bool
        let timeoutSeconds: TimeInterval?
        let syntheticMeetingID: Int64?
    }

    static func parseDurationSeconds(_ raw: String) throws -> TimeInterval {
        guard let last = raw.last,
            let multiplier: Double = ["s": 1, "m": 60, "h": 3600, "d": 86400][String(last)],
            let count = Double(raw.dropLast()), count > 0, count.isFinite
        else { throw ArchiveError.invalid }
        return count * multiplier
    }

    static func exitCode(for error: any Error) -> Int32 {
        if let watch = error as? WatchExit {
            return switch watch {
            case .timedOut: 124
            case .brokenPipe: 0
            }
        }
        guard let archive = error as? ArchiveError else { return 1 }
        return switch archive {
        case .invalid: 2
        case .expired: 3
        case .denied: 4
        case .unavailable: 75
        default: 1
        }
    }

    static func run(_ config: Config) async throws {
        // Ignore SIGPIPE so downstream pipelines closing early terminate cleanly without crash.
        _ = signal(SIGPIPE, SIG_IGN)

        if let meetingID = config.syntheticMeetingID {
            try emitSyntheticMeetingEvent(paths: config.paths, scope: config.scope, meetingID: meetingID)
            return
        }

        var service = try SearchService(store: DatabaseStore(config.paths), scope: config.scope)

        // Arm the signal watcher BEFORE draining initial events so no event committed between
        // bootstrap/drain and waiting can ever be missed.
        let wakeStream = SignalWakeStream(paths: config.paths)
        defer { wakeStream.stop() }

        var checkpoint = try resolveInitialCheckpoint(service: &service, config: config)

        let deadline = config.timeoutSeconds.map { Date.now.addingTimeInterval($0) }
        var timerTask: Task<Void, Never>?
        if let timeoutSeconds = config.timeoutSeconds {
            timerTask = Task {
                let ns = UInt64(max(1, (timeoutSeconds * 1_000_000_000).rounded()))
                try? await Task.sleep(nanoseconds: ns)
                wakeStream.finishTimedOut()
            }
        }
        defer { timerTask?.cancel() }

        // Initial drain before suspending on wake events.
        if try drain(service: &service, config: config, checkpoint: &checkpoint) {
            return
        }

        for await reason in wakeStream.stream {
            switch reason {
            case .signal:
                if try drain(service: &service, config: config, checkpoint: &checkpoint) {
                    return
                }
            case .timeout:
                throw WatchExit.timedOut
            case .terminated:
                return
            }
            if let deadline, Date.now >= deadline {
                throw WatchExit.timedOut
            }
        }
    }

    /// A long-lived macOS SQLite reader can lose its vnode between wakeups. Retry only
    /// the read of the same page, before any output, with the original scope and checkpoint.
    static func readEvents(
        _ service: inout SearchService, _ read: (SearchService) throws -> Object
    ) throws -> Object {
        do {
            return try read(service)
        } catch let error as DatabaseError where error.extendedResultCode == .SQLITE_IOERR_VNODE {
            let paths = service.store.paths
            let scope = service.scope
            try? service.store.pool.close()
            service = try SearchService(store: DatabaseStore(paths), scope: scope)
            return try read(service)
        }
    }

    private static func resolveInitialCheckpoint(service: inout SearchService, config: Config) throws -> String {
        if config.after == "now" {
            var args: Object = ["after": .string("now"), "limit": .int(1)]
            if let events = config.events { args["events"] = .array(events.map(JSON.string)) }
            if let minSpeechMS = config.minSpeechMS { args["min_speech_ms"] = .int(minSpeechMS) }
            let bootstrap = try readEvents(&service) { try $0.call(.meetingEvents, args) }
            guard let token = bootstrap["checkpoint"]?.string else { throw ArchiveError.unavailable }
            return token
        }
        return config.after
    }

    /// Drains all committed matching events after `checkpoint`, writing one NDJSON line per item.
    /// Returns `true` when `--once` has been satisfied and the watcher should exit cleanly.
    private static func drain(service: inout SearchService, config: Config, checkpoint: inout String) throws -> Bool {
        while true {
            var args: Object = ["after": .string(checkpoint), "limit": .int(100)]
            if let events = config.events { args["events"] = .array(events.map(JSON.string)) }
            if let minSpeechMS = config.minSpeechMS { args["min_speech_ms"] = .int(minSpeechMS) }
            let response = try readEvents(&service) { try $0.call(.meetingEvents, args) }
            let items = response["items"]?.array ?? []
            for item in items {
                guard let obj = item.object else { continue }
                try writeNDJSONLine(obj)
                if let itemCheckpoint = obj["checkpoint"]?.string {
                    checkpoint = itemCheckpoint
                }
                if config.once {
                    return true
                }
            }
            if let nextCheckpoint = response["checkpoint"]?.string {
                checkpoint = nextCheckpoint
            }
            if response["truncated"] != .bool(true) || items.isEmpty {
                return false
            }
        }
    }

    /// Emits a single synthetic `transcript_ready` test payload for an existing historical meeting
    /// (zero writes to `recalld.db`) so developers can test follow-up hooks in one command:
    /// `recalld watch --meeting 42 --json | ./my-followup-hook`
    private static func emitSyntheticMeetingEvent(paths: RecalldPaths, scope: Scope, meetingID: Int64) throws {
        let store = try DatabaseStore(paths)
        let payload: Object = try store.pool.read { db in
            guard let m = try Row.fetchOne(db, sql: "SELECT * FROM meetings WHERE id = ?", arguments: [meetingID])
            else { throw ArchiveError.missing }
            let startMS: Int64 = m["started_at_ms"]
            let bundle: String? = m["source_bundle_id"]
            if let since = scope.since, startMS < since { throw ArchiveError.denied }
            if let apps = scope.apps, !apps.contains(bundle ?? "") { throw ArchiveError.denied }
            let hasV10 = (try? db.tableExists("meeting_events")) ?? false
            let endMS: Int64? = m["ended_at_ms"]
            let durationMS: Int64? = endMS.map { max(0, $0 - startMS) }
            let chunkCount =
                try Int64.fetchOne(
                    db, sql: "SELECT count(*) FROM transcript_chunks WHERE meeting_id = ? AND is_final = 1",
                    arguments: [meetingID]) ?? 0
            let storedRevision: Int64 = hasV10 ? ((m["transcript_revision"] as Int64?) ?? 0) : 0
            let speechMS: Int64
            if hasV10, let savedSpeech: Int64 = m["speech_ms"], savedSpeech > 0 {
                speechMS = savedSpeech
            } else {
                let spans = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT started_at_ms, ended_at_ms FROM transcript_chunks
                        WHERE meeting_id = ? AND is_final = 1
                        """, arguments: [meetingID])
                speechMS = MeetingEvents.computeSpeechMS(
                    spans.map { ($0["started_at_ms"] as Int64, $0["ended_at_ms"] as Int64) })
            }
            let failedAudio =
                try Int.fetchOne(
                    db, sql: "SELECT count(*) FROM audio_segments WHERE meeting_id = ? AND asr_status = 'failed'",
                    arguments: [meetingID]) ?? 0
            let quality = failedAudio > 0 ? "partial" : "complete"
            let interrupted: Bool = hasV10 ? ((m["end_reason"] as String?) == "interrupted") : false
            return [
                "seq": .int(0),
                "event": .string(MeetingEventKind.transcriptReady.rawValue),
                "meeting_id": .int(meetingID),
                // Preserve positive event keys for consumers. Only positive stored revisions can be pinned.
                "revision": .int(max(1, storedRevision)),
                "transcript_revision": .int(storedRevision),
                "at_iso": .string(Timestamp.iso(endMS ?? Timestamp.now)),
                "duration_ms": durationMS.map(JSON.int) ?? .null,
                "speech_ms": .int(speechMS),
                "chunk_count": .int(chunkCount),
                "quality": .string(quality),
                "interrupted": .bool(interrupted),
                "meeting_url": .string(MeetingDeepLink.meetingURL(id: meetingID)),
                "synthetic": .bool(true),
            ]
        }
        try writeNDJSONLine(payload)
    }

    private static func writeNDJSONLine(_ obj: Object) throws {
        let data = try encoded(obj) + Data([10])
        let bytes = Array(data)
        var writtenTotal = 0
        while writtenTotal < bytes.count {
            // SAFETY: `withUnsafeBytes` borrows the byte array synchronously for `Darwin.write`.
            let n = bytes.withUnsafeBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return 0 }
                return unsafe Darwin.write(STDOUT_FILENO, base.advanced(by: writtenTotal), bytes.count - writtenTotal)
            }
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EPIPE { throw WatchExit.brokenPipe }
                throw ArchiveError.unavailable
            }
            writtenTotal += n
        }
    }
}

private enum WakeReason: Sendable {
    case signal
    case timeout
    case terminated
}

/// Watches `$RECALLD_HOME/meetings.signal` (falling back to `$RECALLD_HOME` directory watch until
/// the signal file is created) and coalesces wakes cleanly onto an `AsyncStream`.
private final class SignalWakeStream: Sendable {
    private struct State {
        var fileSource: (any DispatchSourceFileSystemObject)?
        var dirSource: (any DispatchSourceFileSystemObject)?
        var sigIntSource: (any DispatchSourceSignal)?
        var sigTermSource: (any DispatchSourceSignal)?
        var stopped = false
    }

    private let paths: RecalldPaths
    private let queue = DispatchQueue(label: "recalld.watch.signal", qos: .utility)
    private let state = Mutex(State())
    private let continuation: AsyncStream<WakeReason>.Continuation
    let stream: AsyncStream<WakeReason>

    init(paths: RecalldPaths) {
        self.paths = paths
        let pair = AsyncStream<WakeReason>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.stream = pair.stream
        self.continuation = pair.continuation
        installSignalHandlers()
        armWatch()
    }

    func finishTimedOut() {
        continuation.yield(.timeout)
        stop()
    }

    func stop() {
        let toCancel:
            (
                (any DispatchSourceFileSystemObject)?, (any DispatchSourceFileSystemObject)?,
                (any DispatchSourceSignal)?, (any DispatchSourceSignal)?
            ) = state.withLock { s in
                guard !s.stopped else { return (nil, nil, nil, nil) }
                s.stopped = true
                let out = (s.fileSource, s.dirSource, s.sigIntSource, s.sigTermSource)
                s.fileSource = nil
                s.dirSource = nil
                s.sigIntSource = nil
                s.sigTermSource = nil
                return out
            }
        toCancel.0?.cancel()
        toCancel.1?.cancel()
        toCancel.2?.cancel()
        toCancel.3?.cancel()
        continuation.finish()
    }

    private func installSignalHandlers() {
        _ = signal(SIGINT, SIG_IGN)
        _ = signal(SIGTERM, SIG_IGN)
        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
        intSrc.setEventHandler { [weak self] in
            self?.continuation.yield(.terminated)
            self?.stop()
        }
        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        termSrc.setEventHandler { [weak self] in
            self?.continuation.yield(.terminated)
            self?.stop()
        }
        state.withLock {
            $0.sigIntSource = intSrc
            $0.sigTermSource = termSrc
        }
        intSrc.resume()
        termSrc.resume()
    }

    private func armWatch() {
        queue.async { [weak self] in
            self?.attachFileOrDirectory()
        }
    }

    private func attachFileOrDirectory() {
        let stopped = state.withLock { $0.stopped }
        guard !stopped else { return }

        // SAFETY: `open` borrows the path synchronously with O_EVTONLY for kqueue monitoring.
        let fileFD = unsafe open(paths.meetingSignal.path, O_EVTONLY | O_NOFOLLOW)
        if fileFD >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fileFD,
                eventMask: [.write, .extend, .attrib, .rename, .delete],
                queue: queue)
            source.setEventHandler { [weak self, weak source] in
                guard let self, let source else { return }
                let flags = source.data
                self.continuation.yield(.signal)
                if flags.contains(.delete) || flags.contains(.rename) {
                    self.rearmFileWatch()
                }
            }
            source.setCancelHandler {
                _ = close(fileFD)
            }
            let oldDir: (any DispatchSourceFileSystemObject)? = state.withLock { s in
                guard !s.stopped else { return nil }
                s.fileSource?.cancel()
                s.fileSource = source
                let d = s.dirSource
                s.dirSource = nil
                return d
            }
            oldDir?.cancel()
            source.resume()
            return
        }

        // Signal file does not exist yet: watch `$RECALLD_HOME` directory for its creation.
        // SAFETY: `open` borrows the path synchronously with O_EVTONLY for kqueue monitoring.
        let dirFD = unsafe open(paths.home.path, O_EVTONLY)
        guard dirFD >= 0 else { return }
        let dirSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: dirFD, eventMask: [.write, .extend, .rename], queue: queue)
        dirSource.setEventHandler { [weak self] in
            guard let self else { return }
            self.continuation.yield(.signal)
            self.attachFileOrDirectory()
        }
        dirSource.setCancelHandler {
            _ = close(dirFD)
        }
        let installed: Bool = state.withLock { s in
            guard !s.stopped else { return false }
            s.dirSource?.cancel()
            s.dirSource = dirSource
            return true
        }
        if installed {
            dirSource.resume()
        } else {
            dirSource.cancel()
        }
    }

    private func rearmFileWatch() {
        let old = state.withLock { s -> (any DispatchSourceFileSystemObject)? in
            let prev = s.fileSource
            s.fileSource = nil
            return prev
        }
        old?.cancel()
        attachFileOrDirectory()
    }
}
