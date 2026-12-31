import CoreMedia
import CoreVideo
import Foundation
import GRDB
import RecalldCore
import RecalldMedia
import ScreenCaptureKit
import Testing

@testable import RecalldCapture

func capturePixels(yuv: Bool = false) throws -> CVReadOnlyPixelBuffer {
    let format = yuv ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
    var attributes = CVPixelBufferCreationAttributes(
        pixelFormatType: .init(rawValue: format),
        size: CVImageSize(width: 320, height: 180), bytesPerRowAlignment: 256)
    attributes.backing = .memory
    var pixels = try CVMutablePixelBuffer(attributes)
    pixels.accessUnsafeMutableRawPlaneBytes { planes in
        for (index, plane) in planes.enumerated() {
            plane.bytes.initializeMemory(as: UInt8.self, repeating: UInt8(110 + index))
        }
    }
    return CVReadOnlyPixelBuffer(pixels)
}

func captureFrame(
    _ index: Int64, pixels: CVReadOnlyPixelBuffer, bundle: String = "dev.test",
    title: String = "", keyboard: Bool = false
) -> CapturedFrame {
    let frame = Frame(
        timeMS: 10_000 + index * 2000, monotonicNS: index * 2_000_000_000,
        display: Display(uuid: "fixture", width: pixels.size.width, height: pixels.size.height, scale: 2),
        bundle: bundle, app: "Synthetic", title: title, window: 1)
    return CapturedFrame(frame: frame, displayID: 22, pid: 111, pixels: pixels, hebrewKeyboard: keyboard)
}

struct VisualTests {
    @Test func streamRateAndDirtyRegionRules() throws {
        #expect(VisualCaptureAdapter.effectiveRate(0.5) == 0.5)
        #expect(VisualCaptureAdapter.effectiveRate(2) == 1)
        #expect(VisualCaptureAdapter.effectiveRate(.nan) == 0.5)
        let rect = CGRect(x: 1, y: 5, width: 10, height: 20)
        #expect(ScreenBuffer.rects([NSValue(rect: rect)]) == [rect])
        #expect(ScreenBuffer.rects([rect.dictionaryRepresentation]) == [rect])
        #expect(!ScreenBuffer.changed(status: .idle, dirty: [rect], first: true))
        #expect(!ScreenBuffer.changed(status: .complete, dirty: [], first: false))
        #expect(ScreenBuffer.changed(status: .complete, dirty: [], first: true))
        #expect(ScreenBuffer.changed(status: .complete, dirty: nil, first: false))
        #expect(ScreenBuffer.changed(status: .complete, dirty: [rect], first: false))
    }

    @Test(arguments: [false, true]) func ownershipAndAdoption(yuv: Bool) throws {
        let pixels = try capturePixels(yuv: yuv)
        let sample = CMReadySampleBuffer(pixelBuffer: pixels, presentationTimeStamp: .zero)
        let adopted = try #require(sample.withUnsafeSampleBuffer { ScreenBuffer.adopt($0) })
        #expect(adopted.presentationTimeStamp == .zero)
        let copy = try adopted.content.ownedCopy()
        #expect(copy.pixelFormatType == pixels.pixelFormatType)
        #expect(copy.size == pixels.size)
        #expect((copy.withUnsafeBackingIOSurfaceIfPresent { _ in true } ?? false) == false)
        let correct = copy.accessUnsafeRawPlaneBytes { output in
            pixels.accessUnsafeRawPlaneBytes { source in
                zip(source, output).allSatisfy { a, b in
                    a.bytes.baseAddress != b.bytes.baseAddress && a.bytes[0] == b.bytes[0]
                        && a.bytes[179 * a.properties.bytesPerRow / (a.properties.size.height == 180 ? 1 : 2)]
                            == b.bytes[179 * b.properties.bytesPerRow / (b.properties.size.height == 180 ? 1 : 2)]
                }
            }
        }
        #expect(correct)
    }

