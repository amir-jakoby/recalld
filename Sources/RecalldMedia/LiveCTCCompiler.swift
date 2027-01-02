import Foundation

/// The offline reference compiler (scripts/pack-live-ctc.py) audits tensor
/// definitions and proves the integer bounds. Only the exact graph it audited
/// can reach this rewrite. LiveCTCGraph checks the result before ORT sees it.
enum LiveCTCCompiler {
    private static let graphSHA = "3038001b59aa3076986fe5328bd259575abc7fbb6c27e8f3ec117804b15ccab5"
    static let domain = "com.amirjakoby.recalld.ocr"
    private static let invalid = OrtError(description: "Unsupported live OCR graph")

    static func compile(_ model: consuming Data, runtime: OrtRuntime) throws -> Data {
        try Task.checkCancellation()
        let manager = FileManager.default
        let scratch = manager.temporaryDirectory.appending(path: "recalld-ocr-" + UUID().uuidString)
        try manager.createDirectory(
            at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: scratch) }
        let url = scratch.appending(path: "optimized.onnx")
        // End the source buffer's lifetime before reading the optimized graph
        // and allocating its replacement. Each is about 20 MB.
        try runtime.exportOptimizedModel(consume model, to: url)
        try Task.checkCancellation()
        return try rewrite(Data(contentsOf: url))
    }

    // The pinned ModelProto uses only varints and fixed/length-delimited
    // fields. Slice through the original Data so unmodified tensors and
    // unknown fields retain their exact byte representation and ordering.
    private struct Field {
        let tag: Int
        let raw, payload: Data
        let number: UInt64?
    }

    private static func fields(_ data: Data) throws -> [Field] {
        var index = data.startIndex
        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard index < data.endIndex else { throw invalid }
                let byte = data[index]
                index += 1
                if shift == 63 && byte > 1 { throw invalid }
                value |= UInt64(byte & 127) << shift
                if byte < 128 { return value }
            }
            throw invalid
        }
        var result = [Field]()
        while index < data.endIndex {
            let start = index
            let key = try varint()
            let tag = Int(key >> 3)
            let size: Int
            var number: UInt64?
            switch key & 7 {
            case 0:
                number = try varint()
                size = 0
            case 1: size = 8
            case 2:
                guard let count = Int(exactly: try varint()) else { throw invalid }
                size = count
            case 5: size = 4
            default: throw invalid
            }
            guard tag > 0, size <= data.endIndex - index else { throw invalid }
            let end = index + size
            result.append(Field(tag: tag, raw: data[start..<end], payload: data[index..<end], number: number))
            index = end
        }
        return result
    }

    /// The ten selected ConvInteger weights move from [output,input,y,x]
    /// to [group,y,output-in-group,input,x]. No value is requantized.
    private struct Kernel {
        let name: Data
        let groups, rows, channels, width: Int
        let tensor: [Field]

        init?(_ tensor: [Field]) throws {
            let dims = tensor.filter { $0.tag == 1 }.compactMap(\.number)
            switch dims {
            case [128, 32, 5, 5], [256, 32, 5, 5]: groups = Int(dims[0]) / 32
            case [256, 128, 3, 3], [384, 256, 3, 3]: groups = 1
            default: return nil
            }
            rows = Int(dims[0]) / groups
            channels = Int(dims[1])
            width = Int(dims[2])
            guard let name = tensor.first(where: { $0.tag == 8 })?.payload else { throw invalid }
            self.name = name
            self.tensor = tensor
        }

        func transposed() throws -> Data {
            var data = Data()
            data.ctcNumber(1, groups)
            data.ctcNumber(1, rows * width)
            data.ctcNumber(1, channels * width)
            for field in tensor where field.tag != 1 {
                guard field.tag == 9 else {
                    data.append(field.raw)
                    continue
                }
                let count = groups * rows * channels * width * width
                guard field.payload.count == count else { throw invalid }
                var output = Data(count: count)
                output.withUnsafeMutableBytes { (dest: UnsafeMutableRawBufferPointer) in
                    field.payload.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                        var offset = 0
                        for group in 0..<groups {
                            for y in 0..<width {
                                for row in 0..<rows {
                                    let first = (group * rows + row) * channels
                                    for channel in 0..<channels {
                                        let index = ((first + channel) * width + y) * width
                                        for x in 0..<width { dest[offset + x] = src[index + x] }
                                        offset += width
                                    }
                                }
                            }
                        }
                    }
                }
                data.ctcBytes(9, output)
            }
            return data
        }
    }

    // Once the custom operators have been registered, ORT also emits that
    // domain in later stock exports and reorders the other imports. Restore
    // the offline compiler's ordering and import our audited version once.
    static func canonicalImports(_ suffixBytes: Data) throws -> Data {
        let model = try fields(suffixBytes)
        guard model.allSatisfy({ $0.tag == 8 || $0.tag == 14 }) else { throw invalid }
        let order = [
            "", "com.microsoft.experimental", "ai.onnx.ml", "ai.onnx.training", "com.microsoft",
            "ai.onnx.preview", "org.pytorch.aten", "ai.onnx.preview.training", "com.microsoft.nchwc",
        ]
        var byName: [String: Data] = [:]
        for field in model where field.tag == 8 {
            guard let name = try fields(field.payload).first(where: { $0.tag == 1 })?.payload,
                let key = String(data: name, encoding: .utf8), byName[key] == nil
            else { throw invalid }
            byName[key] = field.raw
        }
        var suffix = Data()
        for name in order {
            guard let item = byName.removeValue(forKey: name) else { throw invalid }
            suffix.append(item)
        }
        byName.removeValue(forKey: domain)
        guard byName.isEmpty else { throw invalid }
        for field in model where field.tag == 14 { suffix.append(field.raw) }
        var opset = Data()
        opset.ctcBytes(1, Data(domain.utf8))
        opset.ctcNumber(2, 1)
        suffix.ctcBytes(8, opset)
        return suffix
    }

    private static func rewrite(_ optimized: Data) throws -> Data {
        let model = try fields(optimized)
        guard let main = model.first(where: { $0.tag == 7 }), LiveCTCGraph.digest(main.payload) == graphSHA else {
            throw invalid
        }
        let body = main.payload
        let graph = try fields(body)
        var kernels = [Int: Kernel]()
        for field in graph where field.tag == 5 {
            if let kernel = try Kernel(fields(field.payload)) { kernels[field.raw.startIndex] = kernel }
        }
        let names = Set(kernels.values.map(\.name))
        var dense = 0, conv = 0, norm = 0
        var result = Data(capacity: LiveCTCGraph.byteCount)
        // Replace the length after writing directly into the final buffer.
        // This avoids a second graph-sized copy on the first live frame.
        result.append(optimized.prefix(body.startIndex))
        for field in graph {
            if field.tag == 5, let kernel = kernels[field.raw.startIndex] {
                try Task.checkCancellation()
                try result.ctcBytes(5, kernel.transposed())
                continue
            }
            guard field.tag == 1 else {
                result.append(field.raw)
                continue
            }
            let node = try fields(field.payload)
            guard let op = node.first(where: { $0.tag == 4 })?.payload else { throw invalid }
            let inputs = node.filter { $0.tag == 1 }.map(\.payload)
            var replacement = Data()
            let kind: String
            var epsilon: Data?
            if op.elementsEqual("DynamicQuantizeMatMul".utf8) {
                kind = "BoundedQuantizedDense"
                guard inputs.count == 5 else { throw invalid }
                let prefix = "recalld_live_\(dense)"
                let q = Data((prefix + "_quant").utf8)
                let scale = Data((prefix + "_scale").utf8)
                let zero = Data((prefix + "_zero").utf8)
                var quant = Data()
                quant.ctcBytes(1, inputs[0])
                for value in [q, scale, zero] { quant.ctcBytes(2, value) }
                quant.ctcBytes(3, Data(prefix.utf8))
                quant.ctcBytes(4, Data("DynamicQuantizeLinear".utf8))
                result.ctcBytes(1, quant)
                for value in [q, inputs[1], scale, zero, inputs[2], inputs[4]] { replacement.ctcBytes(1, value) }
                dense += 1
            } else if op.elementsEqual("ConvInteger".utf8), inputs.count == 4, names.contains(inputs[1]) {
                kind = "BoundedQuantizedConv"
                for value in inputs.prefix(3) { replacement.ctcBytes(1, value) }
                conv += 1
            } else if op.elementsEqual("LayerNormalization".utf8) || op.elementsEqual("SkipLayerNormalization".utf8) {
                // The audited graph uses one output and normalizes only the
                // last dimension. Move the optional residual to the final slot.
                let skip = op.elementsEqual("SkipLayerNormalization".utf8)
                guard inputs.count == (skip ? 4 : 3) else { throw invalid }
                for i in skip ? [0, 2, 3, 1] : [0, 1, 2] { replacement.ctcBytes(1, inputs[i]) }
                for attribute in node where attribute.tag == 5 {
                    let name = try fields(attribute.payload).first { $0.tag == 1 }
                    if name?.payload.elementsEqual("epsilon".utf8) == true { epsilon = attribute.raw }
                }
                guard epsilon != nil else { throw invalid }
                kind = "OrderedLayerNorm"
                norm += 1
            } else {
                result.append(field.raw)
                continue
            }
            guard let out = node.first(where: { $0.tag == 2 }), let name = node.first(where: { $0.tag == 3 }) else {
                throw invalid
            }
            replacement.append(out.raw)
            replacement.append(name.raw)
            replacement.ctcBytes(4, Data(kind.utf8))
            if let epsilon { replacement.append(epsilon) }
            replacement.ctcBytes(7, Data(domain.utf8))
            result.ctcBytes(1, replacement)
        }
        guard dense == 65, conv == 10, kernels.count == conv, norm == 43 else { throw invalid }
        var header = Data()
        header.ctcVarint(7 << 3 | 2)
        header.ctcVarint(result.count - body.startIndex)
        result.replaceSubrange(main.raw.startIndex..<body.startIndex, with: header)
        try result.append(canonicalImports(optimized[main.raw.endIndex...]))
        return result
    }
}

extension Data {
    fileprivate mutating func ctcVarint(_ value: Int) {
        var remaining = value
        while remaining >= 128 {
            append(UInt8(remaining & 127) | 128)
            remaining >>= 7
        }
        append(UInt8(remaining))
    }

    fileprivate mutating func ctcNumber(_ tag: Int, _ value: Int) {
        ctcVarint(tag << 3)
        ctcVarint(value)
    }

    fileprivate mutating func ctcBytes(_ tag: Int, _ value: Data) {
        ctcVarint(tag << 3 | 2)
        ctcVarint(value.count)
        append(value)
    }
}
