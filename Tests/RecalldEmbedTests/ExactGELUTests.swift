import Foundation
import Testing

@testable import RecalldEmbed

struct ExactGELUTests {
    @Test func gatesMatchScalarReaderIncludingUnalignedRowsAndTails() {
        // Odd widths and a leading element force both the input and output off SIMD boundaries.
        let edge: [Float] = [-100, -8, -5.55, -3, -1.25, -0.5, -0.0, 0, .leastNormalMagnitude, 0.5, 1, 3, 5.55, 8, 100]
        for width in [1, 2, 3, 4, 5, 7, 8, 15, 16, 17, 63, 257, 1024, 1536] {
            let rows = 5
            let count = width * rows
            var input = [Float](repeating: 0, count: count * 2 + 1)
            for i in 1..<input.count {
                input[i] = i <= edge.count ? edge[i - 1] : Float((i * 7919) % 16001 - 8000) / 1024
            }
            var actual = [Float](repeating: -42, count: count + 2)
            input.withUnsafeBufferPointer { source in
                actual.withUnsafeMutableBufferPointer { output in
                    BekkoEncoder.exactGate(
                        source.baseAddress!.advanced(by: 1), output.baseAddress!.advanced(by: 1),
                        rows: rows, width: width)
                }
            }
            var expected = [Float](repeating: -42, count: count + 2)
            for row in 0..<rows {
                for column in 0..<width {
                    let i = 1 + row * 2 * width + column
                    let x = input[i]
                    expected[1 + row * width + column] =
                        (x * (0.5 * (1 + erff(x * 0.7071067811865475)))) * input[i + width]
                }
            }
            let equal = actual.map(\.bitPattern) == expected.map(\.bitPattern)
            #expect(equal, "different gate output or overwritten sentinel at width \(width)")
        }
    }
}
