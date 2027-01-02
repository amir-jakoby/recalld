// Accelerate kernels for the pinned INT8 graph only. The domain name is part of
// its serialized ABI. File-based sessions never see these operators.
import Accelerate
import Darwin
import Synchronization
import onnxruntime

private struct InvalidOperand: Error {}

private func ascii(_ literal: StaticString) -> UnsafePointer<CChar> {
    UnsafeRawPointer(literal.utf8Start).assumingMemoryBound(to: CChar.self)
}

// The C callback tables live with this process-wide domain. No input, output,
// allocator or session context is shared between Run calls.
// SAFETY: All callback tables are fully initialized before publication and immutable thereafter.
final class WordReaderOperators: @unchecked Sendable {
    private static let shared: WordReaderOperators? = try? WordReaderOperators()
    private let api: UnsafePointer<OrtApi>
    private let domain: OpaquePointer
    private let definitions: UnsafeMutablePointer<OrtCustomOp>

    private init() throws {
        guard let api = OrtGetApiBase()?.pointee.GetApi(UInt32(ORT_API_VERSION)) else { throw InvalidOperand() }
        self.api = api
        var domain: OpaquePointer?
        try OrtRuntime.check(api, api.pointee.CreateCustomOpDomain(LiveCTCCompiler.domain, &domain))
        guard let domain else { throw InvalidOperand() }
        let defs = UnsafeMutablePointer<OrtCustomOp>.allocate(capacity: 3)
        defs.initialize(to: Self.definition(convolution: false))
        defs.advanced(by: 1).initialize(to: Self.definition(convolution: true))
        defs.advanced(by: 2).initialize(to: Self.layerNorm())
        do {
            for i in 0..<3 {
                try OrtRuntime.check(api, api.pointee.CustomOpDomain_Add(domain, defs.advanced(by: i)))
            }
        } catch {
            api.pointee.ReleaseCustomOpDomain(domain)
            defs.deinitialize(count: 3)
            defs.deallocate()
            throw error
        }
        self.domain = domain
        definitions = defs
    }

    deinit {
        api.pointee.ReleaseCustomOpDomain(domain)
        definitions.deinitialize(count: 3)
        definitions.deallocate()
    }

    static func add(to options: OpaquePointer?) throws {
        guard let owner = shared, let options else { throw InvalidOperand() }
        try OrtRuntime.check(owner.api, owner.api.pointee.AddCustomOpDomain(options, owner.domain))
    }

    // The largest converted convolution needs 1,622,016 floats. Reuse each
    // mapping across synchronous kernels. Return idle mappings to the OS at
    // the end of a recognition pass, including on error or cancellation.
    // No pointer escapes the kernel and trimming cannot free a leased buffer.
    // SAFETY: A buffer is either in the mutex or leased exclusively by one kernel.
    fileprivate final class Workspace: @unchecked Sendable {
        private static let capacity = 1_622_016
        let data: UnsafeMutablePointer<Float>

        init() throws {
            guard let raw = OrtScratch.allocate(Self.capacity * MemoryLayout<Float>.stride) else {
                throw InvalidOperand()
            }
            data = raw.bindMemory(to: Float.self, capacity: Self.capacity)
        }

        deinit { OrtScratch.release(data) }

        private struct Pool {
            var active = 0
            var free: [Workspace] = []
        }
        private static let pool = Mutex(Pool())

        static func take(_ count: Int) throws -> Workspace {
            guard (1...capacity).contains(count) else { throw InvalidOperand() }
            return try pool.withLock { $0.free.popLast() } ?? Workspace()
        }

        func recycle() {
            Self.pool.withLock { pool in
                if pool.active > 0 { pool.free.append(self) }
            }
        }

        static func begin() { pool.withLock { $0.active += 1 } }

        static func end() {
            // Don't unmap buffers while holding the mutex or while a sibling pass is active.
            let retired = pool.withLock { pool -> [Workspace] in
                pool.active -= 1
                guard pool.active == 0 else { return [] }
                defer { pool.free = [] }
                return pool.free
            }
            withExtendedLifetime(retired) {}
        }
    }

    static func withWorkspace<T>(_ body: () throws -> T) rethrows -> T {
        Workspace.begin()
        defer { Workspace.end() }
        return try body()
    }

