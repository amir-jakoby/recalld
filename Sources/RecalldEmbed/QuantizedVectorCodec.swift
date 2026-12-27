import Accelerate
import Foundation

/// Symmetric signed-int8 vector codec storing `dim` bytes in `-127...127` followed by one
/// little-endian IEEE 754 `Float32` inverse norm (`1 / sqrt(sum(q_i^2))`).
/// At 384 dimensions each stored vector takes exactly 388 bytes (37.0 MiB per 100k windows).
public enum QuantizedVectorCodec {
    public static let defaultDimension = 384

    public static func payloadByteCount(for dimension: Int) -> Int {
        dimension + MemoryLayout<UInt32>.size
    }

    /// Encodes a finite non-zero vector into `dim + 4` bytes. Returns `nil` on empty, zero,
    /// or non-finite inputs instead of trapping.
    public static func encode(_ vector: [Float]) -> Data? {
        let dim = vector.count
        guard dim > 0 else { return nil }
        var peak: Float = 0
        for value in vector {
            guard value.isFinite else { return nil }
            let mag = abs(value)
            if mag > peak { peak = mag }
        }
        guard peak > 1e-12 else { return nil }

        let scale = Float(127.0) / peak
        var out = Data()
        out.reserveCapacity(payloadByteCount(for: dim))
        var sumSq: Int64 = 0
        for value in vector {
            let rounded = (value * scale).rounded(.toNearestOrEven)
            let clamped = max(-127, min(127, Int(rounded)))
            let q = Int8(clamping: clamped)
            sumSq += Int64(q) * Int64(q)
            out.append(UInt8(bitPattern: q))
        }
        guard sumSq > 0 else { return nil }
        let invNorm = Float(1.0) / Float(sumSq).squareRoot()
        guard invNorm.isFinite, invNorm > 0, invNorm <= 1.0 else { return nil }
        var bits = invNorm.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { raw in
            unsafe out.append(contentsOf: raw)
        }
        return out
    }

    /// Validates payload length, forbidden `-128` sentinel, non-zero norm, and stored inverse norm.
    public static func validate(_ payload: Data, dimension: Int = defaultDimension) -> Bool {
        guard dimension > 0, payload.count == payloadByteCount(for: dimension) else { return false }
        return unsafe payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            let invBits = UInt32(
                littleEndian: unsafe base.loadUnaligned(fromByteOffset: dimension, as: UInt32.self))
            let inv = Float(bitPattern: invBits)
            guard inv.isFinite, inv > 0, inv <= 1.0 else { return false }
            var sumSq: Int64 = 0
            for i in 0..<dimension {
                let q = Int8(bitPattern: unsafe raw[i])
                if q == Int8.min { return false }
                sumSq += Int64(q) * Int64(q)
            }
            guard sumSq > 0 else { return false }
            let expectedInv = Float(1.0) / Float(sumSq).squareRoot()
            return abs(inv - expectedInv) <= max(1e-5, expectedInv * 1e-4)
        }
    }

    /// Computes exact cosine similarity between a unit-normalized `query` and a quantized `payload`
    /// using `vDSP_vflt8` + `vDSP_dotpr`. Returns `nil` if the payload is malformed.
    public static func dot(query: [Float], payload: Data) -> Float? {
        let dim = query.count
        guard dim > 0, payload.count == payloadByteCount(for: dim) else { return nil }
        return unsafe payload.withUnsafeBytes { raw -> Float? in
            guard let base = raw.baseAddress else { return nil }
            let invBits = UInt32(
                littleEndian: unsafe base.loadUnaligned(fromByteOffset: dim, as: UInt32.self))
            let inv = Float(bitPattern: invBits)
            guard inv.isFinite, inv > 0, inv <= 1.0 else { return nil }
            let qPtr = unsafe base.assumingMemoryBound(to: Int8.self)
            var floats = [Float](repeating: 0, count: dim)
            floats.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                unsafe vDSP_vflt8(qPtr, 1, dstBase, 1, vDSP_Length(dim))
            }
            var rawDot: Float = 0
            query.withUnsafeBufferPointer { qBuf in
                floats.withUnsafeBufferPointer { fBuf in
                    guard let qb = qBuf.baseAddress, let fb = fBuf.baseAddress else { return }
                    unsafe vDSP_dotpr(qb, 1, fb, 1, &rawDot, vDSP_Length(dim))
                }
            }
            let result = rawDot * inv
            return result.isFinite ? result : nil
        }
    }

    /// Scores a contiguous batch of quantized payloads against a single unit-normalized query,
    /// reusing one scratch conversion buffer for zero per-row heap allocations.
    public static func batchDot(query: [Float], payloads: [Data]) -> [Float?] {
        let dim = query.count
        guard dim > 0 else { return Array(repeating: nil, count: payloads.count) }
        let expectedBytes = payloadByteCount(for: dim)
        var scratch = [Float](repeating: 0, count: dim)
        var scores = [Float?](repeating: nil, count: payloads.count)
        query.withUnsafeBufferPointer { qBuf in
            guard let qb = qBuf.baseAddress else { return }
            scratch.withUnsafeMutableBufferPointer { sBuf in
                guard let sb = sBuf.baseAddress else { return }
                for (index, payload) in payloads.enumerated() {
                    guard payload.count == expectedBytes else { continue }
                    let score: Float? = unsafe payload.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return nil }
                        let invBits = UInt32(
                            littleEndian: unsafe base.loadUnaligned(fromByteOffset: dim, as: UInt32.self))
                        let inv = Float(bitPattern: invBits)
                        guard inv.isFinite, inv > 0, inv <= 1.0 else { return nil }
                        let qPtr = unsafe base.assumingMemoryBound(to: Int8.self)
                        unsafe vDSP_vflt8(qPtr, 1, sb, 1, vDSP_Length(dim))
                        var rawDot: Float = 0
                        unsafe vDSP_dotpr(qb, 1, sb, 1, &rawDot, vDSP_Length(dim))
                        let cos = rawDot * inv
                        return cos.isFinite ? cos : nil
                    }
                    scores[index] = score
                }
            }
        }
        return scores
    }
}
