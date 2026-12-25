import CoreGraphics
import CoreVideo
import Foundation
import RecalldCore
import RecalldMedia
import RecalldTestKit
import Testing

@testable import RecalldCapture
@testable import RecalldUI

private struct HUDScrubState: Codable, Equatable {
    var event = "Init"
    var tab = "all", playhead = "m1"
    var gen = 1, navTicket = 1, frameTicket = 1, meetingTicket = 1
    var meetingInFlight = 0, decodeGen = 1
    var prefetchActive = true
    var shownFrame = "none", fidelity = "none"
    var shownGen = 0
    var meetingAttached = false, playbackAttached = false, screenPlaying = false
}

@MainActor
struct DSTUITests {
    @Test func exportHUDNavigationAndScrubTrace() async throws {
        var attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA), size: CVImageSize(width: 64, height: 40),
            bytesPerRowAlignment: 64)
        attributes.backing = .memory
        let buf = CVReadOnlyPixelBuffer(try CVMutablePixelBuffer(attributes))
        let ring = LiveFrameRing()
        ring.insert(
            CapturedFrame(
                frame: Frame(
                    timeMS: 1_010_000, monotonicNS: 2,
                    display: Display(uuid: "d", width: 64, height: 40, scale: 1), bundle: "b", app: "App"),
                pixels: buf), id: 2)

        struct LiveCapture: HUDCaptureControlling {
            let liveFrames: LiveFrameRing
            func setMeetingLanguage(_ mode: MeetingLanguageMode) async throws {}
        }

        let data = FakeData()
        let img = picture(width: 100, height: 40)
        let m1 = Moment(
            id: 1, timeMS: 1_000_000, segmentID: 1,
            media: MediaRef(
                chunkID: 1, file: URL(filePath: "/fixture/chunk.mov"), isMovie: true,
                frameIndex: 1, sync: SyncRef(frameID: 1, index: 0, ptsNS: 0), sealed: true))
        let m2 = Moment(id: 2, timeMS: 1_010_000, segmentID: 1)
        let m3 = Moment(id: 3, timeMS: 1_020_000, segmentID: 1)

        let meeting = MeetingDetail(
            id: 10, title: "Sync", startMS: 990_000, endMS: 1_005_000,
            tracks: [
                AudioTrack(
                    id: 1, channel: "system", file: URL(filePath: "/fixture/a.m4a"),
                    startMS: 990_000, endMS: 1_005_000)
            ],
            chunks: [
                TranscriptChunk(
                    id: 1, audioSegmentID: 1, startMS: 995_000, endMS: 1_002_000, channel: "system",
                    speaker: "Alex", language: "en", engine: "whisperkit_en_turbo", text: "Hello", words: [])
            ])
        data.state.withLock {
            $0.moments = [m1, m2, m3]
            $0.meetings[10] = meeting
            $0.recents = [
                HUDResult(
                    id: "m10", kind: .meeting(meetingID: 10, chunkID: nil), appName: "Zoom",
                    title: "Sync", timeMS: 1_000_000, durationMS: 60_000)
            ]
            $0.timelineMeetings = [TimelineMeeting(id: 10, startMS: 990_000, endMS: 1_005_000, title: "Sync")]
            $0.thumbnails[1] = img
        }

        let decoder = FakeDecoder()
        let sources = ScrubEngine.Sources(
            live: { id in id == 2 ? img : nil },
            thumbnail: { await data.thumbnail(frameID: $0) },
            decoder: decoder,
            still: { _ in img },
            adjacentSync: { await data.adjacentSync(chunkID: $0, syncIndex: $1, forward: $2) })
        let engine = ScrubEngine(sources: sources, settle: .zero)
        let model = HUDViewModel(data: data, capture: LiveCapture(liveFrames: ring), engine: engine)
        model.makePlayer = { (_: URL) in FakePlayer(duration: 15) }
        defer { model.deactivate() }

        var trace = TraceRecorder<HUDScrubState>()
        var state = HUDScrubState()
        trace.record(state)

        // 1. Open on m1, receive preview + exact full decode via real ScrubEngine.
        model.jump(toTime: 1_000_000)
        try await eventually { model.display?.frameID == 1 && model.display?.fidelity == FrameFidelity.exact }
        state.event = "DecodePreview"
        state.shownFrame = "m1"
        state.shownGen = 1
        state.fidelity = "preview"
        trace.record(state)

        state.event = "DecodeFull"
        state.decodeGen = 0
        state.fidelity = "exact"
        trace.record(state)

        // 2. Open meeting on m1 (All tab) -> attaches playback cleanly.
        model.activate()
        if let search = model.searchTask { await search.value }
        model.selectResult(0)
        state.event = "BeginOpenMeeting"
        state.gen = 2
        state.meetingTicket = 2
        state.meetingInFlight = 2
        trace.record(state)

        if let task = model.meetingTask { await task.value }
        #expect(model.meeting?.id == 10 && model.playback != nil)
        state.event = "FinishOpenMeeting"
        state.meetingInFlight = 0
        state.meetingAttached = true
        state.playbackAttached = true
        trace.record(state)

        // 3. Switch to .screen tab -> MUST preserve playhead m1 and detach meeting/playback!
        let beforeSwitch = model.playheadMS
        model.setSource(.screen)
        #expect(model.playheadMS == beforeSwitch && model.meeting == nil && model.playback == nil)
        state.event = "SetSource"
        state.tab = "screen"
        state.gen = 3
        state.navTicket = 3
        state.meetingTicket = 3
        state.meetingAttached = false
        state.playbackAttached = false
        trace.record(state)

        // 4. Scrub to live-ring m2 -> instant exact display + prefetch cancelled!
        model.jump(toTime: 1_010_000)
        try await eventually { model.display?.frameID == 2 && model.display?.fidelity == FrameFidelity.exact }
        state.event = "ScrubTo"
        state.playhead = "m2"
        state.gen = 4
        state.navTicket = 4
        state.frameTicket = 4
        state.decodeGen = 0
        state.prefetchActive = false
        state.shownFrame = "m2"
        state.shownGen = 4
        state.fidelity = "exact"
        trace.record(state)

        // 5. Start screen playback then deactivate -> proves clean teardown.
        model.toggleScreenPlayback()
        #expect(model.isScreenPlaying)
        state.event = "StartScreenPlay"
        state.screenPlaying = true
        trace.record(state)

        model.deactivate()
        #expect(!model.isScreenPlaying)
        state.event = "Deactivate"
        state.prefetchActive = false
        state.meetingAttached = false
        state.playbackAttached = false
        state.screenPlaying = false
        trace.record(state)

        let root = ProcessInfo.processInfo.environment["RECALLD_DST_TRACE_DIR"].map { URL(filePath: $0) }
        try trace.export("HUDNavigationAndScrub", to: root ?? FileManager.default.temporaryDirectory)
    }
}
