import CoreGraphics
import CoreVideo
import Foundation
import RecalldCore
import RecalldMedia
import Synchronization
import Testing

@testable import RecalldCapture
@testable import RecalldUI

@MainActor
struct ScrubEngineTests {
    final class Log {
        var shown: [(display: FrameDisplay, generation: UInt64)] = []
        var fidelities: [FrameFidelity] { shown.map(\.display.fidelity) }
    }

    func engine(
        _ decoder: FakeDecoder, thumbnails: [Int64: CGImage] = [:], thumbnailDelay: Duration = .zero,
        settle: Duration = .milliseconds(5)
    ) -> (ScrubEngine, Log) {
        let log = Log()
        let engine = ScrubEngine(
            sources: .init(
                live: { _ in nil },
                thumbnail: { id in
                    if thumbnailDelay > .zero { try? await Task.sleep(for: thumbnailDelay) }
                    return thumbnails[id]
                },
                decoder: decoder, still: { _ in picture(width: 7) },
                adjacentSync: { _, sync, forward in
                    let index = forward ? sync + 30 : sync - 30
                    return index < 0
                        ? nil : SyncRef(frameID: Int64(index + 1), index: index, ptsNS: Int64(index) * 2_000_000_000)
                }),
            settle: settle)
        engine.onDisplay = { log.shown.append(($0, $1)) }
        return (engine, log)
    }