    private static func baseDefinition() -> OrtCustomOp {
        var op = OrtCustomOp()
        op.version = UInt32(ORT_API_VERSION)
        op.GetExecutionProviderType = { _ in ascii("CPUExecutionProvider") }
        op.GetInputMemoryType = { _, _ in OrtMemTypeDefault }
        op.GetInputCharacteristic = { _, _ in INPUT_OUTPUT_REQUIRED }
        op.GetOutputCharacteristic = { _, _ in INPUT_OUTPUT_REQUIRED }
        op.GetVariadicInputMinArity = { _ in 1 }
        op.GetVariadicInputHomogeneity = { _ in 1 }
        op.GetVariadicOutputMinArity = { _ in 1 }
        op.GetVariadicOutputHomogeneity = { _ in 1 }
        op.GetOutputTypeCount = { _ in 1 }
        op.GetStartVersion = { _ in 1 }
        op.GetEndVersion = { _ in 1 }
        return op
    }

    private static func layerNorm() -> OrtCustomOp {
        var op = baseDefinition()
        op.GetName = { _ in ascii("OrderedLayerNorm") }
        op.GetInputTypeCount = { _ in 4 }
        op.GetInputCharacteristic = { _, i in i == 3 ? INPUT_OUTPUT_OPTIONAL : INPUT_OUTPUT_REQUIRED }
        op.GetInputType = { _, _ in ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT }
        op.GetOutputType = { _, _ in ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT }
        // Keep the graph's epsilon as an immutable per-node parameter. ORT
        // destroys it after all concurrent calls to this kernel have returned.
        op.CreateKernelV2 = { _, api, info, destination in
            let api = api ?? WordReaderOperators.shared!.api
            guard let info, let destination else {
                return api.pointee.CreateStatus(ORT_FAIL, "Missing layer normalization context")
            }
            var epsilon: Float = 0
            if let failure = api.pointee.KernelInfoGetAttribute_float(info, "epsilon", &epsilon) { return failure }
            guard epsilon == 1e-6 || epsilon == 1e-5 else {
                return api.pointee.CreateStatus(ORT_FAIL, "Invalid layer normalization attributes")
            }
            let parameter = UnsafeMutablePointer<Float>.allocate(capacity: 1)
            parameter.initialize(to: epsilon)
            destination.pointee = UnsafeMutableRawPointer(parameter)
            return nil
        }
        op.KernelDestroy = { context in
            let parameter = context?.assumingMemoryBound(to: Float.self)
            parameter?.deinitialize(count: 1)
            parameter?.deallocate()
        }
        op.KernelComputeV2 = { parameter, context in
            let api = WordReaderOperators.shared!.api
            do {
                guard let context, let parameter else { throw InvalidOperand() }
                let job = LocalInference(api: api, context: context)
                try job.normalize(epsilon: parameter.load(as: Float.self))
                return nil
            } catch {
                return api.pointee.CreateStatus(ORT_FAIL, "Invalid operand in live CTC normalization")
            }
        }
        return op
    }

    private static func definition(convolution: Bool) -> OrtCustomOp {
        var op = baseDefinition()
        op.CreateKernelV2 = { descriptor, _, _, destination in
            destination?.pointee = UnsafeMutableRawPointer(mutating: descriptor)
            return nil
        }
        op.KernelDestroy = { _ in }
        if convolution {
            op.GetName = { _ in ascii("BoundedQuantizedConv") }
            op.GetInputTypeCount = { _ in 3 }
            op.GetInputType = { _, i in
                i == 1 ? ONNX_TENSOR_ELEMENT_DATA_TYPE_INT8 : ONNX_TENSOR_ELEMENT_DATA_TYPE_UINT8
            }
            op.GetOutputType = { _, _ in ONNX_TENSOR_ELEMENT_DATA_TYPE_INT32 }
            op.KernelComputeV2 = { _, context in WordReaderOperators.compute(context, convolution: true) }
        } else {
            op.GetName = { _ in ascii("BoundedQuantizedDense") }
            op.GetInputTypeCount = { _ in 6 }
            op.GetInputType = { _, i in
                switch i {
                case 0, 3: ONNX_TENSOR_ELEMENT_DATA_TYPE_UINT8
                case 1: ONNX_TENSOR_ELEMENT_DATA_TYPE_INT8
                default: ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT
                }
            }
            op.GetOutputType = { _, _ in ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT }
            op.KernelComputeV2 = { _, context in WordReaderOperators.compute(context, convolution: false) }
        }
        return op
    }

