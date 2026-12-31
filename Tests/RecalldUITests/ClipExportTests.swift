import AVFoundation
import AppKit
import Foundation
import GRDB
import RecalldCapture
import RecalldCore
import RecalldMedia
import RecalldReplay
import Testing

@testable import RecalldUI

struct ClipExportTests {
    private let start: Int64 = 1_750_000_000_000
    private var selected: Range<Int64> { (start + 1000)..<(start + 3000) }

    /// Two consecutive calls, a watched window, an unrelated app, display frames
    /// right at both cut points and an ordinary work session after the calls.
    private func fixture() async throws -> ClipArchive {
        let store = try scratchStore()
        let desktop = picture(width: 640, height: 360)
        let window = picture(width: 320, height: 240)
        let moments: [(Int64, String)] = [
            (999, "display"), (1000, "display"), (1000, "call"), (1400, "watched"),
            (1500, "other"), (1600, "unproven"), (2999, "display"), (2999, "call"),
            (3000, "display"), (3000, "call"), (4000, "display"), (4000, "call"),
            (6200, "display"), (7000, "display"),
        ]
        var events: [CaptureEvent] = []
        for (index, item) in moments.enumerated() {
            let (offset, kind) = item
            let isScreen = kind == "display"
            let file = "frame-\(index + 1).heic"
            let image = isScreen ? desktop : window
            try StillStore().write(image, to: store.paths.mediaFile(file))
            events.append(
                .frame(
                    frame: Frame(
                        timeMS: start + offset, monotonicNS: Int64(index + 1) * 1_000_000_000,
                        display: Display(
                            uuid: isScreen ? "screen" : "call_window-1",
                            width: image.width, height: image.height, scale: 1),
                        bundle: isScreen ? "example.work" : (kind == "other" ? "example.other" : "example.meet"),
                        app: kind, still: file)))
        }
        events += [
            .meeting(start: start + 1000, end: start + 4000, title: "First", bundle: "example.meet"),
            .meeting(start: start + 4000, end: start + 6000, title: "Next", bundle: "example.meet"),
        ]
        try ReplayDriver(store: store).ingest(events)
        let words = MeetingPlaybackController.encodeWordTimings([
            WordTiming(utf8Start: 0, utf8Length: 6, startMS: 0, endMS: 200),
            WordTiming(utf8Start: 7, utf8Length: 8, startMS: 400, endMS: 800),
            WordTiming(utf8Start: 16, utf8Length: 3, startMS: 900, endMS: 1100),
            WordTiming(utf8Start: 20, utf8Length: 5, startMS: 1800, endMS: 2300),
        ])
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE frames SET capture_kind='call_window' WHERE id IN (3,4,5,6,8,10,12);
                    INSERT INTO background_captures(frame_id,kind) VALUES
                      (3,'call_window'),(4,'watched_window'),(5,'call_window'),(8,'call_window'),
                      (10,'call_window'),(12,'call_window');
                    INSERT INTO transcript_chunks(meeting_id,started_at_ms,ended_at_ms,published_seq,channel,
                      speaker_label,language,engine,text,word_timings_blob,is_final)
                    VALUES (1,?,?,1,'system','Speaker 1','he-en','whisperkit_ivrit_turbo','before שלום now after',?,1),
                           (1,?,?,2,'mic','Me','en','whisperkit_en_turbo','Agreed.',NULL,1),
                           (1,?,?,3,'system','Guest','en','whisperkit_en_turbo','Boundary text',NULL,1),
                           (1,?,?,4,'mic','Me','en','whisperkit_en_turbo','Draft text',NULL,0),
                           (2,?,?,5,'mic','Me','en','whisperkit_en_turbo','Other call',NULL,1);
                    """,
                arguments: [
                    start + 1000, start + 3400, words, start + 2200, start + 2800,
                    start + 2900, start + 3100, start + 1500, start + 2000, start + 4000, start + 4600,
                ])
        }
        return ClipArchive(store: store)
    }

    private func output() throws -> URL {
        let folder = RecalldPaths.testScratch()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "Example.mp4")
    }

    @Test func inclusiveTimelineEdgesAndExactPrivateWindowProvenance() async throws {
        let archive = try await fixture()
        let range = try ClipArchive.interval((start + 1000)...(start + 2999), now: start + 3000)
        #expect(range == selected)
        #expect(throws: ClipArchive.Failure.self) { try ClipArchive.interval(0...Int64.max, now: .max) }
        #expect(throws: ClipArchive.Failure.self) { try ClipArchive.interval(0...2000, now: 1999) }
        let choices = try await archive.choices(in: range, preferredMeeting: nil)
        try #require(choices.count == 2)
        #expect(choices[0].window && choices[0].meeting?.id == 1)
        #expect(!choices[1].window && choices[1].meeting?.id == 1)
        let window = try await archive.input(for: choices[0], sound: false, transcript: false)
        #expect(window.frames.map(\.id) == [3, 8])
        #expect(window.audio.isEmpty && window.transcript == nil)
        let desktop = try await archive.input(for: choices[1], sound: false, transcript: false)
        #expect(desktop.frames.map(\.id) == [2, 7])
        let work = try await archive.choices(in: (start + 6000)..<(start + 7500), preferredMeeting: nil)
        try #require(work.count == 1)
        #expect(work[0].meeting == nil && !work[0].window)
        #expect(work[0].channels.isEmpty && !work[0].hasTranscript)
        await #expect(throws: ClipArchive.Failure.self) {
            try await archive.input(for: work[0], sound: true, transcript: false)
        }
    }

    @Test func helperBundleUsesTheCapturedParentButNeverGuessesForManualCalls() async throws {
        let archive = try await fixture()
        try await archive.store.pool.write { db in
            try db.execute(sql: "UPDATE meetings SET source_bundle_id='us.zoom.aomhost' WHERE id=1")
            try db.execute(sql: "UPDATE apps SET bundle_id='US.ZOOM.XOS' WHERE bundle_id='example.meet'")
            try db.execute(sql: "UPDATE apps SET bundle_id='us.zoom.unrelated' WHERE bundle_id='example.other'")
        }
        let calls = try await archive.choices(in: selected, preferredMeeting: 1)
        let input = try await archive.input(for: calls[0], sound: false, transcript: false)
        #expect(input.frames.map(\.id) == [3, 8])
        try await archive.store.pool.write { db in
            try db.execute(sql: "UPDATE meetings SET source_bundle_id=NULL WHERE id=1")
        }
        let unknown = try await archive.choices(in: selected, preferredMeeting: 1)
        #expect(unknown[0].window && unknown[0].frameCount == 0)
        #expect(!unknown[1].window && unknown[1].frameCount == 2)
    }

    @Test func titleAndUnrequestedTranscriptUpdatesDoNotInterruptVideo() async throws {
        let archive = try await fixture()
        let choice = try await archive.choices(in: selected, preferredMeeting: 1)[0]
        try await archive.store.pool.write { db in
            try db.execute(
                sql: "UPDATE meetings SET title='Updated', transcript_revision=transcript_revision+1 WHERE id=1")
        }
        let input = try await archive.input(for: choice, sound: false, transcript: false)
        #expect(input.frames.map(\.id) == [3, 8])
        await #expect(throws: ClipArchive.Failure.changed) {
            try await archive.input(for: choice, sound: false, transcript: true)
        }
    }

    @MainActor @Test func sparseWorkRangeWarnsAboutBlackVideoBeforeSaving() async throws {
        _ = NSApplication.shared
        let archive = try await fixture()
        let range = (start + 7000)..<(start + 37_000)
        let options = try await archive.choices(in: range, preferredMeeting: nil)
        let review = ClipExportReview(choices: options, selection: range, archiveHome: archive.store.paths.home)
        let choice = try #require(review.current)
        #expect(choice.frameCount == 1 && choice.blackoutMS == 28_000)
        #expect(review.coverage.stringValue.contains("28s without video"))
        #expect(review.sound.isHidden && review.transcript.isHidden)
        #expect(review.alert.buttons.first?.isEnabled == true)
    }

    @Test func ongoingCallStaysPrivateAndEndingItRequiresAnotherReview() async throws {
        let archive = try await fixture()
        try await archive.store.pool.write { db in
            try db.execute(sql: "UPDATE meetings SET ended_at_ms=NULL WHERE id=1")
        }
        let options = try await archive.choices(in: selected, preferredMeeting: nil)
        try #require(options.count == 2 && options[0].window)
        #expect(options[0].meeting?.ongoing == true)
        let input = try await archive.input(for: options[0], sound: false, transcript: false)
        #expect(input.frames.map(\.id) == [3, 8])
        try await archive.store.pool.write { db in
            try db.execute(sql: "UPDATE meetings SET ended_at_ms=? WHERE id=1", arguments: [start + 4000])
        }
        await #expect(throws: ClipArchive.Failure.changed) {
            try await archive.input(for: options[0], sound: false, transcript: false)
        }
    }

    @Test func cuttingThroughTheOnlyWordStillAllowsVideoWithoutPromisingText() async throws {
        let archive = try await fixture()
        let part = (start + 1000)..<(start + 1199)
        let choices = try await archive.choices(in: part, preferredMeeting: nil)
        try #require(choices.first?.window == true)
        #expect(!choices[0].hasTranscript)
        let input = try await archive.input(for: choices[0], sound: false, transcript: false)
        #expect(input.frames.map(\.id) == [3] && input.transcript == nil)
        let full = try await archive.choices(in: (start + 1000)..<(start + 1200), preferredMeeting: nil)
        #expect(full[0].hasTranscript)
        let text = try await archive.input(for: full[0], sound: false, transcript: true)
        let transcript = try #require(text.transcript)
        #expect(String(decoding: transcript, as: UTF8.self) == "[00:00:00.000] Speaker 1  before\n")
    }

    @Test func callsStaySeparateAndTranscriptCutsRespectUnicodeAndTime() async throws {
        let archive = try await fixture()
        let choices = try await archive.choices(in: (start + 1300)..<(start + 7100), preferredMeeting: 2)
        try #require(choices.count == 5)
        #expect(choices[0].meeting?.id == 2 && choices[0].window)
        #expect(choices[0].range == (start + 4000)..<(start + 6000))
        #expect(choices[2].meeting?.id == 1 && choices[2].window)
        #expect(choices[2].range == (start + 1300)..<(start + 4000))
        #expect(choices[4].meeting == nil && choices[4].channels.isEmpty)
        let cut = try await archive.choices(in: (start + 1300)..<(start + 3000), preferredMeeting: 1)
        let input = try await archive.input(for: cut[0], sound: false, transcript: true)
        let bytes = try #require(input.transcript)
        #expect(
            String(decoding: bytes, as: UTF8.self) == "[00:00:00.100] Speaker 1  שלום now\n[00:00:00.900] Me  Agreed.\n"
        )
        let full = try await archive.input(for: choices[2], sound: false, transcript: true)
        let fullBytes = try #require(full.transcript)
        #expect(!String(decoding: fullBytes, as: UTF8.self).contains("Other call"))
        #expect(full.frames.map(\.id) == [8, 10])
    }

    @MainActor @Test func missingPrivateFramesNeverSelectDesktopOrAllowExportByDefault() async throws {
        _ = NSApplication.shared
        let archive = try await fixture()
        try await archive.store.pool.write { db in
            try db.execute(sql: "UPDATE media_chunks SET status='pruned' WHERE id IN (3,8)")
        }
        let options = try await archive.choices(in: selected, preferredMeeting: nil)
        let review = ClipExportReview(choices: options, selection: selected, archiveHome: archive.store.paths.home)
        try #require(review.current?.window == true)
        #expect(review.alert.buttons.first?.isEnabled == false)
        let url = try output()
        #expect(review.request(destination: url) == nil)
        review.source.selectItem(at: 1)
        review.changed()
        #expect(review.notice.stringValue.contains("all visible apps"))
        #expect(review.alert.buttons.first?.isEnabled == true)
        let request = try #require(review.request(destination: url))
        #expect(!request.choice.window && !request.sound && !request.transcript)
    }

    @MainActor @Test func keyboardActionsSelectTheCurrentCallAndExportOnlyWithAnExplicitRange() async throws {
        _ = NSApplication.shared
        let archive = try await fixture()
        let hud = HUDPanelController(data: HUDArchive(store: archive.store), capture: DetachedCapture())
        let model = hud.model
        defer { model.deactivate() }
        var exports = 0
        #expect(model.onExportClip != nil)
        model.onExportClip = { exports += 1 }
        model.toggleActions()
        #expect(model.actions?.contains { $0.action == .exportClip || $0.action == .selectMeetingRange } == false)
        model.toggleActions()
        model.openDeepLink(.meeting(id: 1, offsetMS: 0, chunkID: nil, isoTimeMS: nil))
        await model.meetingTask?.value
        hud.content.layoutSubtreeIfNeeded()
        let lanes = hud.content.meetingBar.lanes
        let point = lanes.convert(CGPoint(x: lanes.bounds.midX, y: lanes.bounds.midY), to: hud.content.superview)
        let receivesDrag = hud.content.hitTest(point) === lanes
        #expect(receivesDrag)
        #expect(lanes.accessibilityRole() == .menuButton)
        #expect(lanes.accessibilityLabel() == "Meeting waveform actions")
        func choose(_ action: HUDAction) throws {
            _ = model.handle(.actions)
            let items = try #require(model.actions)
            let index = try #require(items.firstIndex { $0.action == action && $0.enabled })
            for _ in items where model.selectedAction != index { _ = model.handle(.down) }
            #expect(model.selectedAction == index)
            _ = model.handle(.enter)
            #expect(model.actions == nil)
        }
        try choose(.selectMeetingRange)
        #expect(model.timeRangeBounds == (start + 1000)...(start + 3999))
        #expect(exports == 0)
        try choose(.exportClip)
        #expect(exports == 1)
        model.setTimeRange(.any)
        model.perform(.exportClip)
        #expect(exports == 1)
        #expect(hud.screenRemovalTask == nil)
    }

    @MainActor @Test func waveformShiftDragSelectsInEitherDirectionWithoutSeekingOrStartingExport() async throws {
        _ = NSApplication.shared
        let archive = try await fixture()
        let hud = HUDPanelController(data: HUDArchive(store: archive.store), capture: DetachedCapture())
        defer { hud.model.deactivate() }
        let lanes = hud.content.meetingBar.lanes
        lanes.frame = CGRect(x: 0, y: 0, width: 352, height: 34)
        lanes.meeting = MeetingDetail(id: 1, title: "First", startMS: start + 1000, endMS: start + 4000)
        var seeks: [Int64] = []
        lanes.onSeek = { seeks.append($0) }
        func mouse(_ type: NSEvent.EventType, x: CGFloat, shift: Bool = true) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type,
                    location: lanes.convert(CGPoint(x: x, y: 8), to: nil), modifierFlags: shift ? [.shift] : [],
                    timestamp: 0, windowNumber: hud.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                    pressure: 1))
        }
        lanes.mouseDown(with: try mouse(.leftMouseDown, x: 196, shift: false))
        #expect(seeks == [start + 2500])
        lanes.mouseDown(with: try mouse(.leftMouseDown, x: 348))
        lanes.mouseDragged(with: try mouse(.leftMouseDragged, x: 146))
        #expect(hud.model.timeRangeBounds == nil)
        lanes.mouseUp(with: try mouse(.leftMouseUp, x: 146))
        #expect(hud.model.timeRangeBounds == (start + 2000)...(start + 3999))
        #expect(lanes.highlightedRange == hud.model.timeRangeBounds)
        #expect(!hud.content.railRangeBanner.exportButton.isHidden)
        lanes.mouseDown(with: try mouse(.leftMouseDown, x: 46))
        lanes.mouseDragged(with: try mouse(.leftMouseDragged, x: 198, shift: false))
        lanes.mouseUp(with: try mouse(.leftMouseUp, x: 196, shift: false))
        #expect(hud.model.timeRangeBounds == (start + 1000)...(start + 2500))
        #expect(seeks == [start + 2500])
        #expect(hud.clipExporter.task == nil && hud.screenRemovalTask == nil)
        let context = try mouse(.rightMouseDown, x: 146, shift: false)
        let menu = try #require(lanes.menu(for: context))
        #expect(menu.items.map(\.title) == ["Export Selected Clip…", "Select Meeting Range"])
        var requested = false
        lanes.onExportRange = { requested = true }
        menu.performActionForItem(at: 0)
        #expect(requested)
        hud.model.setTimeRange(.any)
        #expect(lanes.highlightedRange == nil)
        let whole = try #require(lanes.menu(for: context))
        #expect(whole.items.map(\.title) == ["Select Meeting Range"])
        whole.performActionForItem(at: 0)
        #expect(hud.model.timeRangeBounds == (start + 1000)...(start + 3999))
        #expect(hud.clipExporter.task == nil && hud.screenRemovalTask == nil)
    }

    @Test func overlappingCallsExcludeAmbiguousWindowFrames() async throws {
        let archive = try await fixture()
        try await archive.store.pool.write { db in
            try db.execute(sql: "UPDATE meetings SET started_at_ms=? WHERE id=2", arguments: [start + 2000])
        }
        let choices = try await archive.choices(in: selected, preferredMeeting: 1)
        let input = try await archive.input(for: choices[0], sound: false, transcript: false)
        #expect(input.frames.map(\.id) == [3])
    }

    @MainActor @Test func exportMenuMakesRealMP4WithOnlyChosenCallAndOptionalSidecar() async throws {
        _ = NSApplication.shared
        let archive = try await fixture()
        let writer = AudioChunkWriter(store: archive.store)
        for (mic, id) in [(false, 1), (true, 1), (false, 2)] {
            let samples = (0..<96_000).map { Float(sin(Double($0) * 0.04) * 0.18) }
            let block = PCMBlock(
                channel: mic ? .mic : .system, sampleRate: 48000,
                timeMS: start + (id == 1 ? 1000 : 4000), monotonicNS: 1_000_000_000, samples: samples)
            try await writer.append(block, meetingID: Int64(id))
            try await writer.seal()
        }
        let controller = HUDPanelController(data: HUDArchive(store: archive.store), capture: DetachedCapture())
        defer { controller.model.deactivate() }
        let model = controller.model
        let banner = controller.content.railRangeBanner
        let timeline = controller.content.timeline
        let url = try output()
        model.setTimeRange(.last30Minutes)
        #expect(banner.exportButton.isHidden && timeline.onExportRange == nil)
        model.setTimeRange(.custom(startMS: selected.lowerBound, endMS: selected.upperBound - 1))
        controller.panel.contentView?.layoutSubtreeIfNeeded()
        #expect(!banner.exportButton.isHidden && !banner.exportButton.frame.isEmpty)
        #expect(!banner.exportButton.frame.intersects(banner.deleteButton.frame))
        let event = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: controller.panel.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try #require(timeline.menu(for: event))
        let index = menu.indexOfItem(withTitle: "Export Selected Clip…")
        try #require(index >= 0)
        var selections = 0
        controller.clipExporter.choose = { review, _ in
            selections += 1
            #expect(review.current?.window == true)
            #expect(review.sound.state == .on && review.sound.isEnabled)
            #expect(review.transcript.state == .off && review.transcript.isEnabled)
            review.transcript.state = .on
            return review.request(destination: url)
        }
        menu.performActionForItem(at: index)
        await controller.clipExporter.task?.value
        #expect(selections == 1)
        #expect(model.toast == "MP4 and transcript saved")
        #expect(controller.screenRemovalTask == nil && controller.clipExporter.task == nil)
        #expect(model.timeRangeBounds == selected.lowerBound...(selected.upperBound - 1))
        let asset = AVURLAsset(url: url)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration)
        let size = try await video.first?.load(.naturalSize)
        #expect(video.count == 1 && audio.count == 1 && abs(duration.seconds - 2) < 0.04)
        #expect(size == CGSize(width: 320, height: 240))
        let text = try String(contentsOf: url.deletingPathExtension().appendingPathExtension("txt"), encoding: .utf8)
        #expect(text.contains("שלום now") && text.contains("Agreed."))
        #expect(!text.contains("Other call") && !text.contains("after") && !text.contains("Draft"))
        let choices = try await archive.choices(in: selected, preferredMeeting: 1)
        let input = try await archive.input(for: choices[0], sound: true, transcript: false)
        #expect(input.audio.map(\.id) == [1, 2] && input.frames.map(\.id) == [3, 8])

        let workURL = try output()
        model.setTimeRange(.custom(startMS: start + 6200, endMS: start + 7699))
        controller.clipExporter.choose = { review, _ in
            #expect(!review.sound.isEnabled && !review.transcript.isEnabled)
            #expect(review.current?.meeting == nil)
            return review.request(destination: workURL)
        }
        banner.exportButton.performClick(nil)
        await controller.clipExporter.task?.value
        let work = AVURLAsset(url: workURL)
        let workAudio = try await work.loadTracks(withMediaType: .audio)
        let workVideo = try await work.loadTracks(withMediaType: .video)
        let workSize = try await workVideo.first?.load(.naturalSize)
        #expect(workAudio.isEmpty && workSize == CGSize(width: 640, height: 360))
        #expect(
            !FileManager.default.fileExists(atPath: workURL.deletingPathExtension().appendingPathExtension("txt").path))
    }

    @MainActor @Test func savePanelLetsYouCorrectCollisionsBeforeRendering() async throws {
        _ = NSApplication.shared
        let archive = try await fixture()
        let choices = try await archive.choices(in: selected, preferredMeeting: nil)
        let home = archive.store.paths.home
        let review = ClipExportReview(choices: choices, selection: selected, archiveHome: home)
        let url = try output()
        let existing = url.deletingPathExtension().appendingPathExtension("txt")
        try Data([7]).write(to: existing, options: .withoutOverwriting)
        try review.panel(review, validate: url)
        review.transcript.state = .on
        #expect(throws: ClipArchive.Failure.nameInUse) { try review.panel(review, validate: url) }
        #expect(throws: ClipArchive.Failure.unsafeDestination) {
            try review.panel(review, validate: home.appending(path: "clip.mp4"))
        }
        try review.panel(review, validate: url.deletingLastPathComponent().appending(path: "fresh.mp4"))
        #expect(try Data(contentsOf: existing) == Data([7]))
    }

    @Test func existingSidecarAndArchiveAreProtectedAndFailedExportsLeaveNoStagingData() async throws {
        let archive = try await fixture()
        let choices = try await archive.choices(in: selected, preferredMeeting: nil)
        let url = try output()
        let request = ClipExport(choice: choices[0], sound: false, transcript: true, destination: url)
        let previous = Data("keep".utf8)
        try previous.write(to: request.sidecar, options: .withoutOverwriting)
        await #expect(throws: ClipArchive.Failure.nameInUse) {
            try await request.save(from: archive, progress: { _ in })
        }
        #expect(try Data(contentsOf: request.sidecar) == previous)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let unsafe = ClipExport(
            choice: choices[0], sound: false, transcript: false,
            destination: archive.store.paths.media.appending(path: "output.mp4"))
        await #expect(throws: ClipArchive.Failure.unsafeDestination) {
            try await unsafe.save(from: archive, progress: { _ in })
        }
        let newFile = try output()
        let other = ClipExport(choice: choices[1], sound: false, transcript: true, destination: newFile)
        await #expect(throws: CancellationError.self) {
            try await other.save(from: archive, progress: { _ in }) { _, _, _, temporary, _ in
                try previous.write(to: temporary)
                throw CancellationError()
            }
        }
        let folder = newFile.deletingLastPathComponent()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        await #expect(throws: ClipArchive.Failure.nameInUse) {
            try await other.save(from: archive, progress: { _ in }) { _, _, _, temporary, _ in
                try previous.write(to: newFile, options: .withoutOverwriting)
                try Data([1, 2, 3]).write(to: temporary)
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Example.mp4"])
        #expect(try Data(contentsOf: newFile) == previous)
    }

    @Test func unsupportedDriveStopsBeforeRenderingAndLeavesNoFiles() async throws {
        let archive = try await fixture()
        let choice = try await archive.choices(in: selected, preferredMeeting: 1)[0]
        let url = try output()
        let request = ClipExport(choice: choice, sound: false, transcript: true, destination: url)
        await #expect(throws: ClipArchive.Failure.unsupportedVolume) {
            try await request.save(
                from: archive, progress: { _ in },
                render: { _, _, _, _, _ in
                    Issue.record("The encoder started on a drive without exclusive rename support")
                    throw CancellationError()
                },
                publish: { source, target in
                    let scratch = source.deletingLastPathComponent()
                    #expect(scratch.lastPathComponent.hasPrefix(".recalld-clip-"))
                    #expect(target.deletingLastPathComponent() == scratch)
                    #expect(source != target)
                    #expect(try Data(contentsOf: source).isEmpty)
                    throw ClipArchive.Failure.unsupportedVolume
                })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).isEmpty)
    }

    @Test func archiveChangeDuringRenderingInvalidatesBothFiles() async throws {
        let archive = try await fixture()
        let choices = try await archive.choices(in: selected, preferredMeeting: nil)
        let url = try output()
        let request = ClipExport(choice: choices[0], sound: false, transcript: true, destination: url)
        await #expect(throws: ClipArchive.Failure.changed) {
            try await request.save(from: archive, progress: { _ in }) { _, _, _, temporary, _ in
                try Data([1, 2, 3]).write(to: temporary)
                try await archive.store.pool.write { db in
                    try db.execute(sql: "UPDATE meetings SET transcript_revision=transcript_revision+1 WHERE id=1")
                }
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).isEmpty)
    }
}
