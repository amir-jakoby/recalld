import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import RecalldCore
import Synchronization
import VideoToolbox

public enum VideoError: Error, Equatable, Sendable {
    case status(OSStatus)
    case missingSample

    static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw VideoError.status(status) }
    }
}

typealias EncodedSample = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>

extension EncodedSample {
    var isSyncSample: Bool { sampleProperties.first?.attachments.isNotSync == false }
}

extension CVReadOnlyPixelBuffer {
    public func cgImage() throws -> CGImage {
        try cgImage(materializeNV12: {
            try PixelTransfer().image(
                self, width: size.width, height: size.height, destinationFormat: kCVPixelFormatType_32BGRA)
        })
    }

    func cgImage(materializeNV12: () throws -> CGImage) throws -> CGImage {
        // A memory-backed NV12 buffer can produce a lazy CGImage that fails
        // when ImageIO encodes the still. Prefer original-size RGB pixels, but
        // keep the native conversion available if the device rejects transfer.
        let format = pixelFormatType.rawValue
        if (format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) && !surfaceBacked,
            let image = try? materializeNV12()
        {
            return image
        }
        return try withUnsafeBuffer { buffer in
            var image: CGImage?
            try VideoError.check(VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image))
            guard let image else { throw ArchiveError.damaged }
            return image
        }
    }
}

/// Owned by one HEVCChunkWriter. At 0.5 fps drain each submission to bound
/// outstanding capture surfaces and publish only acknowledged sample metadata.
final class HEVCEncoder {
    static let gop = 30
    static let quality = 0.5
    private let session: VTCompressionSession

    init(width: Int, height: Int, quality: Double = HEVCEncoder.quality) throws {
        guard let w = Int32(exactly: width), let h = Int32(exactly: height), w > 0, h > 0,
            quality > 0, quality <= 1
        else { throw ArchiveError.invalid }
        let specification = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        var result: VTCompressionSession?
        try VideoError.check(
            VTCompressionSessionCreate(
                allocator: nil, width: w, height: h, codecType: kCMVideoCodecType_HEVC,
                encoderSpecification: specification, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &result))
        guard let result else { throw VideoError.missingSample }
        session = result
        let properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_Quality, quality as CFNumber),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, Self.gop as CFNumber),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 60.0 as CFNumber),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_AllowOpenGOP, kCFBooleanFalse),
            (kVTCompressionPropertyKey_RealTime, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel),
        ]
        for (key, value) in properties {
            try VideoError.check(VTSessionSetProperty(session, key: key, value: value))
        }
        try VideoError.check(VTCompressionSessionPrepareToEncodeFrames(session))
        var hardware: CFTypeRef?
        try VideoError.check(
            withUnsafeMutablePointer(to: &hardware) {
                VTSessionCopyProperty(
                    result, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                    allocator: nil, valueOut: $0)
            })
        guard hardware as? Bool == true else { throw VideoError.missingSample }
    }

    deinit { VTCompressionSessionInvalidate(session) }

    func encode(_ pixels: CVReadOnlyPixelBuffer, pts: CMTime, forceKeyFrame: Bool) throws -> EncodedSample {
        let properties = forceKeyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let output = Mutex<Result<EncodedSample, VideoError>>(.failure(.missingSample))
        let status = pixels.withUnsafeBuffer { buffer in
            VTCompressionSessionEncodeFrame(
                session, imageBuffer: buffer, presentationTimeStamp: pts, duration: .invalid,
                frameProperties: properties, infoFlagsOut: nil
            ) { status, _, sample in
                guard status == noErr, let sample else {
                    output.withLock { $0 = .failure(status == noErr ? .missingSample : .status(status)) }
                    return
                }
                // VT delivers an immutable compressed sample exclusively to this callback.
                // SAFETY: Adopt its retained reference exactly once before crossing to the writer.
                nonisolated(unsafe) let owned = sample
                let ready = EncodedSample(unsafeBuffer: owned)
                output.withLock { $0 = .success(ready) }
            }
        }
        try VideoError.check(status)
        try VideoError.check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: pts))
        return try output.withLock { try $0.get() }
    }
}