    private static func compute(_ context: OpaquePointer?, convolution: Bool) -> OpaquePointer? {
        // A callback cannot be reached until the registered domain exists.
        let api = shared!.api
        do {
            guard let context else { throw InvalidOperand() }
            let job = LocalInference(api: api, context: context)
            // macOS stores this per thread. Restore the caller's mode even on failure.
            let previous = BLASGetThreading()
            guard BLASSetThreading(BLAS_THREADING_SINGLE_THREADED) == 0 else { throw InvalidOperand() }
            defer { _ = BLASSetThreading(previous) }
            if convolution { try job.convolve() } else { try job.project() }
            return nil
        } catch {
            return api.pointee.CreateStatus(ORT_FAIL, "Invalid operand in live CTC kernel")
        }
    }
}

// No pointer from the kernel context ever escapes this synchronous call.
private struct LocalInference {
    let api: UnsafePointer<OrtApi>
    let context: OpaquePointer

    private func check(_ status: OpaquePointer?) throws { try OrtRuntime.check(api, status) }

    private func input<T>(_ slot: Int, _ rank: Int, _: T.Type) throws -> (UnsafePointer<T>, [Int]) {
        var value, info: OpaquePointer?
        try check(api.pointee.KernelContext_GetInput(context, slot, &value))
        guard let value else { throw InvalidOperand() }
        try check(api.pointee.GetTensorTypeAndShape(value, &info))
        defer { api.pointee.ReleaseTensorTypeAndShapeInfo(info) }
        var actual = 0
        try check(api.pointee.GetDimensionsCount(info, &actual))
        guard actual == rank else { throw InvalidOperand() }
        var dims = [Int64](repeating: 0, count: rank)
        if rank > 0 { try check(api.pointee.GetDimensions(info, &dims, rank)) }
        var raw: UnsafeRawPointer?
        try check(api.pointee.GetTensorData(value, &raw))
        guard let raw else { throw InvalidOperand() }
        return (raw.assumingMemoryBound(to: T.self), dims.map(Int.init))
    }

    private func output<T>(_ shape: [Int], _: T.Type) throws -> UnsafeMutablePointer<T> {
        var tensor: OpaquePointer?
        try check(api.pointee.KernelContext_GetOutput(context, 0, shape.map(Int64.init), shape.count, &tensor))
        guard let tensor else { throw InvalidOperand() }
        var p: UnsafeMutableRawPointer?
        try check(api.pointee.GetTensorMutableData(tensor, &p))
        guard let p else { throw InvalidOperand() }
        return p.assumingMemoryBound(to: T.self)
    }

    func normalize(epsilon: Float) throws {
        let (x, shape) = try input(0, 3, Float.self)
        let (scale, gamma) = try input(1, 1, Float.self)
        let (bias, beta) = try input(2, 1, Float.self)
        let rows = shape[1], columns = shape[2]
        guard shape[0] == 1, (1...768).contains(rows), [128, 256, 384].contains(columns),
            gamma[0] == columns, beta[0] == columns
        else { throw InvalidOperand() }
        var count = 0
        try check(api.pointee.KernelContext_GetInputCount(context, &count))
        var residual: UnsafePointer<Float>?
        if count == 4 {
            let (skip, size) = try input(3, 3, Float.self)
            guard size == shape else { throw InvalidOperand() }
            residual = skip
        } else if count != 3 {
            throw InvalidOperand()
        }
        try OrderedLayerNorm.apply(
            x, residual: residual, scale: scale, bias: bias, epsilon: epsilon, columns: columns, rows: rows,
            output: output(shape, Float.self))
    }

