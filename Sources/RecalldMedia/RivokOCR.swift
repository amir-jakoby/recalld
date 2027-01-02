// Swift port of the Rivok/paddleocr-hebrew flagship pipeline (github.com/RivoksLab/paddleocr-hebrew v0.1.2,
// Apache-2.0): DBNet detector -> SVTRv2 CTC -> script-gated NRTR cascade -> Hebrew post-processing + reading order.
// Written for parity with the upstream Python (OpenCV + pyclipper + numpy); every non-obvious numeric choice
// below mirrors a specific upstream behaviour and is marked "parity:".
import Foundation
import RecalldCore
import Synchronization

// MARK: - Image (OpenCV layout: row-major, 3 bytes per pixel, B G R)

struct BGRImage {
    var width: Int
    var height: Int
    var data: [UInt8]

    /// `img[y1:y2, x1:x2]` clamped to bounds; nil when empty (detect.crop_bbox).
    func crop(_ box: (x1: Int, y1: Int, x2: Int, y2: Int)) -> BGRImage? {
        let ax = max(0, box.x1), ay = max(0, box.y1), bx = min(width, box.x2), by = min(height, box.y2)
        guard bx > ax, by > ay else { return nil }
        let cw = bx - ax, ch = by - ay
        var out = [UInt8](repeating: 0, count: cw * ch * 3)
        data.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for row in 0..<ch {
                    let from = ((ay + row) * width + ax) * 3
                    dst.baseAddress!.advanced(by: row * cw * 3).update(
                        from: src.baseAddress!.advanced(by: from), count: cw * 3)
                }
            }
        }
        return BGRImage(width: cw, height: ch, data: out)
    }

    /// Columns `[from, to)` of this image.
    func columns(_ from: Int, _ to: Int) -> BGRImage {
        crop((from, 0, to, height)) ?? BGRImage(width: 0, height: height, data: [])
    }
}

/// Bilinear resize with half-pixel centres and no antialiasing, in the arithmetic of OpenCV's
/// `INTER_LINEAR_EXACT` (8-bit weights from float64 coordinates, 16-bit intermediate, one final rounding).
///
/// parity: bit-identical to `cv2.resize(..., interpolation=cv2.INTER_LINEAR_EXACT)` on every platform.
/// Upstream calls plain `INTER_LINEAR`, whose 8-bit rounding is build-specific: measured on the arm64 wheel
/// (cv2 5.1.0, Carotene / KleidiCV HAL) it matches neither the generic 11-bit fixed-point formula nor EXACT
/// (+-1 LSB on a fraction of a percent to a few percent of samples). EXACT is the reproducible choice and is what the parity fixtures use.
func resizeLinear(_ src: BGRImage, width dw: Int, height dh: Int) -> BGRImage {
    if dw == src.width && dh == src.height { return src }
    let sw = src.width, sh = src.height

    func table(_ destination: Int, _ source: Int) -> (offset: [Int], near: [Int32], far: [Int32]) {
        let scale = 1.0 / (Double(destination) / Double(source))
        var offset = [Int](repeating: 0, count: destination)
        var near = [Int32](repeating: 0, count: destination), far = [Int32](repeating: 0, count: destination)
        for d in 0..<destination {
            let coordinate = scale * (Double(d) + 0.5) - 0.5
            var index = Int(coordinate.rounded(.down))
            var weight = Int32(((coordinate - Double(index)) * 256).rounded(.toNearestOrEven))
            if index < 0 { weight = 0; index = 0 }
            if index >= source - 1 { weight = 0; index = source - 1 }
            offset[d] = index
            near[d] = 256 - weight
            far[d] = weight
        }
        return (offset, near, far)
    }
    let xs = table(dw, sw), ys = table(dh, sh)

    var out = [UInt8](repeating: 0, count: dw * dh * 3)
    // Source rows advance monotonically. Keep the two possible neighbors and
    // reuse their storage across the whole image, including one-row crops.
    var top = [Int32](repeating: 0, count: dw * 3)
    var bottom = [Int32](repeating: 0, count: dw * 3)
    var topY = -1, bottomY = -1
    func horizontal(_ sy: Int, into row: inout [Int32]) {
        src.data.withUnsafeBufferPointer { s in
            let base = sy * sw * 3
            for dx in 0..<dw {
                let sx = xs.offset[dx]
                let left = base + sx * 3
                let right = base + min(sx + 1, sw - 1) * 3
                let a0 = xs.near[dx], a1 = xs.far[dx]
                row[dx * 3] = Int32(s[left]) * a0 + Int32(s[right]) * a1
                row[dx * 3 + 1] = Int32(s[left + 1]) * a0 + Int32(s[right + 1]) * a1
                row[dx * 3 + 2] = Int32(s[left + 2]) * a0 + Int32(s[right + 2]) * a1
            }
        }
    }

    for dy in 0..<dh {
        let y0 = ys.offset[dy], y1 = min(y0 + 1, sh - 1)
        let beta0 = ys.near[dy], beta1 = ys.far[dy]
        if topY != y0 {
            if bottomY == y0 {
                swap(&top, &bottom)
                bottomY = topY
            } else {
                horizontal(y0, into: &top)
            }
            topY = y0
        }
        if bottomY != y1 && y0 != y1 {
            horizontal(y1, into: &bottom)
            bottomY = y1
        }
        let base = dy * dw * 3
        // At the last row beta1 is zero. Both pairs of weights sum to 256,
        // so the largest rounded sum is 255 * 65536 + 32768, within Int32.
        for i in 0..<(dw * 3) {
            out[base + i] = UInt8(truncatingIfNeeded: (beta0 &* top[i] &+ beta1 &* bottom[i] &+ 32768) >> 16)
        }
    }
    return BGRImage(width: dw, height: dh, data: out)
}

// MARK: - Detector post-processing

/// parity: cv2.findContours(mask, RETR_EXTERNAL, CHAIN_APPROX_NONE) — Suzuki-Abe border following with OpenCV's
/// pixel marks, outer borders only (a component nested in another component's hole is skipped), every border
/// pixel emitted. Returned in OpenCV's order (last found first).
func externalContours(mask: [UInt8], width: Int, height: Int) -> [[(x: Int, y: Int)]] {
    let step = width + 2
    var image = [Int8](repeating: 0, count: step * (height + 2))
    for y in 0..<height {
        for x in 0..<width where mask[y * width + x] != 0 { image[(y + 1) * step + x + 1] = 1 }
    }
    let deltas = [1, -step + 1, -step, -step - 1, -1, step - 1, step, step + 1]
    let moveX = [1, 1, 0, -1, -1, -1, 0, 1], moveY = [0, -1, -1, -1, 0, 1, 1, 1]
    let rightEdge = Int8(bitPattern: 0x82)  // nbd | -128
    var contours: [[(x: Int, y: Int)]] = []

    for y in 1...max(height, 1) where height > 0 {
        var previous: Int8 = 0
        var lastBorderX = 0
        var x = 1
        while x <= width {
            let pixel = image[y * step + x]
            if pixel == previous { x += 1; continue }
            // An outer border starts at a 0 -> 1 transition that is not inside an already-open border.
            if previous == 0 && pixel == 1 && image[y * step + lastBorderX] <= 0 {
                let start = y * step + x
                var points: [(x: Int, y: Int)] = []
                var px = x - 1, py = y - 1
                var s = 4
                var first = start
                repeat {
                    s = (s - 1) & 7
                    first = start + deltas[s]
                } while image[first] == 0 && s != 4
                if s == 4 && image[first] == 0 {
                    image[start] = rightEdge  // isolated pixel
                    points.append((px, py))
                } else {
                    var current = start
                    while true {
                        let searchEnd = s
                        var next = current
                        while s < 15 {
                            s += 1
                            next = current + deltas[s & 7]
                            if image[next] != 0 { break }
                        }
                        s &= 7
                        if UInt(bitPattern: s - 1) < UInt(bitPattern: searchEnd) {
                            image[current] = rightEdge
                        } else if image[current] == 1 {
                            image[current] = 2
                        }
                        points.append((px, py))
                        px += moveX[s]
                        py += moveY[s]
                        if next == start && current == first { break }
                        current = next
                        s = (s + 4) & 7
                    }
                }
                contours.append(points)
                lastBorderX = x
            }
            previous = image[y * step + x]
            if previous & -2 != 0 { lastBorderX = x }
            x += 1
        }
    }
    return contours.reversed()
}

