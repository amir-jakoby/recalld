import CoreGraphics
import CoreVideo
import Foundation
import RecalldCore
import RecalldMedia
import Synchronization

public struct CapturedFrame: Sendable {
    public var frame: Frame
    public let displayID: CGDirectDisplayID
    public let pid: pid_t
    public let pixels: CVReadOnlyPixelBuffer
    public let dirtyRects: [CGRect]
    public let hebrewKeyboard: Bool
    /// Only the filtered display stream supplies an identity. Never persisted.
    var visionStream: UUID?

    public init(
        frame: Frame, displayID: CGDirectDisplayID = 0, pid: pid_t = 0,
        pixels: CVReadOnlyPixelBuffer, dirtyRects: [CGRect] = [], hebrewKeyboard: Bool = false
    ) {
        self.frame = frame
        self.displayID = displayID
        self.pid = pid
        self.pixels = pixels
        self.dirtyRects = dirtyRects
        self.hebrewKeyboard = hebrewKeyboard
    }
}

/// SwiftUI/AppKit can fetch the live edge synchronously, without hopping to the
/// capture actor or decoding the active movie. The stream adapter copies into
/// independently owned planes before insertion. Never retain SCK's surface pool.
public final class LiveFrameRing: Sendable {
    public struct Snapshot: Sendable {
        public let id: Int64
        public let captured: CapturedFrame
        let vision = LiveVisionSlot()
        public var pixels: CVReadOnlyPixelBuffer { captured.pixels }
        public var frame: Frame { captured.frame }
    }

    private struct State {
        var slots: [Snapshot?]
        var next = 0
    }
    private let state: Mutex<State>
    public let capacity: Int

    public init(capacity: Int = 3) {
        self.capacity = max(1, capacity)
        state = Mutex(State(slots: Array(repeating: nil, count: self.capacity)))
    }

    public var latest: Snapshot? {
        state.withLock { $0.slots[($0.next + capacity - 1) % capacity] }
    }

    public func snapshot(id: Int64) -> Snapshot? {
        state.withLock { state in state.slots.first { $0?.id == id } ?? nil }
    }

    public var newestFirst: [Snapshot] {
        state.withLock { state in
            (1...capacity).compactMap { state.slots[(state.next + capacity - $0) % capacity] }
        }
    }

    func insert(_ captured: CapturedFrame, id: Int64) {
        state.withLock {
            $0.slots[$0.next]?.vision.retire()
            $0.slots[$0.next] = Snapshot(id: id, captured: captured)
            $0.next = ($0.next + 1) % capacity
        }
    }

    func discard(in range: Range<Int64>) {
        state.withLock { state in
            // A deletion must also cut the chain between surviving neighbours.
            for item in state.slots { item?.vision.retire() }
            let kept = (1...capacity).reversed().compactMap {
                state.slots[(state.next + capacity - $0) % capacity]
            }.filter { !range.contains($0.frame.timeMS) }
            var next = State(slots: Array(repeating: nil, count: capacity))
            for item in kept {
                next.slots[next.next] = Snapshot(id: item.id, captured: item.captured)
                next.next = (next.next + 1) % capacity
            }
            state = next
        }
    }

    func retireVision() {
        state.withLock { state in
            for item in state.slots { item?.vision.retire() }
        }
    }

    func clear() {
        state.withLock {
            for item in $0.slots { item?.vision.retire() }
            $0 = State(slots: Array(repeating: nil, count: capacity))
        }
    }
}

extension CVReadOnlyPixelBuffer {
    /// Never retain an SCStream pool slot, and avoid pinning GPU/IOSurface memory in the
    /// ring. Plain pageable `.memory` planes feed VideoToolbox, Vision and Rivok without
    /// starving other Metal apps under memory pressure.
    func ownedCopy() throws -> CVReadOnlyPixelBuffer {
        var attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: pixelFormatType, size: size,
            compatibility: [],
            attachments: attachments.copy())
        attributes.backing = .memory
        var target = try CVMutablePixelBuffer(attributes)
        try accessUnsafeRawPlaneBytes { source in
            try target.accessUnsafeMutableRawPlaneBytes { destination in
                guard source.count == destination.count, !source.isEmpty else { throw ArchiveError.invalid }
                for (input, output) in zip(source, destination) {
                    let src = input.properties
                    let dst = output.properties
                    guard src.size == dst.size, let from = input.bytes.baseAddress, let to = output.bytes.baseAddress,
                        src.bytesPerRow * src.size.height <= input.bytes.count,
                        dst.bytesPerRow * dst.size.height <= output.bytes.count
                    else { throw ArchiveError.invalid }
                    let width = min(src.bytesPerRow, dst.bytesPerRow)
                    for row in 0..<src.size.height {
                        to.advanced(by: row * dst.bytesPerRow).copyMemory(
                            from: from.advanced(by: row * src.bytesPerRow), byteCount: width)
                    }
                }
            }
        }
        return CVReadOnlyPixelBuffer(target)
    }

    /// A matching luma sample grid alone can miss small glyphs and color-only changes.
    /// Compare the owned planes in place, including chroma, before skipping RGB conversion.
    func sameImage(as other: CVReadOnlyPixelBuffer) -> Bool {
        if self === other { return true }
        guard size == other.size, pixelFormatType == other.pixelFormatType else { return false }
        let sameMetadata = withUnsafeBuffer { lhs in
            other.withUnsafeBuffer { rhs in
                for mode in [CVAttachmentMode.shouldPropagate, .shouldNotPropagate] {
                    switch (CVBufferCopyAttachments(lhs, mode), CVBufferCopyAttachments(rhs, mode)) {
                    case (nil, nil): continue
                    case let (a?, b?) where CFEqual(a, b): continue
                    default: return false
                    }
                }
                return true
            }
        }
        guard sameMetadata else { return false }
        return accessUnsafeRawPlaneBytes { lhs in
            other.accessUnsafeRawPlaneBytes { rhs in
                guard !lhs.isEmpty, lhs.count == rhs.count else { return false }
                for (a, b) in zip(lhs, rhs) {
                    guard a.properties.bytesPerRow == b.properties.bytesPerRow, a.bytes.count == b.bytes.count,
                        let left = a.bytes.baseAddress, let right = b.bytes.baseAddress,
                        memcmp(left, right, a.bytes.count) == 0
                    else { return false }
                }
                return true
            }
        }
    }
}
