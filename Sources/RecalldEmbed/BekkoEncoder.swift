import Accelerate
import Foundation
import Synchronization

/// Pure-Swift + Accelerate ModernBERT inference engine for Bekko (`a8m` / `a25m`) packs.
///
/// Key production properties (A6 / A10 / N3):
/// - Opens weights via `ReadOnlyMappedFile` (`O_NOFOLLOW` + `fstat` + `mmap`, ~4.9 MiB physical footprint).
/// - Enforces ModernBERT's `local_attention: 128` sliding mask (`|i - j| <= 64`) on local layers
///   (`layer % 3 != 0`) while keeping global layers (`layer % 3 == 0`) unmasked, supporting up to
///   128 tokens cleanly (screen windows = 64 tokens, transcript chunks = up to 128 tokens).
/// - Protects mutable scratch buffers behind `Synchronization.Mutex` for TSan-clean concurrent access.
public final class BekkoEncoder: Sendable {
    public static let magic: UInt32 = 0x324B_424D
    public static let supportedMaxSequenceLength = 128
    public static let localAttentionRadius = 64

    public struct Geometry: Equatable, Sendable {
        public let vocabSize: Int
        public let hiddenDim: Int
        public let headCount: Int
        public let headDim: Int
        public let ffnDim: Int
        public let layerCount: Int
        public let packedMaxSeq: Int
        public let expectedByteCount: Int

        public init(
            vocabSize: Int, hiddenDim: Int, headCount: Int, ffnDim: Int, layerCount: Int, packedMaxSeq: Int
        ) throws(EmbedError) {
            guard vocabSize > 0, vocabSize <= 1_000_000,
                hiddenDim > 0, hiddenDim % 64 == 0,
                headCount > 0, hiddenDim % headCount == 0,
                ffnDim > 0, layerCount > 0, layerCount <= 64,
                packedMaxSeq > 0
            else {
                throw .invalidGeometry
            }
            let hDim = hiddenDim / headCount
            guard hDim % 2 == 0 else { throw .invalidGeometry }
            let tableBytes = vocabSize * hiddenDim
            let scaleBytes = vocabSize * MemoryLayout<Float>.size
            let normWeights = hiddenDim
            var perLayerFloats = 0
            for layer in 0..<layerCount {
                if layer > 0 { perLayerFloats += hiddenDim }  // pre-attn LN
                perLayerFloats += hiddenDim * (3 * hiddenDim)  // QKV
                perLayerFloats += hiddenDim * hiddenDim  // Wo
                perLayerFloats += hiddenDim  // pre-FFN LN
                perLayerFloats += hiddenDim * (2 * ffnDim)  // gated up
                perLayerFloats += ffnDim * hiddenDim  // down
            }
            let finalNormFloats = hiddenDim
            let totalFloats = normWeights + perLayerFloats + finalNormFloats
            let totalBytes = 64 + tableBytes + scaleBytes + totalFloats * MemoryLayout<Float>.size
            self.vocabSize = vocabSize
            self.hiddenDim = hiddenDim
            self.headCount = headCount
            self.headDim = hDim
            self.ffnDim = ffnDim
            self.layerCount = layerCount
            self.packedMaxSeq = packedMaxSeq
            self.expectedByteCount = totalBytes
        }
    }

    // SAFETY: `buffer` is owned by `ScratchBox`, accessed solely under `BekkoEncoder.scratchLock`, and freed in `deinit`.
    @safe private final class ScratchBox: @unchecked Sendable {
        let buffer: UnsafeMutablePointer<Float>
        let capacity: Int

        init(maxSeq: Int, hiddenDim: Int, ffnDim: Int, exactGELU: Bool) {
            // Only the approximate activation needs a separate buffer for vvtanhf.
            let b = maxSeq * hiddenDim
            let upSize = maxSeq * max(3 * hiddenDim, 2 * ffnDim)
            let ffSize = max(maxSeq * maxSeq, maxSeq * ffnDim)
            let extraSize = exactGELU ? 0 : maxSeq * ffnDim
            let cap = b + b + upSize + ffSize + extraSize
            self.capacity = cap
            unsafe self.buffer = UnsafeMutablePointer<Float>.allocate(capacity: cap)
        }