    @Test func liveRingFrameIsShownWithoutAnyDecode() throws {
        var attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA), size: CVImageSize(width: 64, height: 40),
            bytesPerRowAlignment: 64)
        attributes.backing = .memory
        let pixels = CVReadOnlyPixelBuffer(try CVMutablePixelBuffer(attributes))
        let ring = LiveFrameRing()
        let frame = Frame(
            timeMS: 5000, monotonicNS: 0, display: Display(uuid: "d", width: 64, height: 40, scale: 2), bundle: "b",
            app: "App")
        ring.insert(CapturedFrame(frame: frame, pixels: pixels), id: 42)

        let engine = ScrubEngine(sources: .init(data: FakeData(), frames: ring))
        let log = Log()
        engine.onDisplay = { log.shown.append(($0, $1)) }
        engine.show(Moment(id: 42, timeMS: 5000), generation: 9)
        // Delivered before `show` returns: no task, no file, no decoder.
        #expect(log.shown.count == 1)
        let shown = try #require(log.shown.first)
        #expect(shown.display.frameID == 42 && shown.display.fidelity == .exact && shown.display.note == nil)
        #expect(shown.display.image?.width == 64 && shown.generation == 9)

        // The view model opens on that frame the same way.
        struct Live: HUDCaptureControlling {
            let liveFrames: LiveFrameRing
            func setMeetingLanguage(_ mode: MeetingLanguageMode) async throws {}
        }
        let model = HUDViewModel(data: FakeData(), capture: Live(liveFrames: ring))
        model.activate()
        #expect(model.display?.frameID == 42 && model.display?.fidelity == .exact && model.display?.image != nil)
        #expect(model.currentMoment?.timeMS == 5000 && model.playheadMS == 5000)
        model.deactivate()
    }

    @Test func aThumbnailOfTheSyncFrameIsApproximateUntilTheExactFrameArrives() async throws {
        let decoder = FakeDecoder()
        decoder.hold(7)
        let moments = movieMoments(40)
        // Thumbnails exist only for sync frames. Frame 7 belongs to the GOP that starts at frame 0.
        let (engine, log) = engine(decoder, thumbnails: [1: picture(width: 48)])
        engine.show(moments[7], generation: 3, direction: 1)
        try await eventually { log.shown.count == 1 }
        let first = try #require(log.shown.first)
        #expect(first.display.fidelity == .approximate && first.display.note == .seeking)
        #expect(first.display.frameID == 8 && first.display.image?.width == 48 && first.generation == 3)

        decoder.release(7)
        try await eventually { log.fidelities.last == .exact }
        // Never exact before the exact frame: thumbnail, then quarter preview, then full frame.
        #expect(log.fidelities == [.approximate, .preview, .exact])
        #expect(log.shown.map(\.display.image?.width) == [48, 107, 107])
        #expect(log.shown.map(\.display.image?.height) == [10, 10, 40])
        #expect(log.shown.allSatisfy { $0.generation == 3 && $0.display.frameID == 8 })
        #expect(decoder.calls == [.init(index: 7, full: false), .init(index: 7, full: true)])
    }

    @Test func aCachedPreviewNeverFlashesTheDimmedThumbnail() async throws {
        let decoder = FakeDecoder()
        let (engine, log) = engine(decoder, thumbnails: [1: picture(width: 48)], thumbnailDelay: .milliseconds(40))
        engine.show(movieMoments(40)[7], generation: 1)
        try await eventually { log.fidelities.last == .exact }
        try await Task.sleep(for: .milliseconds(80))
        #expect(log.fidelities == [.preview, .exact])
    }

    @Test func aSyncFramesOwnThumbnailIsAPreviewOfIt() async throws {
        let decoder = FakeDecoder()
        decoder.hold(30)
        let (engine, log) = engine(decoder, thumbnails: [31: picture(width: 48)])
        engine.show(movieMoments(40)[30], generation: 1)
        try await eventually { log.shown.count == 1 }
        #expect(log.shown[0].display.fidelity == .preview && log.shown[0].display.note == nil)
        decoder.release(30)
        try await eventually { log.fidelities.last == .exact }
    }

    @Test func aNewerRequestSilencesTheOlderOne() async throws {
        let decoder = FakeDecoder()
        decoder.hold(3)
        let moments = movieMoments(40)
        let (engine, log) = engine(decoder)
        engine.show(moments[3], generation: 1)
        try await eventually { decoder.calls.contains(.init(index: 3, full: false)) }
        engine.show(moments[4], generation: 2)
        try await eventually { log.fidelities.last == .exact }
        decoder.release(3)
        try await Task.sleep(for: .milliseconds(40))
        #expect(log.shown.allSatisfy { $0.display.frameID == 5 && $0.generation == 2 })
    }

    @Test func prefetchFollowsTheScrubDirectionAndIsNotRepeated() async throws {
        let decoder = FakeDecoder()
        let moments = movieMoments(90)
        let (engine, _) = engine(decoder)
        engine.show(moments[35], generation: 1, direction: 1)
        // The current GOP, then the one the playhead is heading into.
        try await eventually { decoder.prefetched == [35, 60] }
        engine.show(moments[36], generation: 2, direction: 1)
        try await Task.sleep(for: .milliseconds(30))
        #expect(decoder.prefetched == [35, 60])
        // Turning around prefetches the GOP behind, entered at its last frame.
        engine.show(moments[35], generation: 3, direction: -1)
        try await eventually { decoder.prefetched == [35, 60, 35, 29] }
        // A jump has no direction: only the GOP it lands in.
        engine.show(moments[70], generation: 4, direction: 0)
        try await eventually { decoder.prefetched == [35, 60, 35, 29, 70] }
        engine.cancel()
    }

    @Test func failuresAndStillsAreReportedHonestly() async throws {
        let decoder = FakeDecoder()
        decoder.fail(2)
        let (engine, log) = engine(decoder)
        let moments = movieMoments(10)
        engine.show(moments[2], generation: 1)
        try await eventually { !log.shown.isEmpty }
        #expect(log.shown[0].display.image == nil && log.shown[0].display.note == .unavailable)

        // A chunk still being written may not expose its newest frame yet.
        let media = try #require(moments[2].media)
        let open = Moment(
            id: 3, timeMS: 1,
            media: MediaRef(chunkID: 1, file: media.file, isMovie: true, frameIndex: 2, sync: media.sync, sealed: false)
        )
        log.shown.removeAll()
        engine.show(open, generation: 2)
        try await eventually { !log.shown.isEmpty }
        #expect(log.shown[0].display.note == .recording)

        // Stills have no GOP. They resolve through the still reader.
        log.shown.removeAll()
        let still = Moment(
            id: 77, timeMS: 1, media: MediaRef(chunkID: 2, file: media.file, isMovie: false, frameIndex: 0))
        engine.show(still, generation: 3)
        try await eventually { log.fidelities.last == .exact }
        #expect(log.shown.last?.display.image?.width == 7)
        #expect(await engine.exactImage(still)?.width == 7)
        #expect(await engine.exactImage(moments[5])?.height == 40)

        // Nothing stored for the moment at all.
        log.shown.removeAll()
        engine.show(Moment(id: 99, timeMS: 1), generation: 4)
        #expect(log.shown.first?.display.note == .unavailable && log.shown.first?.display.image == nil)
    }
}
