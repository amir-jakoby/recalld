import CoreGraphics
import CoreVideo
import Foundation
import RecalldCore
import VideoToolbox

public struct ThumbnailWriter: Sendable {
    private let storage: ThumbsStore
    public init(storage: ThumbsStore) { self.storage = storage }

    public func save(_ image: CGImage, frameID: Int64, chunkID: Int64) throws {
        let scaled = try StillStore.resized(image, width: min(480, image.width))
        try store(scaled, frameID: frameID, chunkID: chunkID)
    }

    func save(_ pixels: CVReadOnlyPixelBuffer, scaler: ThumbnailScaler, frameID: Int64, chunkID: Int64) throws {
        try autoreleasepool {
            guard let scaled = try? scaler.scaled(pixels) else {
                // Preserve previews on devices or formats without a supported transfer path.
                return try save(pixels.cgImage(), frameID: frameID, chunkID: chunkID)
            }
            try store(scaled, frameID: frameID, chunkID: chunkID)
        }
    }

    private func store(_ scaled: CGImage, frameID: Int64, chunkID: Int64) throws {
        let jpeg = try StillStore().encode(scaled, type: "public.jpeg", quality: 0.68)
        try storage.save(frame: frameID, chunk: chunkID, width: scaled.width, height: scaled.height, jpeg: jpeg)
    }
}

/// Owned by the serialized chunk writer. Never let a mutable destination escape to another
/// frame. VT propagates the source color attachments during the transfer.
final class ThumbnailScaler {
    private let transfer = PixelTransfer()

    func scaled(_ pixels: CVReadOnlyPixelBuffer) throws -> CGImage {
        let width = 480
        let height = max(1, width * pixels.size.height / pixels.size.width)
        let format = pixels.pixelFormatType.rawValue
        guard pixels.size.width > width,
            format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        else { return try StillStore.resized(pixels.cgImage(), width: min(width, pixels.size.width)) }
        // Memory-backed NV12 can transfer successfully yet render black during
        // deferred YUV conversion without IOSurface support. Convert directly
        // to thumbnail-sized RGB in that case and for odd heights (NV12 is even).
        let destinationFormat = height.isMultiple(of: 2) && pixels.surfaceBacked ? format : kCVPixelFormatType_32BGRA
        return try transfer.image(pixels, width: width, height: height, destinationFormat: destinationFormat)
    }
}

extension CVReadOnlyPixelBuffer {
    var surfaceBacked: Bool { withUnsafeBuffer { CVPixelBufferGetIOSurface($0) != nil } }
}

final class PixelTransfer {
    private var session: VTPixelTransferSession?

    deinit {
        if let session { VTPixelTransferSessionInvalidate(session) }
    }

    func image(_ pixels: CVReadOnlyPixelBuffer, width: Int, height: Int, destinationFormat: OSType) throws -> CGImage {
        if session == nil {
            try VideoError.check(VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session))
        }
        guard let session else { throw VideoError.missingSample }
        var target: CVPixelBuffer?
        try VideoError.check(CVPixelBufferCreate(nil, width, height, destinationFormat, nil, &target))
        guard let target else { throw VideoError.missingSample }
        try pixels.withUnsafeBuffer { source in
            try VideoError.check(
                VTPixelTransferSessionTransferImage(session, from: source, to: target))
        }
        var image: CGImage?
        try VideoError.check(VTCreateCGImageFromCVPixelBuffer(target, options: nil, imageOut: &image))
        guard let image else { throw VideoError.missingSample }
        return image
    }
}
