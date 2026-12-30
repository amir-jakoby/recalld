import AppKit
import Foundation
import GRDB
import RecalldCore
import RecalldMedia
import RecalldReplay
import Testing

@testable import RecalldUI

/// Uses only a synthetic replay home. The selected second sits in one continuous app visit.
struct ScreenRemovalTests {
    private let start: Int64 = 1_750_000_000_000
    private var interval: Range<Int64> { (start + 1000)..<(start + 2000) }

    @MainActor @Test func reviewingAShortRangePreservesTheExactFramesAndRejectsInvalidEdits() throws {
        _ = NSApplication.shared
        let picker = TimeNavigationView(frame: .zero)
        let first = start + 2600
        let last = start + 4450
        let timeRange = TimeRangeFilter.custom(startMS: first, endMS: last)
        var applied: [TimeRangeFilter] = []
        picker.onSelectRange = { applied.append($0) }
        picker.configure(
            mode: .range, activeRange: timeRange, activeBounds: first...last,
            playheadMS: first, nowMS: start + 10_000, archiveBounds: nil)
        picker.applyRangeBtn.performClick(nil)
        #expect(applied == [timeRange])
        func field(_ view: NSView, _ label: String) -> NSTextField? {
            if let value = view as? NSTextField, value.accessibilityLabel() == label { return value }
            for child in view.subviews {
                if let match = field(child, label) { return match }
            }
            return nil
        }
        let from = try #require(field(picker, "Range start time"))
        let to = try #require(field(picker, "Range end time"))
        #expect(from.stringValue.hasSuffix(".600"))
        #expect(to.stringValue.hasSuffix(".450"))
        from.stringValue = ""
        picker.commitActiveMode()
        #expect(applied.count == 1)
        from.stringValue = TimeRangeFilter.formatISO(last - 237)
        picker.commitActiveMode()
        #expect(applied == [timeRange, .custom(startMS: last - 237, endMS: last)])
    }