    private func multiply(
        _ x: UnsafePointer<Float>, _ y: UnsafePointer<Float>, _ z: UnsafeMutablePointer<Float>,
        rows: Int, inner: Int, columns: Int
    ) {
        let m = Int32(rows), n = Int32(columns), k = Int32(inner)
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, m, n, k, 1, x, k, y, n, 0, z, n)
    }

    // The model converter checks 255 * sum(abs(weights)) < 2^24 for every output.
    // Accumulate the bounded integers first and perform the two scale/bias operations separately.
    func project() throws {
        let (x, dims) = try input(0, 3, UInt8.self)
        let (w, weights) = try input(1, 2, Int8.self)
        var scale = try input(2, 0, Float.self).0.pointee
        var shift = try -Float(input(3, 0, UInt8.self).0.pointee)
        scale *= try input(4, 0, Float.self).0.pointee
        let (bias, b) = try input(5, 1, Float.self)
        let m = dims[1], k = dims[2], n = weights[1]
        guard dims[0] == 1, (1...768).contains(m), (1...1536).contains(k), (1...1536).contains(n),
            weights[0] == k, b[0] == n, scale.isFinite, scale >= 0
        else { throw InvalidOperand() }
        let dst = try output([1, m, n], Float.self)
        let count = (m + n) * k
        let workspace = try WordReaderOperators.Workspace.take(count)
        defer { workspace.recycle() }
        let a = workspace.data
        let rhs = a.advanced(by: m * k)
        vDSP_vfltu8(x, 1, a, 1, vDSP_Length(m * k))
        vDSP_vsadd(a, 1, &shift, a, 1, vDSP_Length(m * k))
        vDSP_vflt8(w, 1, rhs, 1, vDSP_Length(k * n))
        multiply(a, rhs, dst, rows: m, inner: k, columns: n)
        vDSP_vsmul(dst, 1, &scale, dst, 1, vDSP_Length(m * n))
        for i in 0..<m {
            let row = dst.advanced(by: i * n)
            vDSP_vadd(row, 1, bias, 1, row, 1, vDSP_Length(n))
        }
    }

    func convolve() throws {
        let (x, shape) = try input(0, 4, UInt8.self)
        let (w, weights) = try input(1, 3, Int8.self)
        var shift = try -Float(input(2, 0, UInt8.self).0.pointee)
        let groups = weights[0], height = shape[2], width = shape[3]
        guard shape[0] == 1, (8...64).contains(width), width.isMultiple(of: 4),
            (shape[1] == 128 && height == 12) || (shape[1] == 256 && height == 6)
        else { throw InvalidOperand() }
        let step: Int, size: Int, channels: Int
        switch (groups, shape[1], weights[1], weights[2]) {
        case (4, 128, 160, 160), (8, 256, 160, 160):
            step = 1
            size = 5
            channels = 32
        case (1, 128, 768, 384):
            step = 2
            size = 3
            channels = 256
        case (1, 256, 1152, 768):
            step = 2
            size = 3
            channels = 384
        default: throw InvalidOperand()
        }
        let inCh = shape[1] / groups, outH = height / step
        let dst = try output([1, groups * channels, outH, width], Int32.self)
        let m = weights[1], k = weights[2], area = height * width, radius = size / 2
        let count = m * k + (m + k) * area
        let workspace = try WordReaderOperators.Workspace.take(count)
        defer { workspace.recycle() }
        let lhs = workspace.data
        let rhs = lhs.advanced(by: m * k)
        let slices = rhs.advanced(by: k * area)
        for group in 0..<groups {
            vDSP_vflt8(w.advanced(by: group * m * k), 1, lhs, 1, vDSP_Length(m * k))
            for ch in 0..<inCh {
                let src = x.advanced(by: (group * inCh + ch) * area)
                let center = rhs.advanced(by: (ch * size + radius) * area)
                vDSP_vfltu8(src, 1, center, 1, vDSP_Length(area))
                vDSP_vsadd(center, 1, &shift, center, 1, vDSP_Length(area))
                for dx in 1...radius {
                    let left = center.advanced(by: -dx * area)
                    let right = center.advanced(by: dx * area)
                    left.advanced(by: dx).update(from: center, count: area - dx)
                    right.update(from: center.advanced(by: dx), count: area - dx)
                    for y in 0..<height {
                        left[y * width] = 0
                        right[(y + 1) * width - 1] = 0
                        if dx == 2 {
                            left[y * width + 1] = 0
                            right[(y + 1) * width - 2] = 0
                        }
                    }
                }
            }
            multiply(lhs, rhs, slices, rows: m, inner: k, columns: area)
            let plane = channels * area + width
            for ch in 0..<channels {
                for y in 0..<outH {
                    let sy = y * step
                    let start = (radius * channels + ch) * area + sy * width
                    let mid = slices.advanced(by: start)
                    let row = dst.advanced(by: ((group * channels + ch) * outH + y) * width)
                    for j in 0..<width {
                        var sum = mid[j]
                        if sy > 0 { sum += mid[j - plane] }
                        if sy + 1 < height { sum += mid[j + plane] }
                        if size == 5 {
                            if sy > 1 { sum += mid[j - 2 * plane] }
                            if sy + 2 < height { sum += mid[j + 2 * plane] }
                        }
                        guard let integer = Int32(exactly: sum) else { throw InvalidOperand() }
                        row[j] = integer
                    }
                }
            }
        }
    }
}