/// parity: cv2.contourArea (shoelace over the border-pixel polygon).
func contourArea(_ points: [(x: Int, y: Int)]) -> Double {
    guard points.count >= 3 else { return 0 }
    var sum = 0.0
    var previous = points[points.count - 1]
    for point in points {
        sum += Double(previous.x) * Double(point.y) - Double(previous.y) * Double(point.x)
        previous = point
    }
    return abs(sum) * 0.5
}

/// parity: detect._unclip_contour + cv2.boundingRect. Upstream offsets the contour with pyclipper
/// (Clipper 6.4.2, JT_ROUND, ET_CLOSEDPOLYGON, arc tolerance 0.25) and keeps only the bounding rectangle of the
/// result, so this reproduces Clipper's offset-vertex generation (same arc stepping and rounding) and returns the
/// extents, skipping the union clean-up that cannot move them.
func unclipBounds(_ contour: [(x: Int, y: Int)], ratio: Double) -> (x: Int, y: Int, w: Int, h: Int)? {
    let count = contour.count
    guard count >= 3 else { return nil }
    // parity: area / perimeter are accumulated from float32 point arrays in Python.
    var area = 0.0, perimeter = 0.0
    for i in 0..<count {
        let a = contour[i], b = contour[(i + 1) % count]
        area += Double(Float(a.x) * Float(b.y) - Float(b.x) * Float(a.y))
        let dx = Float(b.x - a.x), dy = Float(b.y - a.y)
        perimeter += Double((dx * dx + dy * dy).squareRoot())
    }
    area = abs(area) / 2
    guard area >= 1 else { return nil }
    let delta = area * ratio / max(perimeter, 1e-6)

    // Clipper AddPath: drop closing duplicates and consecutive duplicates.
    var path: [(x: Int, y: Int)] = []
    var high = count - 1
    while high > 0 && contour[0] == contour[high] { high -= 1 }
    path.append(contour[0])
    for i in stride(from: 1, through: high, by: 1) where contour[i] != path[path.count - 1] { path.append(contour[i]) }
    guard path.count >= 3 else { return nil }

    // Clipper FixOrientations: reverse when the signed area is negative.
    var signed = 0.0
    var j = path.count - 1
    for i in 0..<path.count {
        signed += (Double(path[j].x) + Double(path[i].x)) * (Double(path[j].y) - Double(path[i].y))
        j = i
    }
    if -signed * 0.5 < 0 { path.reverse() }

    let pi = 3.141592653589793238
    let arcTolerance = 0.25 > abs(delta) * 0.25 ? abs(delta) * 0.25 : 0.25
    var steps = pi / acos(1 - arcTolerance / abs(delta))
    if steps > abs(delta) * pi { steps = abs(delta) * pi }
    let stepSin = sin(2 * pi / steps), stepCos = cos(2 * pi / steps)
    let stepsPerRadian = steps / (2 * pi)

    func clipperRound(_ value: Double) -> Int { value < 0 ? Int(value - 0.5) : Int(value + 0.5) }
    let n = path.count
    var normals: [(x: Double, y: Double)] = []
    normals.reserveCapacity(n)
    for i in 0..<n {
        let a = path[i], b = path[(i + 1) % n]
        var dx = Double(b.x - a.x), dy = Double(b.y - a.y)
        let f = 1.0 / (dx * dx + dy * dy).squareRoot()
        dx *= f
        dy *= f
        normals.append((dy, -dx))
    }

    var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
    func emit(_ x: Int, _ y: Int) {
        minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
    }
    var k = n - 1
    for index in 0..<n {
        let point = path[index], nk = normals[k], nj = normals[index]
        var sinA = nk.x * nj.y - nj.x * nk.y
        var handled = false
        if abs(sinA * delta) < 1.0 {
            let cosA = nk.x * nj.x + nj.y * nk.y
            if cosA > 0 {
                emit(clipperRound(Double(point.x) + nk.x * delta), clipperRound(Double(point.y) + nk.y * delta))
                handled = true  // parity: Clipper returns here without advancing k
            }
        } else if sinA > 1.0 {
            sinA = 1.0
        } else if sinA < -1.0 {
            sinA = -1.0
        }
        if handled { continue }
        if sinA * delta < 0 {
            emit(clipperRound(Double(point.x) + nk.x * delta), clipperRound(Double(point.y) + nk.y * delta))
            emit(point.x, point.y)
            emit(clipperRound(Double(point.x) + nj.x * delta), clipperRound(Double(point.y) + nj.y * delta))
        } else {
            let angle = atan2(sinA, nk.x * nj.x + nk.y * nj.y)
            let arcSteps = max(clipperRound(stepsPerRadian * abs(angle)), 1)
            var vx = nk.x, vy = nk.y
            for _ in 0..<arcSteps {
                emit(clipperRound(Double(point.x) + vx * delta), clipperRound(Double(point.y) + vy * delta))
                let previousX = vx
                vx = vx * stepCos - stepSin * vy
                vy = previousX * stepSin + vy * stepCos
            }
            emit(clipperRound(Double(point.x) + nj.x * delta), clipperRound(Double(point.y) + nj.y * delta))
        }
        k = index
    }
    guard minX <= maxX else { return nil }
    return (minX, minY, maxX - minX + 1, maxY - minY + 1)
}

// MARK: - Pipeline

struct OCRWord { var box: (x1: Int, y1: Int, x2: Int, y2: Int); var text: String }
struct OCRLine { var box: (x1: Int, y1: Int, x2: Int, y2: Int); var text: String; var wordCount: Int }

struct OCRCropTrace {
    var box: (x1: Int, y1: Int, x2: Int, y2: Int)
    var tensorWidth: Int?
    var ctcText = ""
    var confidence = 0.0
    var prediction = ""
    var usedNRTR = false
}

struct OCRResult {
    var words: [OCRWord] = []
    var lines: [OCRLine] = []
    var crops: [OCRCropTrace] = []
    var fallbackCount = 0
    var scale = 1.0
    var validSize = (w: 0, h: 0)
    var timings: [String: Double] = [:]
}

struct RivokOCRConfiguration {
    var detector = "word-det/det.onnx"
    var threshold: Float = 0.40
    var unclipRatio = 1.3
    var maxSide = 1280
    var ctc = "server-svtrv2/ctc.onnx"
    var nrtrEncoder = "server-svtrv2/nrtr-encoder.onnx"
    var nrtrDecoderStep = "server-svtrv2/nrtr-decstep.onnx"
    var charset = "charset_v2f.txt"
    var confidenceThreshold = 0.50
    var splitLong = 80
    var maxWidth = 1280
    var maxDecodeLength = 100
    var batchSize = 4
    var concurrentBatches = 1
    var recognitionCacheBytes = 0
    var useCoreML = false
    // Off retains the upstream FP32 cascade. Vision already covers Latin in the live pipeline.
    var nrtrHebrewOnlyGate = false
    // Optional cap on autoregressive NRTR fallbacks per frame for live capture. Nil preserves
    // exhaustive upstream parity for golden tests.
    var maxNRTRFallbacks: Int? = nil
    // Optional two-stage Hebrew probe count for live capture on non-Hebrew apps. Nil runs
    // exhaustive CTC across every uncovered crop.
    var hebrewProbeCount: Int? = nil