    @Test func shortSelectionLabelsDistinguishBothEnds() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let first: Int64 = 1_735_689_600_000
        func label(_ a: Int64, _ b: Int64) -> String {
            TimeRangeFilter.custom(startMS: first + a, endMS: first + b).shortLabel(nowMS: first, calendar: cal)
        }
        #expect(label(4450, 2600) == "00:00:02–00:00:04")
        #expect(label(59_999, 60_001) == "00:00:59–00:01:00")
        #expect(label(4213, 4450) == "00:00:04.213–00:00:04.450")
        #expect(TimeRangeFilter.formatDuration(237) == "237 ms")
        #expect(TimeRangeFilter.formatDuration(1850) == "1.850s")
        #expect(label(0, 60_000) == "00:00–00:01")
        // DateFormatter.defaultDate used to supply the current second and fraction.
        let now = first + 42_817
        func parsed(_ text: String) -> Int64? {
            TimeInputParser.parse(text, nowMS: now, calendar: cal)
        }
        #expect(parsed("2025-01-01 00:00") == first)
        #expect(parsed("2025-01-01 00:00:02") == first + 2000)
        #expect(parsed("2025-01-01 00:00:02.213") == first + 2213)
        #expect(parsed("2025-01-01 00:00:02.4321") == nil)
        for offset: Int64 in [0, 1, 213, 450, 999] {
            #expect(parsed(TimeRangeFilter.formatISO(first + offset, calendar: cal)) == first + offset)
        }
    }

    @MainActor @Test func shiftDragAndReviewRequireAnExplicitUnchangedConfirmation() async throws {
        _ = NSApplication.shared
        let store = try await fixture()
        let archive = HUDArchive(store: store)
        let controller = HUDPanelController(data: archive, capture: DetachedCapture())
        defer { controller.model.deactivate() }
        let content = controller.content
        let model = controller.model
        let banner = content.railRangeBanner
        let timeline = content.timeline
        controller.panel.contentView?.layoutSubtreeIfNeeded()
        let selected = TimeRangeFilter.custom(startMS: start + 1000, endMS: start + 1999)
        model.setTimeRange(.last30Minutes)
        #expect(banner.deleteButton.isHidden)
        model.setTimeRange(.any)
        model.toggleSidebar()
        timeline.data = nil
        timeline.setCenter(start + 5000, animated: false)
        timeline.setVisibleSeconds(60)
        func mouse(_ type: NSEvent.EventType, time: Int64) throws -> NSEvent {
            let point = NSPoint(x: timeline.layout.x(forTimeMS: time), y: timeline.bounds.height - 6)
            return try #require(
                NSEvent.mouseEvent(
                    with: type, location: timeline.convert(point, to: nil), modifierFlags: [.shift], timestamp: 0,
                    windowNumber: controller.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                    pressure: 1))
        }
        // Reverse drag of a section under the old five-second filter minimum.
        timeline.mouseDown(with: try mouse(.leftMouseDown, time: start + 1999))
        timeline.mouseDragged(with: try mouse(.leftMouseDragged, time: start + 1000))
        timeline.mouseUp(with: try mouse(.leftMouseUp, time: start + 1000))
        try #require(model.timeRange == selected)
        controller.panel.contentView?.layoutSubtreeIfNeeded()
        #expect(!model.sidebarCollapsed && !banner.isHidden && !banner.deleteButton.isHidden)
        #expect(!banner.deleteButton.frame.isEmpty)
        let menu = try #require(timeline.menu(for: mouse(.rightMouseDown, time: start + 1600)))
        #expect(menu.items.contains { $0.title == "Delete Screens in Selection…" && $0.isEnabled })
        var confirmations = 0
        controller.confirmScreenRemoval = { alert, _ in
            confirmations += 1
            #expect(alert.buttons.first?.title == "Cancel")
            #expect(alert.buttons.last?.hasDestructiveAction == true)
            #expect(alert.buttons.last?.keyEquivalent.isEmpty == true)
            #expect(alert.informativeText.contains("1 watched"))
            #expect(alert.informativeText.contains("all apps"))
            #expect(alert.informativeText.contains("Meetings"))
            return .alertFirstButtonReturn
        }
        banner.deleteButton.performClick(nil)
        await controller.screenRemovalTask?.value
        #expect(confirmations == 1)
        #expect(try await archive.context(frameID: 2) != nil)
        controller.confirmScreenRemoval = { alert, _ in
            confirmations += 1
            model.setTimeRange(.any)
            return .alertSecondButtonReturn
        }
        banner.deleteButton.performClick(nil)
        await controller.screenRemovalTask?.value
        #expect(confirmations == 2)
        #expect(try await archive.context(frameID: 2) != nil)
        controller.confirmScreenRemoval = { _, _ in
            confirmations += 1
            return .alertSecondButtonReturn
        }
        model.setTimeRange(selected)
        await model.searchTask?.value
        await model.windowTask?.value
        model.jump(toTime: start + 1000)
        await model.windowTask?.value
        await model.contextTask?.value
        #expect(model.currentMoment?.id == 2)
        banner.deleteButton.performClick(nil)
        await controller.screenRemovalTask?.value
        await model.searchTask?.value
        await model.windowTask?.value
        #expect(confirmations == 3)
        #expect(model.currentMoment?.id != 2 && model.context?.frameID != 2)
        #expect(model.moments.allSatisfy { $0.id != 2 && $0.id != 5 })
        #expect(try await archive.context(frameID: 2) == nil)
        #expect(try await archive.context(frameID: 5) == nil)
        #expect(try await archive.context(frameID: 4) != nil)
        #expect(try await archive.meeting(id: 1) != nil)
        #expect(model.timelineTask == nil)
        model.now = { start + 5000 }
        model.setTimeRange(.custom(startMS: start, endMS: start + 6000))
        banner.deleteButton.performClick(nil)
        await controller.screenRemovalTask?.value
        #expect(confirmations == 3)
        #expect(model.toast == "Select a time range in the past.")
    }

    private func input(_ i: Int, at instant: Int64? = nil) -> CaptureEvent {
        .frame(
            frame: Frame(
                timeMS: instant ?? start + Int64(i) * 1000, monotonicNS: Int64(i + 1) * 1_000_000_000,
                display: Display(uuid: "demo", width: 1200, height: 800, scale: 1), bundle: "example.editor",
                app: "Editor", title: "Report", still: "screen-\(i).heic"),
            heic: Data([UInt8(i)]))
    }

    func fixture() async throws -> DatabaseStore {
        let store = try scratchStore()
        try ReplayDriver(store: store).ingest([
            input(0), .observation(frame: 0, value: Observation(.visionOCR, "shared")),
            input(1), .observation(frame: 1, value: Observation(.visionOCR, "shared")),
            .observation(frame: 1, value: Observation(.axLite, "removeEditor")),
            .observation(frame: 1, value: Observation(.paddleOCRHe, "להסיר")),
            input(2), .observation(frame: 2, value: Observation(.visionOCR, "shared")),
            input(3, at: start + 1499), .observation(frame: 3, value: Observation(.visionOCR, "preserveSlides")),
            input(4, at: start + 1999), .observation(frame: 4, value: Observation(.visionOCR, "removeWatched")),
            .meeting(start: start, end: start + 3000, title: "Call", bundle: "example.meet"),
            .audio(chunk: AudioChunk(startMS: start, endMS: start + 3000, channel: "mic", path: "keep.m4a")),
            .transcript(value: Transcript("preserveSpeech", language: "en", speaker: "Guest")),
        ])
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE frames SET capture_kind='call_window' WHERE id IN (4,5);
                    INSERT INTO background_captures(frame_id,kind) VALUES (4,'call_window'),(5,'watched_window');
                    """)
        }
        for id: Int64 in 1...5 {
            try store.thumbs?.save(frame: id, chunk: id, width: 1, height: 1, jpeg: Data([UInt8(id)]))
        }
        return store
    }

    @Test func previewRequiresAWritableArchiveAndAStableSelection() async throws {
        let store = try await fixture()
        let readOnly = try DatabaseStore(store.paths)
        await #expect(throws: ArchiveError.denied) { try await ScreenRemoval.preview(in: readOnly, range: interval) }
        await #expect(throws: ArchiveError.invalid) { try await ScreenRemoval.preview(in: store, range: start..<start) }
        let empty = try await ScreenRemoval.preview(in: store, range: 0..<start)
        #expect(empty.frameCount == 0)
        await #expect(throws: ArchiveError.missing) { try await empty.commit() }
        let stale = try await ScreenRemoval.preview(in: store, range: interval)
        try await store.pool.write { db in
            try db.execute(sql: "UPDATE background_captures SET kind='call_window' WHERE frame_id=5")
        }
        await #expect(throws: ArchiveError.revisionChanged) { try await stale.commit() }
        let narrowed = try await ScreenRemoval.preview(in: store, range: interval)
        #expect(narrowed.frameCount == 1)
        try await store.pool.write { db in
            try db.execute(sql: "UPDATE background_captures SET kind='watched_window' WHERE frame_id=5")
        }
        await #expect(throws: ArchiveError.revisionChanged) { try await narrowed.commit() }
        #expect(try await store.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM frames") } == 5)
    }

    @Test func interruptedStagingOnlyCleansUnusedOutputs() async throws {
        let store = try await fixture()
        let owned = UUID().uuidString + ".mov"
        let scratch = try store.paths.mediaFile(owned)
        let original = try store.paths.mediaFile("screen-1.heic")
        let job = ScreenRemovalJournal(frameIDs: [2], originals: ["screen-1.heic"], outputs: [owned])
        try job.reserve(in: store)
        try Data([1, 2, 3]).write(to: scratch, options: .withoutOverwriting)
        let reader = try DatabaseStore(store.paths)
        #expect(FileManager.default.fileExists(atPath: scratch.path))
        #expect(try await HUDArchive(store: reader).context(frameID: 2) != nil)
        try store.pool.close()
        try store.thumbs?.queue.close()
        let again = try DatabaseStore(store.paths, readOnly: false)
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
        #expect(FileManager.default.fileExists(atPath: original.path))
        #expect(try await HUDArchive(store: again).context(frameID: 2) != nil)
        #expect(
            try await again.thumbs?.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM thumbnails") } == 5)
    }

    @Test func oldReadersDeferUnlinkAndBlockPublishingAnObsoleteBackup() async throws {
        let store = try await fixture()
        let folder = RecalldPaths.testScratch()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let service = DatabaseBackupService(store: store, probe: { _, _ in nil })
        let first = try service.run(to: folder)
        let originalSize = try Data(contentsOf: first.file).count
        let snapshot = try store.pool.makeSnapshot()
        let file = try store.paths.mediaFile("screen-1.heic")
        let plan = try await ScreenRemoval.preview(in: store, range: interval)
        #expect(try await plan.commit() == .cleanupPending)
        #expect(throws: ArchiveError.unavailable) { try ScreenRemovalJournal.recover(in: store) }
        let timeout = try await store.pool.writeWithoutTransaction { try Int.fetchOne($0, sql: "PRAGMA busy_timeout") }
        #expect(timeout == 5000)
        #expect(try await HUDArchive(store: store).context(frameID: 2) == nil)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(throws: DatabaseBackupService.Failure.notWritable) { try service.run(to: folder) }
        #expect(try Data(contentsOf: first.file).count == originalSize)
        try snapshot.close()
        try ScreenRemovalJournal.recover(in: store)
        try ScreenRemovalJournal.recover(in: store)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        _ = try service.run(to: folder)
        let copy = try DatabaseQueue(path: first.file.path)
        #expect(try await copy.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM frames WHERE id IN (2,5)") } == 0)
    }

    @Test func failureInFinalTransactionRestoresTextIndexesAndAllOriginalMedia() async throws {
        let store = try await fixture()
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fail_publication BEFORE UPDATE OF phase ON maintenance_jobs
                    WHEN NEW.phase='published' BEGIN SELECT RAISE(ABORT, 'fixture failure'); END
                    """)
        }
        let plan = try await ScreenRemoval.preview(in: store, range: interval)
        let pinned = try store.pool.makeSnapshot()
        await #expect(throws: DatabaseError.self) { try await plan.commit() }
        try pinned.close()
        let archive = HUDArchive(store: store)
        #expect(try await archive.search(.init(query: "removeEditor"), cursor: nil).results.count == 1)
        #expect(try await archive.context(frameID: 2) != nil)
        #expect(
            try await store.pool.read {
                try Int.fetchOne(
                    $0, sql: "SELECT mutation_gen FROM maintenance_jobs WHERE phase='complete' AND manifest IS NULL")
            } == 0)
        #expect(
            try await store.thumbs?.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM thumbnails") } == 5)
        for i in 0..<5 {
            #expect(try FileManager.default.fileExists(atPath: store.paths.mediaFile("screen-\(i).heic").path))
        }
    }

    @Test func prunedScreensAndBothVectorIndexesDisappearWithoutTouchingTranscriptVectors() async throws {
        let store = try await fixture()
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE media_chunks SET status='pruned',pruned_at_ms=1 WHERE id=2;
                    INSERT INTO semantic_vectors(item_kind,item_id,captured_at_ms,model,dim,vector_blob,snippet)
                      VALUES ('frame',2,1,'test',1,X'01','removeEditor'),('transcript',2,1,'test',1,X'01','kept');
                    INSERT INTO neural_windows(generation,item_kind,item_id,ordinal,captured_at_ms,indexed_seq,
                        source_revision,dim,vec_q8) VALUES ('test','frame',2,0,1,1,X'01',1,X'02'),('test','transcript',2,0,1,1,X'01',1,X'02');
                    """)
        }
        let plan = try await ScreenRemoval.preview(in: store, range: interval)
        #expect(try await plan.commit() == .complete)
        let (vectors, windows, text) = try await store.pool.read { db in
            (
                try String.fetchAll(db, sql: "SELECT item_kind FROM semantic_vectors WHERE item_id=2"),
                try String.fetchAll(db, sql: "SELECT item_kind FROM neural_windows WHERE item_id=2"),
                try Int.fetchOne(db, sql: "SELECT count(*) FROM text_contents WHERE body='removeEditor'")
            )
        }
        #expect(vectors == ["transcript"])
        #expect(windows == ["transcript"])
        #expect(text == 0)
    }

    @Test func publishedRemovalRecoversFilesAndThumbnailsOnWriterRestart() async throws {
        let store = try await fixture()
        let original = try store.paths.mediaFile("screen-1.heic")
        let job = ScreenRemovalJournal(frameIDs: [2], originals: ["screen-1.heic"], outputs: [])
        try job.reserve(in: store)
        try await store.pool.write { db in
            try job.advance(db, from: "staging", to: "verified")
            try db.execute(sql: "DELETE FROM frames WHERE id=2; DELETE FROM media_chunks WHERE id=2")
            try job.advance(db, from: "verified", to: "published")
        }
        try store.pool.close()
        try store.thumbs?.queue.close()
        let again = try DatabaseStore(store.paths, readOnly: false)
        #expect(!FileManager.default.fileExists(atPath: original.path))
        #expect(try await HUDArchive(store: again).context(frameID: 2) == nil)
        #expect(
            try await again.thumbs?.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM thumbnails") } == 4)
        #expect(
            try await again.pool.read {
                try Int.fetchOne(
                    $0, sql: "SELECT mutation_gen FROM maintenance_jobs WHERE phase='complete' AND manifest IS NULL")
            } == 1)
    }

    @Test func losingAnOCRDonorOnlyRequeuesTheFirstEligibleSurvivingDuplicate() async throws {
        for mode in ["eligible", "expired", "excluded", "pruned"] {
            let store = try scratchStore()
            try ReplayDriver(store: store).ingest([
                input(0), .observation(frame: 0, value: Observation(.visionOCR, "oldReading")),
                input(1), .observation(frame: 1, value: Observation(.visionOCR, "removedReading")),
                input(2), input(3),
                input(4), .observation(frame: 4, value: Observation(.visionOCR, "differentLaterReading")),
            ])
            try await store.pool.write { db in
                try db.execute(sql: "UPDATE frames SET ocr_status=CASE WHEN id IN (3,4) THEN 'skipped' ELSE 'done' END")
                if mode == "expired" {
                    try db.execute(sql: "UPDATE retention_policies SET enabled=1,max_age_days=1 WHERE tier='text'")
                } else if mode == "excluded" {
                    try db.execute(
                        sql: "INSERT INTO capture_exclusions(rule_type,pattern) VALUES ('bundle_id','example.editor')")
                } else if mode == "pruned" {
                    try db.execute(sql: "UPDATE media_chunks SET status='pruned' WHERE id IN (3,4)")
                }
            }
            let plan = try await ScreenRemoval.preview(in: store, range: interval)
            #expect(try await plan.commit() == .complete)
            let statuses = try await store.pool.read { db in
                try String.fetchAll(db, sql: "SELECT ocr_status FROM frames ORDER BY id")
            }
            #expect(statuses == ["done", mode == "eligible" ? "pending" : "skipped", "skipped", "done"])
            if mode == "eligible" {
                let archive = HUDArchive(store: store)
                #expect(try await archive.context(frameID: 3)?.text(.visionOCR) == nil)
                #expect(try await archive.search(.init(query: "removedReading"), cursor: nil).results.isEmpty)
            }
        }
    }

    @MainActor @Test(arguments: [false, true])
    func openingAMeetingInsideTheCutStillShowsTheRetainedCallWindow(removeAll: Bool) async throws {
        let store = try await fixture()
        let range = removeAll ? start..<(start + 2500) : interval
        let plan = try await ScreenRemoval.preview(in: store, range: range)
        #expect(try await plan.commit() == .complete)
        let model = HUDViewModel(data: HUDArchive(store: store), capture: DetachedCapture())
        defer { model.deactivate() }
        model.timelineVisible(start...(start + 3000))
        await model.timelineTask?.value
        model.openDeepLink(.meeting(id: 1, offsetMS: 1600, chunkID: nil, isoTimeMS: nil))
        await model.meetingTask?.value
        await model.windowTask?.value
        await model.companionTask?.value
        #expect(model.meeting?.id == 1)
        #expect(model.meeting?.callWindowMoments.map(\.id) == [4])
        #expect(model.currentMoment == nil)
        #expect(model.frameNote == "Screens deleted")
        #expect(model.companionMoment?.id == 4)
        #expect(model.showsDualWindows)
        model.setMeetingVisualSource(.callWindow)
        await model.windowTask?.value
        #expect(model.currentMoment?.id == 4)
        model.scrub(to: start + 1700, direction: 1)
        await model.windowTask?.value
        #expect(model.currentMoment?.id == 4)
        #expect(model.captureOff == nil)
        #expect(model.meeting?.id == 1)
    }

    @Test func deletingOnlyTheSelectedScreensKeepsBothEdgesAndMeetingTracks() async throws {
        let store = try await fixture()
        let archive = HUDArchive(store: store)
        let plan = try await ScreenRemoval.preview(in: store, range: interval)
        #expect(plan.frameCount == 2)
        #expect(plan.watchedCount == 1)
        #expect(try await archive.context(frameID: 2) != nil)
        #expect(try await archive.search(.init(query: "removeEditor"), cursor: nil).results.count == 1)
        let outcome = try await plan.commit()
        #expect(outcome == .complete)
        let reader = HUDArchive(store: try DatabaseStore(store.paths))
        for id: Int64 in 1...5 {
            let retained = id != 2 && id != 5
            let context = try await reader.context(frameID: id)
            #expect((context != nil) == retained)
            let url = try store.paths.mediaFile("screen-\(id - 1).heic")
            #expect(FileManager.default.fileExists(atPath: url.path) == retained)
        }
        for query in ["removeEditor", "להסיר", "removeWatched"] {
            #expect(try await reader.search(.init(query: query), cursor: nil).results.isEmpty)
        }
        #expect(try await reader.search(.init(query: "shared"), cursor: nil).results.count == 2)
        #expect(try await reader.search(.init(query: "preserveSlides"), cursor: nil).results.count == 1)
        #expect(try await reader.search(.init(query: "preserveSpeech"), cursor: nil).results.count == 1)
        #expect(try await reader.meeting(id: 1)?.title == "Call")
        let remaining = try await store.thumbs?.queue.read { db in
            try Int64.fetchAll(db, sql: "SELECT frame_id FROM thumbnails ORDER BY frame_id")
        }
        #expect(remaining == [1, 3, 4])
        let stale = FrameText(
            source: .visionOCR, body: "late",
            lines: [
                LineBox(start: 0, length: 4, minX: 0.1, minY: 0.2, maxX: 0.5, maxY: 0.4)
            ])
        #expect(try await !archive.indexScreenText(stale, frameID: 2, timeMS: start + 1000))
        #expect(try store.verifyIntegrity().foreignKeysOK)
        #expect(try store.verifyIntegrity().failedFTS5Tables.isEmpty)
    }
}
