import CoreGraphics
import CoreVideo
import Foundation

/// Ultra-fast 64×40 grayscale luma grid sampled directly from VideoToolbox NV12 Plane 0
/// (or a CGImage) in ~5 microseconds — zero 31 MB RGBA CGImage conversion for duplicate frames!
/// Supports morphological cluster-filtered deduplication, video-call text-edge stability checks,
/// and compact Dirty-Tile ROI bounding-box extraction for incremental OCR.
public struct LumaGrid: Sendable, Equatable {
    public static let width = 64
    public static let height = 40
    public let pixels: [UInt8]
    public let sourceWidth: Int
    public let sourceHeight: Int

    /// Samples directly from Plane 0 (8-bit Y luma) of a bi-planar YUV `CVPixelBuffer`,
    /// trimming the top 4% macOS menu bar strip so clock ticks never trigger false changes.
    public init?(pixelBuffer: CVReadOnlyPixelBuffer) {
        let result: ([UInt8], Int, Int)? = pixelBuffer.withUnsafeBuffer { pb in
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            guard w >= Self.width, h >= Self.height else { return nil }
            let status = CVPixelBufferLockBaseAddress(pb, .readOnly)
            guard status == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

            let planeCount = CVPixelBufferGetPlaneCount(pb)
            let topTrim = max(0, h / 25)
            let usableH = max(1, h - topTrim)
            var out = [UInt8](repeating: 0, count: Self.width * Self.height)

            if planeCount >= 1, let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
                let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                for gy in 0..<Self.height {
                    let sy = topTrim + (gy * usableH) / Self.height
                    let row = ptr.advanced(by: sy * stride)
                    let dstRow = gy * Self.width
                    for gx in 0..<Self.width {
                        let sx = (gx * w) / Self.width
                        out[dstRow + gx] = row[sx]
                    }
                }
                return (out, w, h)
            } else if let base = CVPixelBufferGetBaseAddress(pb) {
                // Packed BGRA fallback
                let stride = CVPixelBufferGetBytesPerRow(pb)
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                for gy in 0..<Self.height {
                    let sy = topTrim + (gy * usableH) / Self.height
                    let row = ptr.advanced(by: sy * stride)
                    let dstRow = gy * Self.width
                    for gx in 0..<Self.width {
                        let sx = ((gx * w) / Self.width) * 4
                        let b = Int(row[sx]), g = Int(row[sx + 1]), r = Int(row[sx + 2])
                        out[dstRow + gx] = UInt8((b * 29 + g * 150 + r * 77) >> 8)
                    }
                }
                return (out, w, h)
            }
            return nil
        }
        guard let (pixels, w, h) = result else { return nil }
        self.pixels = pixels
        self.sourceWidth = w
        self.sourceHeight = h
    }

    public init?(image: CGImage) {
        let w = image.width, h = image.height
        guard w >= Self.width, h >= Self.height else { return nil }
        let topTrim = max(0, h / 25)
        let cropRect = CGRect(x: 0, y: topTrim, width: w, height: max(1, h - topTrim))
        guard let content = image.cropping(to: cropRect) else { return nil }
        var bytes = [UInt8](repeating: 0, count: Self.width * Self.height)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard
                let ctx = CGContext(
                    data: raw.baseAddress, width: Self.width, height: Self.height, bitsPerComponent: 8,
                    bytesPerRow: Self.width, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(content, in: CGRect(x: 0, y: 0, width: Self.width, height: Self.height))
            return true
        }
        guard ok else { return nil }
        self.pixels = bytes
        self.sourceWidth = w
        self.sourceHeight = h
    }

    public struct Diff: Sendable, Equatable {
        /// Fraction (`0...1`) of clustered grid cells whose luminance shifted by >= `threshold`.
        public let changedRatio: Double
        /// Normalized top-left `[0, 1]` bounding box covering all clustered changed cells (padded by 1 cell),
        /// or `.zero` if unchanged.
        public let dirtyRect: CGRect
        /// Fraction (`0...1`) of the screen covered by `dirtyRect`.
        public var dirtyArea: Double { Double(dirtyRect.width * dirtyRect.height) }
    }

    /// Computes a 3×3 cluster-filtered luminance diff so isolated 1-cell noise (blinking cursors,
    /// spinners, HEVC quantization shimmer) never triggers false OCRs or blows up a compact dirty ROI.
    public func diff(against other: LumaGrid, threshold: Int = 14) -> Diff {
        let w = Self.width
        let h = Self.height
        guard pixels.count == w * h, other.pixels.count == w * h else {
            return Diff(changedRatio: 1, dirtyRect: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        var mask = [UInt8](repeating: 0, count: w * h)
        var rawChanged = 0
        for i in 0..<(w * h) {
            if abs(Int(pixels[i]) - Int(other.pixels[i])) >= threshold {
                mask[i] = 1
                rawChanged += 1
            }
        }
        guard rawChanged > 0 else { return Diff(changedRatio: 0, dirtyRect: .zero) }

        var clusterCells = 0
        var minX = w, maxX = -1, minY = h, maxY = -1
        for y in 0..<h {
            for x in 0..<w where mask[y * w + x] == 1 {
                var neighbors = 0
                let y0 = max(0, y - 1), y1 = min(h - 1, y + 1)
                let x0 = max(0, x - 1), x1 = min(w - 1, x + 1)
                for ny in y0...y1 {
                    let row = ny * w
                    for nx in x0...x1 where mask[row + nx] == 1 { neighbors += 1 }
                }
                if neighbors >= 3 {
                    clusterCells += 1
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        let ratio = Double(clusterCells) / Double(w * h)
        guard clusterCells > 0 else { return Diff(changedRatio: 0, dirtyRect: .zero) }

        // Pad by 1 tile on each side and map back into full frame normalized [0, 1] top-left coords
        // (accounting for the 4% top menu-bar trim).
        let x0 = max(0, minX - 1)
        let x1 = min(w, maxX + 2)
        let y0 = max(0, minY - 1)
        let y1 = min(h, maxY + 2)
        let topFrac = 0.04
        let usableFrac = 1.0 - topFrac
        let nx = Double(x0) / Double(w)
        let nw = Double(x1 - x0) / Double(w)
        let ny = topFrac + (Double(y0) / Double(h)) * usableFrac
        let nh = min(1.0 - ny, (Double(y1 - y0) / Double(h)) * usableFrac)
        return Diff(changedRatio: ratio, dirtyRect: CGRect(x: nx, y: ny, width: nw, height: nh))
    }

    /// Fraction (`0...1`) of high-contrast horizontal text-like edges that changed between frames.
    /// Moving webcam faces in Zoom/FaceTime/Teams have smooth gradients (low edge diff), while
    /// screen-shared slides and newly opened chat panes have sharp edge deltas.
    public func textEdgeDiff(against other: LumaGrid) -> Double {
        let w = Self.width
        let h = Self.height
        guard pixels.count == w * h, other.pixels.count == w * h else { return 1 }
        var changedEdges = 0
        var totalEdges = 0
        for y in 1..<(h - 1) {
            let row = y * w
            for x in 1..<(w - 1) {
                let ea = abs(Int(pixels[row + x + 1]) - Int(pixels[row + x - 1])) >= 24
                let eb = abs(Int(other.pixels[row + x + 1]) - Int(other.pixels[row + x - 1])) >= 24
                if ea || eb {
                    totalEdges += 1
                    if ea != eb { changedEdges += 1 }
                }
            }
        }
        return totalEdges > 0 ? Double(changedEdges) / Double(totalEdges) : 0
    }
}
