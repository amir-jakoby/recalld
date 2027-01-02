import Accelerate
import Foundation

/// An independent, insertion-only check on an intact live word. The input and
/// output are in logical order. Only the glyph features are in screen order.
struct LiveDigitReader: Sendable {
    private let weights: [Float]
    private static let digest = "529f25c04b4b2c5a280ad5f41ef4e4d556849e5952ff1a0c747cc8cfca1a647f"
    private static let inputs = 104, hidden = 128, classes = 40

    static let bundled: Self? = {
        guard ProcessInfo.processInfo.environment["RECALLD_LIVE_DIGITS"] != "0",
            let url = Bundle.main.url(forResource: "hebrew-digits", withExtension: "f16")
        else { return nil }
        return Self(resource: url)
    }()

    init?(resource: URL) {
        let size = 2 * ((Self.inputs + 1) * Self.hidden + (Self.hidden + 1) * Self.classes)
        guard resource.isFileURL,
            let info = try? FileManager.default.attributesOfItem(atPath: resource.path),
            info[.type] as? FileAttributeType == .typeRegular, info[.size] as? Int == size,
            let data = try? Data(contentsOf: resource), data.count == size,
            LiveCTCGraph.digest(data) == Self.digest
        else { return nil }
        // The pinned file is little-endian binary16. Inference accumulates in Float.
        weights = data.withUnsafeBytes { raw in
            stride(from: 0, to: size, by: 2).map {
                Float(raw.loadUnaligned(fromByteOffset: $0, as: Float16.self))
            }
        }
    }

    private struct Word {
        let index: Int
        let start: Int
        let digits: Int
        let letters: Int
    }

    func recover(_ crops: [BGRImage], traces: inout [OCRCropTrace], frame: BGRImage? = nil) throws {
        guard crops.count == traces.count else { return }
        var words = [Word]()
        var features = [Float]()
        for (i, crop) in crops.enumerated() {
            try Task.checkCancellation()
            let trace = traces[i]
            guard !trace.usedNRTR, trace.prediction == trace.ctcText,
                let head = Self.hebrewLength(trace.ctcText)
            else { continue }
            let first = features.count / Self.inputs
            // A Hebrew letter occupies two UTF-8 bytes. Every accepted
            // remaining byte is an ASCII digit.
            let original = trace.ctcText.utf8.count - head
            let count = Self.appendFeatures(
                crop, box: trace.box, frame: frame, letters: head, longerThan: original, to: &features)
            guard count > original else { continue }
            words.append(Word(index: i, start: first, digits: count - head, letters: head))
        }
        guard !words.isEmpty, Int32(exactly: features.count / Self.inputs) != nil else { return }
        try Task.checkCancellation()
        let scores = classify(features)
        for word in words {
            try Task.checkCancellation()
            let original = traces[word.index].ctcText
            if let repaired = Self.repair(original, word: word, scores: scores) {
                traces[word.index].prediction = repaired
            }
        }
    }