    @Test func exactComparisonIncludesChromaAndSinglePixelChanges() throws {
        let reference = try capturePixels(yuv: true)
        #expect(reference.sameImage(as: try capturePixels(yuv: true)))
        #expect(!reference.sameImage(as: try capturePixels()))
        for changed in [0, 1] {
            var attributes = CVPixelBufferCreationAttributes(
                pixelFormatType: reference.pixelFormatType, size: reference.size, bytesPerRowAlignment: 256)
            attributes.backing = .memory
            var candidate = try CVMutablePixelBuffer(attributes)
            candidate.accessUnsafeMutableRawPlaneBytes { planes in
                for (index, plane) in planes.enumerated() {
                    plane.bytes.initializeMemory(as: UInt8.self, repeating: UInt8(110 + index))
                    if index == changed { plane.bytes[17] = 0 }
                }
            }
            #expect(!reference.sameImage(as: CVReadOnlyPixelBuffer(candidate)))
        }
    }

    @Test func missingWindowMetadataCannotSuppressBackgroundMeetings() {
        let candidates: [pid_t: String] = [71: "com.google.Chrome"]
        var info: [String: Any] = [kCGWindowOwnerPID as String: pid_t(71), kCGWindowLayer as String: 0]
        #expect(MacCallWindowCapturer.needsWindowScan(nil, candidates: candidates))
        #expect(MacCallWindowCapturer.needsWindowScan([info], candidates: candidates))
        info[kCGWindowName as String] = "Project notes"
        #expect(!MacCallWindowCapturer.needsWindowScan([info], candidates: candidates))
        info[kCGWindowName as String] = "Meet - abc-defg-hij"
        #expect(MacCallWindowCapturer.needsWindowScan([info], candidates: candidates))
    }

    @Test func fullIndexingStillFinishesAfterAUserInspectsAPendingFrame() async throws {
        let store = try captureStore()
        let frames = LiveFrameRing()
        let ocr = ReplayOCR()
        let indexer = ArchiveIndexer(store: store, frames: frames, ocr: ocr, speech: ReplaySpeech())
        let writer = HEVCChunkWriter(store: store)
        let pixels = try capturePixels(yuv: true)
        let input = captureFrame(1, pixels: pixels)
        let result = try await writer.append(frame: input.frame, pixels: pixels)
        frames.insert(input, id: result.id)
        let inspected = Observation(
            .visionOCR, "microtype",
            lines: [
                LineBox(start: 0, length: 9, minX: 0.2, minY: 0.1, maxX: 0.6, maxY: 0.15)
            ])
        let published = try await store.pool.write { db in
            try ArchiveIngest.indexScreenText(db, frameID: result.id, timeMS: input.frame.timeMS, reading: inspected)
        }
        #expect(published)
        await indexer.setEnabled(true)
        await indexer.schedulePictures()
        await indexer.waitUntilIdle()
        await indexer.setEnabled(false)
        try await writer.seal()
        #expect(await ocr.calls == [false])
        for needle in ["microtype", "deployment"] {
            let result = try SearchService(store: store).call(.search, ["query": .string(needle)])
            #expect(result["items"]?.array?.count == 1)
        }
    }

