import Testing

@testable import RecalldMedia

struct OrderedLayerNormTests {
    @Test(arguments: [128, 256, 384])
    func matchesScalarWelfordBitForBit(columns: Int) {
        // Starting one Float into each buffer also covers unaligned loads and stores.
        for rows in [1, 2, 15, 16, 17, 26, 32, 33, 96] {
            let count = rows * columns
            var state: UInt64 = 17
            func series(_ length: Int) -> [Float] {
                (0..<length).map { _ in
                    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    return Float(Int32(truncatingIfNeeded: state >> 32)) / 536_870_912
                }
            }
            var x = series(count + 1)
            // A constant row and a near-constant row exercise epsilon and cancellation.
            for i in 1...columns {
                x[i] = 7
                if rows > 1 { x[i + columns] = i.isMultiple(of: 2) ? 7 : Float(7).nextUp }
            }
            let skip = series(count + 1), scale = series(columns), bias = series(columns)
            for (residual, epsilon) in [(true, Float(1e-6)), (false, 1e-6), (false, 1e-5)] {
                var expected = [Float](repeating: -42, count: count + 2)
                var actual = expected
                for base in stride(from: 1, through: count, by: columns) {
                    var mean: Float = 0, moment: Float = 0
                    for c in 0..<columns {
                        let v = residual ? x[base + c] + skip[base + c] : x[base + c]
                        let delta = v - mean
                        mean += delta / Float(c + 1)
                        moment = moment.addingProduct(delta, v - mean)
                        expected[base + c] = v
                    }
                    let sd = (moment / Float(columns) + epsilon).squareRoot()
                    for c in 0..<columns {
                        let z = (expected[base + c] - mean) / sd
                        expected[base + c] = bias[c].addingProduct(z, scale[c])
                    }
                }
                actual.withUnsafeMutableBufferPointer { dst in
                    x.withUnsafeBufferPointer { input in
                        skip.withUnsafeBufferPointer { add in
                            OrderedLayerNorm.apply(
                                input.baseAddress! + 1, residual: residual ? add.baseAddress! + 1 : nil,
                                scale: scale, bias: bias, epsilon: epsilon, columns: columns, rows: rows,
                                output: dst.baseAddress! + 1)
                        }
                    }
                }
                let identical = actual.map(\.bitPattern) == expected.map(\.bitPattern)
                #expect(identical, "Different bits or overwritten sentinel at \(rows) rows, residual \(residual)")
            }
        }
    }
}