    // Exactly Hebrew letters followed by zero or more ASCII digits. Do not
    // normalize, reorder, strip punctuation, or reinterpret whitespace.
    private static func hebrewLength(_ text: String) -> Int? {
        var letters = 0
        var number = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x05D0...0x05EA where !number: letters += 1
            case 48...57 where letters > 0: number = true
            default: return nil
            }
        }
        return letters == 0 ? nil : letters
    }

    private static func repair(_ text: String, word: Word, scores: [Float]) -> String? {
        // 1...10 identify digits and 11...37 Hebrew. All other classes abstain.
        func glyph(_ offset: Int, digit: Bool) -> Int? {
            let first = (word.start + offset) * classes
            var best = first
            var second = -Float.infinity
            for i in (first + 1)..<(first + classes) {
                if scores[i] > scores[best] {
                    second = scores[best]
                    best = i
                } else {
                    second = max(second, scores[i])
                }
            }
            guard scores[best].isFinite, second.isFinite else { return nil }
            let label = best - first
            if digit {
                // Calibrated on synthetic full and partial omissions. A lone
                // glyph can be punctuation. Even beside another digit, 0,
                // 1, 5 and 6 need stronger evidence to rule out O, l, S and €.
                let lookalike = label == 1 || label == 2 || label == 6 || label == 7
                let margin: Float = word.digits == 1 ? 8 : (lookalike ? 6 : 4)
                guard scores[best] - second >= margin else { return nil }
            }
            return label
        }

        var suffix = [UInt8]()
        for j in 0..<word.digits {
            guard let k = glyph(j, digit: true), (1...10).contains(k) else { return nil }
            suffix.append(UInt8(47 + k))
        }
        // The rightmost glyph is the first logical Hebrew letter. Reuse the
        // exact original stem and require every existing digit in order.
        for (i, scalar) in text.unicodeScalars.prefix(word.letters).enumerated() {
            let column = word.digits + word.letters - 1 - i
            guard glyph(column, digit: false) == 11 + Int(scalar.value) - 0x05D0 else { return nil }
        }
        let stem = text.utf8.prefix(2 * word.letters)
        var remaining = suffix[...]
        for digit in text.utf8.dropFirst(stem.count) {
            guard let found = remaining.firstIndex(of: digit) else { return nil }
            remaining = remaining[(found + 1)...]
        }
        return String(text.prefix(word.letters)) + String(decoding: suffix, as: UTF8.self)
    }

    private typealias Box = (x1: Int, y1: Int, x2: Int, y2: Int)

    // Match BGRImage.crop's clamping before looking outside a detector box.
    private static func bounds(_ box: Box, in frame: BGRImage, width: Int, height: Int) -> Box? {
        let (pixels, overflow) = frame.width.multipliedReportingOverflow(by: frame.height)
        guard frame.width > 0, frame.height > 0, !overflow, pixels <= Int.max / 3,
            frame.data.count == pixels * 3
        else { return nil }
        let x = max(0, box.x1)
        let y = max(0, box.y1)
        let right = min(frame.width, box.x2)
        let bottom = min(frame.height, box.y2)
        guard right > x, bottom > y, right - x == width, bottom - y == height else { return nil }
        return (x, y, right, bottom)
    }

    private static func luminance(_ frame: BGRImage, _ pixel: Int) -> UInt8 {
        let i = 3 * pixel
        let b = Int(frame.data[i])
        let g = Int(frame.data[i + 1])
        let r = Int(frame.data[i + 2])
        return UInt8((b + g + g + r + 2) >> 2)
    }

    // A clipped 6 can be indistinguishable from a 5. Follow only strokes
    // already present at the detector boundary, using the same filtered
    // frame. A new, disconnected stroke could belong to another word.
    private static func closeStrokes(
        _ frame: BGRImage, box: Box, first: Int, last: Int, ink: (Int) -> Bool
    ) -> Box? {
        let (x, y, right, bottom) = box
        let height = bottom - y
        // Every contiguous new interval must touch the preceding row or
        // column. Include one empty line to prove that the stroke ended.
        func extent(
            _ start: Int, stride: Int, length: Int, outward: Int, visible: Int, room: Int
        ) -> Int? {
            guard (0..<length).contains(where: { ink(start + $0 * stride) }) else { return 0 }
            var edge = start
            var distance = 0
            while distance < visible, distance < room {
                var anyInk = false
                var inRun = false
                var connected = false
                for i in 0..<length {
                    let pixel = edge + i * stride
                    if ink(pixel + outward) {
                        anyInk = true
                        inRun = true
                        connected = connected || ink(pixel)
                    } else if inRun {
                        guard connected else { return nil }
                        inRun = false
                        connected = false
                    }
                }
                guard !inRun || connected else { return nil }
                distance += 1
                if !anyInk { return distance }
                edge += outward
            }
            return nil
        }

        let row = frame.width
        var l = x
        var t = y
        var r = right
        var b = bottom
        // Require the detector to have seen at least half of each outer
        // run and of the word height. A line through the word must stop
        // recovery instead of extending the word into another cell.
        while b - t <= 2 * height {
            guard
                let left = extent(
                    t * row + l, stride: row, length: b - t, outward: -1,
                    visible: first - (x - l), room: l),
                let end = extent(
                    t * row + r - 1, stride: row, length: b - t, outward: 1,
                    visible: last - (r - right), room: row - r)
            else { return nil }
            l -= left
            r += end
            // Use the new width so each exposed corner is checked too.
            guard
                let top = extent(
                    t * row + l, stride: 1, length: r - l, outward: -row,
                    visible: height, room: t),
                let down = extent(
                    (b - 1) * row + l, stride: 1, length: r - l, outward: row,
                    visible: height, room: frame.height - b)
            else { return nil }
            if top + down == 0 { return (l, t, r, b) }
            t -= top
            b += down
        }
        return nil
    }

    private static func appendFeatures(
        _ crop: BGRImage, box: Box, frame: BGRImage?, expectedRuns: Int? = nil,
        letters: Int, longerThan original: Int, to output: inout [Float]
    ) -> Int {
        let w = crop.width
        let h = crop.height
        let (pixels, overflow) = w.multipliedReportingOverflow(by: h)
        guard w > 0, h > 0, !overflow, pixels <= Int.max / 510, crop.data.count == pixels * 3 else {
            return 0
        }

        // The detector can cut through an outer stroke. Infer polarity from
        // the entire crop, so corners need not contain background.
        var gray = [UInt8](repeating: 0, count: w * h)
        var minColumn = [UInt8](repeating: 255, count: w)
        var maxColumn = [UInt8](repeating: 0, count: w)
        // Separate contiguous loops let the compiler vectorize the BGR
        // conversion and the reduction. The largest lane sum is 1,022.
        var sum = 0
        for i in 0..<pixels {
            let k = 3 * i
            let b = UInt16(crop.data[k])
            let g = UInt16(crop.data[k + 1])
            let r = UInt16(crop.data[k + 2])
            gray[i] = UInt8(truncatingIfNeeded: (b &+ g &+ g &+ r &+ 2) >> 2)
        }
        for i in 0..<pixels { sum &+= Int(gray[i]) }
        for y in 0..<h {
            for x in 0..<w {
                let value = gray[y * w + x]
                minColumn[x] = min(minColumn[x], value)
                maxColumn[x] = max(maxColumn[x], value)
            }
        }
        let lo = Int(minColumn.min()!)
        let hi = Int(maxColumn.max()!)
        let span = hi - lo
        guard span >= 32 else { return 0 }
        let light = sum * 2 > gray.count * (hi + lo)
        let background = light ? hi : lo
        // The same 54% contrast projection used to generate training labels.
        let threshold = (54 * span + 99) / 100
        var runs = [Range<Int>]()
        var left = 0
        func columnInk(_ x: Int) -> Int {
            light ? hi - Int(minColumn[x]) : Int(maxColumn[x]) - lo
        }
        for x in 0..<w {
            if columnInk(x) < threshold {
                if left < x { runs.append(left..<x) }
                left = x + 1
            }
        }
        if left < w { runs.append(left..<w) }
        guard runs.count > original, expectedRuns == nil || expectedRuns == runs.count else { return 0 }
        func ink(_ value: UInt8) -> Bool {
            (light ? hi - Int(value) : Int(value) - lo) >= threshold
        }
        let visible = frame.flatMap { bounds(box, in: $0, width: w, height: h) }
        guard frame == nil || visible != nil else { return 0 }
        if runs[0].lowerBound == 0 || runs[runs.count - 1].upperBound == w
            || gray.prefix(w).contains(where: ink) || gray.suffix(w).contains(where: ink)
        {
            guard expectedRuns == nil, let frame, let visible,
                let extended = closeStrokes(
                    frame, box: visible, first: runs[0].count, last: runs[runs.count - 1].count,
                    ink: { ink(luminance(frame, $0)) }),
                let whole = frame.crop(extended)
            else { return 0 }
            // Recheck once. A second request for extension always abstains.
            return appendFeatures(
                whole, box: extended, frame: frame, expectedRuns: runs.count,
                letters: letters, longerThan: original, to: &output)
        }

        var top = h
        var bottom = 0
        // A row spans exactly w bytes. The product and length were checked
        // before allocation. Subtraction is always from the brighter value.
        gray.withUnsafeMutableBufferPointer { gray in
            let base = gray.baseAddress!
            let bg = UInt8(background)
            for y in 0..<h {
                let line = base + y * w
                var peak: UInt8 = 0
                for x in 0..<w {
                    let ink = light ? bg &- line[x] : line[x] &- bg
                    line[x] = ink
                    peak = max(peak, ink)
                }
                if Int(peak) * 2 >= span {
                    top = min(top, y)
                    bottom = y + 1
                }
            }
        }
        // Resizing can make adjacent digits touch only at a corner. Separate
        // an over-wide pair only between two other digits and only where no
        // row connects the two columns. At an outer edge a detached stroke
        // could be currency or punctuation instead.
        for i in stride(from: runs.count - letters - 2, through: 1, by: -1) {
            let run = runs[i]
            guard run.count > bottom - top else { continue }
            for col in (run.lowerBound + 1)..<run.upperBound {
                let connected = (top..<bottom).contains { y in
                    let index = y * w + col
                    return Int(gray[index - 1]) >= threshold && Int(gray[index]) >= threshold
                }
                if connected { continue }
                runs[i] = run.lowerBound..<col
                runs.insert(col..<run.upperBound, at: i + 1)
                break
            }
        }
        let digits = runs.count - letters
        var vertical = [Range<Int>]()
        var digitHeight = 0
        var shortestDigit = h
        var widestDigit = 0
        var highestBaseline = bottom
        var lowestBaseline = top
        var widestGap = 0
        for (i, run) in runs.enumerated() {
            func blank(_ y: Int) -> Bool {
                for x in run where Int(gray[y * w + x]) >= threshold { return false }
                return true
            }
            var first = top
            var end = bottom
            while first < end && blank(first) { first += 1 }
            while first < end && blank(end - 1) { end -= 1 }
            guard first < end else { return 0 }
            vertical.append(first..<end)
            if i < digits {
                digitHeight = max(digitHeight, end - first)
                shortestDigit = min(shortestDigit, end - first)
                widestDigit = max(widestDigit, run.count)
                highestBaseline = min(highestBaseline, end)
                lowestBaseline = max(lowestBaseline, end)
                widestGap = max(widestGap, runs[i + 1].lowerBound - run.upperBound)
            }
        }
        // A touching comma can make a digit both wider and taller. Compare
        // it against its peers. Also reject short operators such as '+'.
        guard widestDigit <= shortestDigit, shortestDigit * 4 > digitHeight * 3,
            (lowestBaseline - highestBaseline) * 6 <= shortestDigit
        else { return 0 }

        // The detector can combine neighboring cells. A space can also go
        // missing in the original read. Require continuous digit spacing up
        // to and including the boundary with the first Hebrew glyph.
        guard widestGap * 3 <= digitHeight else { return 0 }

        // A detector can cut between two digits without clipping any ink.
        // Check half a digit height beyond the first visible glyph. Nearby
        // ink can veto the repair, never contribute characters to it.
        let faint = (threshold + 1) / 2
        let start = runs[0].lowerBound
        let extent = digitHeight / 2 + 1
        let firstColumn = max(0, start - extent)
        if let frame, let visible, extent > start {
            let left = max(0, visible.x1 + start - extent)
            for y in top..<bottom {
                let row = (visible.y1 + y) * frame.width
                for x in left..<visible.x1 {
                    let value = Int(luminance(frame, row + x))
                    if (light ? hi - value : value - lo) >= faint { return 0 }
                }
            }
        }
        // A faint leading digit can also be entirely inside the box. Skip
        // antialiasing that reaches the first digit without a break.
        if (firstColumn..<start).contains(where: { columnInk($0) >= faint }) {
            for y in top..<bottom {
                let row = y * w
                var clear = false
                for x in stride(from: start, through: firstColumn, by: -1) {
                    if Int(gray[row + x]) < faint {
                        clear = true
                    } else if clear {
                        return 0
                    }
                }
            }
        }

        // A small separator can disappear from the column projection. Look
        // for faint ink with clear space on both sides on the same row.
        // A soft edge connected to either adjacent glyph is not a separator.
        for i in 0..<digits {
            let gap = runs[i].upperBound..<runs[i + 1].lowerBound
            // The gap before a narrow letter such as yod can hide a space
            // even at a quarter of the digit height. A single clear column
            // between small characters is common after downscaling.
            guard gap.contains(where: { columnInk($0) >= faint }) else {
                if gap.count * 3 == digitHeight { return 0 }
                if i + 1 == digits, gap.count > 1, gap.count * 4 >= digitHeight { return 0 }
                continue
            }
            for y in 0..<h {
                let base = y * w
                var ink = Int(gray[base + gap.lowerBound - 1]) >= faint
                var detached = false
                for x in gap {
                    let next = Int(gray[base + x]) >= faint
                    if !ink && next { detached = true }
                    if detached && !next { return 0 }
                    ink = next
                }
                if detached && Int(gray[base + gap.upperBound]) < faint { return 0 }
            }
        }

        // Twice the center distance between successive silhouettes. Narrow
        // monospace O and proportional 0 overlap in isolation. Include the
        // surrounding and word-wide spacing in each glyph's features.
        func advance(_ i: Int) -> Int {
            runs[i].lowerBound - runs[i - 1].lowerBound + (runs[i].upperBound - runs[i - 1].upperBound)
        }
        var loStep = Int.max
        var hiStep = 0
        for i in 1..<runs.count {
            let step = advance(i)
            loStep = min(loStep, step)
            hiStep = max(hiStep, step)
        }
        // Slanted letters can project across a space, even for narrow
        // endings. Check the actual gap on a shared row. A curved digit
        // beside a fixed-width letter has extra whitespace even when the
        // centers are as close as the tightest other pair in the word.
        let digit = runs[digits - 1]
        let letter = runs[digits]
        let tight = runs.count > 2 && advance(digits) == loStep
        let maxGap = tight ? digitHeight / 3 : min(digitHeight / 3, (digitHeight + 3) / 4)
        let close = (top..<bottom).contains { y in
            let row = y * w
            guard let last = digit.last(where: { Int(gray[row + $0]) >= threshold }),
                let first = letter.first(where: { Int(gray[row + $0]) >= threshold })
            else { return false }
            return first - last - 1 <= maxGap
        }
        guard close else { return 0 }

        let scale = 2 / Float(bottom - top)

        for i in runs.indices {
            let run = runs[i]
            let extent = vertical[i]
            appendGlyph(run, extent, gray: gray, width: w, span: span, bounds: top..<bottom, to: &output)
            output.append(Float(loStep) * scale)
            output.append(Float(hiStep) * scale)
            output.append(i > 0 ? Float(advance(i)) * scale : 0)
            output.append(i + 1 < runs.count ? Float(advance(i + 1)) * scale : 0)
        }
        return runs.count
    }

    /// Bilinear half-pixel sampling followed by four normalized shape features.
    private static func appendGlyph(
        _ run: Range<Int>, _ extent: Range<Int>, gray: [UInt8], width w: Int, span: Int,
        bounds: Range<Int>,
        to output: inout [Float]
    ) {
        let geometryScale = 4 / Float(bounds.count)
        let top = bounds.lowerBound
        let bottom = bounds.upperBound
        let first = extent.lowerBound
        let end = extent.upperBound
        let scale = 1 / Float(span)
        // The same eight horizontal coordinates apply to all twelve rows.
        func axis(_ index: Int, _ count: Int, _ source: Range<Int>) -> (Int, Int, Float) {
            let offset = (Float(index) + 0.5) * Float(source.count) / Float(count) - 0.5
            let position = min(
                Float(source.upperBound - 1),
                max(Float(source.lowerBound), Float(source.lowerBound) + offset))
            let first = Int(position)
            return (first, min(first + 1, source.upperBound - 1), position - Float(first))
        }
        var columns: InlineArray<8, (Int, Int, Float)> = .init(repeating: (0, 0, 0))
        for col in 0..<8 { columns[col] = axis(col, 8, run) }
        for row in 0..<12 {
            let (y0, y1, fy) = axis(row, 12, extent)
            for col in 0..<8 {
                let (x0, x1, fx) = columns[col]
                let a = Float(gray[y0 * w + x0])
                let b = Float(gray[y0 * w + x1])
                let c = Float(gray[y1 * w + x0])
                let d = Float(gray[y1 * w + x1])
                let above = a + fx * (b - a)
                let below = c + fx * (d - c)
                output.append((above + fy * (below - above)) * scale)
            }
        }
        output.append(Float(end - first) * geometryScale)
        output.append(Float(run.count) * geometryScale)
        output.append(Float(bottom - end) * geometryScale)
        output.append(Float(first - top) * geometryScale)
    }

    private func classify(_ features: [Float]) -> [Float] {
        let rows = features.count / Self.inputs
        func layer(_ x: [Float], from k: Int, to n: Int, offset: Int, relu: Bool) -> [Float] {
            var result = [Float](repeating: 0, count: rows * n)
            let cols = Int32(n)
            let inner = Int32(k)
            weights.withUnsafeBufferPointer { weights in
                let matrix = weights.baseAddress! + offset
                // For 104 × 128 and 128 × 40 on M3 Max, matrix-matrix
                // overtakes per-glyph matrix-vector at 4 and 5 rows.
                if rows < (relu ? 4 : 5) {
                    x.withUnsafeBufferPointer { input in
                        result.withUnsafeMutableBufferPointer { output in
                            for row in 0..<rows {
                                cblas_sgemv(
                                    CblasRowMajor, CblasTrans, inner, cols, 1, matrix, cols,
                                    input.baseAddress! + row * k, 1, 0, output.baseAddress! + row * n, 1)
                            }
                        }
                    }
                } else {
                    cblas_sgemm(
                        CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(rows), cols,
                        inner, 1, x, inner, matrix, cols, 0, &result, cols)
                }
                let bias = matrix + k * n
                for i in stride(from: 0, to: result.count, by: n) {
                    for j in 0..<n {
                        let value = result[i + j] + bias[j]
                        result[i + j] = relu ? max(0, value) : value
                    }
                }
            }
            return result
        }
        let hidden = layer(features, from: Self.inputs, to: Self.hidden, offset: 0, relu: true)
        return layer(
            hidden, from: Self.hidden, to: Self.classes, offset: (Self.inputs + 1) * Self.hidden,
            relu: false)
    }
}