        deinit {
            unsafe buffer.deallocate()
        }
    }

    public let geometry: Geometry
    public let maxSequenceLength: Int
    public let exactGELU: Bool
    private let mapped: ReadOnlyMappedFile
    private let cosines: [Float]
    private let sines: [Float]
    private let scratchLock: Mutex<ScratchBox>

    public var receipt: FileIdentityReceipt { mapped.receipt }

    public convenience init(
        url: URL,
        maxSequenceLength: Int = supportedMaxSequenceLength,
        exactGELU: Bool = true,
        expectedByteCount: Int? = nil,
        expectedReceipt: FileIdentityReceipt? = nil,
        expectedSHA256: String? = nil
    ) throws(EmbedError) {
        let file = try ReadOnlyMappedFile(
            path: url.path,
            expectedByteCount: expectedByteCount,
            expectedReceipt: expectedReceipt,
            expectedSHA256: expectedSHA256)
        try self.init(mapped: file, maxSequenceLength: maxSequenceLength, exactGELU: exactGELU)
    }

    public init(
        mapped: ReadOnlyMappedFile,
        maxSequenceLength: Int = supportedMaxSequenceLength,
        exactGELU: Bool = true
    ) throws(EmbedError) {
        guard maxSequenceLength >= 2, maxSequenceLength <= Self.supportedMaxSequenceLength else {
            throw .invalidGeometry
        }
        guard mapped.byteCount >= 64 else { throw .invalidHeader }
        let magic = try mapped.readUInt32(at: 0)
        let version = try mapped.readUInt32(at: 4)
        let vocab = Int(try mapped.readUInt32(at: 8))
        let hidden = Int(try mapped.readUInt32(at: 12))
        let heads = Int(try mapped.readUInt32(at: 16))
        let ffn = Int(try mapped.readUInt32(at: 20))
        let layers = Int(try mapped.readUInt32(at: 24))
        let packedSeq = Int(try mapped.readUInt32(at: 28))

        guard magic == Self.magic, version == 1 else { throw .invalidHeader }
        let geom = try Geometry(
            vocabSize: vocab, hiddenDim: hidden, headCount: heads, ffnDim: ffn,
            layerCount: layers, packedMaxSeq: packedSeq)
        guard mapped.byteCount == geom.expectedByteCount else {
            throw .sizeMismatch(expected: geom.expectedByteCount, actual: mapped.byteCount)
        }
        // Verify 4-byte alignment for Float scales and weights.
        guard (64 + geom.vocabSize * geom.hiddenDim) % MemoryLayout<Float>.alignment == 0 else {
            throw .unalignedAccess
        }

        let halfHead = geom.headDim / 2
        var cosTable: [Float] = []
        var sinTable: [Float] = []
        cosTable.reserveCapacity(maxSequenceLength * halfHead)
        sinTable.reserveCapacity(maxSequenceLength * halfHead)
        for pos in 0..<maxSequenceLength {
            for j in 0..<halfHead {
                let angle = Float(pos) / powf(160_000.0, Float(j) / Float(halfHead))
                cosTable.append(cosf(angle))
                sinTable.append(sinf(angle))
            }
        }

        self.geometry = geom
        self.maxSequenceLength = maxSequenceLength
        self.exactGELU = exactGELU
        self.mapped = mapped
        self.cosines = cosTable
        self.sines = sinTable
        self.scratchLock = Mutex(
            ScratchBox(maxSeq: maxSequenceLength, hiddenDim: geom.hiddenDim, ffnDim: geom.ffnDim, exactGELU: exactGELU))
    }

