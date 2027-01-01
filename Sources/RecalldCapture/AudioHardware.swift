import CoreAudio
import Foundation

enum AudioCaptureError: Error, Equatable {
    case hardware(OSStatus)
    case unsupportedFormat
    case permission
    case alreadyRunning
}

/// Core Audio writes C values. An inferred Swift Optional can be one byte larger
/// than its payload, even when the caller immediately unwraps it with try?.
protocol HALPropertyValue {}
extension Int32: HALPropertyValue {}
extension UInt32: HALPropertyValue {}
extension Float64: HALPropertyValue {}
extension AudioStreamBasicDescription: HALPropertyValue {}

protocol AudioProcessReading {
    static func read<T: HALPropertyValue & BitwiseCopyable>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, initial: T
    ) throws -> T
    static func bundleID(_ object: AudioObjectID) throws -> String
}

extension AudioProcessReading {
    static func processID(_ id: AudioObjectID) throws -> pid_t {
        try read(id, kAudioProcessPropertyPID, initial: pid_t(-1))
    }

    /// A stopped client cannot have active input or output. If the query races a process
    /// transition or is unsupported, fall through to the original per-stream checks.
    static func knownIdle(_ id: AudioObjectID) -> Bool {
        (try? read(id, kAudioProcessPropertyIsRunning, initial: UInt32(0))) == 0
    }
}

/// HAL property access is never called from the real-time thread.
enum HAL: AudioProcessReading {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func check(_ status: OSStatus) throws {
        if status == kAudioDevicePermissionsError { throw AudioCaptureError.permission }
        if status != noErr { throw AudioCaptureError.hardware(status) }
    }

    static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    static func read<T: HALPropertyValue & BitwiseCopyable>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        initial: T
    ) throws -> T {
        var address = address(selector)
        var size = UInt32(MemoryLayout<T>.size)
        var result = initial
        try check(AudioObjectGetPropertyData(object, &address, 0, nil, &size, &result))
        guard size == MemoryLayout<T>.size else { throw AudioCaptureError.unsupportedFormat }
        return result
    }

    static func processes() throws -> [AudioObjectID] {
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size))
        let capacity = Int(size) / MemoryLayout<AudioObjectID>.stride
        if capacity == 0 { return [] }
        return try [AudioObjectID](unsafeUninitializedCapacity: capacity) { buffer, initialized in
            try check(AudioObjectGetPropertyData(system, &address, 0, nil, &size, buffer.baseAddress!))
            initialized = Int(size) / MemoryLayout<AudioObjectID>.stride
        }
    }

    static func bundleID(_ object: AudioObjectID) throws -> String {
        var addr = address(kAudioProcessPropertyBundleID)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        try check(AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value))
        return value.map { $0.takeRetainedValue() as String } ?? ""
    }

    /// Checks whether the macOS default output device is muted so silence while the user muted
    /// their speakers is never misreported as a missing System Audio Recording permission.
    static func isDefaultOutputMuted() -> Bool {
        guard
            let device = try? read(
                system, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioObjectID(kAudioObjectUnknown)),
            device != kAudioObjectUnknown
        else { return false }
        for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1] {
            var muteAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element)
            if AudioObjectHasProperty(device, &muteAddr) {
                var muted: UInt32 = 0
                var size = UInt32(MemoryLayout<UInt32>.size)
                if AudioObjectGetPropertyData(device, &muteAddr, 0, nil, &size, &muted) == noErr, muted != 0 {
                    return true
                }
            }
        }
        return false
    }
}

/// Keep the exact block and dispatch queue until the observation is removed.
final class HALListener {
    private static let queue = DispatchQueue(label: "recalld.audio.properties", qos: .utility)
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let block: AudioObjectPropertyListenerBlock

    init(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        onChange: @escaping @Sendable () -> Void
    ) throws {
        self.object = object
        self.address = HAL.address(selector)
        self.block = { _, _ in onChange() }
        try HAL.check(AudioObjectAddPropertyListenerBlock(object, &address, Self.queue, block))
    }

    deinit { _ = AudioObjectRemovePropertyListenerBlock(object, &address, Self.queue, block) }
}

protocol AudioDeviceSession: AnyObject {
    var ring: LockFreeAudioRing { get }
    var rate: Int { get }
    func open(excluding bundles: Set<String>, routeChanged: @escaping @Sendable () -> Void) throws
    func close()
}

