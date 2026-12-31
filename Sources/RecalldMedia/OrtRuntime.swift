// Minimal Swift 6 wrapper over the ONNX Runtime C API (no Objective-C bindings needed).
import Foundation
import Synchronization
import onnxruntime

struct OrtError: Error, CustomStringConvertible { let description: String }

/// Call during executable startup and before any ORT call, including in test hosts.
/// The 1.32.0 binary queues telemetry as soon as CreateEnv runs.
public enum MediaRuntime {
    public static func prepare() throws {
        guard setenv("ORT_DISABLE_TELEMETRY", "1", 1) == 0 else {
            throw OrtError(description: "Cannot disable ORT telemetry")
        }
    }
}

/// Return large, short-lived inference buffers directly to the VM system.
/// The default heap can keep hundreds of MB of empty large allocations dirty.
enum OrtScratch {
    static let threshold = 256 * 1024
    static let alignment = 64

    static func allocate(_ size: Int) -> UnsafeMutableRawPointer? {
        guard size > 0, size <= Int.max - alignment else { return nil }
        let count = size + alignment
        let base: UnsafeMutableRawPointer
        if size >= threshold {
            guard let address = mmap(nil, count, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
                address != MAP_FAILED
            else { return nil }
            base = address
        } else {
            var address: UnsafeMutableRawPointer?
            guard posix_memalign(&address, alignment, count) == 0, let address else { return nil }
            base = address
        }
        // The private prefix preserves the alignment required by the CPU kernels.
        base.storeBytes(of: size, as: Int.self)
        return base.advanced(by: alignment)
    }

    static func release(_ address: UnsafeMutableRawPointer?) {
        guard let address else { return }
        // SAFETY: ORT pairs Free with Alloc or Reserve on this same allocator.
        let base = address.advanced(by: -alignment)
        let size = base.load(as: Int.self)
        if size >= threshold {
            munmap(base, size + alignment)
        } else {
            free(base)
        }
    }

    // ORT environments can be shared and registering a second allocator replaces
    // the first. Keep one stateless callback table alive for the process lifetime.
    // SAFETY: Initialized once, the C table is immutable and contains no session data.
    private final class Callbacks: @unchecked Sendable {
        let pointer: UnsafeMutablePointer<OrtAllocator>

        init() {
            var callbacks = OrtAllocator()
            callbacks.version = UInt32(ORT_API_VERSION)
            callbacks.Alloc = { _, size in OrtScratch.allocate(size) }
            callbacks.Reserve = callbacks.Alloc
            callbacks.Free = { _, address in OrtScratch.release(address) }
            callbacks.Info = { _ in
                guard let api = OrtGetApiBase()?.pointee.GetApi(UInt32(ORT_API_VERSION)) else { return nil }
                var cpu: UnsafeMutablePointer<OrtAllocator>?
                if let status = api.pointee.GetAllocatorWithDefaultOptions(&cpu) {
                    api.pointee.ReleaseStatus(status)
                    return nil
                }
                return cpu?.pointee.Info(cpu)
            }
            pointer = .allocate(capacity: 1)
            pointer.initialize(to: callbacks)
        }

        deinit {
            pointer.deinitialize(count: 1)
            pointer.deallocate()
        }
    }

    private static let shared = Callbacks()

    static func register(_ api: UnsafePointer<OrtApi>, _ env: OpaquePointer) -> Bool {
        if let status = api.pointee.RegisterAllocator(env, shared.pointer) {
            api.pointee.ReleaseStatus(status)
            return false
        }
        return true
    }
}

/// One environment per process. Not Sendable: confine to the OCR worker.
final class OrtRuntime {
    // ORT registers allocators and the first custom domain in shared registries.
    // Protect concurrent cold starts, including stock sessions reading those maps.
    // Run calls never hold this lock.
    fileprivate static let creation = Mutex(())
    let api: UnsafePointer<OrtApi>
    let env: OpaquePointer
    let cpuMemory: OpaquePointer
    let allocator: UnsafeMutablePointer<OrtAllocator>
    let usesScratch: Bool