    func batchLimit(width: Int) -> Int {
        width >= 640 ? 1 : max(1, min(4, batchSize))
    }

    func needsNRTR(text: String, confidence: Double) -> Bool {
        if confidence < confidenceThreshold { return true }
        let latinOrDigit = text.utf8.contains {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
        return latinOrDigit
            && (!nrtrHebrewOnlyGate || text.unicodeScalars.contains(where: HebrewPostProcessor.isHebrewBlock))
    }

    static var word: RivokOCRConfiguration { RivokOCRConfiguration() }
    static var line: RivokOCRConfiguration {
        var configuration = RivokOCRConfiguration()
        configuration.detector = "line-det/det.onnx"
        configuration.threshold = 0.30
        configuration.unclipRatio = 1.8
        return configuration
    }
}

// The session is retained until all calls return. The mutable NRTR sessions stay on the worker.
// SAFETY: The CPU session supports concurrent Run. Each call owns its inputs, outputs and error state.
struct CTCRunner: @unchecked Sendable {
    let session: OrtSession

    func run(_ input: OrtInput) throws -> OrtFloatOutput {
        try session.run([(session.inputs[0].name, input)])[0]
    }

    func run(_ inputs: [OrtInput], workers: Int) throws -> [OrtFloatOutput] {
        if inputs.count == 1 { return [try run(inputs[0])] }
        let outputs = Mutex([Result<OrtFloatOutput, Error>?](repeating: nil, count: inputs.count))
        // Long and short crops take different amounts of time. Pull more work
        // as soon as a CPU is free, without growing the number of in-flight runs.
        let next = Mutex(0)
        DispatchQueue.concurrentPerform(iterations: min(workers, inputs.count)) { _ in
            while true {
                let i = next.withLock { cursor in
                    defer { cursor += 1 }
                    return cursor
                }
                guard i < inputs.count else { return }
                let result = Result { try run(inputs[i]) }
                outputs.withLock { $0[i] = result }
            }
        }
        // Preserve the original bucket order for decoding and fallback prioritization.
        return try outputs.withLock { try $0.map { try $0!.get() } }
    }
}

/// The live workers in a pipeline all use the same input transform. Only share
/// predictions from the same model generation and byte-exact decoder alphabet.
final class LiveCTCModels: Sendable {
    let live: LiveCTCReader
    let digits: LiveDigitReader?

    init(
        liveResource: URL? = Bundle.main.url(forResource: "ctc.live", withExtension: "onnx"),
        cache: URL? = nil, digits: LiveDigitReader? = LiveDigitReader.bundled
    ) {
        live = LiveCTCReader(resource: liveResource, cache: cache)
        self.digits = digits
    }

    struct Revision: Equatable, Sendable {
        let device, inode, bytes: UInt64
        let modified: Date

        init?(path: String) {
            guard let file = try? FileManager.default.attributesOfItem(atPath: path),
                file[.type] as? FileAttributeType == .typeRegular,
                let device = file[.systemNumber] as? NSNumber, let inode = file[.systemFileNumber] as? NSNumber,
                let bytes = file[.size] as? NSNumber, let modified = file[.modificationDate] as? Date
            else { return nil }
            self.device = device.uint64Value
            self.inode = inode.uint64Value
            self.bytes = bytes.uint64Value
            self.modified = modified
        }
    }

    private struct Group: Sendable {
        let model: Revision
        let alphabet: [UInt8]
        let peers = CTCRecognitionCache.Peers()
    }

    private let current = Mutex<Group?>(nil)

    func peers(
        before: Revision?, after: Revision?, alphabet: [UInt8]
    ) -> CTCRecognitionCache.Peers? {
        guard let before, before == after else { return nil }
        return current.withLock { group in
            if let existing = group, existing.model == before, existing.alphabet == alphabet {
                return existing.peers
            }
            let replacement = Group(model: before, alphabet: alphabet)
            group = replacement
            return replacement.peers
        }
    }
}

/// Not Sendable (owns ORT sessions): keep one instance inside the OCR worker.
final class RivokOCR {
    let configuration: RivokOCRConfiguration
    private let runtime: OrtRuntime
    private let encoderPath: String
    private let decoderPath: String
    private let detector: OrtSession
    private let ctcPath: String
    private var ctc: OrtSession?
    private var liveCTC: (reader: LiveCTCReader, source: LiveCTCGraph.Source, digits: LiveDigitReader?)?
    private(set) var recognitionCache: CTCRecognitionCache
    // NRTR models total ~95 MB on disk and are only needed when CTC falls back to NRTR.
    // Load them lazily so screens that CTC resolves directly never pay their RAM cost.
    private var encoderSession: OrtSession?
    private var decoderSession: OrtSession?
    private let ctcVocabulary: [String]  // ["blank"] + chars + [" "]
    private let nrtrVocabulary: [String]  // ["blank", "<unk>", "<s>", "</s>"] + chars + [" "]

    // parity: detector normalisation is float32 / 255 then float64 (x - mean) / std then float32; RGB order.
    private let detectorLUT: [[Float]] = {
        let mean = [0.485, 0.456, 0.406], std = [0.229, 0.224, 0.225]
        return (0..<3).map { channel in
            (0..<256).map { Float((Double(Float($0) / 255) - mean[channel]) / std[channel]) }
        }
    }()
    // parity: recogniser normalisation stays in float32.
    private let recognizerLUT: [Float] = (0..<256).map { (Float($0) / 255 - 0.5) / 0.5 }

    init(
        runtime: OrtRuntime, modelsDirectory: String, configuration: RivokOCRConfiguration = .word,
        recognitionModels: LiveCTCModels? = nil, firstSource: OCRHints.Source = .archive
    ) throws {
        self.runtime = runtime
        self.configuration = configuration
        func path(_ relative: String) -> String { modelsDirectory + "/" + relative }
        encoderPath = path(configuration.nrtrEncoder)
        decoderPath = path(configuration.nrtrDecoderStep)
        detector = try OrtSession(
            runtime: runtime, modelPath: path(configuration.detector), useCoreML: configuration.useCoreML)
        // CTC uses variable crop widths; CoreML EP recompiles per shape on dynamic widths, so keep CTC on CPU.
        let modelPath = path(configuration.ctc)
        ctcPath = modelPath
        let before = recognitionModels.flatMap { _ in LiveCTCModels.Revision(path: modelPath) }
        let eligible =
            configuration.batchSize == 1 && configuration.maxWidth == 256
            && configuration.maxNRTRFallbacks == 0 && recognitionModels != nil
        // Keep stock initialization unchanged for video. A worker starting on a live
        // frame can avoid retaining both models until its first actual video job.
        if firstSource != .liveRing || !eligible || before == nil || !EnergySwitches.current.liveCTC {
            ctc = try OrtSession(runtime: runtime, modelPath: modelPath)
        }
        let after = recognitionModels.flatMap { _ in LiveCTCModels.Revision(path: modelPath) }
        let text = try String(contentsOfFile: path(configuration.charset), encoding: .utf8)
        var characters = text.components(separatedBy: "\n")
        if characters.last == "" { characters.removeLast() }
        guard characters.count == 120,
            FileManager.default.isReadableFile(atPath: encoderPath),
            FileManager.default.isReadableFile(atPath: decoderPath)
        else {
            throw OrtError(description: "Incompatible Rivok models")
        }
        if eligible, let recognitionModels, let before, before == after {
            liveCTC = (
                recognitionModels.live, .init(path: modelPath, revision: before, alphabet: Data(text.utf8)),
                recognitionModels.digits
            )
        } else {
            liveCTC = nil
        }
        let peers = recognitionModels?.peers(before: before, after: after, alphabet: Array(text.utf8))
        recognitionCache = CTCRecognitionCache(byteLimit: configuration.recognitionCacheBytes, peers: peers)
        ctcVocabulary = ["blank"] + characters + [" "]
        nrtrVocabulary = ["blank", "<unk>", "<s>", "</s>"] + characters + [" "]
    }

