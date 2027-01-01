import Foundation
import GRDB
import RecalldCore
import RecalldMedia

struct AudioHealth: Sendable {
    var system = "not_configured"
    var mic = "not_configured"
    var silent = false
    var error: String?
    var meetingID: Int64?
    var meetingBundle: String?
    var meetingTitle: String?
    var meetingStartedAtMS: Int64?
    var activeSpeaker: String?
}

/// Meeting transitions run serially under the coordinator's lifecycle gate.
/// The audio drain stays independent of screen writes, OCR and permission UI.
actor MeetingRecorder {
    private let store: DatabaseStore
    private let clock: any CaptureEnvironment
    private let writer: AudioChunkWriter
    private let indexer: ArchiveIndexer
    private let system: any AudioCapturing
    private let microphone: any AudioCapturing
    private let contextObserver: any MeetingContextObserving
    private let graceWindow: Duration
    private let reopenWindow: Duration
    private let pollInterval: Duration
    private let gaps: CaptureGaps
    private var exclusions = CaptureExclusions()
    private var listeners: [AudioChannel: Task<Void, Never>] = [:]
    private var started: Set<AudioChannel> = []
    private var recording: Set<AudioChannel> = []
    private var meetingEpoch: UInt64 = 0
    private var indicator: AsyncStream<Bool>.Continuation?
    private var generation: [AudioChannel: UInt64] = [:]
    private var retryAfter: [AudioChannel: Int64] = [:]
    private(set) var health = AudioHealth()
    private var signal: MeetingSignal = .idle
    private var activeBundle: String?
    private var activePID: pid_t = 0
    private var pinnedCalendarUID: String?
    private var graceClose: Task<Void, Never>?
    private var contextPoller: Task<Void, Never>?
    private var recordedCalendarAttendees: Set<String> = []
    private var recordedParticipants: Set<String> = []
    private var lastAXSpeaker: (name: String, atMS: Int64)?
    private var manual = false
    private var active = false
    private var mode: MeetingLanguageMode = .auto
    private var rewindBuffer = LiveRewindBuffer(maxSeconds: 50)
    private var idleSinceNS: Int64?
    private var ambientSystemOpen = false
    private var ambientQuietSeconds: Double = 0

    init(
        store: DatabaseStore, clock: any CaptureEnvironment, writer: AudioChunkWriter,
        indexer: ArchiveIndexer, system: any AudioCapturing, microphone: any AudioCapturing,
        contextObserver: any MeetingContextObserving = NoMeetingContextObserver(),
        graceWindow: Duration = .zero, reopenWindow: Duration = .zero,
        pollInterval: Duration = .milliseconds(1500)
    ) {
        self.store = store
        self.clock = clock
        self.writer = writer
        self.indexer = indexer
        self.system = system
        self.microphone = microphone
        self.contextObserver = contextObserver
        self.graceWindow = graceWindow
        self.reopenWindow = reopenWindow
        self.pollInterval = pollInterval
        self.gaps = CaptureGaps(store: store)
    }

    /// One menu bar observer. A new subscriber immediately sees the current state.
    /// No meeting identity, audio levels or content leave the recorder.
    func recordingUpdates() -> AsyncStream<Bool> {
        indicator?.finish()
        let (stream, sink) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        indicator = sink
        sink.yield(!recording.isEmpty)
        return stream
    }

    private func endRecording(_ channel: AudioChannel? = nil) {
        guard !recording.isEmpty else { return }
        if let channel { recording.remove(channel) } else { recording.removeAll() }
        if recording.isEmpty { indicator?.yield(false) }
    }

    func start(exclusions: CaptureExclusions) async throws {
        guard !active else { return }
        active = true
        self.exclusions = exclusions
        listen(.system)
        try await updateMeeting()
    }

    func detect(_ next: MeetingSignal) async throws {
        guard active else { return }
        if case .input(_, let bundle) = next, exclusions.bundles.contains(bundle) { return }
        switch next {
        case .input(let pid, let bundle):
            graceClose?.cancel()
            graceClose = nil
            // Switching to a genuinely different call app closes the previous call.
            // Same bundle resuming (even after an audio route change or PID refresh) stays one call.
            if !manual, health.meetingID != nil, let existing = activeBundle, existing != bundle {
                try await closeMeeting()
            }
            activePID = pid
            activeBundle = bundle
            signal = next
            try await updateMeeting()
        case .idle:
            signal = .idle
            if manual { return }
            guard health.meetingID != nil else { return }
            if graceWindow > .zero {
                scheduleGraceClose()
            } else {
                try await closeMeeting()
            }
        }
    }

    func setManual(_ enabled: Bool) async throws {
        manual = enabled
        if enabled {
            graceClose?.cancel()
            graceClose = nil
        }
        try await updateMeeting()
    }

    func setMode(_ next: MeetingLanguageMode) throws {
        mode = next
        guard let id = health.meetingID else { return }
        try store.pool.write { db in
            try db.execute(sql: "UPDATE meetings SET language_mode=? WHERE id=?", arguments: [next.rawValue, id])
        }
    }

    /// Reattach after a failed route rebuild. Permission denials require a
    /// deliberate next start, never periodic authorization requests.
    func retryUnavailableDevices() {
        guard active else { return }
        for channel in AudioChannel.allCases where listeners[channel] == nil {
            if let deadline = retryAfter[channel], clock.monotonicNS >= deadline,
                channel == .system || health.meetingID != nil
            {
                listen(channel)
            }
        }
    }

    private func updateMeeting() async throws {
        guard active, manual || signal != .idle || graceClose != nil else {
            try await closeMeeting()
            return
        }
        if health.meetingID == nil {
            let source: String? = if case .input(_, let bundle) = signal { bundle } else { activeBundle }
            let now = clock.nowMS
            let mode = self.mode
            let reopenMS: Int64 =
                reopenWindow > .zero
                ? Int64(reopenWindow.components.seconds) * 1000
                    + Int64(reopenWindow.components.attoseconds / 1_000_000_000_000_000)
                : 0
            let opened: (id: Int64, startedAtMS: Int64, title: String?, calendarUID: String?) =
                try await store.pool.write { [paths = store.paths] db in
                    // Reopen an interrupted call (e.g. after screen lock, sleep, or crash) if the
                    // same call app resumes within the reopen window instead of splitting into two.
                    if reopenMS > 0, let source, !source.isEmpty,
                        let candidate = try Row.fetchOne(
                            db,
                            sql: """
                                SELECT id, started_at_ms, ended_at_ms, title, calendar_uid
                                FROM meetings
                                WHERE ended_at_ms IS NOT NULL
                                  AND end_reason = 'interrupted'
                                  AND source_bundle_id = ?
                                  AND ended_at_ms >= ?
                                  AND transcript_state = 'processing'
                                ORDER BY ended_at_ms DESC, id DESC LIMIT 1
                                """, arguments: [source, now - reopenMS])
                    {
                        let existingID: Int64 = candidate["id"]
                        try db.execute(
                            sql: "UPDATE meetings SET ended_at_ms = NULL, end_reason = NULL WHERE id = ?",
                            arguments: [existingID])
                        let rawTitle: String = candidate["title"] ?? ""
                        return (
                            existingID, candidate["started_at_ms"],
                            rawTitle.isEmpty ? nil : rawTitle, candidate["calendar_uid"]
                        )
                    }
                    // Finalize any older interrupted meeting superseded by a genuinely new call.
                    if let superseded = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT id, ended_at_ms FROM meetings
                            WHERE ended_at_ms IS NOT NULL AND end_reason = 'interrupted'
                              AND transcript_state = 'processing'
                            """) as [Row]?
                    {
                        for row in superseded {
                            if let oldID: Int64 = row["id"], let oldEnd: Int64 = row["ended_at_ms"] {
                                try MeetingEvents.emitEndedIfNeeded(db, paths: paths, meetingID: oldID, atMS: oldEnd)
                            }
                        }
                    }
                    try db.execute(
                        sql: """
                            INSERT INTO meetings(started_at_ms,source_bundle_id,language_mode) VALUES(?,?,?)
                            """, arguments: [now, source, mode.rawValue])
                    let newID = db.lastInsertedRowID
                    try MeetingEvents.recordStarted(db, paths: paths, meetingID: newID, atMS: now)
                    return (newID, now, nil, nil)
                }
            meetingEpoch &+= 1
            health.meetingID = opened.id
            await (system as? any MeetingAwareAudio)?.setMeetingActive(true)
            health.meetingBundle = source
            health.meetingStartedAtMS = opened.startedAtMS
            health.meetingTitle = opened.title
            health.activeSpeaker = nil
            pinnedCalendarUID = opened.calendarUID
            recordedCalendarAttendees.removeAll()
            recordedParticipants.removeAll()
            lastAXSpeaker = nil
            await seal(.system)
            startContextPolling(meetingID: opened.id)
        }
        if listeners[.mic] == nil { listen(.mic) }
    }

    private func scheduleGraceClose() {
        graceClose?.cancel()
        let window = graceWindow
        graceClose = Task { [weak self] in
            do { try await Task.sleep(for: window) } catch { return }
            await self?.finishGraceWindow()
        }
    }

    private func finishGraceWindow() async {
        graceClose = nil
        guard active, !manual, signal == .idle, let expectedMeetingID = health.meetingID else { return }
        // If a live meeting window is still open (e.g. user muted/switched headsets while
        // working on another screen), keep the exact same meeting open and re-check after grace.
        if activePID > 0, let bundle = activeBundle,
            let snap = await contextObserver.observe(pid: activePID, bundle: bundle, at: clock.nowMS)
        {
            // Re-verify actor state after suspension so an interleaved .input(), manual toggle,
            // call switch, or stop() is never clobbered by a stale observation.
            guard active, !manual, signal == .idle, health.meetingID == expectedMeetingID else { return }
            if snap.callWindowOpen {
                scheduleGraceClose()
                return
            }
        }
        guard active, !manual, signal == .idle, health.meetingID == expectedMeetingID else { return }
        try? await closeMeeting()
    }

    private func startContextPolling(meetingID: Int64) {
        contextPoller?.cancel()
        let interval = pollInterval
        contextPoller = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollMeetingContext(meetingID: meetingID)
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    private func pollMeetingContext(meetingID: Int64) async {
        guard active, health.meetingID == meetingID else { return }
        let bundle = activeBundle ?? health.meetingBundle ?? ""
        let pid = activePID
        let now = clock.nowMS
        let currentPinnedUID = pinnedCalendarUID
        guard
            let snap = await contextObserver.observe(
                pid: pid, bundle: bundle, at: now, pinnedCalendarUID: currentPinnedUID)
        else { return }
        guard active, health.meetingID == meetingID else { return }

        // Pin the first matched calendar event per meeting so a back-to-back event starting in
        // the final 5 minutes never overwrites the current call's title, UID, or attendees.
        let incomingUID = snap.calendarUID?.isEmpty == false ? snap.calendarUID : nil
        let isForeignCalendarEvent: Bool
        if let pinned = pinnedCalendarUID, let incomingUID, pinned != incomingUID {
            isForeignCalendarEvent = true
        } else {
            isForeignCalendarEvent = false
            if pinnedCalendarUID == nil, let incomingUID {
                pinnedCalendarUID = incomingUID
            }
        }

        if !isForeignCalendarEvent {
            let titleChanged = snap.title?.isEmpty == false && snap.title != health.meetingTitle
            let uidToPersist = (currentPinnedUID == nil) ? incomingUID : nil
            if titleChanged, let title = snap.title {
                health.meetingTitle = title
                try? await store.pool.write { db in
                    try db.execute(
                        sql: "UPDATE meetings SET title=?,calendar_uid=coalesce(calendar_uid,?) WHERE id=?",
                        arguments: [title, uidToPersist, meetingID])
                }
            } else if let uidToPersist {
                // Persist calendar_uid independently even when title already matched.
                try? await store.pool.write { db in
                    try db.execute(
                        sql: "UPDATE meetings SET calendar_uid=coalesce(calendar_uid,?) WHERE id=?",
                        arguments: [uidToPersist, meetingID])
                }
            }
        }
        if let speaker = snap.activeSpeaker {
            health.activeSpeaker = speaker
            let shouldRecord =
                lastAXSpeaker.map { $0.name != speaker || now - $0.atMS >= 1500 } ?? true
            if shouldRecord {
                lastAXSpeaker = (speaker, now)
                try? await store.pool.write { db in
                    try db.execute(
                        sql: """
                            INSERT INTO meeting_speaker_hints(meeting_id,observed_at_ms,speaker_name,source)
                            VALUES(?,?,?,'zoom_ax')
                            """, arguments: [meetingID, now, speaker])
                }
            }
        } else if let last = lastAXSpeaker, now - last.atMS >= 5000 {
            health.activeSpeaker = nil
        }

        if !isForeignCalendarEvent {
            let newAttendees = snap.calendarAttendeeDetails.filter {
                !recordedCalendarAttendees.contains("\($0.name)|\($0.email ?? "")")
            }
            if !newAttendees.isEmpty {
                for attendee in newAttendees {
                    recordedCalendarAttendees.insert("\(attendee.name)|\(attendee.email ?? "")")
                }
                try? await store.pool.write { db in
                    for attendee in newAttendees {
                        try db.execute(
                            sql: """
                                INSERT INTO meeting_speaker_hints(meeting_id,observed_at_ms,speaker_name,source)
                                VALUES(?,?,?,'calendar')
                                """, arguments: [meetingID, now, attendee.name])
                        try MeetingEvents.upsertParticipant(
                            db, meetingID: meetingID, displayName: attendee.name,
                            email: attendee.email, invited: true, inCall: false)
                    }
                }
            }
        }

        let newParticipants = snap.participants.filter { !recordedParticipants.contains($0) }
        if !newParticipants.isEmpty {
            recordedParticipants.formUnion(newParticipants)
            try? await store.pool.write { db in
                for participant in newParticipants {
                    try MeetingEvents.upsertParticipant(
                        db, meetingID: meetingID, displayName: participant,
                        email: nil, invited: false, inCall: true)
                }
            }
        }
    }

    private func closeMeeting(interrupted: Bool = false) async throws {
        graceClose?.cancel()
        graceClose = nil
        contextPoller?.cancel()
        contextPoller = nil
        guard let id = health.meetingID else { return }
        await finish(.mic)
        health.meetingID = nil
        meetingEpoch &+= 1
        endRecording()
        await (system as? any MeetingAwareAudio)?.setMeetingActive(false)
        health.meetingBundle = nil
        health.meetingTitle = nil
        health.meetingStartedAtMS = nil
        health.activeSpeaker = nil
        activeBundle = nil
        activePID = 0
        pinnedCalendarUID = nil
        recordedCalendarAttendees.removeAll()
        recordedParticipants.removeAll()
        lastAXSpeaker = nil
        let now = clock.nowMS
        await seal(.system)
        try await store.pool.write { [paths = store.paths] db in
            try db.execute(
                sql: """
                    UPDATE meetings SET ended_at_ms=max(started_at_ms,?,coalesce(
                        (SELECT max(ended_at_ms) FROM audio_segments WHERE meeting_id=?),0))
                    WHERE id=?
                    """, arguments: [now, id, id])
            let endedAtMS =
                try Int64.fetchOne(db, sql: "SELECT ended_at_ms FROM meetings WHERE id=?", arguments: [id]) ?? now
            try MeetingEvents.recordEnded(db, paths: paths, meetingID: id, atMS: endedAtMS, interrupted: interrupted)
        }
        await indexer.scheduleAudio()
    }

    private func listen(_ channel: AudioChannel) {
        retryAfter[channel] = nil
        let adapter = channel == .mic ? microphone : system
        generation[channel, default: 0] &+= 1
        let token = generation[channel, default: 0]
        // Authorization may suspend while an app is already recording video.
        // A cancelled start must not activate the mic after a meeting ends.
        listeners[channel] = Task { [weak self, exclusions] in
            do {
                try Task.checkCancellation()
                let stream = try await adapter.start(exclusions: exclusions)
                guard !Task.isCancelled, await self?.admit(channel, token: token) == true else {
                    await adapter.stop()
                    return
                }
                for await event in stream {
                    await self?.consume(event, from: channel, token: token)
                }
                await self?.failed(channel, token: token, denied: false)
            } catch {
                await self?.failed(channel, token: token, denied: (error as? AudioCaptureError) == .permission)
            }
        }
    }

    private func admit(_ channel: AudioChannel, token: UInt64) -> Bool {
        guard generation[channel] == token, listeners[channel] != nil else { return false }
        started.insert(channel)
        if health.error == channel.rawValue + "_unavailable" { health.error = nil }
        if channel == .system { health.system = "granted" } else { health.mic = "granted" }
        try? gaps.end("audio", channel.rawValue + "_unavailable", at: clock.nowMS)
        return true
    }

    private func consume(_ event: AudioCaptureEvent, from channel: AudioChannel, token: UInt64) async {
        guard generation[channel] == token else { return }
        let epoch = meetingEpoch
        do {
            switch event {
            case .samples(let block):
                guard channel == block.channel, channel != .mic || health.meetingID != nil else { return }
                if channel == .system {
                    advanceIdleRewind(until: block.monotonicNS)
                    idleSinceNS = nil
                    rewindBuffer.append(samples: block.samples, sampleRate: block.sampleRate)
                    if health.meetingID == nil {
                        let audible = block.samples.contains { $0 != 0 }
                        if audible {
                            ambientQuietSeconds = 0
                            ambientSystemOpen = true
                        } else if !ambientSystemOpen {
                            return
                        } else {
                            ambientQuietSeconds += Double(block.samples.count) / Double(max(1, block.sampleRate))
                            if ambientQuietSeconds >= 3.0 {
                                await seal(.system)
                                return
                            }
                        }
                    } else {
                        ambientSystemOpen = false
                        ambientQuietSeconds = 0
                    }
                }
                // A successful append means audio was accepted. Its Bool only
                // says whether a full segment is ready for transcription.
                let meeting = health.meetingID
                let sealed = try await writer.append(block, meetingID: meeting)
                if meeting != nil, active, epoch == meetingEpoch, generation[channel] == token,
                    started.contains(channel), !recording.contains(channel)
                {
                    recording.insert(channel)
                    if recording.count == 1 { indicator?.yield(true) }
                }
                if sealed { await indexer.scheduleAudio() }
                if health.error == "audio_write_failed" {
                    try gaps.end("audio", "audio_write_failed", at: clock.nowMS)
                    health.error = nil
                }
            case .systemIdle:
                guard channel == .system else { return }
                endRecording(channel)
                if idleSinceNS == nil { idleSinceNS = clock.monotonicNS }
                if health.meetingID == nil { await seal(.system) }
            case .silent(let silent):
                if channel == .system { health.silent = silent }
            case .routeChanged:
                endRecording(channel)
                await seal(channel)
                try gaps.mark("audio", "device_changed", at: clock.nowMS)
            case .unavailable:
                endRecording(channel)
                health.error = "audio_route_unavailable"
            }
        } catch {
            if epoch == meetingEpoch && generation[channel] == token { endRecording(channel) }
            health.error = "audio_write_failed"
            try? gaps.start("audio", "audio_write_failed", at: clock.nowMS)
        }
    }

    private func failed(_ channel: AudioChannel, token: UInt64, denied: Bool) async {
        guard generation[channel] == token && listeners[channel] != nil else { return }
        listeners[channel] = nil
        started.remove(channel)
        endRecording(channel)
        let state = denied ? "denied" : "not_configured"
        if channel == .mic {
            health.mic = state
        } else {
            health.system = state
            health.silent = false
        }
        health.error = channel.rawValue + "_unavailable"
        if !denied { retryAfter[channel] = clock.monotonicNS + 30_000_000_000 }
        try? gaps.start("audio", channel.rawValue + "_unavailable", at: clock.nowMS)
        await seal(channel)
    }

    private func seal(_ channel: AudioChannel) async {
        if channel == .system {
            ambientSystemOpen = false
            ambientQuietSeconds = 0
        }
        do {
            if try await writer.seal(channel) { await indexer.scheduleAudio() }
        } catch { health.error = "audio_seal_failed" }
    }

    private func finish(_ channel: AudioChannel) async {
        let listener = listeners.removeValue(forKey: channel)
        endRecording(channel)
        if started.remove(channel) != nil {
            // Finish the stream, then drain every already delivered packet.
            if channel == .mic { await microphone.stop() } else { await system.stop() }
            await listener?.value
        } else {
            listener?.cancel()
            await listener?.value
        }
        retryAfter[channel] = nil
        generation[channel, default: 0] &+= 1
        await seal(channel)
        try? gaps.end("audio", channel.rawValue + "_unavailable", at: clock.nowMS)
        if channel == .system { health.silent = false }
    }

    // Age the rolling window on demand while the tap is parked. Never write these zeros to AAC.
    private func advanceIdleRewind(until now: Int64) {
        guard let idleSinceNS, now > idleSinceNS else { return }
        let elapsed = min(now - idleSinceNS, 50_000_000_000)
        let rate = LiveRewindBuffer.targetRate
        let count = Int(elapsed * Int64(rate) / 1_000_000_000)
        rewindBuffer.append(samples: Array(repeating: 0, count: count), sampleRate: rate)
        self.idleSinceNS = now
    }

    func snapshotSystemRewind(seconds: Int = 45) -> (
        samples: [Float], mode: MeetingLanguageMode, speaker: String?
    ) {
        advanceIdleRewind(until: clock.monotonicNS)
        return (rewindBuffer.snapshot(lastSeconds: seconds), mode, health.activeSpeaker)
    }

    func stop(interrupted: Bool = false) async throws {
        active = false
        endRecording()
        signal = .idle
        await finish(.system)
        idleSinceNS = nil
        rewindBuffer.clear()
        try await closeMeeting(interrupted: interrupted)
        try gaps.end("audio", "audio_write_failed", at: clock.nowMS)
    }
}
