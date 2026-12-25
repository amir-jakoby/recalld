import CoreGraphics
import Foundation
import RecalldCore

public struct ThumbnailWriter: Sendable {
    private let storage: ThumbsStore
    public init(storage: ThumbsStore) { self.storage = storage }

    public func save(_ image: CGImage, frameID: Int64, chunkID: Int64) throws {
        let scaled = try StillStore.resized(image, width: min(480, image.width))
        let jpeg = try StillStore().encode(scaled, type: "public.jpeg", quality: 0.68)
        try storage.save(frame: frameID, chunk: chunkID, width: scaled.width, height: scaled.height, jpeg: jpeg)
    }
}