    /// Evaluate both halves of each projected row in one pass, preserving the FP32 operation order.
    /// SAFETY: The caller supplies rows * 2 * width input and rows * width disjoint output floats.
    /// Width need not be a multiple of four. No vector load crosses a row or its gate boundary.
    @unsafe static func exactGate(
        _ projected: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>, rows: Int, width: Int
    ) {
        let scale: Float = 0.7071067811865475
        let end = width - width % 4
        for row in 0..<rows {
            let x = unsafe projected.advanced(by: row * 2 * width)
            let gate = unsafe x.advanced(by: width)
            let result = unsafe output.advanced(by: row * width)
            for i in stride(from: 0, to: end, by: 4) {
                let v = unsafe UnsafeRawPointer(x + i).loadUnaligned(as: SIMD4<Float>.self)
                let g = unsafe UnsafeRawPointer(gate + i).loadUnaligned(as: SIMD4<Float>.self)
                // Keep the same libm rounding as existing on-disk embeddings. Vectorize
                // scaling, activation and gating around the four independent error functions.
                let t = v * scale
                let error = SIMD4<Float>(erff(t.x), erff(t.y), erff(t.z), erff(t.w))
                let activated = v * (0.5 * (1 + error))
                unsafe UnsafeMutableRawPointer(result + i).storeBytes(of: activated * g, as: SIMD4<Float>.self)
            }
            for i in end..<width {
                let v = unsafe x[i]
                unsafe result[i] = (v * (0.5 * (1 + erff(v * scale)))) * gate[i]
            }
        }
    }

