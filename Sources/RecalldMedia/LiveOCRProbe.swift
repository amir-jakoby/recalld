import Foundation
import RecalldCore

/// Exercise the shipped runtime and the same reader as the live pipeline
/// without opening an archive, starting capture, or accepting user pixels.
package enum LiveOCRProbe {
    /// Test bundle lookup and a full prediction without requiring the optional Rivok pack.
    package static func checkDigits() throws -> Object {
        guard EnergySwitches.current.liveCTC, let reader = LiveCTCModels().digits else {
            return ["digit_reader": .bool(false)]
        }
        // A fixed, synthetic עד22 crop in screen order, independent of the host's fonts.
        let rows = [
            "...........................",
            "..####..###..#####..#..#...",
            ".....#....##....#...#..#...",
            "....##....#.....#...#..#...",
            "...##....#......#...#..#...",
            "..##....#.......#...###....",
            "..####.#####....#..###.....",
            "...........................",
        ]
        let pixels: [UInt8] = rows.joined().utf8.flatMap { Array(repeating: $0 == 35 ? UInt8(0) : 255, count: 3) }
        let crop = BGRImage(width: rows[0].utf8.count, height: rows.count, data: pixels)
        let box = (0, 0, crop.width, crop.height)
        var traces = ["עד2", "עד3"].map { OCRCropTrace(box: box, ctcText: $0, prediction: $0) }
        try reader.recover([crop, crop], traces: &traces)
        return [
            "digit_reader": .bool(true), "recovered": .bool(traces[0].prediction == "עד22"),
            "preserved": .bool(traces[1].prediction == "עד3"),
        ]
    }

    package static func run(models: LocalModels) throws -> Object {
        guard EnergySwitches.current.liveCTC else { return ["enabled": .bool(false)] }
        let path = models.rivok.appending(path: "server-svtrv2/ctc.int8.onnx").path
        guard let revision = LiveCTCModels.Revision(path: path) else {
            throw ModelError.notProvisioned(models.rivok.lastPathComponent)
        }
        let source = LiveCTCGraph.Source(
            path: path, revision: revision,
            alphabet: try Data(contentsOf: models.rivok.appending(path: "charset_v2f.txt")))
        let runtime = try OrtRuntime()
        let group = LiveCTCModels(cache: models.liveCTCCache)
        let reader = group.live
        guard let fast = try reader.runner(source: source, runtime: runtime) else {
            throw ModelError.inferenceFailed
        }
        let stock = CTCRunner(session: try OrtSession(runtime: runtime, modelPath: path))
        let widths = Array(stride(from: 32, through: 256, by: 16))
        let inputs = widths.map { width in
            let pixels = (0..<(3 * 48 * width)).map { Float(($0 * 17 + width) % 256) / 127.5 - 1 }
            return OrtInput.float32(pixels, shape: [1, 3, 48, Int64(width)])
        }
        func measure(_ runner: CTCRunner) throws -> ([OrtFloatOutput], UInt64) {
            let start = DispatchTime.now().uptimeNanoseconds
            let outputs = try inputs.map { try runner.run($0) }
            return (outputs, DispatchTime.now().uptimeNanoseconds - start)
        }
        // Warm up both sessions, then alternate which runs first. Compare every
        // output byte even during warm-up. Timings cover inference alone.
        var liveTimes = [UInt64](), stockTimes = [UInt64]()
        var scores = 0
        for round in 0...6 {
            let actual, expected: ([OrtFloatOutput], UInt64)
            if round.isMultiple(of: 2) {
                actual = try WordReaderOperators.withWorkspace { try measure(fast) }
                expected = try measure(stock)
            } else {
                expected = try measure(stock)
                actual = try WordReaderOperators.withWorkspace { try measure(fast) }
            }
            for i in widths.indices {
                let output = actual.0[i], baseline = expected.0[i]
                try LiveCTCGraph.validate(output, width: widths[i])
                let identical = baseline.values.withUnsafeBytes { lhs in
                    output.values.withUnsafeBytes { rhs in lhs.elementsEqual(rhs) }
                }
                guard output.shape == baseline.shape && identical else { throw ModelError.inferenceFailed }
                scores += output.values.count
            }
            if round > 0 {
                liveTimes.append(actual.1)
                stockTimes.append(expected.1)
            }
        }
        func median(_ values: [UInt64]) -> JSON {
            let sorted = values.sorted()
            return .int(Int64((sorted[2] + sorted[3]) / 2))
        }
        return [
            "enabled": .bool(true), "digit_reader": .bool(group.digits != nil),
            "widths": .int(Int64(widths.count)), "identical_scores": .int(Int64(scores)),
            "live_p50_ns": median(liveTimes), "stock_p50_ns": median(stockTimes),
        ]
    }
}