struct SilenceDetector {
    private var quietSeconds: Double = 0
    private(set) var warning = false
    /// Set once any non-zero audio sample flows through the tap. System Audio TCC denial delivers
    /// permanent digital zeros from byte 0; once real audio has been heard, later silence while
    /// a browser or Electron app holds an open output stream is normal muted/paused audio.
    private(set) var heardSignal = false

    /// Clears transient silence counters across tap park/resume or route rebuilds while keeping
    /// proof that System Audio permission has already delivered real audio in this session.
    mutating func resetForPark() {
        quietSeconds = 0
        warning = false
    }

    /// Returns a value only on a transition. Meeting packets still reach the AAC writer.
    /// Only accumulates silence toward a permission warning when `activeOutput` is true,
    /// the tap has never observed real audio, and macOS default output is not muted.
    mutating func observe(
        _ mono: [Float], rate: Int, activeOutput: Bool = true, isSystemMuted: () -> Bool = { false }
    ) -> Bool? {
        guard !mono.isEmpty && rate > 0 else { return nil }
        var energy: Double = 0
        for sample in mono { energy += Double(sample) * Double(sample) }
        let rms = sqrt(energy / Double(mono.count))
        if rms >= 0.00001 {
            heardSignal = true
            quietSeconds = 0
            if warning {
                warning = false
                return false
            }
            return nil
        }
        guard activeOutput && !heardSignal else {
            quietSeconds = 0
            if warning {
                warning = false
                return false
            }
            return nil
        }
        quietSeconds += Double(mono.count) / Double(rate)
        if quietSeconds >= 10 && isSystemMuted() {
            quietSeconds = 0
            if warning {
                warning = false
                return false
            }
            return nil
        }
        let next = quietSeconds >= 10
        guard next != warning else { return nil }
        warning = next
        return next
    }
}