    init(intraOpThreads: Int32 = 1) throws {
        try MediaRuntime.prepare()
        guard let base = OrtGetApiBase(), let api = base.pointee.GetApi(UInt32(ORT_API_VERSION)) else {
            throw OrtError(description: "ORT API version \(ORT_API_VERSION) unavailable")
        }
        self.api = api
        var threading: OpaquePointer?
        try Self.check(api, api.pointee.CreateThreadingOptions(&threading))
        defer { api.pointee.ReleaseThreadingOptions(threading) }
        try Self.check(api, api.pointee.SetGlobalIntraOpNumThreads(threading, max(1, intraOpThreads)))
        try Self.check(api, api.pointee.SetGlobalInterOpNumThreads(threading, 1))
        // Never busy-spin background OCR worker threads: spinning starves interactive Metal/UI apps.
        try Self.check(api, api.pointee.SetGlobalSpinControl(threading, 0))
        var env: OpaquePointer?
        try Self.check(
            api, api.pointee.CreateEnvWithGlobalThreadPools(ORT_LOGGING_LEVEL_FATAL, "recalld", threading, &env))
        guard let env else { throw OrtError(description: "Missing ORT environment") }
        do {
            try Self.check(api, api.pointee.DisableTelemetryEvents(env))
            var allocator: UnsafeMutablePointer<OrtAllocator>?
            try Self.check(api, api.pointee.GetAllocatorWithDefaultOptions(&allocator))
            var memory: OpaquePointer?
            try Self.check(api, api.pointee.CreateCpuMemoryInfo(OrtDeviceAllocator, OrtMemTypeDefault, &memory))
            guard let memory, let allocator else { throw OrtError(description: "Missing ORT allocator") }
            self.env = env
            self.allocator = allocator
            cpuMemory = memory
            usesScratch = Self.creation.withLock { _ in OrtScratch.register(api, env) }
        } catch {
            api.pointee.ReleaseEnv(env)
            throw error
        }
    }

    deinit {
        api.pointee.ReleaseMemoryInfo(cpuMemory)
        api.pointee.ReleaseEnv(env)
    }

    var versionString: String { String(cString: OrtGetApiBase().pointee.GetVersionString()!) }

    /// Export the CPU optimizer's graph once. Use the checked bytes rather
    /// than reopening the model while a model-pack update may be in progress.
    func exportOptimizedModel(_ bytes: consuming Data, to url: URL) throws {
        var options: OpaquePointer?
        try check(api.pointee.CreateSessionOptions(&options))
        defer { api.pointee.ReleaseSessionOptions(options) }
        try check(api.pointee.DisablePerSessionThreads(options))
        try check(api.pointee.DisableCpuMemArena(options))
        try check(api.pointee.SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL))
        try check(api.pointee.SetOptimizedModelFilePath(options, url.path))
        try Self.creation.withLock { _ in
            var session: OpaquePointer?
            defer { if let session { api.pointee.ReleaseSession(session) } }
            try bytes.withUnsafeBytes { data in
                try check(api.pointee.CreateSessionFromArray(env, data.baseAddress, data.count, options, &session))
            }
        }
    }

    static func check(_ api: UnsafePointer<OrtApi>, _ status: OpaquePointer?) throws {
        guard let status else { return }
        let message = String(cString: api.pointee.GetErrorMessage(status)!)
        api.pointee.ReleaseStatus(status)
        throw OrtError(description: message)
    }

    func check(_ status: OpaquePointer?) throws { try Self.check(api, status) }
}

struct OrtTensorInfo {
    let name: String
    let elementType: ONNXTensorElementDataType
    let dimensions: [Int64]  // -1 = dynamic
    let symbolic: [String]

    var shapeDescription: String {
        "[" + zip(dimensions, symbolic).map { $0 < 0 ? ($1.isEmpty ? "?" : $1) : String($0) }.joined(separator: ", ")
            + "]"
    }
    var typeDescription: String {
        switch elementType {
        case ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT: "float32"
        case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64: "int64"
        case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT32: "int32"
        case ONNX_TENSOR_ELEMENT_DATA_TYPE_UINT8: "uint8"
        case ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16: "float16"
        default: "type(\(elementType.rawValue))"
        }
    }
}

enum OrtInput {
    case float32([Float], shape: [Int64])
    case int64([Int64], shape: [Int64])
}

struct OrtFloatOutput {
    let shape: [Int]
    let values: [Float]

    func validate(_ expected: [Int]) throws {
        guard shape == expected else { throw OrtError(description: "Unexpected OCR tensor shape") }
        var count = 1
        for axis in expected {
            guard axis > 0, count <= values.count / axis else {
                throw OrtError(description: "Invalid OCR tensor size")
            }
            count *= axis
        }
        guard count == values.count else { throw OrtError(description: "Unexpected OCR tensor size") }
    }
}

