import CoreAudio
import Synchronization

/// One sample clock per packet. Convert Mach ticks to nanoseconds on the consumer.
public struct AudioPacket: Sendable {
    public let hostTime: UInt64
    public let mono: [Float]
    public let dropsBefore: UInt64
}

private struct PacketHeader {
    var hostTime: UInt64 = 0
    var frames: Int = 0
    var drops: UInt64 = 0
}

/// No reference-counted fields. Only the producer writes head and dropped,
/// only the consumer writes tail. Slot ownership crosses the release/acquire
/// pairs. A full ring drops the *new* packet, never overwriting a reader.
private struct AudioRingStorage: ~Copyable {
    let head = Atomic<UInt64>(0)
    let tail = Atomic<UInt64>(0)
    let dropped = Atomic<UInt64>(0)
    let mask: UInt64
    let framesPerSlot: Int
    let slots: UnsafeMutablePointer<PacketHeader>
    let samples: UnsafeMutablePointer<Float>

    init(capacity: Int, maxFrames: Int) {
        precondition(capacity > 1 && capacity.nonzeroBitCount == 1 && maxFrames > 0)
        mask = UInt64(capacity - 1)
        framesPerSlot = maxFrames
        slots = .allocate(capacity: capacity)
        slots.initialize(repeating: PacketHeader(), count: capacity)
        samples = .allocate(capacity: capacity * maxFrames)
        samples.initialize(repeating: 0, count: capacity * maxFrames)
    }

    deinit {
        samples.deallocate()
        slots.deallocate()
    }

    @inline(__always)
    func drop() {
        dropped.store(dropped.load(ordering: .relaxed) &+ 1, ordering: .relaxed)
    }

    // Float32 is checked when the device is configured. The tap-only aggregate
    // can deliver interleaved stereo or two mono planes. A nil plane is silence.
    @inline(__always)
    func write(_ list: UnsafePointer<AudioBufferList>, time: UInt64) {
        let position = head.load(ordering: .relaxed)
        guard position &- tail.load(ordering: .acquiring) <= mask else {
            drop()
            return
        }
        let count = Int(list.pointee.mNumberBuffers)
        guard count > 0 && count <= 32 else {
            drop()
            return
        }
        let offset = MemoryLayout<AudioBufferList>.size - MemoryLayout<AudioBuffer>.size
        let buffers = UnsafeRawPointer(list).advanced(by: offset).assumingMemoryBound(to: AudioBuffer.self)
        var channels = 0
        var frames = 0
        var i = 0
        while i < count {
            let block = buffers[i]
            let n = Int(block.mNumberChannels)
            guard n > 0 && n <= 32 else {
                drop()
                return
            }
            let stride = n &* MemoryLayout<Float>.stride
            let size = Int(block.mDataByteSize)
            let length = size / stride
            guard
                length > 0 && length <= framesPerSlot && length &* stride == size
                    && (i == 0 || length == frames)
            else {
                drop()
                return
            }
            frames = length
            channels &+= n
            i &+= 1
        }

        let index = Int(position & mask)
        let destination = samples.advanced(by: index &* framesPerSlot)
        var f = 0
        let scale = 1 / Float(channels)
        while f < frames {
            var sum: Float = 0
            var plane = 0
            while plane < count {
                let block = buffers[plane]
                if let base = block.mData {
                    let n = Int(block.mNumberChannels)
                    let input = base.assumingMemoryBound(to: Float.self).advanced(by: f &* n)
                    var channel = 0
                    while channel < n {
                        sum += input[channel]
                        channel &+= 1
                    }
                }
                plane &+= 1
            }
            destination[f] = sum * scale
            f &+= 1
        }
        slots[index] = PacketHeader(hostTime: time, frames: frames, drops: dropped.load(ordering: .relaxed))
        head.store(position &+ 1, ordering: .releasing)
    }

    func read() -> AudioPacket? {
        let position = tail.load(ordering: .relaxed)
        guard position != head.load(ordering: .acquiring) else { return nil }
        let index = Int(position & mask)
        let header = slots[index]
        let mono = Array(UnsafeBufferPointer(start: samples.advanced(by: index * framesPerSlot), count: header.frames))
        tail.store(position &+ 1, ordering: .releasing)
        return AudioPacket(hostTime: header.hostTime, mono: mono, dropsBefore: header.drops)
    }
}

// The device owner retains the buffer until IOProc destruction and drain completion.
// SAFETY: One producer and one reader exchange slots through atomic indices.
public final class LockFreeAudioRing: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<AudioRingStorage>

    public init(capacity: Int = 128, maxFrames: Int = 8192) {
        storage = .allocate(capacity: 1)
        storage.initialize(to: AudioRingStorage(capacity: capacity, maxFrames: maxFrames))
    }

    deinit {
        storage.deinitialize(count: 1)
        storage.deallocate()
    }

    var context: UnsafeMutableRawPointer { UnsafeMutableRawPointer(storage) }
    public var droppedPackets: UInt64 { storage.pointee.dropped.load(ordering: .relaxed) }
    public func pop() -> AudioPacket? { storage.pointee.read() }

    func push(_ buffers: UnsafePointer<AudioBufferList>, hostTime: UInt64) {
        storage.pointee.write(buffers, time: hostTime)
    }
}

// C entry point. No captured context, ARC, callbacks into the OS or allocation.
// Keep conversion, timebase mapping, diagnostics and all actor hops in the drain.
let systemTapIOProc: AudioDeviceIOProc = { _, now, input, stamp, _, _, context in
    if let context {
        let timestamp = stamp.pointee.mHostTime
        context.assumingMemoryBound(to: AudioRingStorage.self).pointee.write(
            input, time: timestamp == 0 ? now.pointee.mHostTime : timestamp)
    }
    return noErr
}