    private func stockCTC() throws -> OrtSession {
        if let ctc { return ctc }
        try Task.checkCancellation()
        let before = LiveCTCModels.Revision(path: ctcPath)
        let session = try OrtSession(runtime: runtime, modelPath: ctcPath)
        if before == nil || before != liveCTC?.source.revision || before != LiveCTCModels.Revision(path: ctcPath) {
            // The file changed since the live worker was created. Keep this
            // session's cache private rather than publishing to an older generation.
            recognitionCache = CTCRecognitionCache(byteLimit: configuration.recognitionCacheBytes)
            liveCTC = nil
        }
        ctc = session
        return session
    }

    private func nrtrSessions() throws -> (encoder: OrtSession, decoder: OrtSession) {
        if let encoderSession, let decoderSession { return (encoderSession, decoderSession) }
        let encoder = try OrtSession(runtime: runtime, modelPath: encoderPath)
        let decoder = try OrtSession(runtime: runtime, modelPath: decoderPath)
        guard decoder.inputs.count == 2 else { throw OrtError(description: "Incompatible Rivok models") }
        encoderSession = encoder
        decoderSession = decoder
        return (encoder, decoder)
    }

    // MARK: Detector

    func detect(_ image: BGRImage, result: inout OCRResult) throws -> [(x1: Int, y1: Int, x2: Int, y2: Int)] {
        let longest = max(image.width, image.height)
        var scale = 1.0
        var resized = image
        if longest > configuration.maxSide {
            scale = Double(configuration.maxSide) / Double(longest)
            resized = resizeLinear(
                image, width: Int(Double(image.width) * scale), height: Int(Double(image.height) * scale))
        }
        let validW = resized.width, validH = resized.height
        let paddedW = (validW + 31) / 32 * 32, paddedH = (validH + 31) / 32 * 32
        let plane = paddedW * paddedH
        // Black padding normalises to (0 - mean) / std, exactly as upstream (it pads before normalising).
        var tensor = [Float](repeating: 0, count: 3 * plane)
        for channel in 0..<3 {
            let fill = detectorLUT[channel][0]
            for i in 0..<plane { tensor[channel * plane + i] = fill }
        }
        resized.data.withUnsafeBufferPointer { pixels in
            for y in 0..<validH {
                for x in 0..<validW {
                    let source = (y * validW + x) * 3, target = y * paddedW + x
                    tensor[target] = detectorLUT[0][Int(pixels[source + 2])]  // R
                    tensor[plane + target] = detectorLUT[1][Int(pixels[source + 1])]  // G
                    tensor[2 * plane + target] = detectorLUT[2][Int(pixels[source])]  // B
                }
            }
        }
        let output = try detector.run([
            (detector.inputs[0].name, .float32(tensor, shape: [1, 3, Int64(paddedH), Int64(paddedW)]))
        ])[0]
        try output.validate([1, 1, paddedH, paddedW])

        var mask = [UInt8](repeating: 0, count: validW * validH)
        for y in 0..<validH {
            for x in 0..<validW {
                let value = output.values[y * paddedW + x]
                if value > configuration.threshold { mask[y * validW + x] = 1 }
            }
        }
        result.scale = scale
        result.validSize = (validW, validH)
        var boxes: [(x1: Int, y1: Int, x2: Int, y2: Int)] = []
        for contour in externalContours(mask: mask, width: validW, height: validH) {
            if contourArea(contour) < 3 { continue }
            guard let rect = unclipBounds(contour, ratio: configuration.unclipRatio) else { continue }
            if rect.w < 6 || rect.h < 6 { continue }
            // parity: int(x / scale) truncates toward zero.
            boxes.append(
                (
                    Int(Double(rect.x) / scale), Int(Double(rect.y) / scale),
                    Int(Double(rect.x + rect.w) / scale), Int(Double(rect.y + rect.h) / scale)
                ))
        }
        return boxes
    }

    // MARK: Recogniser

    /// parity: rec_decode.quantize_width (Python `round` = half-to-even).
    func tensorWidth(for crop: BGRImage) -> Int {
        let natural = Int((48.0 * Double(crop.width) / Double(max(crop.height, 1))).rounded(.toNearestOrEven))
        return max(32, min(configuration.maxWidth, (natural + 15) / 16 * 16))
    }

    /// parity: rec_decode.prep_dynamic_target_w — height 48, aspect-preserving, right-padded with white, BGR, [-1, 1].
    func tensor(for crop: BGRImage, width target: Int) -> [Float] {
        let ratio = Double(crop.width) / Double(max(crop.height, 1))
        let newWidth = max(1, min(target, Int((48.0 * ratio).rounded(.toNearestOrEven))))
        let resized = resizeLinear(crop, width: newWidth, height: 48)
        let plane = 48 * target
        var tensor = [Float](repeating: recognizerLUT[255], count: 3 * plane)
        resized.data.withUnsafeBufferPointer { pixels in
            for y in 0..<48 {
                for x in 0..<newWidth {
                    let source = (y * newWidth + x) * 3, destination = y * target + x
                    tensor[destination] = recognizerLUT[Int(pixels[source])]  // B
                    tensor[plane + destination] = recognizerLUT[Int(pixels[source + 1])]  // G
                    tensor[2 * plane + destination] = recognizerLUT[Int(pixels[source + 2])]  // R
                }
            }
        }
        return tensor
    }

    /// parity: PlanECascade._ctc_decode_conf — greedy decode, confidence = mean max-probability over emitting steps.
    func decodeCTC(_ values: ArraySlice<Float>, steps: Int, classes: Int) -> (text: String, confidence: Double) {
        let base = values.startIndex
        var isProbability = true
        var firstRowSum: Float = 0
        for i in 0..<(steps * classes) where values[base + i] < 0 { isProbability = false; break }
        for c in 0..<classes { firstRowSum += values[base + c] }
        if abs(Double(firstRowSum) - 1.0) >= 0.05 { isProbability = false }

        var text = ""
        var confidences: [Double] = []
        var previous = -1
        for t in 0..<steps {
            let row = base + t * classes
            var best = 0
            var bestValue = values[row]
            for c in 1..<classes where values[row + c] > bestValue { best = c; bestValue = values[row + c] }
            var probability = Double(bestValue)
            if !isProbability {  // softmax of the row, evaluated at the argmax
                var sum = 0.0
                for c in 0..<classes { sum += exp(Double(values[row + c] - bestValue)) }
                probability = 1.0 / sum
            }
            if best != previous && best != 0 && best < ctcVocabulary.count {
                text += ctcVocabulary[best]
                confidences.append(probability)
            }
            previous = best
        }
        let mean = confidences.isEmpty ? 0.0 : confidences.reduce(0, +) / Double(confidences.count)
        return (text, mean)
    }