    /// Runs a forward pass on `tokenIDs` (length `2...maxSequenceLength`) and returns an
    /// L2-normalized `hiddenDim` (384d) FP32 embedding vector.
    public func embed(_ tokenIDs: [Int64]) throws(EmbedError) -> [Float] {
        let m = tokenIDs.count
        guard m >= 2, m <= maxSequenceLength else { throw .invalidTokenSequence }
        for id in tokenIDs {
            guard id >= 0, id < Int64(geometry.vocabSize) else { throw .invalidTokenSequence }
        }

        let d = geometry.hiddenDim
        let ffnDim = geometry.ffnDim
        let heads = geometry.headCount
        let hDim = geometry.headDim
        let halfHead = hDim / 2
        let layers = geometry.layerCount
        let vocab = geometry.vocabSize
        let useExact = exactGELU
        let cosArr = cosines
        let sinArr = sines

        do {
            return try scratchLock.withLock { box in
                try unsafe mapped.withRawBytes { raw in
                    guard let base = raw.baseAddress else { throw EmbedError.invalidHeader }
                    let tableByteOffset = 64
                    let scaleByteOffset = tableByteOffset + vocab * d
                    guard
                        Int(bitPattern: unsafe base.advanced(by: scaleByteOffset)) % MemoryLayout<Float>.alignment == 0
                    else { throw EmbedError.unalignedAccess }

                    let table = unsafe base.advanced(by: tableByteOffset).assumingMemoryBound(to: Int8.self)
                    let scales = unsafe base.advanced(by: scaleByteOffset).assumingMemoryBound(to: Float.self)
                    var w = unsafe scales.advanced(by: vocab)

                    let b = m * d
                    let upSize = m * max(3 * d, 2 * ffnDim)
                    let ffSize = max(m * m, m * ffnDim)
                    let x = unsafe box.buffer
                    let norm = unsafe x.advanced(by: b)
                    let up = unsafe norm.advanced(by: b)
                    let ff = unsafe up.advanced(by: upSize)

                    // 1. Dequantize selected token rows directly from mmap.
                    for (i, id) in tokenIDs.enumerated() {
                        let idx = Int(id)
                        let dst = unsafe norm.advanced(by: i * d)
                        unsafe vDSP_vflt8(table.advanced(by: idx * d), 1, dst, 1, vDSP_Length(d))
                        unsafe vDSP_vsmul(dst, 1, scales.advanced(by: idx), dst, 1, vDSP_Length(d))
                    }

                    @inline(__always)
                    func linear(
                        _ lhs: UnsafePointer<Float>, _ rhs: UnsafePointer<Float>, _ out: UnsafeMutablePointer<Float>,
                        _ rows: Int, _ k: Int, _ cols: Int, accumulate: Bool = false
                    ) {
                        unsafe cblas_sgemm(
                            CblasRowMajor, CblasNoTrans, CblasNoTrans,
                            Int32(rows), Int32(cols), Int32(k),
                            1.0, lhs, Int32(k), rhs, Int32(cols),
                            accumulate ? 1.0 : 0.0, out, Int32(cols))
                    }

                    func layerNorm(
                        _ src: UnsafePointer<Float>, _ gamma: UnsafePointer<Float>, _ dst: UnsafeMutablePointer<Float>
                    ) {
                        let invD = Float(1.0) / Float(d)
                        for i in 0..<m {
                            let p = unsafe src.advanced(by: i * d)
                            let o = unsafe dst.advanced(by: i * d)
                            var mu: Float = 0
                            var sq: Float = 0
                            unsafe vDSP_meanv(p, 1, &mu, vDSP_Length(d))
                            mu = -mu
                            unsafe vDSP_vsadd(p, 1, &mu, o, 1, vDSP_Length(d))
                            unsafe vDSP_svesq(o, 1, &sq, vDSP_Length(d))
                            var scale = 1.0 / sqrtf(sq * invD + 1e-5)
                            unsafe vDSP_vsmul(o, 1, &scale, o, 1, vDSP_Length(d))
                            unsafe vDSP_vmul(o, 1, gamma, 1, o, 1, vDSP_Length(d))
                        }
                    }

                    func attention(
                        _ qkv: UnsafeMutablePointer<Float>, _ score: UnsafeMutablePointer<Float>,
                        _ ctx: UnsafeMutablePointer<Float>, localMask: Bool
                    ) {
                        let qkvStride = 3 * d
                        // Apply RoPE to Q and K heads (2 * heads total).
                        for i in 0..<m {
                            let cosBase = i * halfHead
                            for h in 0..<(2 * heads) {
                                let headPtr = unsafe qkv.advanced(by: i * qkvStride + h * hDim)
                                for j in 0..<halfHead {
                                    let c = cosArr[cosBase + j]
                                    let s = sinArr[cosBase + j]
                                    let a = unsafe headPtr[j]
                                    let bVal = unsafe headPtr[j + halfHead]
                                    unsafe headPtr[j] = a * c - bVal * s
                                    unsafe headPtr[j + halfHead] = bVal * c + a * s
                                }
                            }
                        }

                        let z = Int32(m)
                        let attnScale = 1.0 / sqrtf(Float(hDim))
                        for h in 0..<heads {
                            let q = unsafe qkv.advanced(by: h * hDim)
                            let k = unsafe q.advanced(by: d)
                            let v = unsafe k.advanced(by: d)
                            unsafe cblas_sgemm(
                                CblasRowMajor, CblasNoTrans, CblasTrans,
                                z, z, Int32(hDim),
                                attnScale, q, Int32(qkvStride), k, Int32(qkvStride),
                                0.0, score, z)

                            // A6: ModernBERT sliding local attention mask on local layers (layer % 3 != 0).
                            if localMask && m > Self.localAttentionRadius + 1 {
                                for i in 0..<m {
                                    let rowPtr = unsafe score.advanced(by: i * m)
                                    let lo = max(0, i - Self.localAttentionRadius)
                                    let hi = min(m - 1, i + Self.localAttentionRadius)
                                    for j in 0..<lo { unsafe rowPtr[j] = -.infinity }
                                    if hi + 1 < m {
                                        for j in (hi + 1)..<m { unsafe rowPtr[j] = -.infinity }
                                    }
                                }
                            }

                            for i in 0..<m {
                                let rowPtr = unsafe score.advanced(by: i * m)
                                var high: Float = -.infinity
                                unsafe vDSP_maxv(rowPtr, 1, &high, vDSP_Length(m))
                                var negHigh = -high
                                unsafe vDSP_vsadd(rowPtr, 1, &negHigh, rowPtr, 1, vDSP_Length(m))
                            }
                            var elemCount = Int32(m * m)
                            unsafe vvexpf(score, score, &elemCount)
                            for i in 0..<m {
                                let rowPtr = unsafe score.advanced(by: i * m)
                                var sum: Float = 0
                                unsafe vDSP_sve(rowPtr, 1, &sum, vDSP_Length(m))
                                var invSum = sum > 0 ? (1.0 / sum) : 0
                                unsafe vDSP_vsmul(rowPtr, 1, &invSum, rowPtr, 1, vDSP_Length(m))
                            }
                            unsafe cblas_sgemm(
                                CblasRowMajor, CblasNoTrans, CblasNoTrans,
                                z, Int32(hDim), z,
                                1.0, score, z, v, Int32(qkvStride),
                                0.0, ctx.advanced(by: h * hDim), Int32(d))
                        }
                    }

                    func gatedGeGLU(_ all: UnsafeMutablePointer<Float>, _ gelu: UnsafeMutablePointer<Float>) {
                        if useExact {
                            unsafe BekkoEncoder.exactGate(all, gelu, rows: m, width: ffnDim)
                            return
                        }
                        let temp = unsafe gelu.advanced(by: ffSize)
                        let total = m * ffnDim
                        let twoFFN = 2 * ffnDim
                        for i in 0..<m {
                            let src = unsafe all.advanced(by: i * twoFFN)
                            let dst = unsafe gelu.advanced(by: i * ffnDim)
                            unsafe dst.update(from: src, count: ffnDim)
                        }
                        for i in 0..<total {
                            let val = unsafe gelu[i]
                            unsafe temp[i] = val * (0.7978845608 + 0.0356774081 * val * val)
                        }
                        var n32 = Int32(total)
                        unsafe vvtanhf(temp, temp, &n32)
                        for i in 0..<total {
                            unsafe gelu[i] *= 0.5 * (1.0 + temp[i])
                        }
                        for i in 0..<m {
                            let dst = unsafe gelu.advanced(by: i * ffnDim)
                            let gate = unsafe all.advanced(by: i * twoFFN + ffnDim)
                            unsafe vDSP_vmul(dst, 1, gate, 1, dst, 1, vDSP_Length(ffnDim))
                        }
                    }

                    // 2. Input LayerNorm + Transformer blocks.
                    unsafe layerNorm(norm, w, x)
                    unsafe w = w.advanced(by: d)

                    for layer in 0..<layers {
                        if layer == 0 {
                            unsafe linear(x, w, up, m, d, 3 * d)
                        } else {
                            unsafe layerNorm(x, w, norm)
                            unsafe w = w.advanced(by: d)
                            unsafe linear(norm, w, up, m, d, 3 * d)
                        }
                        unsafe w = w.advanced(by: d * 3 * d)

                        unsafe attention(up, ff, norm, localMask: (layer % 3) != 0)
                        unsafe linear(norm, w, x, m, d, d, accumulate: true)
                        unsafe w = w.advanced(by: d * d)

                        unsafe layerNorm(x, w, norm)
                        unsafe w = w.advanced(by: d)
                        unsafe linear(norm, w, up, m, d, 2 * ffnDim)
                        unsafe w = w.advanced(by: d * 2 * ffnDim)

                        unsafe gatedGeGLU(up, ff)
                        unsafe linear(ff, w, x, m, ffnDim, d, accumulate: true)
                        unsafe w = w.advanced(by: ffnDim * d)
                    }

                    // 3. Final LayerNorm, exact end-of-file pointer verification, mean pooling & L2 normalization.
                    unsafe layerNorm(x, w, norm)
                    unsafe w = w.advanced(by: d)
                    guard unsafe UnsafeRawPointer(w) == base.advanced(by: raw.count) else {
                        throw EmbedError.invalidHeader
                    }

                    for i in 1..<m {
                        unsafe vDSP_vadd(norm, 1, norm.advanced(by: i * d), 1, norm, 1, vDSP_Length(d))
                    }
                    var sq: Float = 0
                    unsafe vDSP_svesq(norm, 1, &sq, vDSP_Length(d))
                    guard sq.isFinite, sq > 1e-14 else { throw EmbedError.nonFiniteOutput }
                    var invNorm = 1.0 / sqrtf(sq)
                    unsafe vDSP_vsmul(norm, 1, &invNorm, norm, 1, vDSP_Length(d))
                    let out = unsafe Array(UnsafeBufferPointer(start: norm, count: d))
                    guard out.allSatisfy(\.isFinite) else { throw EmbedError.nonFiniteOutput }
                    return out
                }
            }
        } catch let err as EmbedError {
            throw err
        } catch {
            throw .invalidHeader
        }
    }
}
