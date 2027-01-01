import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import GRDB
import ImageIO
import RecalldCore
import RecalldReplay
import RecalldTestKit
import Synchronization
import Testing

@testable import RecalldMedia

func syntheticPixels(_ index: Int = 0, width: Int = 640, height: Int = 360, surface: Bool = false) throws
    -> CVReadOnlyPixelBuffer
{
    var attributes = CVPixelBufferCreationAttributes(
        pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA),
        size: CVImageSize(width: width, height: height))
    attributes.backing = surface ? .ioSurface : .memory
    if surface { attributes.compatibility = [.metalTexture, .ioSurfaceCoreAnimation] }
    var pixels = try CVMutablePixelBuffer(attributes)
    pixels.accessUnsafeMutableRawPlaneBytes { planes in
        let plane = planes[0]
        for y in 0..<height {
            let row = plane.bytes.baseAddress!.advanced(by: y * plane.properties.bytesPerRow)
                .assumingMemoryBound(to: UInt32.self)
            row.initialize(repeating: y < height / 2 ? 0xFFFF_0010 : 0xFF10_00FF, count: width)
            row[(index * 8) % width] = 0xFF00_FF00
        }
    }
    return CVReadOnlyPixelBuffer(pixels)
}

struct VideoTests {
    let store: DatabaseStore
    init() throws {
        let root = RecalldPaths.testScratch()
        store = try DatabaseStore(RecalldPaths(home: root), readOnly: false)
    }

    private func frame(_ index: Int, width: Int = 128, height: Int = 96) -> Frame {
        Frame(
            timeMS: 1000 + Int64(index) * 2000, monotonicNS: 1000 + Int64(index) * 2_000_000_000,
            display: Display(uuid: "display", width: width, height: height, scale: 2),
            bundle: index < 12 ? "test.A" : "test.B", app: "App", window: index < 12 ? 1 : 2)
    }

    @Test func nv12ThumbnailsPreserveAspectAndLumaAcrossSizes() throws {
        try checkLuma(format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, black: 0, white: 255)
        try checkLuma(format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, black: 16, white: 235)
    }

    private func checkLuma(format: OSType, black: Int, white: Int) throws {
        let scaler = ThumbnailScaler()
        for height in [540, 542, 540] {
            var attributes = CVPixelBufferCreationAttributes(
                pixelFormatType: .init(rawValue: format),
                size: CVImageSize(width: 960, height: height))
            attributes.backing = .memory
            var pixels = try CVMutablePixelBuffer(attributes)
            pixels.accessUnsafeMutableRawPlaneBytes { planes in
                for (index, plane) in planes.enumerated() {
                    plane.bytes.initializeMemory(as: UInt8.self, repeating: index == 0 ? 235 : 128)
                    if index == 0 {
                        for row in 0..<height {
                            memset(plane.bytes.baseAddress! + row * plane.properties.bytesPerRow, 16, 480)
                        }
                    }
                }
            }
            let source = CVReadOnlyPixelBuffer(pixels)
            var attempted = false
            let fallback = try source.cgImage(materializeNV12: {
                attempted = true
                throw VideoError.missingSample
            })
            #expect(attempted && fallback.width == 960 && fallback.height == height)
            let preview = try scaler.scaled(source)
            #expect(preview.width == 480 && preview.height == height / 2)
            let original = try source.cgImage()
            #expect(original.width == 960 && original.height == height)
            for image in [preview, original] {
                let canvas = try StillStore.canvas(width: image.width, height: image.height)
                canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                let row = try #require(canvas.data).assumingMemoryBound(to: UInt8.self)
                #expect(abs(Int(row[image.width / 4 * 4]) - black) < 8)
                #expect(abs(Int(row[image.width * 3 / 4 * 4]) - white) < 8)
            }
        }
    }