    func ctcText(_ tensor: [Float], width: Int) throws -> String {
        let ctc = try stockCTC()
        let output = try ctc.run([(ctc.inputs[0].name, .float32(tensor, shape: [1, 3, 48, Int64(width)]))])[0]
        try output.validate([1, width / 8, ctcVocabulary.count])
        return decodeCTC(output.values[...], steps: output.shape[1], classes: output.shape[2]).text
    }

    /// parity: PlanECascade._nrtr_infer — encoder once, then one decode step per token, greedy, BOS 2 / EOS 3.
    func nrtrInfer(_ tensor: [Float], width: Int) throws -> String {
        try Task.checkCancellation()
        let (encoder, decoder) = try nrtrSessions()
        let memory = try encoder.run([(encoder.inputs[0].name, .float32(tensor, shape: [1, 3, 48, Int64(width)]))])[0]
        try memory.validate([1, width / 8, 384])
        let memoryShape = memory.shape.map(Int64.init)
        var sequence: [Int64] = [2]
        for _ in 0..<configuration.maxDecodeLength {
            try Task.checkCancellation()
            let output = try decoder.run([
                (decoder.inputs[0].name, .float32(memory.values, shape: memoryShape)),
                (decoder.inputs[1].name, .int64(sequence, shape: [1, Int64(sequence.count)])),
            ])[0]
            try output.validate([1, 126])
            let scores = output.values
            var next = 0
            for i in 1..<scores.count where scores[i] > scores[next] { next = i }
            if next == 3 { break }
            sequence.append(Int64(next))
        }
        var text = ""
        for token in sequence.dropFirst() {
            if token == 3 { break }
            if token < 4 || token >= Int64(nrtrVocabulary.count) { continue }
            text += nrtrVocabulary[Int(token)]
        }
        return text
    }

    /// parity: plan_e_rec.split_column — least ink in the middle 30-70 % of the width.
    func splitColumn(_ crop: BGRImage) -> Int {
        let w = crop.width, h = crop.height
        var gray = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) {  // parity: cv2 BGR2GRAY fixed point
            let b = Int(crop.data[i * 3]), g = Int(crop.data[i * 3 + 1]), r = Int(crop.data[i * 3 + 2])
            gray[i] = Float((b * 1868 + g * 9617 + r * 4899 + 8192) >> 14)
        }
        let sorted = gray.sorted()
        let median =
            sorted.count % 2 == 1
            ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        var ink = [Float](repeating: 0, count: w)
        for y in 0..<h { for x in 0..<w { ink[x] += abs(gray[y * w + x] - median) } }
        let k = max(3, h / 3)
        var smooth = [Float](repeating: 0, count: w)
        let back = k - 1 - (k - 1) / 2, forward = (k - 1) / 2  // numpy.convolve(..., "same") window
        for x in 0..<w {
            var sum: Float = 0
            for m in max(0, x - back)...min(w - 1, x + forward) { sum += ink[m] / Float(k) }
            smooth[x] = sum
        }
        let a = Int(0.3 * Double(w)), b = max(Int(0.7 * Double(w)), Int(0.3 * Double(w)) + 1)
        var best = a
        for x in a..<min(b, w) where smooth[x] < smooth[best] { best = x }
        return best
    }

