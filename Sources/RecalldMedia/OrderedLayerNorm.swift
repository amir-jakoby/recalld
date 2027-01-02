// The pinned reader runs Welford's recurrence across each row in column order.
// Use independent rows as lanes so the divisions can overlap without reassociating
// a single sum or replacing a division with an approximate reciprocal.
enum OrderedLayerNorm {
    // The operator checks all shapes. Buffers hold rows * columns floats, except
    // scale and bias (one row each). ORT supplies a distinct output buffer.
    static func apply(
        _ input: UnsafePointer<Float>, residual: UnsafePointer<Float>?, scale: UnsafePointer<Float>,
        bias: UnsafePointer<Float>, epsilon: Float, columns: Int, rows: Int, output: UnsafeMutablePointer<Float>
    ) {
        precondition(columns == 128 || columns == 256 || columns == 384)

        @inline(__always) func value(_ index: Int) -> Float {
            if let residual { return input[index] + residual[index] }
            return input[index]
        }
        @inline(__always) func column(_ i: Int) -> SIMD4<Float> {
            SIMD4(value(i), value(i + columns), value(i + 2 * columns), value(i + 3 * columns))
        }
        @inline(__always) func load(_ p: UnsafePointer<Float>, _ i: Int) -> SIMD8<Float> {
            UnsafeRawPointer(p.advanced(by: i)).loadUnaligned(as: SIMD8<Float>.self)
        }
        // Read contiguous columns for the affine pass. The pinned runtime uses
        // fused multiply-add here and for the second moment, with one rounding.
        @inline(__always) func write(_ start: Int, _ mean: Float, _ sd: Float) {
            var c = 0
            while c < columns {
                var v = load(input, start + c)
                if let residual { v += load(residual, start + c) }
                let y = load(bias, c).addingProduct((v - mean) / sd, load(scale, c))
                UnsafeMutableRawPointer(output.advanced(by: start + c)).storeBytes(of: y, as: SIMD8<Float>.self)
                c += 8
            }
        }

        var r = 0
        while r + 16 <= rows {
            var mean = SIMD16<Float>.zero, moment = SIMD16<Float>.zero
            var c = 0
            while c < columns {
                let i = r * columns + c
                let lo = SIMD8<Float>(lowHalf: column(i), highHalf: column(i + 4 * columns))
                let hi = SIMD8<Float>(lowHalf: column(i + 8 * columns), highHalf: column(i + 12 * columns))
                let v = SIMD16<Float>(lowHalf: lo, highHalf: hi)
                let delta = v - mean
                mean += delta / Float(c + 1)
                moment = moment.addingProduct(delta, v - mean)
                c += 1
            }
            let sd = (moment / Float(columns) + epsilon).squareRoot()
            for j in 0..<16 { write((r + j) * columns, mean[j], sd[j]) }
            r += 16
        }
        // Narrow word crops can have as few as two rows.
        while r < rows {
            var mean: Float = 0, moment: Float = 0
            let start = r * columns
            for c in 0..<columns {
                let v = value(start + c), delta = v - mean
                mean += delta / Float(c + 1)
                moment = moment.addingProduct(delta, v - mean)
            }
            write(start, mean, (moment / Float(columns) + epsilon).squareRoot())
            r += 1
        }
    }
}