    @Test func captureFinishingAfterPendingInspectionKeepsMergedGeometryAndSemanticVector() async throws {
        actor LocatedOCR: ScreenTextExtracting {
            func hasHebrewModel() async -> Bool { false }
            func warmUp() {}
            func recognize(_ image: CGImage, hints: OCRHints) async -> OCRExtraction {
                let text = "coarse_top\nbottom_banner"
                return OCRExtraction([
                    Observation(
                        .visionOCR, text,
                        lines: [
                            LineBox(start: 0, length: 10, minX: 0.1, minY: 0.1, maxX: 0.4, maxY: 0.16),
                            LineBox(start: 11, length: 13, minX: 0.1, minY: 0.8, maxX: 0.6, maxY: 0.86),
                        ])
                ])
            }
        }

        let store = try captureStore()
        let frames = LiveFrameRing()
        let indexer = ArchiveIndexer(store: store, frames: frames, ocr: LocatedOCR(), speech: ReplaySpeech())
        let writer = HEVCChunkWriter(store: store)
        let pixels = try capturePixels(yuv: true)
        let input = captureFrame(1, pixels: pixels)
        let result = try await writer.append(frame: input.frame, pixels: pixels)
        frames.insert(input, id: result.id)
        let inspected = Observation(
            .visionOCR, "microtype",
            lines: [
                LineBox(start: 0, length: 9, minX: 0.1, minY: 0.1, maxX: 0.4, maxY: 0.16)
            ])
        let published = try await store.pool.write { db in
            try ArchiveIngest.indexScreenText(db, frameID: result.id, timeMS: input.frame.timeMS, reading: inspected)
        }
        #expect(published)
        await indexer.setEnabled(true)
        await indexer.schedulePictures()
        await indexer.waitUntilIdle()
        await indexer.setEnabled(false)
        try await writer.seal()

        let (contentBody, layoutBlob, vectorSnippet): (String, Data, String?) = try await store.pool.read { db in
            let fetched = try Row.fetchOne(
                db,
                sql: """
                    SELECT t.body, t.layout_blob FROM text_observations o
                    JOIN text_contents t ON t.id = o.text_content_id WHERE o.id = ?
                    """, arguments: [4 * result.id])
            let row = try #require(fetched)
            let snippet = try String.fetchOne(
                db, sql: "SELECT snippet FROM semantic_vectors WHERE item_kind='frame' AND item_id=?",
                arguments: [result.id])
            return (row["body"], row["layout_blob"], snippet)
        }
        let decodedLines = try RCL1Codec.decode(layoutBlob)
        #expect(contentBody == "microtype\nbottom_banner")
        #expect(decodedLines.count == 2)
        #expect(vectorSnippet?.contains("microtype") == true)
        #expect(vectorSnippet?.contains("bottom_banner") == true)
        for needle in ["microtype", "bottom_banner", "coarse_top"] {
            let hits = try SearchService(store: store).call(.search, ["query": .string(needle)])
            #expect(hits["items"]?.array?.count == 1)
        }
    }

    @Test func liveDedupKeepsNewSegmentsAndHebrewWork() async throws {
        let store = try captureStore()
        let frames = LiveFrameRing()
        let ocr = ReplayOCR()
        let indexer = ArchiveIndexer(
            store: store, frames: frames, ocr: ocr, speech: ReplaySpeech(), deduplicatePictures: true)
        let writer = HEVCChunkWriter(store: store)
        await indexer.setEnabled(true)
        for index in 0..<6 {
            let pixels = try capturePixels(yuv: true)
            let input = captureFrame(Int64(index), pixels: pixels, bundle: index == 5 ? "test.second" : "test.first")
            let result = try await writer.append(frame: input.frame, pixels: pixels, hebrewHint: index >= 4)
            frames.insert(input, id: result.id)
            await indexer.schedulePictures()
            await indexer.waitUntilIdle()
        }
        try await writer.seal()
        #expect(await ocr.calls == [false, true, true])
        #expect(await ocr.sources == [.liveRing, .liveRing, .liveRing])
        await indexer.setEnabled(false)
    }

    @Test(arguments: [false, true]) func readerFollowsPixelsAcrossEvictionAndForceDrain(force: Bool) async throws {
        let store = try captureStore()
        let frames = LiveFrameRing()
        let ocr = ReplayOCR()
        let indexer = ArchiveIndexer(
            store: store, frames: frames, ocr: ocr, speech: ReplaySpeech(), adaptivePacing: true)
        let writer = HEVCChunkWriter(store: store)
        // The first two-frame task group gets one video decode and one ring hit.
        // Only the evicted frame lacks a Hebrew hint, so task order is immaterial.
        for i in 0...frames.capacity {
            let pixels = try capturePixels(yuv: true)
            let input = captureFrame(Int64(i), pixels: pixels)
            let written = try await writer.append(frame: input.frame, pixels: pixels, hebrewHint: i > 0)
            frames.insert(input, id: written.id)
        }
        try await writer.seal()
        if force {
            await indexer.forceIndexNow()
        } else {
            await indexer.setEnabled(true)
        }
        await indexer.waitUntilIdle()
        await indexer.setEnabled(false)
        let sources = await ocr.sources
        let hints = await ocr.calls
        #expect(sources.count == frames.capacity + 1)
        #expect(hints.filter { $0 }.count == frames.capacity)
        for (source, inRing) in zip(sources, hints) {
            #expect(source == (inRing && !force ? .liveRing : .archive))
        }
    }

