import CoreAudio
import Testing

@testable import RecalldCapture

struct AudioRingTests {
    private static func send(_ ring: LockFreeAudioRing, sequence: Int) -> Bool {
        var samples: (Float, Float, Float, Float) = (Float(sequence), Float(sequence + 2), -1, 1)
        let drops = ring.droppedPackets
        withUnsafeMutableBytes(of: &samples) { bytes in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            var stamp = AudioTimeStamp()
            stamp.mHostTime = UInt64(sequence)
            var now = AudioTimeStamp()
            var output = AudioBufferList()
            var outputTime = AudioTimeStamp()
            _ = systemTapIOProc(0, &now, &list, &stamp, &output, &outputTime, ring.context)
        }
        return drops == ring.droppedPackets
    }

    @Test func boundedDropAndClock() throws {
        let ring = LockFreeAudioRing(capacity: 2, maxFrames: 2)
        #expect(Self.send(ring, sequence: 1))
        #expect(Self.send(ring, sequence: 2))
        #expect(!Self.send(ring, sequence: 3))
        #expect(ring.pop()?.hostTime == 1)
        #expect(Self.send(ring, sequence: 4))
        #expect(ring.pop()?.mono == [3, 0])
        let packet = try #require(ring.pop())
        #expect(packet.dropsBefore == 1)
        #expect(packet.hostTime == 4)
        #expect(ring.pop() == nil)
    }

    @Test func rejectsOversizedBuffersAndAcceptsSilentPlanes() {
        let ring = LockFreeAudioRing(capacity: 8, maxFrames: 4)
        var list = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: 20, mData: nil))
        ring.push(&list, hostTime: 800)
        #expect(ring.droppedPackets == 1)
        list.mBuffers.mDataByteSize = 16
        ring.push(&list, hostTime: 801)
        #expect(ring.pop()?.mono == [0, 0, 0, 0])
    }

    @Test(.timeLimit(.minutes(1))) func concurrentProducerAndConsumer() async {
        let ring = LockFreeAudioRing(capacity: 16, maxFrames: 8)
        let count = 100_000
        let producer = Task.detached {
            for i in 1...count {
                while !Self.send(ring, sequence: i) { await Task.yield() }
            }
        }
        var errors = 0
        var previousDrops: UInt64 = 0
        for i in 1...count {
            var packet = ring.pop()
            while packet == nil {
                await Task.yield()
                packet = ring.pop()
            }
            guard let packet else { continue }
            if packet.hostTime != UInt64(i) || packet.mono != [Float(i + 1), 0]
                || packet.dropsBefore < previousDrops
            {
                errors += 1
            }
            previousDrops = packet.dropsBefore
        }
        await producer.value
        #expect(errors == 0)
        #expect(ring.pop() == nil)
        #expect(ring.droppedPackets == previousDrops)
    }
}
