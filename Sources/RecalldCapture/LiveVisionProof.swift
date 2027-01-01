import CoreVideo
import Foundation
import RecalldMedia

extension LiveFrameRing {
    /// Only consider consecutive live slots that demonstrably share the same
    /// capture context. No history outside the ring, even on A → B → A.
    func visionReuse(for live: Snapshot, segmentID: Int64, chunkID: Int64, hints: OCRHints) -> LiveVisionReuse? {
        let current = live.captured
        guard hints.source == .liveRing, current.visionStream != nil, current.pid > 0, current.displayID != 0,
            current.frame.window > 0, !current.frame.bundle.isEmpty, segmentID > 0, chunkID > 0,
            NV12LocalityProof.isEligibleMemory420v(current.pixels)
        else { return nil }
        let key = LiveVisionReuse.Key(segmentID: segmentID, chunkID: chunkID, hints: hints)
        let height = live.pixels.size.height
        let candidates = newestFirst
        guard let index = candidates.firstIndex(where: { $0.vision === live.vision }) else { return nil }
        var result = LiveVisionReuse(key: key, target: live.vision, sourceHeight: height)
        var compared = false
        for prior in candidates.dropFirst(index + 1).prefix(2) {
            guard prior.id < live.id, current.sharesVisionContext(with: prior.captured),
                let available = prior.vision.available(for: key)
            else { break }
            if !available { continue }
            if !compared {
                compared = true
                guard let changed = live.pixels.visionChangedRows(from: prior.pixels) else { break }
                // A broad change can still be a return to the older slot. Keep
                // exact results for that case, without building a word table.
                result = LiveVisionReuse(
                    key: key, target: live.vision, sourceHeight: height,
                    source: changed.count <= height / 2 ? prior.vision : nil, changedRows: changed)
                if changed.isEmpty { break }
            } else if live.pixels.sameImage(as: prior.pixels) {
                return LiveVisionReuse(
                    key: key, target: live.vision, sourceHeight: height, source: prior.vision, changedRows: 0..<0)
            }
        }
        return result
    }
}

extension CapturedFrame {
    fileprivate func sharesVisionContext(with previous: CapturedFrame) -> Bool {
        let a = frame
        let b = previous.frame
        let age = a.monotonicNS.subtractingReportingOverflow(b.monotonicNS)
        return !age.overflow && (1...8_000_000_000).contains(age.partialValue)
            && visionStream == previous.visionStream && displayID == previous.displayID && pid == previous.pid
            && a.display.scale == b.display.scale && a.display.uuid == b.display.uuid
            && a.display.width == b.display.width && a.display.height == b.display.height
            && a.bundle == b.bundle && a.window == b.window && hebrewKeyboard == previous.hebrewKeyboard
            && a.title.utf8.elementsEqual(b.title.utf8) && a.url.utf8.elementsEqual(b.url.utf8)
    }
}

extension CVReadOnlyPixelBuffer {
    /// Find the outermost changed rows in both planes. Every pixel in each
    /// retained band must match. ScreenCaptureKit dirty rectangles are hints only.
    func visionChangedRows(from previous: CVReadOnlyPixelBuffer) -> Range<Int>? {
        guard NV12LocalityProof.sameFormatAndAttachments(self, previous),
            NV12LocalityProof.isEligibleMemory420v(self), NV12LocalityProof.isEligibleMemory420v(previous)
        else { return nil }
        let height = size.height
        let width = size.width
        return accessUnsafeRawPlaneBytes { current in
            previous.accessUnsafeRawPlaneBytes { old in
                var first = height
                var end = 0
                for plane in 0..<2 {
                    let a = current[plane]
                    let b = old[plane]
                    guard let left = a.bytes.baseAddress, let right = b.bytes.baseAddress else { return nil }
                    let scale = plane + 1
                    let strideA = a.properties.bytesPerRow
                    let strideB = b.properties.bytesPerRow
                    var top = 0
                    var bottom = height / scale
                    while top < bottom, memcmp(left + top * strideA, right + top * strideB, width) == 0 {
                        top += 1
                    }
                    if top == bottom { continue }
                    while bottom > top + 1,
                        memcmp(left + (bottom - 1) * strideA, right + (bottom - 1) * strideB, width) == 0
                    {
                        bottom -= 1
                    }
                    first = min(first, top * scale)
                    end = max(end, bottom * scale)
                    // Reject partial reuse as soon as a plane rules it out.
                    // Scrolling need not scan an unchanged chroma plane.
                    if end - first > height / 2 { return 0..<height }
                }
                return first < end ? first..<end : 0..<0
            }
        }
    }
}
