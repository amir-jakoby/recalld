import CoreGraphics
import Foundation
import ImageIO
import RecalldCore

public protocol StillWriter: Sendable {
    func write(_ image: CGImage, to url: URL) throws
}

public struct StillStore: MediaReader, StillWriter {
    public init() {}

    func encode(_ image: CGImage, type: String, quality: Double) throws -> Data {
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, type as CFString, 1, nil)
        else { throw ArchiveError.damaged }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ArchiveError.damaged }
        return bytes as Data
    }

    public func write(_ image: CGImage, to url: URL) throws {
        let data = try encode(image, type: "public.heic", quality: 0.8)
        try data.write(to: url, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func canvas(width: Int, height: Int) throws -> CGContext {
        guard (1...16384).contains(width), (1...16384).contains(height),
            let ctx = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw ArchiveError.damaged }
        return ctx
    }

    public func image(at url: URL) throws -> CGImage {
        guard url.isFileURL, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw ArchiveError.damaged }
        return image
    }

    public func jpeg(_ request: ScreenshotRequest) throws -> Data {
        guard request.frameIndex == 0 else { throw ArchiveError.damaged }
        return try jpeg(image(at: request.file), request)
    }

    static func resized(_ image: CGImage, width: Int, interpolation: CGInterpolationQuality = .high) throws -> CGImage {
        let height = max(1, width * image.height / image.width)
        let ctx = try canvas(width: width, height: height)
        ctx.interpolationQuality = interpolation
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = ctx.makeImage() else { throw ArchiveError.damaged }
        return scaled
    }

    func jpeg(_ image: CGImage, _ request: ScreenshotRequest) throws -> Data {
        let c = request.crop
        guard c.count == 4, c.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }),
            c[2] > 0, c[3] > 0, c[0] + c[2] <= 1, c[1] + c[3] <= 1,
            request.maxWidth > 0, request.maxBytes > 0
        else { throw ArchiveError.invalid }
        let w = Double(image.width)
        let h = Double(image.height)
        guard
            let region = image.cropping(
                to: CGRect(x: w * c[0], y: h * c[1], width: w * c[2], height: h * c[3]).integral)
        else { throw ArchiveError.invalid }
        var width = min(region.width, request.maxWidth)
        while width > 0 {
            let scaled = try Self.resized(region, width: width)
            for quality in [0.9, 0.7, 0.5, 0.3] {
                let bytes = try encode(scaled, type: "public.jpeg", quality: quality)
                if bytes.count <= request.maxBytes { return bytes }
            }
            width = width * 3 / 4
        }
        throw ArchiveError.damaged
    }
}