    func nrtrRead(_ crop: BGRImage, tensor: [Float], width: Int, ctcText text: String, level: Int = 0) throws -> String
    {
        if configuration.splitLong <= 0 || text.count < configuration.splitLong || level >= 3 {
            return try nrtrInfer(tensor, width: width)
        }
        let column = splitColumn(crop)
        var halves: [String] = []
        for half in [crop.columns(0, column), crop.columns(column, crop.width)] {
            let halfWidth = tensorWidth(for: half)
            let halfTensor = self.tensor(for: half, width: halfWidth)
            halves.append(
                try nrtrRead(
                    half, tensor: halfTensor, width: halfWidth, ctcText: try ctcText(halfTensor, width: halfWidth),
                    level: level + 1))
        }
        let left = halves[0].trimmingCharacters(in: .whitespaces),
            right = halves[1].trimmingCharacters(in: .whitespaces)
        let hasHebrew = (left + right).unicodeScalars.contains { $0.value >= 0x05D0 && $0.value <= 0x05EA }
        return (hasHebrew ? [right, left] : [left, right]).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// parity: PlanECascade.rec_crops(mode="cascade").
    func recognize(
        _ crops: [BGRImage], traces: inout [OCRCropTrace], timings: inout [String: Double],
        source: OCRHints.Source = .archive, frame: BGRImage? = nil
    ) throws -> Int {
        var widths = [Int?](repeating: nil, count: crops.count)
        var start = ContinuousClock.now
        for (index, crop) in crops.enumerated() where crop.height >= 2 && crop.width >= 2 {
            let width = tensorWidth(for: crop)
            widths[index] = width
            traces[index].tensorWidth = width
        }
        var prepMS = elapsedMs(since: start)

        var bucketOrder: [Int] = []
        var buckets: [Int: [Int]] = [:]
        for (index, width) in widths.enumerated() {
            guard let width else { continue }
            if buckets[width] == nil { bucketOrder.append(width) }
            buckets[width, default: []].append(index)
        }
        var batches: [(width: Int, indices: ArraySlice<Int>)] = []
        for width in bucketOrder {
            let indexes = buckets[width]!
            let batchSize = configuration.batchLimit(width: width)
            for batchStart in stride(from: 0, to: indexes.count, by: batchSize) {
                batches.append((width, indexes[batchStart..<min(batchStart + batchSize, indexes.count)]))
            }
        }

        let workers = max(1, configuration.concurrentBatches)
        let limit = workers > 1 ? workers * 4 : 1
        var fallback: [Int] = []
        func decode(_ runner: CTCRunner, accelerated: Bool) throws -> [[CTCRecognitionCache.Prediction]] {
            try recognitionCache.resolve(
                batches[...], crops: crops, groupLimit: limit, accelerated: accelerated
            ) { missing in
                let prepStart = ContinuousClock.now
                let inputs = missing.map { width, indices -> OrtInput in
                    var pixels: [Float] = []
                    pixels.reserveCapacity(indices.count * 3 * 48 * width)
                    for index in indices { pixels.append(contentsOf: tensor(for: crops[index], width: width)) }
                    return .float32(pixels, shape: [Int64(indices.count), 3, 48, Int64(width)])
                }
                prepMS += elapsedMs(since: prepStart)
                let outputs = try runner.run(inputs, workers: workers)
                let decoded = try zip(missing, outputs).map { batch, output in
                    if accelerated {
                        try LiveCTCGraph.validate(output, width: batch.width)
                    } else {
                        try output.validate([batch.indices.count, batch.width / 8, ctcVocabulary.count])
                    }
                    let steps = output.shape[1], classes = output.shape[2]
                    return (0..<batch.indices.count).map { position in
                        let first = position * steps * classes
                        return decodeCTC(
                            output.values[first..<(first + steps * classes)], steps: steps, classes: classes)
                    }
                }
                if accelerated {
                    LiveCTCReader.recordBatches(missing.count)
                } else {
                    EnergyCounters.shared.increment(\.stockCTCBatches, by: Int64(missing.count))
                }
                return decoded
            }
        }

        func livePass() throws -> [[CTCRecognitionCache.Prediction]]? {
            guard source == .liveRing, let liveCTC, EnergySwitches.current.liveCTC, !batches.isEmpty,
                bucketOrder.allSatisfy(LiveCTCGraph.supports(width:))
            else { return nil }
            return try liveCTC.reader.attempt {
                guard let runner = try liveCTC.reader.runner(source: liveCTC.source, runtime: runtime) else {
                    return nil
                }
                return try WordReaderOperators.withWorkspace { try decode(runner, accelerated: true) }
            }
        }

        let accelerated = batches.isEmpty ? nil : try livePass()
        let decodedBatches =
            batches.isEmpty ? [] : try accelerated ?? decode(CTCRunner(session: stockCTC()), accelerated: false)
        for (batch, predictions) in zip(batches, decodedBatches) {
            for (index, decoded) in zip(batch.indices, predictions) {
                traces[index].ctcText = decoded.text
                traces[index].confidence = decoded.confidence
                if configuration.needsNRTR(text: decoded.text, confidence: decoded.confidence) {
                    fallback.append(index)
                } else {
                    traces[index].prediction = decoded.text
                }
            }
        }
        timings["rec_prep_ms"] = prepMS
        timings["rec_ctc_ms"] = elapsedMs(since: start) - prepMS

        start = ContinuousClock.now
        let selectedFallback: [Int]
        if let limit = configuration.maxNRTRFallbacks, !fallback.isEmpty {
            // In live capture, dense English terminal/UI screens produce dozens of tiny icon or
            // punctuation crops with low CTC confidence. When CTC detected zero Hebrew anywhere on
            // the frame, Vision already covers Latin text accurately—skip loading the 95 MB FP32
            // NRTR models on pure-English screens. When Hebrew IS present, prioritize Hebrew crops
            // first and bound total NRTR calls per frame.
            let frameHasHebrew = traces.contains {
                $0.ctcText.unicodeScalars.contains(where: HebrewPostProcessor.isHebrewBlock)
            }
            if frameHasHebrew {
                let prioritized = fallback.filter { index in
                    let text = traces[index].ctcText
                    if text.unicodeScalars.contains(where: HebrewPostProcessor.isHebrewBlock) { return true }
                    // In Hebrew-only live mode, retry uncertain or mixed Hebrew words
                    // without loading the attention models solely for UI noise.
                    if configuration.nrtrHebrewOnlyGate { return false }
                    let crop = crops[index]
                    let area = crop.width * crop.height
                    return traces[index].confidence < 0.35 && area >= 600 && crop.width >= 20 && crop.height >= 14
                }.sorted { lhs, rhs in
                    let lhsHeb = traces[lhs].ctcText.unicodeScalars.contains(where: HebrewPostProcessor.isHebrewBlock)
                    let rhsHeb = traces[rhs].ctcText.unicodeScalars.contains(where: HebrewPostProcessor.isHebrewBlock)
                    if lhsHeb != rhsHeb { return lhsHeb }
                    return (crops[lhs].width * crops[lhs].height) > (crops[rhs].width * crops[rhs].height)
                }
                selectedFallback = Array(prioritized.prefix(max(0, limit)))
            } else {
                selectedFallback = []
            }
            let selectedSet = Set(selectedFallback)
            for index in fallback where !selectedSet.contains(index) {
                traces[index].prediction = traces[index].ctcText
            }
        } else {
            selectedFallback = fallback
        }
        // Keep lazy NRTR sessions cached inside RivokOCR across frames so Hebrew-heavy apps
        // don't reload & re-optimize 95 MB of ONNX graphs on every frame; HebrewWorker.unload()
        // drops the entire RivokOCR instance when paused or during live calls.
        for index in selectedFallback {
            try Task.checkCancellation()
            let width = widths[index]!
            traces[index].prediction = try nrtrRead(
                crops[index], tensor: tensor(for: crops[index], width: width), width: width,
                ctcText: traces[index].ctcText)
            traces[index].usedNRTR = true
        }
        timings["rec_nrtr_ms"] = elapsedMs(since: start)
        // Preserve the raw prediction for shared cache hits, stock fallback and video.
        // Resolve the final text only after the zero-NRTR live path has settled.
        if accelerated != nil, let digits = liveCTC?.digits {
            let began = ContinuousClock.now
            try digits.recover(crops, traces: &traces, frame: frame)
            timings["rec_digits_ms"] = elapsedMs(since: began)
        }
        return selectedFallback.count
    }

    // MARK: End to end

    // Both engines operate on the same upright pixels. Ignore DBNet's unclip margin,
    // but keep a crop when Vision covers only a fragment or a neighboring row.
    static func covered(_ box: (x1: Int, y1: Int, x2: Int, y2: Int), by regions: [CGRect]) -> Bool {
        let width = CGFloat(box.x2 - box.x1), height = CGFloat(box.y2 - box.y1)
        let center = CGPoint(x: CGFloat(box.x1) + width / 2, y: CGFloat(box.y1) + height / 2)
        return regions.contains { region in
            region.contains(center)
                && region.minX <= center.x - width * 0.35 && region.maxX >= center.x + width * 0.35
                && region.height >= height * 0.5
        }
    }

    // An English line can span unrecognized Hebrew. Require agreement on a
    // majority of the detected words and keep long crops unless coverage is high.
    static func recognitionBoxes(
        _ boxes: [(x1: Int, y1: Int, x2: Int, y2: Int)], latinRegions: [CGRect], latinWords: [CGRect] = []
    ) -> [(x1: Int, y1: Int, x2: Int, y2: Int)] {
        guard boxes.count >= 16, !latinRegions.isEmpty else { return boxes }
        let coverage = boxes.map { covered($0, by: latinRegions) }
        let known = coverage.count(where: { $0 })
        guard known > boxes.count / 2 else { return boxes }
        let highCoverage = boxes.count - known <= boxes.count / 5
        return zip(boxes, coverage).compactMap { box, recognized in
            let short = box.x2 - box.x1 <= 2 * (box.y2 - box.y1)
            return recognized && (highCoverage || short || covered(box, by: latinWords)) ? nil : box
        }
    }

    struct Detection: Sendable {
        let image: BGRImage
        let boxes: [(x1: Int, y1: Int, x2: Int, y2: Int)]
        let result: OCRResult
    }

    func detect(_ image: BGRImage) throws -> Detection {
        var result = OCRResult()
        let start = ContinuousClock.now
        let boxes = try detect(image, result: &result)
        result.timings["det_ms"] = elapsedMs(since: start)
        return Detection(image: image, boxes: boxes, result: result)
    }

    func read(_ image: BGRImage) throws -> OCRResult {
        try read(detect(image), latinRegions: [])
    }

    /// Selects up to `probeCount` spatially stratified box indices for non-Hebrew-app probing,
    /// prioritizing boxes not already covered by Vision's confident Latin mask (where Hebrew lives)
    /// and skipping tiny icon artifacts so probe budget is not wasted on English UI chrome.
    static func selectProbeIndices(
        _ boxes: [(x1: Int, y1: Int, x2: Int, y2: Int)],
        probeCount: Int,
        latinRegions: [CGRect],
        latinWords: [CGRect]
    ) -> Set<Int> {
        guard probeCount > 0, boxes.count > probeCount else { return Set(boxes.indices) }
        func stratified(_ indices: [Int], limit: Int) -> [Int] {
            guard limit > 0, !indices.isEmpty else { return [] }
            if indices.count <= limit { return indices }
            let ordered = indices.sorted { a, b in
                let ay = boxes[a].y1 / 64, by = boxes[b].y1 / 64
                if ay != by { return ay < by }
                return boxes[a].x1 < boxes[b].x1
            }
            let step = Double(ordered.count) / Double(limit)
            return (0..<limit).map { ordered[min(ordered.count - 1, Int(Double($0) * step))] }
        }
        let uncovered = boxes.indices.filter { idx in
            let b = boxes[idx]
            let w = b.x2 - b.x1, h = b.y2 - b.y1
            guard w >= 14 && h >= 8 else { return false }
            return !covered(b, by: latinRegions) && !covered(b, by: latinWords)
        }
        if uncovered.count >= probeCount {
            return Set(stratified(uncovered, limit: probeCount))
        }
        var chosen = Set(uncovered)
        let remaining = boxes.indices.filter { !chosen.contains($0) }
        for idx in stratified(remaining, limit: probeCount - chosen.count) {
            chosen.insert(idx)
        }
        return chosen
    }

    /// Confirms real Hebrew presence from probe CTC traces so a single genuine 2-letter
    /// high-confidence word (e.g. "זה", "לא", "די") or 3+ letter word expands to full recognition.
    static func probeDetectsHebrew(_ traces: [OCRCropTrace]) -> Bool {
        var twoLetterHits = 0
        for trace in traces {
            let text = HebrewPostProcessor.postProcess(trace.prediction)
            let heCount = text.unicodeScalars.count(where: HebrewPostProcessor.isHebrewBlock)
            if heCount >= 3 && trace.confidence >= 0.55 { return true }
            if heCount >= 2 && trace.confidence >= 0.70 { return true }
            if heCount >= 2 && trace.confidence >= 0.60 { twoLetterHits += 1 }
        }
        return twoLetterHits >= 2
    }

    func read(
        _ detection: Detection, latinRegions: [CGRect], latinWords: [CGRect] = [],
        strictASCII: [CGRect] = [], forceFull: Bool = true, source: OCRHints.Source = .archive
    ) throws -> OCRResult {
        let image = detection.image
        var result = detection.result
        let baseBoxes: [(x1: Int, y1: Int, x2: Int, y2: Int)] =
            if forceFull && !strictASCII.isEmpty {
                // On Hebrew-dominant apps (WhatsApp/Telegram/Slack), skip pure high-confidence ASCII
                // timestamps/labels that Vision already read while keeping every Hebrew & mixed box.
                detection.boxes.filter { !Self.covered($0, by: strictASCII) }
            } else {
                detection.boxes
            }
        let allBoxes = Self.recognitionBoxes(baseBoxes, latinRegions: latinRegions, latinWords: latinWords)

        if let probeCount = configuration.hebrewProbeCount, !forceFull, allBoxes.count > probeCount {
            let probeIndices = Self.selectProbeIndices(
                allBoxes, probeCount: probeCount, latinRegions: latinRegions, latinWords: latinWords)
            var probeCrops: [BGRImage] = []
            for (idx, box) in allBoxes.enumerated() where probeIndices.contains(idx) {
                guard let crop = image.crop(box) else { continue }
                probeCrops.append(crop)
                result.crops.append(OCRCropTrace(box: box))
            }
            result.fallbackCount = try recognize(
                probeCrops, traces: &result.crops, timings: &result.timings, source: source, frame: image)
            if Self.probeDetectsHebrew(result.crops) {
                var restCrops: [BGRImage] = []
                var restTraces: [OCRCropTrace] = []
                for (idx, box) in allBoxes.enumerated() where !probeIndices.contains(idx) {
                    guard let crop = image.crop(box) else { continue }
                    restCrops.append(crop)
                    restTraces.append(OCRCropTrace(box: box))
                }
                if !restCrops.isEmpty {
                    var restTimings: [String: Double] = [:]
                    result.fallbackCount += try recognize(
                        restCrops, traces: &restTraces, timings: &restTimings, source: source, frame: image)
                    result.crops.append(contentsOf: restTraces)
                    for (k, v) in restTimings { result.timings[k, default: 0] += v }
                }
            } else {
                // Never emit a truncated probe-only stub as if it were a full-frame Hebrew observation.
                result.crops.removeAll()
            }
        } else {
            var crops: [BGRImage] = []
            for box in allBoxes {
                guard let crop = image.crop(box) else { continue }
                crops.append(crop)
                result.crops.append(OCRCropTrace(box: box))
            }
            result.fallbackCount = try recognize(
                crops, traces: &result.crops, timings: &result.timings, source: source, frame: image)
        }

        let start = ContinuousClock.now
        for trace in result.crops {
            let text = HebrewPostProcessor.postProcess(trace.prediction)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result.words.append(OCRWord(box: trace.box, text: text))
            }
        }
        let rows = HebrewPostProcessor.clusterRows(result.words)
        let directions = HebrewPostProcessor.rowDirections(rows)
        for (row, direction) in zip(rows, directions) {
            let ordered = HebrewPostProcessor.orderRow(row, direction: direction)
            let joined = ordered.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            let text = HebrewPostProcessor.fixGereshYod(joined)
            if text.isEmpty { continue }
            result.lines.append(
                OCRLine(
                    box: (
                        ordered.map(\.box.x1).min()!, ordered.map(\.box.y1).min()!, ordered.map(\.box.x2).max()!,
                        ordered.map(\.box.y2).max()!
                    ),
                    text: text, wordCount: ordered.count))
        }
        result.timings["post_ms"] = elapsedMs(since: start)
        return result
    }
}