final class OrtSession {
    let runtime: OrtRuntime
    let session: OpaquePointer
    let inputs: [OrtTensorInfo]
    let outputs: [OrtTensorInfo]

    private enum Model {
        case file(String)
        case live(LiveCTCGraph)
    }

    convenience init(runtime: OrtRuntime, modelPath: String, useCoreML: Bool = false) throws {
        try self.init(runtime: runtime, model: .file(modelPath), useCoreML: useCoreML)
    }

    convenience init(runtime: OrtRuntime, graph: LiveCTCGraph) throws {
        try self.init(runtime: runtime, model: .live(graph), useCoreML: false)
    }

    private init(runtime: OrtRuntime, model: Model, useCoreML: Bool) throws {
        self.runtime = runtime
        let api = runtime.api
        var options: OpaquePointer?
        try runtime.check(api.pointee.CreateSessionOptions(&options))
        defer { api.pointee.ReleaseSessionOptions(options) }
        try runtime.check(api.pointee.SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL))
        // With one intra-op thread, each crop runs directly on its calling thread.
        try runtime.check(api.pointee.DisablePerSessionThreads(options))
        // Disable ORT's unshrinkable BFC CPU arena so multi-hundred-MB inference scratch buffers
        // return to the OS immediately instead of pinning >1 GB of dirty memory while idle.
        try runtime.check(api.pointee.DisableCpuMemArena(options))
        if runtime.usesScratch {
            try runtime.check(api.pointee.AddSessionConfigEntry(options, "session.use_env_allocators", "1"))
        }
        try runtime.check(api.pointee.AddSessionConfigEntry(options, "session.intra_op.allow_spinning", "0"))
        try runtime.check(api.pointee.AddSessionConfigEntry(options, "session.inter_op.allow_spinning", "0"))
        try runtime.check(api.pointee.AddSessionConfigEntry(options, "session.set_denormal_as_zero", "1"))
        if useCoreML {
            let flags = UInt32(COREML_FLAG_ENABLE_ON_SUBGRAPH.rawValue)
            if let status = OrtSessionOptionsAppendExecutionProvider_CoreML(options, flags) {
                api.pointee.ReleaseStatus(status)
            }
        }
        var session: OpaquePointer?
        try OrtRuntime.creation.withLock { _ in
            switch model {
            case .file(let path):
                try runtime.check(api.pointee.CreateSession(runtime.env, path, options, &session))
            case .live(let graph):
                try WordReaderOperators.add(to: options)
                try graph.bytes.withUnsafeBytes { data in
                    try runtime.check(
                        api.pointee.CreateSessionFromArray(runtime.env, data.baseAddress, data.count, options, &session)
                    )
                }
            }
        }
        guard let session else { throw OrtError(description: "Missing ORT session") }
        do {
            inputs = try Self.describe(runtime, session, isInput: true)
            outputs = try Self.describe(runtime, session, isInput: false)
            guard !inputs.isEmpty, outputs.count == 1,
                outputs[0].elementType == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT
            else { throw OrtError(description: "Unexpected OCR graph") }
            self.session = session
        } catch {
            api.pointee.ReleaseSession(session)
            throw error
        }
    }

    deinit { runtime.api.pointee.ReleaseSession(session) }

    private static func describe(_ runtime: OrtRuntime, _ session: OpaquePointer, isInput: Bool) throws
        -> [OrtTensorInfo]
    {
        let api = runtime.api
        var count = 0
        try runtime.check(
            isInput
                ? api.pointee.SessionGetInputCount(session, &count) : api.pointee.SessionGetOutputCount(session, &count)
        )
        return try (0..<count).map { index in
            var rawName: UnsafeMutablePointer<CChar>?
            try runtime.check(
                isInput
                    ? api.pointee.SessionGetInputName(session, index, runtime.allocator, &rawName)
                    : api.pointee.SessionGetOutputName(session, index, runtime.allocator, &rawName))
            guard let rawName else { throw OrtError(description: "Missing OCR tensor name") }
            let name = String(cString: rawName)
            _ = api.pointee.AllocatorFree(runtime.allocator, rawName)

            var typeInfo: OpaquePointer?
            try runtime.check(
                isInput
                    ? api.pointee.SessionGetInputTypeInfo(session, index, &typeInfo)
                    : api.pointee.SessionGetOutputTypeInfo(session, index, &typeInfo))
            defer { api.pointee.ReleaseTypeInfo(typeInfo) }
            var tensorInfo: OpaquePointer?
            try runtime.check(api.pointee.CastTypeInfoToTensorInfo(typeInfo, &tensorInfo))
            guard let tensorInfo else { throw OrtError(description: "Missing OCR tensor metadata") }
            var elementType = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED
            try runtime.check(api.pointee.GetTensorElementType(tensorInfo, &elementType))
            var rank = 0
            try runtime.check(api.pointee.GetDimensionsCount(tensorInfo, &rank))
            var dimensions = [Int64](repeating: 0, count: rank)
            try runtime.check(api.pointee.GetDimensions(tensorInfo, &dimensions, rank))
            var symbols = [UnsafePointer<CChar>?](repeating: nil, count: rank)
            try runtime.check(api.pointee.GetSymbolicDimensions(tensorInfo, &symbols, rank))
            return OrtTensorInfo(
                name: name, elementType: elementType, dimensions: dimensions,
                symbolic: symbols.map { $0.map { String(cString: $0) } ?? "" })
        }
    }

    /// Runs the session; every requested output must be float32.
    func run(_ feeds: [(name: String, value: OrtInput)], outputs outputNames: [String]? = nil) throws
        -> [OrtFloatOutput]
    {
        let api = runtime.api
        let names = outputNames ?? outputs.map(\.name)
        var values: [OpaquePointer?] = []

        // Keep input storage alive (and pinned) for the duration of Run.
        var floatStorage: [UnsafeMutableBufferPointer<Float>] = []
        var intStorage: [UnsafeMutableBufferPointer<Int64>] = []
        defer {
            values.forEach { api.pointee.ReleaseValue($0) }
            floatStorage.forEach { $0.deallocate() }
            intStorage.forEach { $0.deallocate() }
        }
        for feed in feeds {
            var value: OpaquePointer?
            switch feed.value {
            case .float32(let data, let shape):
                let storage = UnsafeMutableBufferPointer<Float>.allocate(capacity: data.count)
                _ = storage.initialize(from: data)
                floatStorage.append(storage)
                try runtime.check(
                    api.pointee.CreateTensorWithDataAsOrtValue(
                        runtime.cpuMemory, storage.baseAddress, data.count * MemoryLayout<Float>.stride, shape,
                        shape.count,
                        ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &value))
            case .int64(let data, let shape):
                let storage = UnsafeMutableBufferPointer<Int64>.allocate(capacity: data.count)
                _ = storage.initialize(from: data)
                intStorage.append(storage)
                try runtime.check(
                    api.pointee.CreateTensorWithDataAsOrtValue(
                        runtime.cpuMemory, storage.baseAddress, data.count * MemoryLayout<Int64>.stride, shape,
                        shape.count,
                        ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &value))
            }
            values.append(value)
        }

        let inputNames: [UnsafeMutablePointer<CChar>?] = feeds.map { strdup($0.name) }
        let outNames: [UnsafeMutablePointer<CChar>?] = names.map { strdup($0) }
        defer { (inputNames + outNames).forEach { free($0) } }
        let inputNamePointers: [UnsafePointer<CChar>?] = inputNames.map { UnsafePointer($0) }
        let outputNamePointers: [UnsafePointer<CChar>?] = outNames.map { UnsafePointer($0) }
        let inputValues = values
        var results = [OpaquePointer?](repeating: nil, count: names.count)
        defer { results.forEach { if let value = $0 { api.pointee.ReleaseValue(value) } } }
        try runtime.check(
            api.pointee.Run(
                session, nil, inputNamePointers, inputValues, feeds.count, outputNamePointers, names.count, &results))

        return try results.map { result in
            var info: OpaquePointer?
            try runtime.check(api.pointee.GetTensorTypeAndShape(result, &info))
            defer { api.pointee.ReleaseTensorTypeAndShapeInfo(info) }
            var rank = 0
            try runtime.check(api.pointee.GetDimensionsCount(info, &rank))
            var dimensions = [Int64](repeating: 0, count: rank)
            try runtime.check(api.pointee.GetDimensions(info, &dimensions, rank))
            var count = 0
            try runtime.check(api.pointee.GetTensorShapeElementCount(info, &count))
            var raw: UnsafeMutableRawPointer?
            try runtime.check(api.pointee.GetTensorMutableData(result, &raw))
            guard let raw, count > 0 else { throw OrtError(description: "Empty OCR tensor") }
            let floats = UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Float.self), count: count)
            return OrtFloatOutput(shape: dimensions.map(Int.init), values: Array(floats))
        }
    }
}
