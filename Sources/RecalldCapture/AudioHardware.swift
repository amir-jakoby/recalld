import CoreAudio
import Foundation

enum AudioCaptureError: Error, Equatable {
    case hardware(OSStatus)
    case unsupportedFormat
    case permission
    case alreadyRunning
}

/// HAL property access is never called from the real-time thread.
enum HAL {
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

    static func read<T: BitwiseCopyable>(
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

    static func hasActiveSystemOutput() -> Bool {
        guard let list = try? processes() else { return false }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for id in list {
            if let pid = try? read(id, kAudioProcessPropertyPID, initial: pid_t(0)), pid == ownPID { continue }
            if let running = try? read(id, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)), running != 0 {
                return true
            }
        }
        return false
    }
    static func bundleID(_ object: AudioObjectID) throws -> String {
        var addr = address(kAudioProcessPropertyBundleID)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        try check(AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value))
        return value.map { $0.takeRetainedValue() as String } ?? ""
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

    /// Returns a value only on a transition. Quiet packets still reach the AAC writer.
    /// Only accumulates silence toward a permission warning when `activeOutput` is true
    /// (another process is actually outputting system audio).
    mutating func observe(_ mono: [Float], rate: Int, activeOutput: Bool = true) -> Bool? {
        guard !mono.isEmpty && rate > 0 else { return nil }
        guard activeOutput else {
            quietSeconds = 0
            if warning {
                warning = false
                return false
            }
            return nil
        }
        var energy: Double = 0
        for sample in mono { energy += Double(sample) * Double(sample) }
        let rms = sqrt(energy / Double(mono.count))
        quietSeconds = rms < 0.00001 ? quietSeconds + Double(mono.count) / Double(rate) : 0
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
    private var lastOutputProbe: ContinuousClock.Instant?
    private var cachedActiveOutput = false
    private var drops: UInt64 = 0
    private var overflow = false

    init(channel: AudioChannel, makeDevice: @escaping @Sendable () -> any AudioDeviceSession) {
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
        poll = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.drain()
                try? await Task.sleep(for: .milliseconds(100))
            }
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
        silence = SilenceDetector()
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
                let quiet = packet.mono.allSatisfy { abs($0) < 0.00001 }
                if quiet {
                    let now = ContinuousClock.now
                    if lastOutputProbe.map({ now - $0 >= .seconds(5) }) ?? true {
                        cachedActiveOutput = HAL.hasActiveSystemOutput()
                        lastOutputProbe = now
                    }
                }
                if let warning = silence.observe(
                    packet.mono, rate: device.rate, activeOutput: quiet ? cachedActiveOutput : true)
                {
                    emit(.silent(warning))
                }
            }
        }
    }

    private func remove() {
        generation &+= 1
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
        poll?.cancel()
        poll = nil
        remove()
        continuation?.finish()
        continuation = nil
    }
}