    @Test func stillFallbackThumbnailAndReadback() async throws {
        let writer = HEVCChunkWriter(store: store) { _, _ in throw VideoError.status(-12908) }
        let result = try await writer.append(frame: frame(0, width: 640, height: 360), pixels: syntheticPixels())
        #expect(!result.isMovie && result.isKeyframe && !result.thumbnailFailed)
        #expect(await writer.hardwareAvailable == false)
        let request = ScreenshotRequest(file: result.file, crop: [0, 0, 0.5, 1], maxWidth: 160, maxBytes: 7000)
        let jpeg = try await MediaArchiveReader().jpegAsync(request)
        #expect(jpeg.count <= 7000)
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let output = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(output.width == 160)
        #expect(output.height == 180)
        let thumbnails = try #require(store.thumbs)
        let bytes = try await thumbnails.queue.read { db -> Int in
            let thumb = try #require(try Row.fetchOne(db, sql: "SELECT * FROM thumbnails"))
            #expect(thumb["width"] as Int == 480)
            return (thumb["jpeg_blob"] as Data).count
        }
        let actual = try await store.pool.read { try Int.fetchOne($0, sql: "SELECT thumb_byte_size FROM media_chunks") }
        #expect(bytes == actual && bytes > 0)
        let full = try await MediaArchiveReader().jpegAsync(ScreenshotRequest(file: result.file))
        #expect(!full.isEmpty)
        await #expect(throws: ArchiveError.invalid) {
            try await MediaArchiveReader().jpegAsync(ScreenshotRequest(file: result.file, crop: [1, 2]))
        }
        await #expect(throws: ArchiveError.damaged) {
            try await MediaArchiveReader().jpegAsync(ScreenshotRequest(file: result.file, maxBytes: 1))
        }
    }

    @Test func realHEICAndLostTailKeepPublishedText() async throws {
        let ids = try ReplayDriver(store: store).ingest(Fixtures.load("terminal-compiler-error"))
        let id = try #require(ids.first)
        let service = try SearchService(store: DatabaseStore(store.paths), media: MediaArchiveReader())
        let response = try await service.callAsync(.screenshot, ["frame_id": .int(id)])
        #expect(response["mime_type"] == .string("image/jpeg"))
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE media_chunks SET status='open',frame_count=900;
                    INSERT INTO frames(captured_at_ms,monotonic_ns,segment_id,display_id,media_chunk_id,frame_index,
                      pts_ns,is_keyframe,preceding_sync_idx,pixel_width,pixel_height,scale_factor)
                    SELECT captured_at_ms+1,monotonic_ns+1,segment_id,display_id,media_chunk_id,1,1000,0,0,
                      pixel_width,pixel_height,scale_factor FROM frames WHERE id=?
                    """, arguments: [id])
        }
        try ReplayDriver(store: store).publish(frameID: id + 1, Observation(.axLite, "preserve"))
        try store.thumbs?.save(frame: id + 1, chunk: 1, width: 8, height: 8, jpeg: Data([17]))
        #expect(try await ChunkReconciler(store: store).reconcile() == 1)
        #expect(try await ChunkReconciler(store: store).reconcile() == 0)
        try await store.pool.read { db throws -> Void in
            #expect(try Int.fetchOne(db, sql: "SELECT frame_count FROM media_chunks WHERE status='recovered'") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM frames WHERE media_chunk_id IS NULL") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM text_observations WHERE body='preserve'") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT thumb_byte_size FROM media_chunks") == 0)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM capture_gaps WHERE reason='crash_recovered'") == 1)
        }
    }

    @Test func recoveryStopsAtTheNextSavedDisplayAfterTheUnsealedChunk() async throws {
        let writer = HEVCChunkWriter(store: store) { _, _ in throw VideoError.status(-12908) }
        let pixels = try syntheticPixels(width: 128, height: 96)
        for index in 0...1 {
            _ = try await writer.append(frame: frame(index), pixels: pixels)
        }
        try await store.pool.write { db in
            try db.execute(sql: "UPDATE media_chunks SET status='open' WHERE started_at_ms=1000")
        }
        #expect(try await ChunkReconciler(store: store).reconcile(nowMS: 50_000) == 1)
        try await store.pool.read { db in
            let gap = try #require(
                try Row.fetchOne(db, sql: "SELECT * FROM capture_gaps WHERE reason='crash_recovered'"))
            #expect(gap["started_at_ms"] as Int64 == 1000)
            #expect(gap["ended_at_ms"] as Int64 == 3000)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM frames WHERE media_chunk_id IS NOT NULL") == 2)
        }
    }

    @Test func idleBreaksStillSegmentsEvenBetweenHeartbeats() async throws {
        let writer = HEVCChunkWriter(store: store) { _, _ in throw VideoError.status(-12908) }
        let pixels = try syntheticPixels(width: 128, height: 96)
        let first = frame(0)
        for offset in [0, 2, 32, 34, 64] {
            var item = first
            item.monotonicNS += Int64(offset) * 1_000_000_000
            item.timeMS += Int64(offset) * 1000
            _ = try await writer.append(frame: item, pixels: pixels)
            if offset == 34 { try await writer.sealIfIdle(nowNS: item.monotonicNS + HEVCChunkWriter.idleNS) }
        }
        let sizes = try await store.pool.read {
            try Int.fetchAll($0, sql: "SELECT frame_count FROM segments ORDER BY id")
        }
        #expect(sizes == [2, 2, 1])
    }

    @Test func chunkRolloverUsesElapsedTime() {
        let first = frame(0)
        let last = frame(449)
        var next = frame(450)
        next.timeMS = first.timeMS - 100
        #expect(HEVCChunkWriter.shouldRotate(first: first, last: last, before: next))
        next.monotonicNS -= 1
        #expect(!HEVCChunkWriter.shouldRotate(first: first, last: last, before: next))
        next.display.width += 1
        #expect(HEVCChunkWriter.shouldRotate(first: first, last: last, before: next))
        #expect(HEVCChunkWriter.shouldRotate(first: first, last: last, before: last))
    }

    @Test func hardwareGOPAndForcedSwitch() async throws {
        do {
            _ = try HEVCEncoder(width: 640, height: 360)
        } catch VideoError.status(let status) where status == -12908 || (status == -12903 && !OCRTests.supportsSurfaces)
        {
            // Only creation can be unavailable. An encode or append failure below is always a failure.
            let receipt = try await HEVCChunkWriter(store: store).append(
                frame: frame(0, width: 640, height: 360), pixels: syntheticPixels())
            #expect(!receipt.isMovie)
            return
        }
        let writer = HEVCChunkWriter(store: store)
        var observed = [Int]()
        var file: URL?
        for i in 0..<45 {
            let item = try await writer.append(
                frame: frame(i, width: 640, height: 360), pixels: syntheticPixels(i, surface: true))
            file = item.file
            #expect(item.isMovie)
            if item.isKeyframe { observed.append(i) }
        }
        try await writer.seal()
        #expect(observed.contains(0) && observed.contains(12))
        #expect(zip(observed, observed.dropFirst()).allSatisfy { $1 - $0 <= 30 })
        // VideoToolbox can insert an earlier sync sample. Check the final partial GOP as well.
        let lastSync = try #require(observed.last)
        #expect(45 - lastSync <= HEVCEncoder.gop)
        let url = try #require(file)
        let diskBytes =
            ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        let dbBytes = try await store.pool.read { try Int64.fetchOne($0, sql: "SELECT byte_size FROM media_chunks") }
        #expect(diskBytes > 0 && dbBytes == diskBytes)
        let decoded = try await HEVCDecoder().image(file: url, frameIndex: 38, resolution: .full)
        #expect(decoded.width == 640 && decoded.height == 360)
        // Backfill repairs finalized chunks whose byte_size was previously written as 0.
        try await store.pool.write { db in
            try db.execute(sql: "UPDATE media_chunks SET byte_size=0")
        }
        #expect(try await ChunkReconciler(store: store).reconcile() == 0)
        #expect(
            try await store.pool.read { try Int64.fetchOne($0, sql: "SELECT byte_size FROM media_chunks") } == diskBytes
        )
        try await store.pool.write { db in
            try db.execute(sql: "UPDATE media_chunks SET status='open', frame_count=99")
        }
        #expect(try await ChunkReconciler(store: store).reconcile() == 1)
        #expect(try await store.pool.read { try Int.fetchOne($0, sql: "SELECT frame_count FROM media_chunks") } == 45)
        #expect(
            try await store.pool.read { try Int64.fetchOne($0, sql: "SELECT byte_size FROM media_chunks") } == diskBytes
        )
    }

    @Test func forcedWindowSwitchUsesActualOutputSyncBit() async throws {
        let fixture = store.paths.home.appending(path: "sync-flags.mov")
        try SyntheticMovie.data.write(to: fixture)
        let samples = try await SyntheticMovie.samples(fixture)
        let writer = HEVCChunkWriter(store: store) { _, _ in
            SyntheticEncoder(samples: samples, expectedForces: [0, 1])
        }
        let pixels = try syntheticPixels(width: 128, height: 96)
        _ = try await writer.append(frame: frame(0), pixels: pixels)
        var second = frame(1)
        second.window += 1
        let receipt = try await writer.append(frame: second, pixels: pixels)
        #expect(receipt.isMovie && !receipt.isKeyframe)
        try await writer.seal()
        try await store.pool.read { db throws -> Void in
            #expect(try Int.fetchAll(db, sql: "SELECT is_keyframe FROM frames ORDER BY id") == [1, 0])
            #expect(try Int.fetchAll(db, sql: "SELECT preceding_sync_idx FROM frames ORDER BY id") == [0, 0])
        }
        let thumbnails = try #require(store.thumbs)
        #expect(try await thumbnails.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM thumbnails") } == 1)
    }

    @Test func indexedSeekPrefetchAndLRU() async throws {
        let file = store.paths.home.appending(path: "second-gop.mov")
        try SyntheticMovie.data.write(to: file)
        let samples = try await SyntheticMovie.samples(file)
        let factory: DecoderFactory
        do {
            _ = try DecodeSession(format: #require(samples.first?.formatDescription))
            factory = { try DecodeSession(format: $0) }
        } catch VideoError.status(-12911) {
            factory = { _ in ReferenceDecoder(samples) }
        }
        let decoder = HEVCDecoder(cacheBytes: 65_536, makeDecoder: factory)
        let anchor = HEVCDecoder.SyncPoint(index: 12, ptsNS: 24_000_000_000)
        try await decoder.prefetchGOP(file: file, frameIndex: 15, precedingSync: anchor)
        for index in (12...17).reversed() {
            let preview = try await decoder.image(file: file, frameIndex: index)
            #expect(preview.width == 32)
        }
        #expect(await decoder.cacheHits == 6)
        #expect(await decoder.cachedBytes <= 65_536)
        let invalid = HEVCDecoder(cacheBytes: 0, makeDecoder: factory)
        await #expect(throws: ArchiveError.damaged) {
            try await invalid.image(file: file, frameIndex: 15, precedingSync: .init(index: 12, ptsNS: 26_000_000_000))
        }
        await #expect(throws: ArchiveError.invalid) {
            try await invalid.image(file: file, frameIndex: 0, precedingSync: anchor)
        }
    }

    @Test func cutThroughMovieKeepsExactNeighborsAcrossMultipleCuts() async throws {
        let fixture = store.paths.home.appending(path: "screen-fixture.mov")
        try SyntheticMovie.data.write(to: fixture, options: .withoutOverwriting)
        let samples = try await SyntheticMovie.samples(fixture)
        let writer = HEVCChunkWriter(store: store) { _, _ in SyntheticEncoder(samples: samples) }
        let pixels = try syntheticPixels(width: 128, height: 96)
        var frames: [WrittenFrame] = []
        for index in samples.indices {
            frames.append(try await writer.append(frame: frame(index), pixels: pixels))
        }
        let original = try #require(frames.first?.file)
        let range = frame(6).timeMS..<frame(10).timeMS
        let plan = try await ScreenRemoval.preview(in: store, range: range)
        #expect(plan.frameCount == 4)
        await #expect(throws: ArchiveError.pending) { try await plan.commit() }
        try await writer.seal()
        let format = try #require(samples.first?.formatDescription)
        let native: Bool
        do {
            _ = try DecodeSession(format: format)
            native = true
        } catch VideoError.status(-12911) {
            native = false
        }
        func remove(_ plan: ScreenRemoval) async throws {
            if native {
                #expect(try await plan.commit() == .complete)
            } else {
                #expect(try await plan.commit(makeDecoder: { _ in ReferenceDecoder(samples) }) == .complete)
            }
        }
        try await remove(plan)
        #expect(!FileManager.default.fileExists(atPath: original.path))
        func contents() async throws -> [(Int64, String, Int, Int, Int64)] {
            try await store.pool.read { db in
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT f.id, m.file_rel_path, f.frame_index, f.preceding_sync_idx, f.pts_ns
                        FROM frames f JOIN media_chunks m ON m.id=f.media_chunk_id ORDER BY f.id
                        """
                ).map { ($0[0], $0[1], $0[2], $0[3], $0[4]) }
            }
        }
        let first = try await contents()
        let kept = Array(0..<6) + Array(10..<18)
        try #require(first.map(\.0) == kept.map { frames[$0].id })
        let firstMovie = try store.paths.mediaFile(first[0].1)
        #expect(try await SyntheticMovie.samples(firstMovie).count == 12)
        for (row, originalIndex) in zip(first, kept) {
            let url = try store.paths.mediaFile(row.1)
            if originalIndex == 10 || originalIndex == 11 {
                #expect(url.pathExtension == "png")
                #expect(try StillStore().image(at: url).width == 128)
                #expect(row.2 == 0 && row.3 == 0 && row.4 == 0)
            } else {
                #expect(url == firstMovie)
                #expect(row.2 == (originalIndex < 6 ? originalIndex : originalIndex - 6))
                #expect(row.3 == (originalIndex < 6 ? 0 : 6))
                #expect(row.4 == frames[originalIndex].ptsNS)
            }
        }
        // Remove the first keyframe. Later stills and the next keyframe survive.
        try await remove(ScreenRemoval.preview(in: store, range: 0..<frame(11).timeMS))
        #expect(!FileManager.default.fileExists(atPath: firstMovie.path))
        let second = try await contents()
        try #require(second.map(\.0) == Array(frames[11...]).map(\.id))
        #expect(second[0].1 == first[7].1)
        #expect(second[1].2 == 0 && second[1].3 == 0)
        let actual = try await store.thumbs?.queue.read {
            try Int.fetchOne($0, sql: "SELECT sum(length(jpeg_blob)) FROM thumbnails")
        }
        let tracked = try await store.pool.read {
            try Int.fetchOne($0, sql: "SELECT sum(thumb_byte_size) FROM media_chunks")
        }
        #expect(actual == tracked)
        try await remove(ScreenRemoval.preview(in: store, range: 0..<(frame(17).timeMS + 1)))
        #expect(try await contents().isEmpty)
        #expect(try await store.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM media_chunks") } == 0)
        #expect(try store.verifyIntegrity().foreignKeysOK)
    }

    @Test func fragmentedMovieRecoverySeekAndCache() async throws {
        let fixture = store.paths.home.appending(path: "source.mov")
        try SyntheticMovie.data.write(to: fixture)
        let samples = try await SyntheticMovie.samples(fixture)
        #expect(samples.count == 18)
        let writer = HEVCChunkWriter(store: store) { _, _ in SyntheticEncoder(samples: samples) }
        let pixels = try syntheticPixels(width: 128, height: 96)
        var outputs = [WrittenFrame]()
        for index in samples.indices {
            let receipt = try await writer.append(frame: frame(index), pixels: pixels)
            #expect(receipt.isMovie)
            #expect(receipt.ptsNS == Int64(index) * 2_000_000_000)
            if index == 12 { #expect(receipt.isKeyframe) }
            outputs.append(receipt)
        }
        let file = try #require(outputs.first?.file)
        let lastNS = frame(17).monotonicNS
        try await writer.sealIfIdle(nowNS: lastNS + HEVCChunkWriter.idleNS - 1)
        #expect(try await store.pool.read { try String.fetchOne($0, sql: "SELECT status FROM media_chunks") } == "open")
        // finishWriting coalesces the movie and replaces the initial fragment header.
        // Snapshot the on-disk bytes while the writer is still open, as a crash would.
        let bytes = try Data(contentsOf: file)
        let fragments = try MovieVerification.fragments(bytes)
        try await writer.sealIfIdle(nowNS: lastNS + HEVCChunkWriter.idleNS)
        #expect(
            try await store.pool.read { try String.fetchOne($0, sql: "SELECT status FROM media_chunks") } == "finalized"
        )
        #expect(try await SyntheticMovie.samples(file).count == 18)
        try MovieVerification.decode(file)
        let last = try #require(fragments.last)
        // Simulate an interrupted write after complete fragments, before the next moof.
        try bytes.prefix(last).write(to: file)
        try await store.pool.write { db in
            try db.execute(sql: "UPDATE media_chunks SET status='open',frame_count=999")
        }
        let unavailable = ChunkReconciler(store: store) { _ in throw VideoError.status(-12911) }
        await #expect(throws: VideoError.status(-12911)) { try await unavailable.reconcile() }
        #expect(
            try await store.pool.read {
                try Int.fetchOne($0, sql: "SELECT count(*) FROM frames WHERE media_chunk_id IS NOT NULL")
            } == 18)

        let factory: DecoderFactory
        do {
            _ = try DecodeSession(format: #require(samples[0].formatDescription))
            factory = { try DecodeSession(format: $0) }
        } catch VideoError.status(-12911) {
            factory = { _ in ReferenceDecoder(samples) }
        }
        let reconciler = ChunkReconciler(store: store, makeDecoder: factory)
        #expect(try await reconciler.reconcile(nowMS: 50000) == 1)
        let prefix = try await store.pool.read { db -> Int in
            let count = try #require(
                try Int.fetchOne(db, sql: "SELECT frame_count FROM media_chunks WHERE status='recovered'"))
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM frames WHERE media_chunk_id IS NULL") == 18 - count)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM capture_gaps WHERE reason='crash_recovered'") == 1)
            return count
        }
        try #require(prefix > 1 && prefix < 18)
        let decoder = HEVCDecoder(cacheBytes: 4096, makeDecoder: factory)
        let preview = try await decoder.image(file: file, frameIndex: prefix - 1)
        #expect(preview.width == 32 && preview.height == 24)
        _ = try await decoder.image(file: file, frameIndex: prefix - 1)
        #expect(await decoder.cacheHits == 1)
        _ = try await decoder.image(file: file, frameIndex: 0)
        #expect(await decoder.cachedBytes <= 4096)
        let reader = MediaArchiveReader(decoder: decoder)
        let jpeg = try await reader.jpegAsync(ScreenshotRequest(file: file, frameIndex: 1, maxWidth: 64))
        #expect(jpeg.starts(with: [0xff, 0xd8]))
        let service = try SearchService(store: DatabaseStore(store.paths), media: reader)
        let response = try await service.callAsync(
            .screenshot,
            [
                "frame_id": .int(outputs[1].id),
                "crop": .array([.int(0), .int(0), .double(0.5), .int(1)]),
            ])
        let data = try #require(Data(base64Encoded: response["image_base64"]?.string ?? ""))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let output = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(output.width == 64 && output.height == 96)
        await #expect(throws: ArchiveError.damaged) {
            try await reader.jpegAsync(ScreenshotRequest(file: file, frameIndex: 18))
        }
    }

    @Test func streamGOPDeliversZeroCopyBuffersInOrder() async throws {
        let file = store.paths.home.appending(path: "stream-gop.mov")
        try SyntheticMovie.data.write(to: file)
        let samples = try await SyntheticMovie.samples(file)
        let factory: DecoderFactory
        do {
            _ = try DecodeSession(format: #require(samples.first?.formatDescription))
            factory = { try DecodeSession(format: $0) }
        } catch VideoError.status(-12911) {
            factory = { _ in ReferenceDecoder(samples) }
        }
        let decoder = HEVCDecoder(cacheBytes: 0, makeDecoder: factory)
        let anchor = HEVCDecoder.SyncPoint(index: 12, ptsNS: 24_000_000_000)
        let received = Mutex<[(Int, Bool)]>([])
        try await decoder.streamGOP(file: file, targetIndices: [12, 14, 17], precedingSync: anchor) { idx, pb in
            received.withLock { $0.append((idx, LumaGrid(pixelBuffer: pb) != nil)) }
        }
        let items = received.withLock { $0 }
        #expect(items.map(\.0) == [12, 14, 17])
        #expect(items.allSatisfy { $0.1 })
    }
}
