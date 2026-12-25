import CoreGraphics
import CoreText
import Foundation
import RecalldCore
import Testing

@testable import RecalldMedia

private let models = LocalModels(
    root: ProcessInfo.processInfo.environment["RECALLD_PERF_MODELS"].map { URL(filePath: $0) }
        ?? RecalldPaths.testScratch("models"))

private struct SyntheticScreen {
    let glyphs: [BGRImage]

    init() throws {
        let font = CTFontCreateWithName("Arial Hebrew" as CFString, 24, nil)
        glyphs = try ["שלום", "עולם", "בדיקה", "Atlas", "Ready"].map { word in
            let canvas = try StillStore.canvas(width: 80, height: 32)
            canvas.setFillColor(gray: 1, alpha: 1)
            canvas.fill(CGRect(x: 0, y: 0, width: 80, height: 32))
            canvas.setFillColor(gray: 0, alpha: 1)
            let text = NSAttributedString(
                string: word, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            canvas.textPosition = CGPoint(x: 4, y: 7)
            CTLineDraw(CTLineCreateWithAttributedString(text), canvas)
            return try BGRImage(#require(canvas.makeImage()))
        }
    }

    /// Move all 100 boxes. A single pixel tags the crop and changes on exactly
    /// the requested fraction of boxes each frame. Detection is outside timing.
    func detection(reused: Int, round: Int) -> RivokOCR.Detection {
        let width = 900, height = 400
        var image = BGRImage(width: width, height: height, data: Array(repeating: 255, count: width * height * 3))
        var boxes: [(x1: Int, y1: Int, x2: Int, y2: Int)] = []
        for index in 0..<100 {
            let glyph = glyphs[index % glyphs.count]
            let x = 90 * (index % 10) + round % 7
            let y = 40 * (index / 10) + round % 5
            boxes.append((x, y, x + glyph.width, y + glyph.height))
            for row in 0..<glyph.height {
                let first = ((y + row) * width + x) * 3
                let start = row * glyph.width * 3
                image.data[first..<(first + glyph.width * 3)] = glyph.data[start..<(start + glyph.width * 3)]
            }
            let pixel = (y * width + x) * 3
            image.data[pixel] = UInt8(index)
            image.data[pixel + 1] = index < reused ? 0 : UInt8(round + 1)
        }
        return RivokOCR.Detection(image: image, boxes: boxes, result: OCRResult())
    }
}

private struct Output: Equatable {
    struct Crop: Equatable {
        let ctc, prediction: [UInt8]
        let confidence: UInt64
        let usedNRTR: Bool
        let geometry: [Int]
    }
    let crops: [Crop]
    let text: [UInt8]
    let layout: Data
    let fallbacks: Int

    init(_ result: OCRResult, image: BGRImage) throws {
        let observation = RivokOCR.observation(result.lines, width: image.width, height: image.height)
        text = Array(observation.text.utf8)
        layout = try RCL1Codec.encode(observation.lines)
        fallbacks = result.fallbackCount
        crops = result.crops.map {
            Crop(
                ctc: Array($0.ctcText.utf8), prediction: Array($0.prediction.utf8),
                confidence: $0.confidence.bitPattern, usedNRTR: $0.usedNRTR,
                geometry: [$0.box.x1, $0.box.y1, $0.box.x2, $0.box.y2, $0.tensorWidth ?? -1])
        }
    }
}

private func recognizer() throws -> RivokOCR {
    var config = RivokOCRConfiguration.word
    config.ctc = "server-svtrv2/ctc.int8.onnx"
    config.nrtrHebrewOnlyGate = true
    config.maxNRTRFallbacks = 0
    config.hebrewProbeCount = 8
    config.maxSide = 960
    config.maxWidth = 256
    config.batchSize = 1
    config.concurrentBatches = min(3, max(2, ProcessInfo.processInfo.activeProcessorCount / 5))
    return try RivokOCR(
        runtime: OrtRuntime(intraOpThreads: 1), modelsDirectory: models.rivok.path, configuration: config)
}

extension PerformanceTests {
    @Test(.enabled(if: models.rivokReady, "Set RECALLD_PERF_MODELS to the locally provisioned models directory"))
    func rivokReuse() throws {
        let screen = try SyntheticScreen()
        let old = try recognizer()
        let new = try recognizer()
        for reused in [0, 50, 90, 98] {
            var before = Bench.Times()
            var after = Bench.Times()
            for i in 0..<24 {
                if i == 3 {
                    before = Bench.Times()
                    after = Bench.Times()
                }
                let detection = screen.detection(reused: reused, round: i + reused)
                let lhs: OCRResult
                let rhs: OCRResult
                if i.isMultiple(of: 2) {
                    lhs = try before.sample { try old.read(detection, latinRegions: []) }
                    rhs = try after.sample { try new.read(detection, latinRegions: []) }
                } else {
                    rhs = try after.sample { try new.read(detection, latinRegions: []) }
                    lhs = try before.sample { try old.read(detection, latinRegions: []) }
                }
                try #require(lhs.crops.count == 100)
                let reference = try Output(lhs, image: detection.image)
                let result = try Output(rhs, image: detection.image)
                try #require(reference == result)
                try #require(
                    lhs.lines.contains { $0.text.unicodeScalars.contains(where: HebrewPostProcessor.isHebrewBlock) })
            }
            print("BENCH rivok-\(reused) n=21 before \(before.summary) after \(after.summary)")
        }
    }
}