/// Serial owner of one device graph. HAL callbacks only schedule an actor
/// message. A callback from a previous route cannot resurrect a stopped graph.
actor AudioDeviceDriver {
    private let channel: AudioChannel
    private let makeDevice: @Sendable () -> any AudioDeviceSession
    private var device: (any AudioDeviceSession)?
    private var continuation: AsyncStream<AudioCaptureEvent>.Continuation?
    private var poll: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var exclusions = Set<String>()
    private var silence = SilenceDetector()
    private let makeObserver: (@Sendable () -> any OutputObserving)?
    private var observer: (any OutputObserving)?
    private var outputActive: Bool?
    private var outputRetry: ContinuousClock.Instant?
    private var meetingActive = false
    private var cooldown: Task<Void, Never>?
    private var lastSignal: ContinuousClock.Instant?
    private let quietDelay: Duration
    private let initialDelay: Duration
    private var drops: UInt64 = 0
    private var overflow = false

    init(
        channel: AudioChannel, makeObserver: (@Sendable () -> any OutputObserving)? = nil,
        quietDelay: Duration = .seconds(15), initialDelay: Duration = .milliseconds(250),
        makeDevice: @escaping @Sendable () -> any AudioDeviceSession
    ) {
        self.makeObserver = makeObserver
        self.quietDelay = quietDelay
        self.initialDelay = initialDelay
        self.channel = channel
        self.makeDevice = makeDevice
    }

    func start(exclusions: Set<String>) throws -> AsyncStream<AudioCaptureEvent> {
        guard device == nil else { throw AudioCaptureError.alreadyRunning }
        self.exclusions = exclusions
        let (stream, continuation) = AsyncStream<AudioCaptureEvent>.makeStream(bufferingPolicy: .bufferingNewest(256))
        self.continuation = continuation
        do { try install() } catch {
            self.continuation = nil
            continuation.finish()
            throw error
        }
        return stream
    }

    private func install() throws {
        generation &+= 1
        let token = generation
        let next = makeDevice()
        do {
            try next.open(excluding: exclusions) { [weak self] in
                Task { await self?.rebuild(token: token) }
            }
        } catch {
            next.close()
            throw error
        }
        device = next
        drops = 0
        overflow = false
        silence.resetForPark()
        lastSignal = nil
        observer = makeObserver?()
        startPolling()
        updateDemand(token, initial: true)
    }

    private func startPolling() {
        let token = generation
        poll = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self, await self.pollOnce(token) else { return }
                do { try await Task.sleep(for: .milliseconds(15)) } catch { return }
            }
        }
    }

    private func pollOnce(_ token: UInt64) -> Bool {
        guard generation == token, poll != nil else { return false }
        drain()
        if let outputRetry, ContinuousClock.now >= outputRetry { updateDemand(token) }
        return true
    }

    func setMeetingActive(_ active: Bool) {
        meetingActive = active
        updateDemand(generation)
    }

    private func readOutput(_ token: UInt64) -> Bool? {
        guard let observer else { return nil }
        let active = try? observer.refresh { [weak self] change in
            Task(priority: .userInitiated) { await self?.updateDemand(token, changed: change) }
        }
        // A failed subscription may never provide another edge. Retry on the already-running
        // drain until the inventory is complete. Only a reliable quiet reading permits parking.
        if active == nil || !observer.monitoringComplete {
            outputRetry = .now + .seconds(2)
            return active == true ? true : nil
        }
        outputRetry = nil
        return active
    }

    private func updateDemand(_ token: UInt64, initial: Bool = false, changed: OutputChange? = nil) {
        guard generation == token, observer != nil, let tap = device as? any PausableTap else { return }
        // An output edge or meeting wakes the prepared graph before an inventory scan.
        // Unrelated HAL client launches alone should not wake the tap.
        if poll == nil && (meetingActive || changed == .output), !resume(tap, token: token) { return }
        outputActive = readOutput(token)
        if meetingActive || outputActive != false {
            cooldown?.cancel()
            cooldown = nil
            if poll == nil { _ = resume(tap, token: token) }
            return
        }
        guard poll != nil, cooldown == nil else { return }
        // An initial start still exercises the real authorization path. Later pauses wait for
        // the tail of an output session, including the recorder's ambient AAC silence tail.
        let delay = initial ? initialDelay : quietDelay
        cooldown = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.parkIfQuiet(token)
        }
    }

    private func resume(_ tap: any PausableTap, token: UInt64) -> Bool {
        do {
            try tap.setRunning(true)
            startPolling()
            return true
        } catch {
            rebuild(token: token)
            return false
        }
    }

    private func parkIfQuiet(_ token: UInt64) {
        guard generation == token, !Task.isCancelled, !meetingActive,
            let tap = device as? any PausableTap
        else { return }
        cooldown = nil
        outputActive = readOutput(token)
        guard outputActive == false else { return }
        drain()
        if let lastSignal, ContinuousClock.now - lastSignal < quietDelay {
            updateDemand(token)
            return
        }
        do { try tap.setRunning(false) } catch { return }
        poll?.cancel()
        poll = nil
        drain()
        if silence.warning { emit(.silent(false)) }
        silence.resetForPark()
        emit(.systemIdle)
    }

    private func emit(_ event: AudioCaptureEvent) {
        if case .dropped = continuation?.yield(event) { overflow = true }
    }

    private func drain() {
        guard let device else { return }
        while let packet = device.ring.pop() {
            let discontinuity = overflow || drops != packet.dropsBefore
            overflow = false
            drops = packet.dropsBefore
            let block = PCMBlock(channel: channel, rate: device.rate, packet: packet, discontinuity: discontinuity)
            emit(.samples(block))
            if channel == .system {
                if outputActive == false, packet.mono.contains(where: { $0 != 0 }) {
                    lastSignal = .now
                }
                if let warning = silence.observe(
                    packet.mono, rate: device.rate, activeOutput: outputActive == true,
                    isSystemMuted: { HAL.isDefaultOutputMuted() })
                {
                    emit(.silent(warning))
                }
            }
        }
    }

    private func remove() {
        generation &+= 1
        cooldown?.cancel()
        cooldown = nil
        poll?.cancel()
        poll = nil
        observer = nil
        outputRetry = nil
        device?.close()
        drain()
        if silence.warning { emit(.silent(false)) }
        device = nil
    }

    private func rebuild(token: UInt64) {
        guard generation == token && device != nil else { return }
        remove()
        emit(.routeChanged)
        do { try install() } catch {
            emit(.unavailable)
            stop()
        }
    }

    func stop() {
        remove()
        silence = SilenceDetector()
        continuation?.finish()
        continuation = nil
    }
}
