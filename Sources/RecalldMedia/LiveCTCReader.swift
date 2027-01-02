import CryptoKit
import Foundation
import RecalldCore
import Synchronization
import os

/// Only this graph was checked for exact integer accumulation in the two Accelerate kernels.
/// ORT consumes the verified bytes directly, without reopening the resource by path.
struct LiveCTCGraph {
    let bytes: Data

    struct Source {
        let path: String
        let revision: LiveCTCModels.Revision
        let alphabet: Data
    }

    static func supports(width: Int) -> Bool {
        (32...256).contains(width) && width.isMultiple(of: 16)
    }

    static let byteCount = 19_702_832
    private static let expected = "a8736675cc7b013b66a8c8aa1b177f2a9a829588ac549870a6e9404c67432c25"
    static let cacheName = ".recalld-live-" + expected.prefix(16) + ".onnx"

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func verifiedFile(_ file: URL) -> Data? {
        guard file.isFileURL, let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            attributes[.size] as? Int == byteCount,
            let data = try? Data(contentsOf: file), digest(data) == expected
        else { return nil }
        return data
    }

    init(resource: URL?, cache: URL? = nil, source: Source, runtime: OrtRuntime) throws {
        guard runtime.versionString == "1.32.0",
            source.revision.bytes == 19_781_392,
            Self.digest(source.alphabet) == "1bdb9e6baaf155ba0661c1a0687bd84ad2bb140a912e0a7c8e5c10eb496b4766",
            LiveCTCModels.Revision(path: source.path) == source.revision,
            let model = try? Data(contentsOf: URL(fileURLWithPath: source.path)),
            Self.digest(model)
                == "c1121cc6470eefe091cfaa72cd72ee5d257f9adde57badb1bbf54297622830d7",
            LiveCTCModels.Revision(path: source.path) == source.revision
        else { throw OrtError(description: "Incompatible live CTC source") }
        if let resource {
            guard let verified = Self.verifiedFile(resource) else {
                throw OrtError(description: "Incompatible live CTC resource")
            }
            bytes = verified
        } else if let cache, let verified = Self.verifiedFile(cache) {
            bytes = verified
        } else {
            let built = try LiveCTCCompiler.compile(consume model, runtime: runtime)
            guard built.count == Self.byteCount, Self.digest(built) == Self.expected else {
                throw OrtError(description: "Incompatible live CTC output")
            }
            try Task.checkCancellation()
            // A read-only model installation can still use the in-memory graph.
            if let cache, cache.isFileURL, cache.lastPathComponent == Self.cacheName,
                LiveCTCModels.Revision(path: source.path) == source.revision
            {
                do {
                    try built.write(to: cache, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cache.path)
                } catch {
                    // The verified in-memory graph is usable even without a writable cache.
                }
            }
            bytes = built
        }
        guard LiveCTCModels.Revision(path: source.path) == source.revision else {
            throw OrtError(description: "Live CTC source changed during preparation")
        }
    }

    static func validate(_ output: OrtFloatOutput, width: Int) throws {
        try output.validate([1, width / 8, 122])
        guard output.values.allSatisfy(\.isFinite) else {
            throw OrtError(description: "Non-finite live CTC output")
        }
    }
}

/// One optional CPU session per pipeline, even when several workers run concurrently.
/// A failure disables this reader for the rest of the pipeline's lifetime.
final class LiveCTCReader: Sendable {
    private enum State {
        case cold
        case ready(LiveCTCGraph.Source, CTCRunner)
        case disabled
    }
    private static let log = Logger(subsystem: "com.amirjakoby.recalld", category: "LiveOCR")
    private static let firstRun: Void = log.notice("Accelerated live CTC completed")
    private let state = Mutex<State>(.cold)
    private let resource: URL?
    private let cache: URL?

    init(resource: URL?, cache: URL? = nil) {
        self.resource = resource
        self.cache = cache
    }

    func unload() {
        state.withLock { if case .ready = $0 { $0 = .cold } }
    }

    func runner(source: LiveCTCGraph.Source, runtime: OrtRuntime) throws -> CTCRunner? {
        // Serialize cold loads to avoid parallel compilers and duplicate model sessions.
        // Worker calls are synchronous. No lock is held during recognition.
        return try state.withLock { state in
            switch state {
            case .disabled: return nil
            case .ready(let verified, let runner):
                if verified.revision == source.revision {
                    return verified.alphabet == source.alphabet ? runner : nil
                }
                // A fresh worker may see a reinstalled pack before the pipeline unloads.
                // A late request from an older lane must never evict the new session.
                guard verified.path == source.path,
                    LiveCTCModels.Revision(path: source.path) == source.revision
                else { return nil }
                state = .cold
                fallthrough
            case .cold:
                try Task.checkCancellation()
                guard LiveCTCModels.Revision(path: source.path) == source.revision else { return nil }
                let graph = try LiveCTCGraph(resource: resource, cache: cache, source: source, runtime: runtime)
                let runner = CTCRunner(session: try OrtSession(runtime: runtime, graph: graph))
                state = .ready(source, runner)
                EnergyCounters.shared.increment(\.liveCTCLoads)
                return runner
            }
        }
    }

    /// Retry the entire pass on stock. resolve() only publishes after every miss succeeds.
    /// Cancellation must never turn into a retry or disable acceleration for a future frame.
    func attempt<T>(_ body: () throws -> T?) throws -> T? {
        try Task.checkCancellation()
        do {
            return try body()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            state.withLock { state in
                if case .disabled = state { return }
                state = .disabled
                EnergyCounters.shared.increment(\.liveCTCFallbacks)
                Self.log.notice("Live CTC disabled, using the stock reader")
            }
            return nil
        }
    }

    static func recordBatches(_ count: Int) {
        _ = firstRun
        EnergyCounters.shared.increment(\.liveCTCBatches, by: Int64(count))
    }
}
