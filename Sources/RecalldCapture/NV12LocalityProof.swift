import CoreVideo
import Foundation

enum NV12LocalityVerdict: Equatable, Sendable {
    /// Upper bound U10 <= 3 (matches `VisualFingerprint.matches`).
    case provenStrict
    /// Upper bound U12 <= 9 with age < 45,000 ms (matches `changedRatio < 0.015`).
    case provenRatio
    /// Cannot prove duplicate safely — run full RGB conversion and standard predicates.
    case fallback
}

/// Proves that a live video-range NV12 (`420v`) frame is a fuzzy duplicate of the segment's
/// authoritative `VisualFingerprint` baseline `B` without running full-resolution RGB conversion.
///
/// Safety guarantees:
/// 1. Requires verified memory-backed even-sized `420v` buffers with identical geometry, strides,
///    and both `.shouldPropagate` and `.shouldNotPropagate` CVBuffer attachments (prevents color-matrix
///    mismatches such as 601 vs 709 where identical bytes shift all 640 grayscale cells).
/// 2. Scans both Y and interleaved CbCr planes in 16x16 luma blocks, expanding each changed block
///    by a 16 px halo before intersecting the exact `floor(height / 25)` top crop.
/// 3. Computes the exact upper bound `Uq = |S| + count(i outside S where |A[i] - B[i]| >= q)` against
///    anchor `A` and authoritative baseline `B`, so baseline drift can never cause a false skip.
enum NV12LocalityProof {
    static let blockSize = 16
    static let halo = 16

    static func isEligibleMemory420v(_ buffer: CVReadOnlyPixelBuffer) -> Bool {
        guard buffer.pixelFormatType.rawValue == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else {
            return false
        }
        let w = buffer.size.width
        let h = buffer.size.height
        guard w >= 32, h >= 32, w % 2 == 0, h % 2 == 0 else { return false }
        if buffer.withUnsafeBackingIOSurfaceIfPresent({ _ in true }) == true {
            return false
        }
        return buffer.accessUnsafeRawPlaneBytes { planes in
            guard planes.count == 2 else { return false }
            let y = planes[0]
            let uv = planes[1]
            return y.properties.size.width == w
                && y.properties.size.height == h
                && y.properties.bytesPerRow >= w
                && y.properties.bytesPerRow * h <= y.bytes.count
                && uv.properties.size.width == w / 2
                && uv.properties.size.height == h / 2
                && uv.properties.bytesPerRow >= w
                && uv.properties.bytesPerRow * (h / 2) <= uv.bytes.count
        }
    }

    static func sameFormatAndAttachments(_ lhs: CVReadOnlyPixelBuffer, _ rhs: CVReadOnlyPixelBuffer) -> Bool {
        guard lhs.size == rhs.size, lhs.pixelFormatType == rhs.pixelFormatType else { return false }
        return lhs.withUnsafeBuffer { left in
            rhs.withUnsafeBuffer { right in
                for mode in [CVAttachmentMode.shouldPropagate, .shouldNotPropagate] {
                    switch (CVBufferCopyAttachments(left, mode), CVBufferCopyAttachments(right, mode)) {
                    case (nil, nil): continue
                    case let (a?, b?) where CFEqual(a, b): continue
                    default: return false
                    }
                }
                return true
            }
        }
    }

