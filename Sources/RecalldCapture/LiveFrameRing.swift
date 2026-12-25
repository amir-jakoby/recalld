import CoreGraphics
import CoreVideo
import Foundation
import RecalldCore
import Synchronization

public struct CapturedFrame: Sendable {
    public var frame: Frame
    public let displayID: CGDirectDisplayID
    public let pid: pid_t
    public let pixels: CVReadOnlyPixelBuffer
    public let dirtyRects: [CGRect]
    public let hebrewKeyboard: Bool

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
            $0.slots[$0.next] = Snapshot(id: id, captured: captured)
            $0.next = ($0.next + 1) % capacity
        }
    }

    func clear() {
        state.withLock { $0 = State(slots: Array(repeating: nil, count: capacity)) }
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
}
