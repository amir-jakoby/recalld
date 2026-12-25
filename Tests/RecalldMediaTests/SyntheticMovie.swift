import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import RecalldCore
@testable import RecalldMedia

/// 18 generated red/blue frames, x265 closed GOP 12, no B-frames, 0.5 fps.
/// Two kilobytes allow exercising the real fragmented muxer even on CI without an encoder.
enum SyntheticMovie {
    static let data = Data(
        base64Encoded: """
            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
            AQAAABBtZnJvAAAAAAAAAI8=
            """, options: .ignoreUnknownCharacters)!

    static func samples(_ file: URL) async throws -> [EncodedSample] {
        let asset = AVURLAsset(url: file)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ArchiveError.invalid }
        let reader = try AVAssetReader(asset: asset)
        let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
        try reader.start()
        var result: [EncodedSample] = []
        while let sample = try await provider.next() {
            if sample.contentType == .dataBuffer { result.append(sample) }
        }
        return result
    }
}

struct SyntheticEncoder: PictureEncoding {
    let samples: [EncodedSample]
    var expectedForces: Set<Int> = [0, 12]
    func encode(_ pixels: CVReadOnlyPixelBuffer, pts: CMTime, forceKeyFrame: Bool) throws -> EncodedSample {
        let index = Int(pts.seconds / 2)
        guard samples.indices.contains(index), forceKeyFrame == expectedForces.contains(index) else {
            throw ArchiveError.invalid
        }
        return samples[index]
    }
}

/// Only for hosts on which VTDecompressionSessionCreate itself fails. The
/// compressed bytes must match the independently decoded fixture, including
/// every suppressed prefix sample. Never accept arbitrary data by frame count.
final class ReferenceDecoder: SampleDecoding {
    let originals: [EncodedSample]
    var next: Int?
    init(_ originals: [EncodedSample]) { self.originals = originals }

    nonisolated(nonsending) func decode(_ group: ArraySlice<EncodedSample>) async throws -> CVReadOnlyPixelBuffer {
        for sample in group {
            let index = Int(sample.presentationTimeStamp.seconds / 2)
            guard originals.indices.contains(index), (index == next || sample.isSyncSample),
                sample.isSyncSample == originals[index].isSyncSample,
                try Self.bytes(sample) == Self.bytes(originals[index])
            else { throw VideoError.missingSample }
            next = index + 1
        }
        return try syntheticPixels(width: 128, height: 96)
    }

    private static func bytes(_ sample: EncodedSample) throws -> Data {
        guard let block = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(sample)?.content else {
            throw VideoError.missingSample
        }
        return Data(block)
    }
}