    @Test func configuredHebrewAppsAndConfirmedWindowsRunFullHebrewOCR() async throws {
        actor RecordingDecoupledOCR: DecoupledScreenTextExtracting {
            nonisolated var hebrewLaneCount: Int { 1 }
            var forceFullCalls: [Bool] = []
            private let responseText: String
            init(responseText: String) { self.responseText = responseText }
            func warmUp() async {}
            func recognize(_ image: CGImage, hints: OCRHints) async -> OCRExtraction {
                OCRExtraction([Observation(.visionOCR, "english")])
            }
            func recognizeVisionOnly(_ image: CGImage, maxWidth: Int) async -> VisionPassResult? {
                VisionPassResult(
                    observation: Observation(.visionOCR, "english"),
                    preparedImage: image, latinRegions: [], latinWords: [], strictASCII: [])
            }
            func recognizeHebrew(_ visionPass: VisionPassResult, forceFull: Bool) async -> Observation? {
                forceFullCalls.append(forceFull)
                return Observation(.paddleOCRHe, responseText)
            }
        }

        let store = try captureStore()
        let frames = LiveFrameRing()
        let ocr = RecordingDecoupledOCR(responseText: "לא יהרוג לי את המעבד והסוללה")
        let indexer = ArchiveIndexer(
            store: store, frames: frames, ocr: ocr, speech: ReplaySpeech(),
            deduplicatePictures: true, adaptivePacing: true)
        await indexer.setHebrewAppBundles(["com.tinyspeck.slackmacgap", "com.custom.hebrew"])
        let writer = HEVCChunkWriter(store: store)
        for (idx, bundle) in ["com.tinyspeck.slackmacgap", "com.custom.hebrew", "com.other.app"].enumerated() {
            let pixels = try capturePixels(yuv: true)
            let input = captureFrame(Int64(idx), pixels: pixels, bundle: bundle)
            let result = try await writer.append(frame: input.frame, pixels: pixels, hebrewHint: true)
            frames.insert(input, id: result.id)
        }
        try await writer.seal()
        await indexer.setEnabled(true)
        await indexer.schedulePictures()
        await indexer.waitUntilIdle()
        await indexer.setEnabled(false)

        let calls = await ocr.forceFullCalls
        // Configured Hebrew apps (Slack + custom) always run exhaustive Rivok (forceFull = true),
        // while an unconfigured app probes first (forceFull = false).
        #expect(calls.count == 3)
        #expect(calls.count(where: { $0 }) == 2)
        #expect(calls.count(where: { !$0 }) == 1)
    }

    @Test func liveRingEvictionAndLatest() throws {
        let pixels = try capturePixels()
        let ring = LiveFrameRing()
        #expect(ring.capacity == 3)
        for id in 1...10 { ring.insert(captureFrame(Int64(id), pixels: pixels), id: Int64(id)) }
        #expect(ring.latest?.id == 10)
        #expect(ring.snapshot(id: 7) == nil)
        #expect(ring.snapshot(id: 8)?.pixels === pixels)
        #expect(ring.newestFirst.map(\.id) == [10, 9, 8])
        ring.clear()
        #expect(ring.latest == nil)
    }

    @Test func axVisibleCapAtScalarBoundary() {
        let prefix = String(repeating: "a", count: 65535)
        #expect(AXLiteAdapter.capped(prefix + "א") == prefix)
        #expect(AXLiteAdapter.capped(prefix + "b") == prefix + "b")
        #expect(AXLiteAdapter.capped(prefix + "🤔x") == prefix)
        #expect(AXLiteAdapter.capped("שלום e\u{301}").utf8.elementsEqual("שלום e\u{301}".utf8))
    }

