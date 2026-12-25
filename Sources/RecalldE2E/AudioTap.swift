import AVFoundation
import CoreAudio

/// Where the audio callback puts what it hears. Allocated before audio runs and read only
/// after it has stopped, so the callback and the reader never touch it at the same time.
private struct TapStore {
    var samples: UnsafeMutablePointer<Float32>
    var capacity: Int
    var count: Int
}

/// Runs on Core Audio's real-time thread: a C function that captures nothing and does one
/// bounded copy. No allocation, no lock, no Objective-C, no logging.
private let tapIOProc: AudioDeviceIOProc = { _, _, input, _, _, _, context in
    guard let context, input.pointee.mNumberBuffers > 0, let data = input.pointee.mBuffers.mData else { return noErr }
    let store = context.assumingMemoryBound(to: TapStore.self)
    let incoming = Int(input.pointee.mBuffers.mDataByteSize) / MemoryLayout<Float32>.size
    let take = min(incoming, store.pointee.capacity - store.pointee.count)
    if take > 0 {
        memcpy(store.pointee.samples + store.pointee.count, data, take * MemoryLayout<Float32>.size)
        store.pointee.count += take
    }
    return noErr
}

struct TapError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// One channel of what a single process played.
struct Recording: Sendable {
    let samples: [Float]
    let rate: Double

    /// Level of the whole recording. Minus infinity for digital silence.
    var decibels: Double {
        guard !samples.isEmpty else { return -.infinity }
        let mean = samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)
        return mean > 0 ? 10 * log10(mean) : -.infinity
    }

    /// Upward zero crossings per second, which for one steady tone is its pitch.
    var pitch: Double {
        guard samples.count > 1 else { return 0 }
        var crossings = 0
        for index in 1..<samples.count where samples[index - 1] < 0 && samples[index] >= 0 { crossings += 1 }
        return Double(crossings) * rate / Double(samples.count)
    }

    /// AAC in an MPEG-4 container, the form Recalld keeps its own audio in.
    func write(to file: URL) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
            let channel = buffer.floatChannelData?[0]
        else { throw TapError("no audio buffer for \(rate) Hz") }
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { channel.update(from: base, count: samples.count) }
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
        ]
        try AVAudioFile(forWriting: file, settings: settings).write(from: buffer)
    }
}

/// A Core Audio tap on one process, muted on the speakers while it is being read.
@MainActor
enum ProcessTap {
    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func check(_ status: OSStatus, _ step: String) throws {
        if status != noErr { throw TapError("\(step) failed with status \(status)") }
    }

    /// The Core Audio object of a process, or nil while it has not opened any audio yet.
    static func object(of pid: pid_t) -> AudioObjectID? {
        var where_ = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &where_, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    /// Records `seconds` of `process`. `reading` runs once the tap delivers audio. That is the
    /// moment from which macOS keeps the process off the speakers.
    static func record(_ process: AudioObjectID, seconds: Double, reading: () -> Void) async throws -> Recording {
        let description = CATapDescription(stereoMixdownOfProcesses: [process])
        description.name = "recalld-e2e"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap), "creating the process tap")
        defer { AudioHardwareDestroyProcessTap(tap) }

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var where_ = address(kAudioTapPropertyFormat)
        try check(AudioObjectGetPropertyData(tap, &where_, 0, nil, &size, &format), "reading the tap format")
        let float = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        guard format.mFormatID == kAudioFormatLinearPCM, float, format.mBitsPerChannel == 32, format.mSampleRate > 0
        else { throw TapError("the tap delivers a format this test does not read") }
        // Channels side by side in the first buffer, or one channel per buffer.
        let separate = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let channels = separate ? 1 : max(1, Int(format.mChannelsPerFrame))

        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "recalld-e2e tap", kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
            ],
        ]
        var device = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device), "creating the tap device")
        defer { AudioHardwareDestroyAggregateDevice(device) }

        // Room for twice what is asked, so the callback never has to decide anything.
        let capacity = Int(format.mSampleRate * (seconds + 2)) * channels * 2
        let samples = UnsafeMutablePointer<Float32>.allocate(capacity: capacity)
        let store = UnsafeMutablePointer<TapStore>.allocate(capacity: 1)
        store.initialize(to: TapStore(samples: samples, capacity: capacity, count: 0))
        defer {
            store.deallocate()
            samples.deallocate()
        }
        var callback: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcID(device, tapIOProc, store, &callback), "installing the audio callback")
        defer { if let callback { AudioDeviceDestroyIOProcID(device, callback) } }
        try check(AudioDeviceStart(device, callback), "starting the tap device")
        try? await Task.sleep(for: .milliseconds(300))
        reading()
        try? await Task.sleep(for: .seconds(seconds + 0.6))
        // Returns only when the callback can no longer run, so the store is safe to read below.
        try check(AudioDeviceStop(device, callback), "stopping the tap device")

        let heard = UnsafeBufferPointer(start: samples, count: store.pointee.count)
        let first = stride(from: 0, to: heard.count, by: channels).map { heard[$0] }
        // The last `seconds`: what came before is the quiet moment before the player began.
        return Recording(samples: Array(first.suffix(Int(format.mSampleRate * seconds))), rate: format.mSampleRate)
    }
}
