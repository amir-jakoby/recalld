import AVFoundation
import CoreMedia
import Foundation
import RecalldCore

/// Executes `AVAssetReaderOutput.Provider.next()` on a dedicated serial GCD
/// queue instead of Swift's cooperative pool. `Provider.next()` invokes
/// blocking `copyNextSampleBuffer()`, which can starve all 3 cooperative pool
/// threads on low-core macOS 27 CI runners when tests read movies concurrently.
enum VideoSampleReader {
    private final class SerialQueueExecutor: TaskExecutor {
        private let queue = DispatchQueue(label: "com.recalld.media.asset-reader", qos: .userInitiated)

        func enqueue(_ job: consuming ExecutorJob) {
            let unowned = UnownedJob(job)
            queue.async {
                unowned.runSynchronously(on: self.asUnownedTaskExecutor())
            }
        }
    }

    private actor Coordinator {
        private let gate = OperationGate()

        func run<Value: Sendable>(_ body: @Sendable () async throws -> Value) async throws -> Value {
            await gate.enter()
            defer { gate.leave() }
            return try await body()
        }
    }

    private static let executor = SerialQueueExecutor()
    private static let coordinator = Coordinator()

    struct Result<Value: Sendable>: Sendable {
        let hasVideoTrack: Bool
        let value: Value
        let readError: (any Error)?
    }

    static func read<Value: Sendable>(
        file: URL,
        timeRange: CMTimeRange? = nil,
        initial: Value,
        _ step: @escaping @Sendable (inout Value, EncodedSample) throws -> Bool
    ) async throws -> Result<Value> {
        try Task.checkCancellation()
        return try await coordinator.run {
            try await withTaskExecutorPreference(executor) {
                try Task.checkCancellation()
                let asset = AVURLAsset(url: file)
                guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                    return Result(hasVideoTrack: false, value: initial, readError: nil)
                }
                let reader = try AVAssetReader(asset: asset)
                if let timeRange { reader.timeRange = timeRange }
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                let provider = reader.outputProvider(for: output)
                try reader.start()
                defer { reader.cancelReading() }
                var value = initial
                var readError: (any Error)?
                while true {
                    let sample: EncodedSample?
                    do {
                        sample = try await provider.next()
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        readError = error
                        break
                    }
                    guard let sample else { break }
                    try Task.checkCancellation()
                    guard sample.contentType == .dataBuffer else { continue }
                    if try !step(&value, sample) { break }
                }
                return Result(hasVideoTrack: true, value: value, readError: readError)
            }
        }
    }
}