    @Test func excludedAppWindowsNeverInvertNativeExclusionsOrFanOutToAllRunningProcesses() {
        let exclusions = CaptureExclusions(bundles: ["blocked.test"], titlePatterns: ["Hidden"])
        var apps: [pid_t: String] = [
            1: RecalldPaths.production, 2: RecalldPaths.development, 3: "blocked.test", 4: "company.thebrowser.dia",
            5: "test.editor",
        ]
        for pid in pid_t(10)..<pid_t(50) { apps[pid] = "helper.\(pid)" }
        func window(_ id: CGWindowID, _ pid: pid_t, _ title: String, layer: Int = 0) -> VisualWindowDescriptor {
            VisualWindowDescriptor(
                windowID: id, ownerPID: pid, bundleID: apps[pid] ?? "", title: title, layer: layer)
        }
        let blocked = [
            window(10, 1, "Search"), window(11, 2, "Work"), window(12, 3, "Hidden"),
            window(13, 3, ""), window(14, 3, "Popup", layer: 9),
        ]
        let ordinary = [window(20, 4, "Normal"), window(21, 5, "Notes")]
        let sensitive = [window(22, 4, "Bank — Incognito"), window(23, 5, "Hidden")]
        let maskedPIDs: Set<pid_t> = [1, 2, 3]
        for extra in [[], sensitive] {
            let plan = VisualFilterPlanner.planFilter(
                display: 1, pixels: CGSize(width: 7680, height: 3240), scale: 2,
                runningApps: apps, windows: blocked + ordinary + extra, selfPID: 1, exclusions: exclusions)
            let selection = plan.selection
            #expect(selection.blockedPIDs == maskedPIDs)
            #expect(selection.excludedWindows == Set(extra.map(\.windowID)))
            for w in blocked + ordinary + extra {
                // ScreenCaptureKit toggles a window's membership after applying its owning app rule.
                let hidden =
                    selection.blockedPIDs.contains(w.ownerPID) != selection.excludedWindows.contains(w.windowID)
                #expect(hidden == !ordinary.contains(w))
            }
            #expect(
                !VisualFilterPlanner.shouldQueryShareableContent(
                    currentSelection: selection, activeDisplay: 1, runningApps: apps, windows: ordinary + extra,
                    selfPID: 1, exclusions: exclusions))
        }
    }

    @Test func visualFilterPlannerSkipsShareableContentAndNeverRestartsOnUnrelatedPIDChurn() {
        let exclusions = CaptureExclusions(bundles: ["com.blocked.app"], excludePrivateBrowsing: true)
        let baseApps: [pid_t: String] = [
            100: RecalldPaths.production,
            200: "company.thebrowser.dia",
            300: "com.apple.Terminal",
        ]
        let normalWindows = [
            VisualWindowDescriptor(
                windowID: 10, ownerPID: 200, bundleID: "company.thebrowser.dia", title: "GitHub — recalld"),
            VisualWindowDescriptor(windowID: 11, ownerPID: 300, bundleID: "com.apple.Terminal", title: "zsh"),
        ]
        let initial = VisualFilterPlanner.planFilter(
            display: 1, pixels: CGSize(width: 2560, height: 1600), scale: 2,
            runningApps: baseApps, windows: normalWindows, selfPID: 100, exclusions: exclusions)
        // With zero excluded windows visible, filter must stay on fast `.excludeApplications` (NOT including all PIDs).
        #expect(initial.mode == .excludeApplications([100]))
        #expect(initial.selection.excludedWindows.isEmpty)

        // Unrelated background helpers spawning/exiting must NEVER query SCShareableContent or change Selection!
        var churnedApps = baseApps
        churnedApps[401] = "com.apple.xpc.helper"
        churnedApps[402] = "com.random.daemon"
        #expect(
            !VisualFilterPlanner.shouldQueryShareableContent(
                currentSelection: initial.selection, activeDisplay: 1, runningApps: churnedApps,
                windows: normalWindows, selfPID: 100, exclusions: exclusions))
        let afterChurn = VisualFilterPlanner.planFilter(
            display: 1, pixels: CGSize(width: 2560, height: 1600), scale: 2,
            runningApps: churnedApps, windows: normalWindows, selfPID: 100, exclusions: exclusions)
        #expect(afterChurn.selection == initial.selection)

        // Opening an Incognito window must update the window mask without listing other apps.
        let withIncognito =
            normalWindows + [
                VisualWindowDescriptor(
                    windowID: 22, ownerPID: 200, bundleID: "company.thebrowser.dia", title: "Banking — Incognito")
            ]
        #expect(
            VisualFilterPlanner.shouldQueryShareableContent(
                currentSelection: initial.selection, activeDisplay: 1, runningApps: churnedApps,
                windows: withIncognito, selfPID: 100, exclusions: exclusions))
        let incognitoPlan = VisualFilterPlanner.planFilter(
            display: 1, pixels: CGSize(width: 2560, height: 1600), scale: 2,
            runningApps: churnedApps, windows: withIncognito, selfPID: 100, exclusions: exclusions)
        #expect(incognitoPlan.selection.excludedWindows == [22])
        #expect(incognitoPlan.mode == .excludeApplicationsAndWindows(blockedPIDs: [100], excludedWindows: [22]))

        // Unrelated helper churn WHILE incognito is open must STILL not trigger a stream restart!
        var churnedAgain = churnedApps
        churnedAgain.removeValue(forKey: 401)
        churnedAgain[499] = "com.apple.SpotlightHelper"
        #expect(
            !VisualFilterPlanner.shouldQueryShareableContent(
                currentSelection: incognitoPlan.selection, activeDisplay: 1, runningApps: churnedAgain,
                windows: withIncognito, selfPID: 100, exclusions: exclusions))

        // Closing the Incognito window cleanly returns to `.excludeApplications([100])`.
        #expect(
            VisualFilterPlanner.shouldQueryShareableContent(
                currentSelection: incognitoPlan.selection, activeDisplay: 1, runningApps: churnedAgain,
                windows: normalWindows, selfPID: 100, exclusions: exclusions))
        let backToNormal = VisualFilterPlanner.planFilter(
            display: 1, pixels: CGSize(width: 2560, height: 1600), scale: 2,
            runningApps: churnedAgain, windows: normalWindows, selfPID: 100, exclusions: exclusions)
        #expect(backToNormal.mode == .excludeApplications([100]))
    }

    @Test func refreshesOnlyWhenWindowlessExcludedOwnerActuallyAppears() {
        let local = VisualFilterPlanner.Mask(blockedPIDs: [7, 8], excludedWindows: [])
        let applied = VisualFilterSelection(
            display: 1, pixels: .zero, scale: 1, blockedPIDs: [8, 9], excludedWindows: [])
        #expect(!local.needsRefresh(previous: local, applied: applied, display: 1, windows: []))
        let hud = VisualWindowDescriptor(windowID: 44, ownerPID: 7, bundleID: "", title: "Search", layer: 3)
        #expect(local.needsRefresh(previous: local, applied: applied, display: 1, windows: [hud]))
        #expect(local.needsRefresh(previous: local, applied: applied, display: 2, windows: []))
        let current = local.selection(display: 1, pixels: .zero, scale: 1)
        #expect(!local.needsRefresh(previous: local, applied: current, display: 1, windows: [hud]))
    }

    @Test func floatingAndUntitledWindowsRespectExplicitExclusions() {
        let panel = VisualWindowDescriptor(windowID: 8, ownerPID: 9, bundleID: "test.panel", title: "Hidden", layer: 3)
        let untitled = VisualWindowDescriptor(windowID: 10, ownerPID: 9, bundleID: "test.panel", title: "")
        let exclusions = CaptureExclusions(titlePatterns: ["Hidden", "^$"])
        let plan = VisualFilterPlanner.planFilter(
            display: 1, pixels: .zero, scale: 1, runningApps: [9: "test.panel"],
            windows: [panel, untitled], selfPID: 1, exclusions: exclusions)
        #expect(plan.selection.excludedWindows == [8, 10])
    }

    @Test func masksNewlyPrivateWindowsUntilNativeStreamCatchesUp() {
        let exclusions = CaptureExclusions(bundles: ["test.blocked"], titlePatterns: ["Secret"])
        func safe(_ pid: pid_t, _ bundle: String, _ title: String, masked: Bool = false, pending: Bool = false) -> Bool
        {
            VisualFilterPlanner.safeToPublish(
                windowID: 91, ownerPID: pid, bundle: bundle, title: title, nativeBlockedPIDs: [1, 2],
                excludedWindows: masked ? [91] : [], pendingWindows: pending ? [91] : [], exclusions: exclusions,
                selfPID: 77)
        }
        #expect(!safe(77, "", "HUD"))
        #expect(safe(1, RecalldPaths.production, "HUD"))
        #expect(safe(2, "test.blocked", "Secret"))
        #expect(!safe(2, "test.blocked", "Secret", masked: true))
        #expect(!safe(3, "test.blocked", "Unlisted window"))
        #expect(!safe(3, "test.blocked", "Unlisted window", masked: true))
        #expect(safe(4, "company.thebrowser.dia", "New Tab"))
        #expect(!safe(4, "company.thebrowser.dia", "New Tab", pending: true))
        #expect(safe(4, "company.thebrowser.dia", "New Tab", masked: true, pending: true))
        #expect(!safe(4, "company.thebrowser.dia", "New Tab — Incognito"))
        #expect(!safe(5, "editor", "Secret"))
        #expect(safe(5, "editor", "Secret", masked: true))
    }

    @Test func streamRestartWatchdogTripsCooldownOnRestartStormAndRecovers() {
        var watchdog = StreamRestartWatchdog(
            windowNS: 60_000_000_000, maxRestartsInWindow: 3, cooldownNS: 30_000_000_000)
        // First 3 restarts within 60s are allowed.
        let r1 = watchdog.recordRestart(nowNS: 1_000_000_000)
        let r2 = watchdog.recordRestart(nowNS: 2_000_000_000)
        let r3 = watchdog.recordRestart(nowNS: 3_000_000_000)
        let throttledAt3 = watchdog.isThrottled(nowNS: 3_000_000_000)
        #expect(r1 && r2 && r3 && !throttledAt3)
        // 4th restart trips cooldown throttling so replayd / WindowServer can never storm.
        let r4 = watchdog.recordRestart(nowNS: 4_000_000_000)
        let throttledAt10 = watchdog.isThrottled(nowNS: 10_000_000_000)
        let r5 = watchdog.recordRestart(nowNS: 20_000_000_000)
        #expect(!r4 && throttledAt10 && !r5)
        // Once cooldown expires and old timestamps age out of the 60s window, restarts are allowed again.
        let throttledAt70 = watchdog.isThrottled(nowNS: 70_000_000_000)
        let r6 = watchdog.recordRestart(nowNS: 70_000_000_000)
        #expect(!throttledAt70 && r6)
    }

    @Test func visualFilterPlannerExcludesDiaIncognitoByAXWindowBoundsEvenWithoutTitleMarker() {
        #expect(
            PrivateBrowsingDetector.isPrivateChromeElement(
                role: "AXWindow", identifier: "bigIncognitoBrowserWindow_ABC123", title: "New Tab"))
        #expect(
            !PrivateBrowsingDetector.isPrivateChromeElement(
                role: "AXWindow", identifier: "bigBrowserWindow_ABC123", title: "New Tab"))

        let exclusions = CaptureExclusions(excludePrivateBrowsing: true)
        let normalRect = CGRect(x: 100, y: 80, width: 1200, height: 800)
        let incognitoRect = CGRect(x: 200, y: 120, width: 1100, height: 750)
        let windows = [
            VisualWindowDescriptor(
                windowID: 10, ownerPID: 200, bundleID: "company.thebrowser.dia", title: "New Tab", bounds: normalRect),
            VisualWindowDescriptor(
                windowID: 11, ownerPID: 200, bundleID: "company.thebrowser.dia", title: "New Tab",
                bounds: incognitoRect),
        ]
        // Even though the title is just "New Tab", matching AX private window bounds excludes window 11 only.
        let excluded = VisualFilterPlanner.excludedWindowIDs(
            windows: windows, exclusions: exclusions, privateWindowBounds: [200: [incognitoRect]])
        #expect(excluded == [11])
    }
}
