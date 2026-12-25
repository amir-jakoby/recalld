import CoreAudio
import Foundation
import RecalldCore

public enum MeetingSignal: Sendable, Equatable {
    case idle
    case input(pid_t, bundle: String)
}

public protocol MeetingDetecting: Sendable {
    func start(exclusions: CaptureExclusions) async throws -> AsyncStream<MeetingSignal>
    func stop() async
}

struct InputProcess: Sendable {
    let pid: pid_t
    let bundle: String
    let running: Bool
}

/// HAL process metadata only. No capture device, audio engine, TCC request or
/// app allowlist. A running application can start or stop input without any
/// change to the process list, so each process also gets its own observation.
public actor MeetingDetector: MeetingDetecting {
    private var list: HALListener?
    private var inputs: [AudioObjectID: HALListener] = [:]
    private var stream: AsyncStream<MeetingSignal>.Continuation?
    private var exclusions = Set<String>()
    private var current: MeetingSignal?
    private var generation: UInt64 = 0
    private var retry: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?

    public init() {}

    public func start(exclusions: CaptureExclusions) throws -> AsyncStream<MeetingSignal> {
        guard list == nil else { throw AudioCaptureError.alreadyRunning }
        generation &+= 1
        let token = generation
        self.exclusions = exclusions.bundles
        list = try HALListener(HAL.system, kAudioHardwarePropertyProcessObjectList) { [weak self] in
            Task { await self?.refresh(token) }
        }
        let pair = AsyncStream<MeetingSignal>.makeStream(bufferingPolicy: .bufferingNewest(1))
        stream = pair.continuation
        refresh(token)
        // Core Audio does not always deliver `kAudioProcessPropertyIsRunningInput` callbacks for
        // already-running processes (e.g. Zoom starting a call later). Keep the two-second fallback
        // for dropped notifications and calls joined while muted.
        heartbeat = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                await self?.refresh(token)
            }
        }
        return pair.stream
    }

    public func stop() {
        generation &+= 1
        retry?.cancel()
        retry = nil
        heartbeat?.cancel()
        heartbeat = nil
        inputs.removeAll()
        list = nil
        current = nil
        stream?.finish()
        stream = nil
    }

    /// Always-on macOS system daemons (e.g. Hey Siri wake-word / Sound Recognition) and
    /// non-call helper processes that probe Core Audio input without being a live meeting.
    static let systemInputDaemons: Set<String> = [
        "com.apple.CoreSpeech",
        "com.apple.Siri",
        "com.apple.assistantd",
        "com.apple.accessibility.heard",
        "com.apple.audio.AudioComponentRegistrar",
        "com.apple.speech.speechsynthesisd",
        "notion.id.helper",
    ]

    static func active(
        _ processes: [InputProcess], excluding: Set<String>, ownPID: pid_t,
        previous: MeetingSignal?
    ) -> MeetingSignal {
        let candidates = processes.filter {
            $0.running && $0.pid > 0 && $0.pid != ownPID
                && !excluding.contains($0.bundle) && !systemInputDaemons.contains($0.bundle)
        }
        if let previous, case .input(let pid, _) = previous, candidates.contains(where: { $0.pid == pid }) {
            return previous
        }
        guard let selected = candidates.min(by: { $0.pid < $1.pid }) else { return .idle }
        return .input(selected.pid, bundle: selected.bundle)
    }

    private func refresh(_ token: UInt64) {
        guard generation == token, list != nil else { return }
        retry?.cancel()
        retry = nil
        guard let objects = try? HAL.processes() else {
            if current != .idle {
                stream?.yield(.idle)
                current = .idle
            }
            rescan(token)
            return
        }
        let present = Set(objects)
        inputs = inputs.filter { present.contains($0.key) }
        var processes: [InputProcess] = []
        var incomplete = false
        for id in objects {
            if inputs[id] == nil {
                inputs[id] = try? HALListener(id, kAudioProcessPropertyIsRunningInput) { [weak self] in
                    Task { await self?.refresh(token) }
                }
                if inputs[id] == nil { incomplete = true }
            }
            if HAL.knownIdle(id) { continue }
            guard let runningIn = try? HAL.read(id, kAudioProcessPropertyIsRunningInput, initial: UInt32(0)),
                let pid = try? HAL.read(id, kAudioProcessPropertyPID, initial: pid_t(-1))
            else {
                incomplete = true
                continue
            }
            let bundle = (try? HAL.bundleID(id)) ?? ""
            var running = runningIn != 0
            // Catch calls joined while muted (mic input off, remote call audio playing, live call window open).
            if !running, MacMeetingContextObserver.isSupportedCallApp(bundle),
                let runningOut = try? HAL.read(id, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)),
                runningOut != 0,
                MacMeetingContextObserver.hasOpenCallWindow(pid: pid, bundle: bundle)
            {
                running = true
            }
            if running {
                processes.append(InputProcess(pid: pid, bundle: bundle, running: true))
            }
        }
        let next = Self.active(processes, excluding: exclusions, ownPID: getpid(), previous: current)
        if next != current {
            stream?.yield(next)
            current = next
        }
        if incomplete { rescan(token) }
    }

    private func rescan(_ token: UInt64) {
        // Processes can exit between the list query and listener installation.
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            await self?.refresh(token)
        }
    }
}