func elapsedMs(since start: ContinuousClock.Instant) -> Double {
    let elapsed = ContinuousClock.now - start
    return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
}

// MARK: - Hebrew post-processing and reading order (heb_postprocess.py)

enum HebrewPostProcessor {
    static func isHebrewBlock(_ scalar: Unicode.Scalar) -> Bool { scalar.value >= 0x0590 && scalar.value <= 0x05FF }
    static func isRTL(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 0x0590 && scalar.value <= 0x05FF) || (scalar.value >= 0x0600 && scalar.value <= 0x077F)
    }
    /// parity: Python `c.isalpha() and ord(c) < 0x0590`.
    static func isLTRLetter(_ scalar: Unicode.Scalar) -> Bool {
        guard scalar.value < 0x0590 else { return false }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return false
        }
    }
    /// parity: Python regex `\w` on str.
    static func isWordCharacter(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "_" { return true }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
            .decimalNumber, .letterNumber, .otherNumber:
            return true
        default: return false
        }
    }
    static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.isWhitespace }

    /// normalize_quote_styles + normalize_gershayim.
    static func postProcess(_ input: String) -> String {
        var scalars: [Unicode.Scalar] = input.unicodeScalars.map { scalar in
            switch scalar.value {
            case 0x05F4, 0x201C, 0x201D: return "\""
            case 0x05F3, 0x2018, 0x2019: return "'"
            default: return scalar
            }
        }
        // 1) Hebrew '' Hebrew -> Hebrew " Hebrew (regex semantics: non-overlapping, left to right).
        var output: [Unicode.Scalar] = []
        var index = 0
        while index < scalars.count {
            if index + 3 < scalars.count, isHebrewBlock(scalars[index]), scalars[index + 1] == "'",
                scalars[index + 2] == "'",
                isHebrewBlock(scalars[index + 3])
            {
                output.append(contentsOf: [scalars[index], "\"", scalars[index + 3]])
                index += 4
            } else {
                output.append(scalars[index])
                index += 1
            }
        }
        scalars = output
        // 2) Hebrew '' followed by end / whitespace / a non-word character -> Hebrew ".
        output = []
        index = 0
        while index < scalars.count {
            if index + 2 < scalars.count, isHebrewBlock(scalars[index]), scalars[index + 1] == "'",
                scalars[index + 2] == "'"
            {
                let after = index + 3
                if after >= scalars.count || isWhitespace(scalars[after]) || !isWordCharacter(scalars[after]) {
                    output.append(contentsOf: [scalars[index], "\""])
                    index += 3
                    continue
                }
            }
            output.append(scalars[index])
            index += 1
        }
        var result = String.UnicodeScalarView()
        result.append(contentsOf: output)
        return String(result)
    }

    static let gereshYodTokens: [(String, String)] = [
        ("עויד", "עו\"ד"), ("פרופי", "פרופ'"), ("וכוי", "וכו'"), ("וגוי", "וגו'"),
        ("בגיץ", "בג\"ץ"), ("דויח", "דו\"ח"), ("צהיל", "צה\"ל"), ("ארהיב", "ארה\"ב"),
    ]
    static let gereshYodPageReferences: [(String, String)] = [("עמי", "עמ'"), ("מסי", "מס'"), ("סיק", "ס\"ק")]

    /// fix_geresh_yod_text: whole-token whitelist, then numeric-gated page / section references.
    static func fixGereshYod(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        var scalars = Array(input.unicodeScalars)
        func replace(_ tokens: [(String, String)], numericGate: Bool) {
            var output: [Unicode.Scalar] = []
            var index = 0
            scan: while index < scalars.count {
                // (?<![Hebrew]) is evaluated against the ORIGINAL text, like the regex.
                let precededByHebrew = index > 0 && isHebrewBlock(scalars[index - 1])
                if !precededByHebrew {
                    for (token, replacement) in tokens {
                        let pattern = Array(token.unicodeScalars)
                        let end = index + pattern.count
                        guard end <= scalars.count, Array(scalars[index..<end]) == pattern else { continue }
                        if numericGate {
                            // (?=\s+\d)
                            var probe = end
                            while probe < scalars.count, isWhitespace(scalars[probe]) { probe += 1 }
                            guard probe > end, probe < scalars.count,
                                scalars[probe].properties.generalCategory == .decimalNumber
                            else { continue }
                        } else if end < scalars.count, isHebrewBlock(scalars[end]) {
                            continue  // (?![Hebrew])
                        }
                        output.append(contentsOf: replacement.unicodeScalars)
                        index = end
                        continue scan
                    }
                }
                output.append(scalars[index])
                index += 1
            }
            scalars = output
        }
        replace(gereshYodTokens, numericGate: false)
        for reference in gereshYodPageReferences { replace([reference], numericGate: true) }
        var result = String.UnicodeScalarView()
        result.append(contentsOf: scalars)
        return String(result)
    }

    /// cluster_rows: y-centre clustering with tolerance max(0.5 * median height, 5) and a running-mean row centre.
    static func clusterRows(_ words: [OCRWord], rowTolerance: Double = 0.5) -> [[OCRWord]] {
        guard !words.isEmpty else { return [] }
        let heights = words.map { $0.box.y2 - $0.box.y1 }.sorted()
        let tolerance = max(Double(heights[heights.count / 2]) * rowTolerance, 5)
        // parity: Python's sort is stable; ties keep detector order.
        let indexed = words.enumerated()
            .map { (center: Double($0.element.box.y1 + $0.element.box.y2) / 2, order: $0.offset, word: $0.element) }
            .sorted { ($0.center, $0.order) < ($1.center, $1.order) }
        var rows: [[OCRWord]] = []
        var current = [indexed[0]]
        var currentY = indexed[0].center
        for item in indexed.dropFirst() {
            if abs(item.center - currentY) <= tolerance {
                current.append(item)
                currentY = current.reduce(0.0) { $0 + $1.center } / Double(current.count)
            } else {
                rows.append(current.map(\.word))
                current = [item]
                currentY = item.center
            }
        }
        rows.append(current.map(\.word))
        return rows
    }

    static func letterCounts(_ row: [OCRWord]) -> (hebrew: Int, latin: Int) {
        var hebrew = 0, latin = 0
        for word in row {
            for scalar in word.text.unicodeScalars {
                if isRTL(scalar) { hebrew += 1 } else if isLTRLetter(scalar) { latin += 1 }
            }
        }
        return (hebrew, latin)
    }

    /// row_directions(window=2, latin_ratio=4.0, min_rows=3): "ltr" override for English text quoting Hebrew.
    static func rowDirections(_ rows: [[OCRWord]], window: Int = 2, latinRatio: Double = 4.0, minRows: Int = 3)
        -> [Bool?]
    {
        let counts = rows.map(letterCounts)
        return counts.indices.map { index in
            let near = counts[max(0, index - window)...min(counts.count - 1, index + window)]
            let hebrew = near.reduce(0) { $0 + $1.hebrew }, latin = near.reduce(0) { $0 + $1.latin }
            let lettered = near.filter { $0.hebrew > 0 || $0.latin > 0 }.count
            let forceLTR =
                counts[index].hebrew > 0 && lettered >= minRows && Double(latin) >= latinRatio * Double(hebrew)
            return forceLTR ? false : nil  // false = ltr, nil = let orderRow decide
        }
    }

    enum Script { case rtl, ltr, neutral }
    static func script(of text: String) -> Script {
        if text.unicodeScalars.contains(where: isRTL) { return .rtl }
        if text.unicodeScalars.contains(where: isLTRLetter) { return .ltr }
        return .neutral
    }

    /// order_row + _restore_runs. `direction`: true = rtl, false = ltr, nil = decide from the row.
    static func orderRow(_ row: [OCRWord], direction: Bool?) -> [OCRWord] {
        func centerX(_ word: OCRWord) -> Double { Double(word.box.x1 + word.box.x2) / 2 }
        func stableSorted(descending: Bool) -> [OCRWord] {
            row.enumerated()
                .sorted { a, b in
                    let ka = descending ? -centerX(a.element) : centerX(a.element)
                    let kb = descending ? -centerX(b.element) : centerX(b.element)
                    return (ka, a.offset) < (kb, b.offset)
                }
                .map(\.element)
        }
        var rightToLeft: Bool
        if let direction {
            rightToLeft = direction
        } else {
            let scripts = stableSorted(descending: false).map { script(of: $0.text) }
            if scripts.contains(.rtl) {
                let strong = scripts.filter { $0 != .neutral }
                let counts = letterCounts(row)
                let englishLine = strong.first == .ltr && strong.last == .ltr && counts.latin >= 3 * counts.hebrew
                rightToLeft = !englishLine
            } else {
                rightToLeft = !scripts.contains(.ltr)
            }
        }
        let visual = stableSorted(descending: rightToLeft)
        let base: Script = rightToLeft ? .rtl : .ltr, other: Script = rightToLeft ? .ltr : .rtl

        var output: [OCRWord] = []
        var segment: [(word: OCRWord, script: Script)] = []
        func flush() {
            let otherIndexes = segment.indices.filter { segment[$0].script == other }
            if let first = otherIndexes.first, let last = otherIndexes.last {
                output.append(contentsOf: segment[..<first].map(\.word))
                output.append(contentsOf: segment[first...last].reversed().map(\.word))
                output.append(contentsOf: segment[(last + 1)...].map(\.word))
            } else {
                output.append(contentsOf: segment.map(\.word))
            }
            segment.removeAll()
        }
        for word in visual {
            let wordScript = script(of: word.text)
            if wordScript == base {
                flush()
                output.append(word)
            } else {
                segment.append((word, wordScript))
            }
        }
        flush()
        return output
    }
}
