import AVFAudio
import AVFoundation
import CoreAudio
import Foundation
import RecalldCore

/// The coordinator calls start only for an external active input or a manual
/// recording. Constructing this adapter never opens the input or requests TCC.
public struct MicCaptureAdapter: AudioCapturing {
    private let driver = AudioDeviceDriver(channel: .mic) { MicDevice() }
    public init() {}

    public func start(exclusions: CaptureExclusions) async throws -> AsyncStream<AudioCaptureEvent> {
        try Task.checkCancellation()
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            // The OS dialog can outlive the meeting. End our wait on task
            // cancellation without trying to dismiss or answer the dialog.
            let (answers, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.yield(granted)
                continuation.finish()
            }
            var iterator = answers.makeAsyncIterator()
            let answer = await iterator.next()
            try Task.checkCancellation()
            guard answer == true else { throw AudioCaptureError.permission }
        default: throw AudioCaptureError.permission
        }
        try Task.checkCancellation()
        return try await driver.start(exclusions: exclusions.bundles)
    }

    public func stop() async { await driver.stop() }
}

private final class MicDevice: AudioDeviceSession {
    let ring = LockFreeAudioRing(capacity: 64, maxFrames: 16_384)
    private let engine = AVAudioEngine()
    private(set) var rate = 0
    private var installed = false
    private var listeners: [HALListener] = []

    func open(excluding bundles: Set<String>, routeChanged: @escaping @Sendable () -> Void) throws {
        listeners.append(try HALListener(HAL.system, kAudioHardwarePropertyDefaultInputDevice, onChange: routeChanged))
        let device = try HAL.read(HAL.system, kAudioHardwarePropertyDefaultInputDevice, initial: AudioObjectID(0))
        listeners.append(try HALListener(device, kAudioDevicePropertyNominalSampleRate, onChange: routeChanged))
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.commonFormat == .pcmFormatFloat32, format.channelCount > 0,
            (8_000...192_000).contains(format.sampleRate)
        else { throw AudioCaptureError.unsupportedFormat }
        rate = Int(format.sampleRate.rounded())
        try input.installAudioTap(onBus: 0, bufferSize: 2048, format: format) { [ring] pcm, stamp in
            pcm.withUnsafeAudioBufferList { buffers in
                ring.push(buffers, hostTime: stamp.isHostTimeValid ? stamp.hostTime : mach_absolute_time())
            }
        }
        installed = true
        engine.prepare()
        try engine.start()
    }

    func close() {
        if installed {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            installed = false
        }
        while !listeners.isEmpty { listeners.removeLast() }
    }

    deinit { close() }
}
