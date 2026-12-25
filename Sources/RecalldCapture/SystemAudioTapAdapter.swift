import CoreAudio
import Foundation
import RecalldCore
import Synchronization

public struct SystemAudioTapAdapter: MeetingAwareAudio {
    private static let verified = Mutex(false)
    public static var accessVerified: Bool { verified.withLock { $0 } }
    private let driver: AudioDeviceDriver

    public init() {
        driver = AudioDeviceDriver(channel: .system, makeObserver: { HALOutputObserver() }) { SystemTap() }
    }

    private init(driver: AudioDeviceDriver) {
        self.driver = driver
    }

    func setMeetingActive(_ active: Bool) async { await driver.setMeetingActive(active) }

    public func start(exclusions: CaptureExclusions) async throws -> AsyncStream<AudioCaptureEvent> {
        let stream = try await driver.start(exclusions: exclusions.bundles)
        Self.verified.withLock { $0 = true }
        return stream
    }

    public func stop() async { await driver.stop() }

    /// macOS asks for System Audio Recording when a tap first runs, and offers no other way to
    /// ask. This runs one for a moment. Nothing it hears is read or stored.
    @discardableResult
    public static func requestAccess() async -> Bool {
        let probe = SystemAudioTapAdapter(driver: AudioDeviceDriver(channel: .system) { SystemTap() })
        guard (try? await probe.start(exclusions: CaptureExclusions())) != nil else { return false }
        try? await Task.sleep(for: .milliseconds(250))
        await probe.stop()
        return true
    }
}

private final class SystemTap: PausableTap {
    let ring = LockFreeAudioRing()
    private(set) var rate = 0
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var listeners: [HALListener] = []
    private var started = false

    func open(excluding bundles: Set<String>, routeChanged: @escaping @Sendable () -> Void) throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "Recalld system audio"
        description.bundleIDs = bundles.sorted()
        description.isProcessRestoreEnabled = true
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try HAL.check(AudioHardwareCreateProcessTap(description, &tap))
        let format = try HAL.read(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
        guard format.mFormatID == kAudioFormatLinearPCM,
            format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32,
            (8_000...192_000).contains(format.mSampleRate)
        else { throw AudioCaptureError.unsupportedFormat }
        rate = Int(format.mSampleRate.rounded())

        // A tap-only device cannot expose an input channel from a duplex
        // output device (e.g. a USB headset) to the system track.
        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Recalld system mix",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]
        try HAL.check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate))
        try HAL.check(AudioDeviceCreateIOProcID(aggregate, systemTapIOProc, ring.context, &proc))
        guard proc != nil else { throw AudioCaptureError.unsupportedFormat }
        listeners.append(try HALListener(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, onChange: routeChanged))
        listeners.append(
            try HALListener(HAL.system, kAudioHardwarePropertyDefaultSystemOutputDevice, onChange: routeChanged))
        let output = try HAL.read(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioObjectID(0))
        listeners.append(try HALListener(output, kAudioDevicePropertyNominalSampleRate, onChange: routeChanged))
        listeners.append(try HALListener(aggregate, kAudioDevicePropertyNominalSampleRate, onChange: routeChanged))
        let sampleRate = try HAL.read(aggregate, kAudioDevicePropertyNominalSampleRate, initial: Float64(0))
        guard (8_000...192_000).contains(sampleRate) else { throw AudioCaptureError.unsupportedFormat }
        rate = Int(sampleRate.rounded())
        try setRunning(true)
    }

    func setRunning(_ running: Bool) throws {
        guard running != started else { return }
        guard let proc else { throw AudioCaptureError.unsupportedFormat }
        try HAL.check(running ? AudioDeviceStart(aggregate, proc) : AudioDeviceStop(aggregate, proc))
        started = running
    }

    /// Unwind every completed stage, including partial failures during open.
    func close() {
        if started, let proc { _ = AudioDeviceStop(aggregate, proc) }
        started = false
        while !listeners.isEmpty { listeners.removeLast() }
        var removed = true
        if let proc {
            removed = AudioDeviceDestroyIOProcID(aggregate, proc) == noErr
            self.proc = nil
        }
        if aggregate != kAudioObjectUnknown {
            if AudioHardwareDestroyAggregateDevice(aggregate) != noErr && !removed {
                // Both HAL removals failed. A callback may still have our raw
                // context. Quarantine this allocation until process exit.
                _ = Unmanaged.passRetained(ring)
            }
            aggregate = AudioObjectID(kAudioObjectUnknown)
        }
        if tap != kAudioObjectUnknown {
            _ = AudioHardwareDestroyProcessTap(tap)
            tap = AudioObjectID(kAudioObjectUnknown)
        }
    }

    deinit { close() }
}