    static func proveDuplicate(
        current: CVReadOnlyPixelBuffer,
        anchorPixels: CVReadOnlyPixelBuffer,
        anchorFingerprint: VisualFingerprint,
        baselineFingerprint: VisualFingerprint,
        ageMS: Int64
    ) -> NV12LocalityVerdict {
        let cellCount = VisualFingerprint.width * VisualFingerprint.height
        guard anchorFingerprint.luma.count == cellCount,
            baselineFingerprint.luma.count == cellCount,
            isEligibleMemory420v(current),
            isEligibleMemory420v(anchorPixels),
            sameFormatAndAttachments(current, anchorPixels)
        else { return .fallback }

        let allowRatio = ageMS < 45_000
        // Precompute outside-difference bitmasks between anchor A and authoritative baseline B.
        // 640 cells fit in 10 UInt64 words.
        var diff10: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0
        )
        var diff12: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0
        )
        var u10 = 0
        var u12 = 0

        withUnsafeMutablePointer(to: &diff10) { d10Ptr in
            withUnsafeMutablePointer(to: &diff12) { d12Ptr in
                let d10 = UnsafeMutableRawPointer(d10Ptr).assumingMemoryBound(to: UInt64.self)
                let d12 = UnsafeMutableRawPointer(d12Ptr).assumingMemoryBound(to: UInt64.self)
                for i in 0..<cellCount {
                    let delta = abs(Int(anchorFingerprint.luma[i]) - Int(baselineFingerprint.luma[i]))
                    if delta >= 10 {
                        let word = i >> 6
                        let bit = UInt64(1) << (i & 63)
                        d10[word] |= bit
                        u10 += 1
                        if delta >= 12 {
                            d12[word] |= bit
                            u12 += 1
                        }
                    }
                }
            }
        }
        if u10 > 3 && (!allowRatio || u12 > 9) {
            return .fallback
        }

        let w = current.size.width
        let h = current.size.height
        let topTrim = max(0, h / 25)
        let cropH = max(1, h - topTrim)

        var touched: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0
        )

        let verdict: NV12LocalityVerdict = current.accessUnsafeRawPlaneBytes { curPlanes in
            anchorPixels.accessUnsafeRawPlaneBytes { ancPlanes in
                guard curPlanes.count == 2, ancPlanes.count == 2 else { return .fallback }
                let curYPlane = curPlanes[0]
                let ancYPlane = ancPlanes[0]
                let curUVPlane = curPlanes[1]
                let ancUVPlane = ancPlanes[1]
                guard curYPlane.properties.bytesPerRow == ancYPlane.properties.bytesPerRow,
                    curYPlane.bytes.count == ancYPlane.bytes.count,
                    curUVPlane.properties.bytesPerRow == ancUVPlane.properties.bytesPerRow,
                    curUVPlane.bytes.count == ancUVPlane.bytes.count,
                    let curY = curYPlane.bytes.baseAddress,
                    let ancY = ancYPlane.bytes.baseAddress,
                    let curUV = curUVPlane.bytes.baseAddress,
                    let ancUV = ancUVPlane.bytes.baseAddress
                else { return .fallback }

                let yStride = curYPlane.properties.bytesPerRow
                let uvStride = curUVPlane.properties.bytesPerRow

                return withUnsafeMutablePointer(to: &touched) { tPtr in
                    withUnsafePointer(to: &diff10) { d10Ptr in
                        withUnsafePointer(to: &diff12) { d12Ptr in
                            let tWords = UnsafeMutableRawPointer(tPtr).assumingMemoryBound(to: UInt64.self)
                            let d10 = UnsafeRawPointer(d10Ptr).assumingMemoryBound(to: UInt64.self)
                            let d12 = UnsafeRawPointer(d12Ptr).assumingMemoryBound(to: UInt64.self)

                            var by = 0
                            while by < h {
                                let bh = min(blockSize, h - by)
                                var bx = 0
                                while bx < w {
                                    let bw = min(blockSize, w - bx)
                                    var changed = false

                                    var y = by
                                    let yEnd = by + bh
                                    while y < yEnd {
                                        let offset = y * yStride + bx
                                        if memcmp(curY.advanced(by: offset), ancY.advanced(by: offset), bw) != 0 {
                                            changed = true
                                            break
                                        }
                                        y += 1
                                    }

                                    if !changed {
                                        // Interleaved CbCr: each chroma sample covers 2x2 luma pixels and occupies 2 bytes,
                                        // so even luma offset `bx` and even width `bw` map directly to byte offsets on the UV plane.
                                        var cy = by >> 1
                                        let cyEnd = yEnd >> 1
                                        while cy < cyEnd {
                                            let offset = cy * uvStride + bx
                                            if memcmp(curUV.advanced(by: offset), ancUV.advanced(by: offset), bw) != 0 {
                                                changed = true
                                                break
                                            }
                                            cy += 1
                                        }
                                    }

                                    if changed {
                                        let sx0 = max(0, bx - halo)
                                        let sx1 = min(w, bx + bw + halo)
                                        let sy0 = max(0, by - halo)
                                        let sy1 = min(h, by + bh + halo)

                                        if sy1 > topTrim {
                                            let cropY0 = max(0, sy0 - topTrim)
                                            let cropY1 = sy1 - topTrim
                                            if cropY1 > cropY0 && sx1 > sx0 {
                                                let gx0 = (VisualFingerprint.width * sx0) / w
                                                let gx1 = min(
                                                    VisualFingerprint.width - 1,
                                                    (VisualFingerprint.width * sx1 - 1) / w)
                                                let gy0 = (VisualFingerprint.height * cropY0) / cropH
                                                let gy1 = min(
                                                    VisualFingerprint.height - 1,
                                                    (VisualFingerprint.height * cropY1 - 1) / cropH)

                                                for gy in gy0...gy1 {
                                                    let rowBase = gy * VisualFingerprint.width
                                                    for gx in gx0...gx1 {
                                                        let idx = rowBase + gx
                                                        let word = idx >> 6
                                                        let bit = UInt64(1) << (idx & 63)
                                                        if (tWords[word] & bit) == 0 {
                                                            tWords[word] |= bit
                                                            if (d10[word] & bit) == 0 { u10 += 1 }
                                                            if (d12[word] & bit) == 0 { u12 += 1 }
                                                        }
                                                    }
                                                }
                                                if u10 > 3 && (!allowRatio || u12 > 9) {
                                                    return .fallback
                                                }
                                            }
                                        }
                                    }
                                    bx += blockSize
                                }
                                by += blockSize
                            }

                            if u10 <= 3 { return .provenStrict }
                            if allowRatio && u12 <= 9 { return .provenRatio }
                            return .fallback
                        }
                    }
                }
            }
        }
        return verdict
    }
}
