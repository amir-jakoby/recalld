import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import RecalldCore
import Synchronization

public struct MediaArchiveReader: MediaReader {
    private let still = StillStore()
    private let decoder: HEVCDecoder
    public init() { decoder = HEVCDecoder() }
    init(decoder: HEVCDecoder) { self.decoder = decoder }

    /// The old synchronous SearchService entry point is also used by local callers.
    /// CLI, MCP and capture workers use the native async path below.
    public func jpeg(_ request: ScreenshotRequest) throws -> Data {
        if request.file.pathExtension.lowercased() != "mov" { return try still.jpeg(request) }
        let signal = DispatchSemaphore(value: 0)
        let result = Mutex<Result<Data, any Error>>(.failure(ArchiveError.damaged))
        let task = Task.detached {
            defer { signal.signal() }
            do {
                let data = try await jpegAsync(request)
                result.withLock { $0 = .success(data) }
            } catch {
                result.withLock { $0 = .failure(error) }
            }
        }
        guard signal.wait(timeout: .now() + 15) == .success else {
            task.cancel()
            throw ArchiveError.damaged
        }
        return try result.withLock { try $0.get() }
    }

    public func jpegAsync(_ request: ScreenshotRequest) async throws -> Data {
        let image = try await image(file: request.file, frameIndex: request.frameIndex, ptsNS: request.ptsNS)
        return try still.jpeg(image, request)
    }

    public func image(file: URL, frameIndex: Int, ptsNS: Int64? = nil) async throws -> CGImage {
        guard file.isFileURL, frameIndex >= 0 else { throw ArchiveError.invalid }
        if file.pathExtension.lowercased() != "mov" {
            guard frameIndex == 0 else { throw ArchiveError.damaged }
            return try still.image(at: file)
        }
        do {
            if let ptsNS, ptsNS >= 0 {
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                let pts = CMTime(value: ptsNS, timescale: 1_000_000_000)
                if let result = try? await generator.image(at: pts), result.actualTime == pts {
                    return result.image
                }
            }
            try Task.checkCancellation()
            return try await decoder.image(file: file, frameIndex: frameIndex, resolution: .full)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ArchiveError.damaged
        }
    }
}
