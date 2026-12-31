import AppKit
import Carbon.HIToolbox
import RecalldCore
import Synchronization
import Testing

@testable import RecalldUI

@MainActor
struct ScreenTextSelectionTests {
    private func inspectWideScreen(_ data: FakeData, width: Int = 5120, extra: [FrameText] = [], second: CGImage? = nil)
        async throws
        -> HUDViewModel
    {
        let picture = picture(width: width, height: 960)
        let engine = ScrubEngine(
            sources: .init(
                live: { id in id == 2 ? second ?? picture : picture }, thumbnail: { _ in nil }, decoder: FakeDecoder(),
                still: { _ in picture },
                adjacentSync: { _, _, _ in nil }))
        let model = HUDViewModel(data: data, capture: DetachedCapture(), engine: engine)
        let indexed = FrameText(
            source: .visionOCR, body: "heading",
            lines: [
                LineBox(start: 0, length: 7, minX: 0.1, minY: 0.02, maxX: 0.25, maxY: 0.08)
            ])
        data.state.withLock {
            $0.moments = [Moment(id: 1, timeMS: 1000), Moment(id: 2, timeMS: 2000)]
            $0.contexts[1] = FrameContext(
                frameID: 1, timeMS: 1000, texts: [indexed, FrameText(source: .axLite, body: "AX")] + extra)
            $0.contexts[2] = FrameContext(frameID: 2, timeMS: 2000, texts: [indexed])
        }
        model.openDeepLink(.frame(id: 1))
        await model.meetingTask?.value
        await model.windowTask?.value
        await model.contextTask?.value
        try #require(model.context?.frameID == 1 && model.display?.fidelity == .exact)
        return model
    }

    @Test func selectingTextReadsSmallPrintEvenWhenOnlyTheHeadingWasIndexed() async throws {
        let reads = Mutex<[Int]>([])
        let data = FakeData()
        data.state.withLock { state in
            state.readText = { image in
                let n = reads.withLock {
                    $0.append(image.width); return $0.count
                }
                let text = n == 1 ? "terminal" : "שלום"
                return [
                    FrameText(
                        source: n == 1 ? .visionOCR : .paddleOCRHe, body: text,
                        lines: [
                            LineBox(
                                start: 0, length: UInt32(text.utf8.count), minX: 0.4, minY: 0.45, maxX: 0.6, maxY: 0.55)
                        ])
                ]
            }
        }
        let model = try await inspectWideScreen(data)
        defer { model.deactivate() }
        #expect(reads.withLock { $0.isEmpty })
        model.setTextInspector(true)
        await model.liveOCRTask?.value
        let result = try #require(model.context?.geometry)
        #expect(result.body == "heading\nterminal\nשלום")
        #expect(model.context?.text(.axLite)?.body == "AX")
        let engine = LiveTextEngine(geometry: result)
        let fitted = CGRect(x: 0, y: 0, width: 1000, height: 200)
        #expect(engine.hitTestLine(at: CGPoint(x: 250, y: 100), in: fitted)?.text == "terminal")
        #expect(engine.hitTestLine(at: CGPoint(x: 750, y: 100), in: fitted)?.text == "שלום")
        #expect(reads.withLock { $0.count == 2 && $0.allSatisfy { $0 <= 2900 } })
        model.setTextInspector(false)
        model.setTextInspector(true)
        await model.liveOCRTask?.value
        #expect(reads.withLock { $0.count } == 2)
    }

    @Test func revisitingAnInspectedFrameReusesTheReadingAndItsSearchPublication() async throws {
        let data = FakeData()
        data.state.withLock { state in
            state.readText = { _ in
                [
                    FrameText(
                        source: .visionOCR, body: "detail",
                        lines: [
                            LineBox(start: 0, length: 6, minX: 0.1, minY: 0.4, maxX: 0.3, maxY: 0.5)
                        ])
                ]
            }
        }
        let model = try await inspectWideScreen(data)
        defer { model.deactivate() }
        #expect(data.state.withLock { $0.indexedDetails.isEmpty })
        model.inspectViewport(CGRect(x: 100, y: 50, width: 500, height: 500))
        await model.liveOCRTask?.value
        for step in [1, -1] {
            model.step(step)
            await model.contextTask?.value
            await model.liveOCRTask?.value
        }
        #expect(data.state.withLock { $0.indexedDetails.map(\.0) } == [1, 2])
        #expect(data.state.withLock { $0.detailLanguages.count } == 2)
        let first = try #require(data.state.withLock { $0.indexedDetails.first?.1 })
        #expect(first.body == "heading\ndetail")
        #expect(model.context?.geometry == first)
    }

    @Test func completingDetailOCRDuringAnActiveDragStillCachesInspectedCropsAfterRelease() async throws {
        let data = FakeData()
        data.state.withLock { state in
            state.readText = { _ in
                [
                    FrameText(
                        source: .visionOCR, body: "detail",
                        lines: [
                            LineBox(start: 0, length: 6, minX: 0.1, minY: 0.4, maxX: 0.3, maxY: 0.5)
                        ])
                ]
            }
        }
        let model = try await inspectWideScreen(data)
        defer { model.deactivate() }
        var dragging = true
        model.isSelectingScreenText = { dragging }
        model.inspectViewport(CGRect(x: 100, y: 50, width: 500, height: 500))
        await model.liveOCRTask?.value
        #expect(model.context?.geometry?.body == "heading")
        dragging = false
        model.applyPendingScreenText()
        #expect(model.context?.geometry?.body == "heading\ndetail")
        for step in [1, -1] {
            model.step(step)
            await model.contextTask?.value
            await model.liveOCRTask?.value
        }
        #expect(data.state.withLock { $0.indexedDetails.map(\.0) } == [1, 2])
        #expect(data.state.withLock { $0.detailLanguages.count } == 2)
    }

    @Test func readsHebrewWhereItWasSeenAndAvoidsTheExtraModelForEnglishTiles() async throws {
        let gate = Mutex<CheckedContinuation<[FrameText], Never>?>(nil)
        let data = FakeData()
        data.state.withLock { state in
            state.readText = { [weak data] _ in
                if data?.state.withLock({ $0.detailLanguages.last }) == true {
                    return await withCheckedContinuation { continuation in gate.withLock { $0 = continuation } }
                }
                return [
                    FrameText(
                        source: .visionOCR, body: "word",
                        lines: [LineBox(start: 0, length: 4, minX: 0.2, minY: 0.45, maxX: 0.4, maxY: 0.5)])
                ]
            }
        }
        let hebrew = FrameText(
            source: .paddleOCRHe, body: "שלום",
            lines: [
                LineBox(start: 0, length: 8, minX: 0.8, minY: 0.45, maxX: 0.9, maxY: 0.5)
            ])
        let model = try await inspectWideScreen(data, extra: [hebrew])
        defer { model.deactivate() }
        model.setTextInspector(true)
        try await eventually { gate.withLock { $0 != nil } }
        // Starting the second model can be slow. Already located text must be
        // selectable on both halves of the screen while the model loads.
        #expect(model.context?.geometry?.body.split(separator: "\n").filter { $0 == "word" }.count == 2)
        #expect(model.context?.geometry?.body.contains("שלום") == true)
        gate.withLock { $0 }?.resume(returning: [])
        await model.liveOCRTask?.value
        #expect(data.state.withLock { $0.detailLanguages } == [false, false, true])
        #expect(model.context?.geometry?.body.contains("שלום") == true)
    }

    @Test func ordinaryScreensReuseTheIndexedTextWithoutRereading() async throws {
        let data = FakeData()
        data.state.withLock {
            $0.readText = { _ in
                Issue.record("Unexpected OCR"); return []
            }
        }
        let model = try await inspectWideScreen(data, width: 1920)
        defer { model.deactivate() }
        model.setTextInspector(true)
        await model.liveOCRTask?.value
        #expect(model.context?.geometry?.body == "heading")
    }

    @Test func aBodyWithoutLocationsDoesNotBlockSelectionOnOrdinaryFrames() async throws {
        let data = FakeData()
        let model = try await inspectWideScreen(data, width: 1920)
        defer { model.deactivate() }
        let body = FrameText(source: .visionOCR, body: "example")
        let located = FrameText(
            source: .visionOCR, body: body.body,
            lines: [LineBox(start: 0, length: 7, minX: 0.2, minY: 0.2, maxX: 0.3, maxY: 0.3)])
        data.state.withLock {
            $0.contexts[2] = FrameContext(frameID: 2, timeMS: 2000, texts: [body])
            $0.readText = { _ in [located] }
        }
        model.step(1)
        await model.contextTask?.value
        await model.liveOCRTask?.value
        #expect(model.context?.geometry == located)
    }

    @Test func anEmptyRangeDuringANewDragDoesNotReplaceThePaneUntilMouseUp() async throws {
        let data = FakeData()
        let model = try await inspectWideScreen(data)
        defer { model.deactivate() }
        data.state.withLock { state in
            state.readText = { _ in
                [
                    FrameText(
                        source: .visionOCR, body: "tiny",
                        lines: [LineBox(start: 0, length: 4, minX: 0.4, minY: 0.4, maxX: 0.5, maxY: 0.5)])
                ]
            }
        }
        let hud = HUDContentView(model: model)
        hud.frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
        model.setTextInspector(true)
        hud.layoutSubtreeIfNeeded()
        let text = hud.inspector.selectableTextView
        #expect(text.string == "heading")
        text.setSelectedRange(NSRange(location: 1, length: 2))
        await model.liveOCRTask?.value
        #expect(text.string == "heading")
        let anchor = [NSValue(range: NSRange(location: 2, length: 0))]
        text.setSelectedRanges(anchor, affinity: .downstream, stillSelecting: true)
        #expect(text.string == "heading")
        text.setSelectedRanges(anchor, affinity: .downstream, stillSelecting: false)
        await Task.yield()
        #expect(text.string.contains("tiny"))
    }

    @Test func aSecondCropCompletesAClippedWordWithoutDuplicatingIt() async throws {
        let first = FrameContext(
            frameID: 5, timeMS: 50,
            texts: [
                FrameText(
                    source: .visionOCR, body: "head\nout",
                    lines: [
                        LineBox(start: 0, length: 4, minX: 0.01, minY: 0.11, maxX: 0.04, maxY: 0.116),
                        LineBox(start: 5, length: 3, minX: 0.48, minY: 0.20, maxX: 0.51, maxY: 0.206),
                    ])
            ])
        let complete = Observation(
            .visionOCR, "output",
            lines: [
                LineBox(start: 0, length: 6, minX: 0.48, minY: 0.20, maxX: 0.54, maxY: 0.206)
            ])
        let result = await ScreenTextDetail.adding([complete, complete], to: first)
        #expect(result.geometry?.body == "head\noutput")
        #expect(first.geometry?.body == "head\nout")
    }

    @Test func detailedRowsCorrectCoarseReadingsWithoutLosingLongerLines() async {
        func word(_ text: String, _ x: Double, _ y: Double, _ end: Double) -> FrameText {
            FrameText(
                source: .visionOCR, body: text,
                lines: [
                    LineBox(start: 0, length: UInt32(text.utf8.count), minX: x, minY: y, maxX: end, maxY: y + 0.01)
                ])
        }
        let coarse = word("err0r", 0.45, 0.2, 0.51)
        let initial = FrameContext(frameID: 1, timeMS: 1000, texts: [coarse])
        let detail = [
            word("error", 0.45, 0.2, 0.51),
            word("left", 0.1, 0.202, 0.18),
            word("hello world", 0.1, 0.3, 0.25),
        ].map { Observation(.visionOCR, $0.body, lines: $0.lines) }
        let updated = await ScreenTextDetail.adding(detail, to: initial)
        #expect(updated.geometry?.body == "left\nerror\nhello world")
        let clipped = word("hello", 0.1, 0.3, 0.16)
        let more = await ScreenTextDetail.adding(
            [Observation(.visionOCR, clipped.body, lines: clipped.lines)], to: updated)
        #expect(more.geometry == updated.geometry)
    }

    @Test func changingFramesWhileInspectingAlsoReadsCachedFrames() async throws {
        for drawer in [false, true] {
            let data = FakeData()
            let model = try await inspectWideScreen(data)
            defer { model.deactivate() }
            model.step(1)
            await model.contextTask?.value
            if drawer {
                model.setTextInspector(true)
            } else {
                model.inspectViewport(CGRect(x: 100, y: 50, width: 500, height: 500))
            }
            await model.liveOCRTask?.value
            let count = drawer ? 2 : 1
            #expect(data.state.withLock { $0.detailLanguages.count } == count)
            model.step(-1)
            await model.contextTask?.value
            await model.liveOCRTask?.value
            #expect(model.context?.frameID == 1)
            #expect(data.state.withLock { $0.detailLanguages.count } == 2 * count)
        }
    }

    @Test func adjacentWordsFormOneSelectableLineAcrossOverlappingCrops() async throws {
        let initial = FrameContext(frameID: 1, timeMS: 1000, texts: [])
        func word(_ text: String, _ x: Double, _ end: Double) -> Observation {
            Observation(
                .visionOCR, text,
                lines: [
                    LineBox(start: 0, length: UInt32(text.utf8.count), minX: x, minY: 0.2, maxX: end, maxY: 0.22)
                ])
        }
        let left = await ScreenTextDetail.adding(
            [word("iiiiiiiiiiii", 0.1, 0.34), word("output", 0.36, 0.48), word("trans", 0.50, 0.60)],
            to: initial)
        let result = await ScreenTextDetail.adding(
            [word("transport", 0.50, 0.68), word("WWWWWW", 0.70, 0.82)],
            to: left)
        let line = try #require(result.geometry)
        #expect(line.body == "iiiiiiiiiiii output transport WWWWWW")
        #expect(line.lines.count == 1)
        let engine = LiveTextEngine(geometry: line)
        let fitted = CGRect(x: 0, y: 0, width: 1000, height: 500)
        func position(_ x: CGFloat) throws -> LiveTextPosition {
            try #require(engine.position(at: CGPoint(x: x, y: 395), in: fitted, allowNearest: false))
        }
        let from = try position(359), to = try position(681)
        let selection = LiveTextSelection(anchor: to, extent: from)
        #expect(engine.text(for: selection) == "output transport")
        let rect = try #require(engine.highlightRects(for: selection, in: fitted).first)
        #expect(abs(rect.minX - 360) < 3 && abs(rect.maxX - 680) < 3)
        #expect(engine.lineSelection(at: from).map { engine.text(for: $0) } == line.body)
    }

    @Test func zoomIncludesTheWordsUnderThePointerAtBothEdgesOfAWideScreen() throws {
        let bounds = CGSize(width: 7680, height: 3240)
        let visible = CGRect(x: 1280, y: 600, width: 5120, height: 2040)
        let crops = ScreenTextDetail.crops(size: bounds, viewport: visible)
        #expect(crops.count <= 6)
        for corner in [CGPoint(x: 1300, y: 640), CGPoint(x: 6200, y: 2420)] {
            #expect(crops.contains(where: { $0.contains(corner) }))
        }
        let corner = ScreenTextDetail.crops(size: bounds, viewport: CGRect(x: 100, y: 80, width: 880, height: 430))
        #expect(corner.count == 1)
    }

    @Test func previewAndAnotherFrameCannotInheritADrag() throws {
        let geometry = FrameText(
            source: .visionOCR, body: "output",
            lines: [
                LineBox(start: 0, length: 6, minX: 0.4, minY: 0.4, maxX: 0.6, maxY: 0.45)
            ])
        let view = zoomedFrame(geometry)
        view.mouseDown(with: try pointer(.leftMouseDown, in: view, x: 0.4001, y: 0.425))
        view.show(image: picture(width: 480, height: 300), pixelSize: .zero, fidelity: .approximate, note: nil)
        view.mouseDragged(with: try pointer(.leftMouseDragged, in: view, x: 0.5999, y: 0.425))
        #expect(view.selectedLiveText == nil)
        #expect(!view.selectAllLiveText())
        view.show(image: picture(width: 160, height: 100), pixelSize: .zero, fidelity: .exact, note: nil)
        view.mouseDragged(with: try pointer(.leftMouseDragged, in: view, x: 0.5999, y: 0.425))
        #expect(view.selectedLiveText == nil)
    }

    @Test func aSharperDecodeOfTheSameFrameKeepsTheSelection() async throws {
        let data = FakeData()
        let decoder = FakeDecoder()
        decoder.hold(0)
        let text = FrameText(
            source: .visionOCR, body: "build notes",
            lines: [
                LineBox(start: 0, length: 11, minX: 0.1, minY: 0.2, maxX: 0.5, maxY: 0.35)
            ])
        data.state.withLock {
            $0.moments = movieMoments(2)
            $0.contexts[1] = FrameContext(frameID: 1, timeMS: 1_000_000, texts: [text])
            $0.thumbnails[1] = picture(width: 48)
        }
        try await withModel(data, decoder: decoder) { model in
            defer { decoder.release(0) }
            let hud = HUDContentView(model: model)
            hud.frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
            hud.layoutSubtreeIfNeeded()
            model.openDeepLink(.frame(id: 1))
            try await eventually { model.display?.fidelity == .preview && model.context?.frameID == 1 }
            #expect(hud.frameView.selectAllLiveText())
            decoder.release(0)
            try await eventually { model.display?.fidelity == .exact }
            #expect(hud.frameView.selectedLiveText == "build notes")
        }
    }

    @Test func theSearchEditorsHighlightedTextGetsCommandC() throws {
        let controller = HUDPanelController(data: FakeData(), capture: DetachedCapture())
        let board = NSPasteboard.withUniqueName()
        controller.model.pasteboard = board
        defer { board.releaseGlobally() }
        let frame = controller.content.frameView
        frame.show(image: picture(width: 160, height: 100), pixelSize: .zero, fidelity: .exact, note: nil)
        frame.setGeometry(
            FrameText(
                source: .visionOCR, body: "output",
                lines: [
                    LineBox(start: 0, length: 6, minX: 0.4, minY: 0.4, maxX: 0.6, maxY: 0.45)
                ]))
        #expect(frame.selectAllLiveText())
        controller.content.field.stringValue = "search phrase"
        controller.content.focusField()
        let editor = try #require(controller.content.field.currentEditor())
        editor.selectedRange = NSRange(location: 0, length: 6)
        let copy = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: controller.panel.windowNumber, context: nil, characters: "c",
                charactersIgnoringModifiers: "c", isARepeat: false, keyCode: UInt16(kVK_ANSI_C)))
        #expect(!controller.handleKey(copy))
        #expect(board.string(forType: .string) == nil)
    }

    @Test func zoomReadsOnlyVisibleCropsAndKeepsAnActiveSelection() async throws {
        let data = FakeData()
        let reads = Mutex(0)
        data.state.withLock { state in
            state.readText = { _ in
                reads.withLock { $0 += 1 }
                return [
                    FrameText(
                        source: .visionOCR, body: "tiny",
                        lines: [
                            LineBox(start: 0, length: 4, minX: 0.4, minY: 0.45, maxX: 0.6, maxY: 0.55)
                        ])
                ]
            }
        }
        let model = try await inspectWideScreen(data, width: 7680)
        defer { model.deactivate() }
        let hud = HUDContentView(model: model)
        hud.frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
        hud.layoutSubtreeIfNeeded()
        let frame = hud.frameView
        frame.setZoom(1.64)
        #expect(frame.selectAllLiveText())
        await model.liveOCRTask?.value
        // At 164% the middle and both flanking regions are still partly visible.
        #expect(reads.withLock { $0 } == 3)
        #expect(data.state.withLock { $0.detailLanguages } == [false, false, false])
        #expect(frame.selectedLiveText == "heading")
        frame.clearLiveSelection()
        await Task.yield()
        #expect(model.context?.geometry?.body.contains("tiny") == true)
        frame.setZoom(1.65)
        await model.liveOCRTask?.value
        #expect(reads.withLock { $0 } == 3)
    }

    @Test(arguments: [false, true])
    func movingToANewMomentCancelsTheRemainingCropsAndDiscardsOldText(nextFinishesFirst: Bool) async throws {
        let data = FakeData()
        let gate = Mutex<CheckedContinuation<[FrameText], Never>?>(nil)
        // Both images split into two full-height tiles. Heights identify the frame
        // even when the inspector starts reading the new frame before the old read returns.
        let heights = Mutex<[Int]>([])
        data.state.withLock { state in
            state.readText = { tile in
                let first = heights.withLock {
                    $0.append(tile.height)
                    return $0.count == 1
                }
                guard first else { return [] }
                return await withCheckedContinuation { continuation in gate.withLock { $0 = continuation } }
            }
        }
        let model = try await inspectWideScreen(data, second: picture(width: 5120, height: 800))
        defer { model.deactivate() }
        model.setTextInspector(true)
        let pending = try #require(model.liveOCRTask)
        try await eventually { gate.withLock { $0 != nil } }
        model.step(1)
        #expect(pending.isCancelled)
        if nextFinishesFirst {
            await model.contextTask?.value
            if let next = model.liveOCRTask, next != pending { await next.value }
        }
        let stale = FrameText(
            source: .visionOCR, body: "stale",
            lines: [
                LineBox(start: 0, length: 5, minX: 0.2, minY: 0.4, maxX: 0.4, maxY: 0.45)
            ])
        gate.withLock { $0 }?.resume(returning: [stale])
        await pending.value
        await model.contextTask?.value
        await model.liveOCRTask?.value
        #expect(model.context?.frameID == 2)
        #expect(model.context?.geometry?.body == "heading")
        #expect(heights.withLock { $0 } == [960, 800, 800])
        #expect(data.state.withLock { $0.indexedDetails.isEmpty })
    }

    private func zoomedFrame(_ geometry: FrameText) -> HistoricalFrameView {
        let view = HistoricalFrameView(frame: CGRect(x: 0, y: 0, width: 812, height: 512))
        view.show(
            image: picture(width: 160, height: 100), pixelSize: CGSize(width: 3200, height: 2000), fidelity: .exact,
            note: nil)
        view.setGeometry(geometry)
        view.setZoom(1.64)
        return view
    }

    private func pointer(_ type: NSEvent.EventType, in view: HistoricalFrameView, x: CGFloat, y: CGFloat) throws
        -> NSEvent
    {
        let area = view.fittedRect
        let point = CGPoint(x: area.minX + x * area.width, y: area.maxY - y * area.height)
        return try #require(
            NSEvent.mouseEvent(
                with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @Test func zoomedDragSelectsTheRowUnderThePointerEvenBesideAShorterRow() throws {
        let geometry = FrameText(
            source: .visionOCR, body: "ok\nterminal output",
            lines: [
                LineBox(start: 0, length: 2, minX: 0.4, minY: 0.489, maxX: 0.46, maxY: 0.498),
                LineBox(start: 3, length: 15, minX: 0.4, minY: 0.500, maxX: 0.6, maxY: 0.510),
            ])
        let view = zoomedFrame(geometry)
        view.mouseDown(with: try pointer(.leftMouseDown, in: view, x: 0.4001, y: 0.505))
        view.mouseDragged(with: try pointer(.leftMouseDragged, in: view, x: 0.5999, y: 0.505))
        view.mouseUp(with: try pointer(.leftMouseUp, in: view, x: 0.5999, y: 0.505))
        #expect(view.selectedLiveText == "terminal output")
        #expect(view.panOffset == .zero)
    }

    @Test func repeatPresentationOfTheSameImageDoesNotCancelADrag() throws {
        let geometry = FrameText(
            source: .visionOCR, body: "terminal output",
            lines: [
                LineBox(start: 0, length: 15, minX: 0.4, minY: 0.40, maxX: 0.6, maxY: 0.45)
            ])
        let view = zoomedFrame(geometry)
        let image = picture(width: 160, height: 100)
        func present() {
            view.show(image: image, pixelSize: CGSize(width: 3200, height: 2000), fidelity: .exact, note: nil)
            view.setGeometry(geometry)
        }
        present()
        view.mouseDown(with: try pointer(.leftMouseDown, in: view, x: 0.4001, y: 0.425))
        present()
        view.mouseDragged(with: try pointer(.leftMouseDragged, in: view, x: 0.5999, y: 0.425))
        view.mouseUp(with: try pointer(.leftMouseUp, in: view, x: 0.5999, y: 0.425))
        #expect(view.selectedLiveText == "terminal output")
    }

    @Test func commandCCopiesTheNewDrawerSelectionAfterSelectingOnFrame() throws {
        let controller = HUDPanelController(data: FakeData(), capture: DetachedCapture())
        let board = NSPasteboard.withUniqueName()
        controller.model.pasteboard = board
        defer { board.releaseGlobally() }
        controller.model.setTextInspector(true)
        let view = controller.content.frameView
        let drawer = controller.content.inspector
        let text = FrameText(
            source: .visionOCR, body: "terminal output",
            lines: [
                LineBox(start: 0, length: 15, minX: 0.4, minY: 0.4, maxX: 0.6, maxY: 0.45)
            ])
        let context = FrameContext(frameID: 1, timeMS: 100, texts: [text])
        drawer.update(meeting: nil, context: context, activeFrameID: 1, playheadMS: 100, showTextDrawer: true)
        controller.content.layoutSubtreeIfNeeded()
        view.show(
            image: picture(width: 160, height: 100), pixelSize: CGSize(width: 3200, height: 2000), fidelity: .exact,
            note: nil)
        view.setGeometry(text)
        view.setZoom(1.64)
        #expect(view.selectAllLiveText())
        #expect(controller.panel.makeFirstResponder(drawer.selectableTextView))
        drawer.selectableTextView.setSelectedRange(NSRange(location: 9, length: 6))
        #expect(drawer.hasTextSelection)
        let copy = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: controller.panel.windowNumber, context: nil, characters: "c",
                charactersIgnoringModifiers: "c", isARepeat: false, keyCode: UInt16(kVK_ANSI_C)))
        #expect(controller.handleKey(copy))
        #expect(board.string(forType: .string) == "output")
        #expect(!view.hasLiveTextSelection)
        let all = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 1,
                windowNumber: controller.panel.windowNumber, context: nil, characters: "a",
                charactersIgnoringModifiers: "a", isARepeat: false, keyCode: UInt16(kVK_ANSI_A)))
        #expect(controller.handleKey(all))
        #expect(drawer.selectableTextView.selectedRange() == NSRange(location: 0, length: 15))
        #expect(!view.hasLiveTextSelection)
        #expect(view.selectAllLiveText())
        #expect(!drawer.hasTextSelection)
    }

    @Test func drawerReceivesTheFirstDragOnLongAndShortDocuments() throws {
        let controller = HUDPanelController(data: FakeData(), capture: DetachedCapture())
        controller.model.setTextInspector(true)
        let drawer = controller.content.inspector
        let text = drawer.selectableTextView
        for count in [250, 1] {
            let body = Array(repeating: "terminal output", count: count).joined(separator: "\n")
            let context = FrameContext(frameID: 1, timeMS: 100, texts: [FrameText(source: .visionOCR, body: body)])
            drawer.update(meeting: nil, context: context, activeFrameID: 1, playheadMS: 100, showTextDrawer: true)
            controller.content.layoutSubtreeIfNeeded()
            let scroll = try #require(text.enclosingScrollView)
            #expect(text.frame.height >= scroll.contentSize.height)
            if count > 1 { #expect(text.frame.height > scroll.contentSize.height) }
            let hit = text.convert(CGPoint(x: 30, y: 15), to: controller.content.superview)
            let receivesDrag = controller.content.hitTest(hit) === text
            #expect(receivesDrag)
            #expect(text.acceptsFirstMouse(for: nil))
        }
    }

    @Test func findEverywhereSearchesTheSelectionOnceAcrossAllFilters() async throws {
        let data = FakeData()
        let controller = HUDPanelController(data: data, capture: DetachedCapture())
        let model = controller.model
        defer { model.deactivate() }
        model.setMode(.semantic)
        model.setSource(.screen)
        model.setLanguage(.he)
        model.setTimeRange(.last30Minutes)
        model.setQuery("earlier")
        await model.searchTask?.value
        data.state.withLock { $0.searchRequests.removeAll() }
        model.setFullScreen(true)

        let frame = controller.content.frameView
        frame.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        frame.show(image: picture(width: 160, height: 100), pixelSize: .zero, fidelity: .exact, note: nil)
        let text = "ה-deploy error[E0382]"
        frame.setGeometry(
            FrameText(
                source: .visionOCR, body: text,
                lines: [LineBox(start: 0, length: UInt32(text.utf8.count), minX: 0.2, minY: 0.4, maxX: 0.8, maxY: 0.5)])
        )
        let event = try pointer(.rightMouseDown, in: frame, x: 0.5, y: 0.45)
        #expect(frame.menu(for: event)?.item(withTitle: "Find Everywhere") == nil)
        #expect(frame.selectAllLiveText())
        let menu = try #require(frame.menu(for: event))
        #expect(menu.item(withTitle: "Copy") != nil)
        let index = try #require(menu.items.firstIndex { $0.title == "Find Everywhere" })
        menu.performActionForItem(at: index)
        await model.searchTask?.value
        #expect(!model.isFullScreen && !model.sidebarCollapsed)
        #expect(model.query == text)
        #expect(model.timeRange == .any)
        let requests = data.state.withLock { $0.searchRequests }
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.query == text)
        #expect(request.mode == .substring)
        #expect(request.source == .all && request.language == .all && request.timeRange == nil)
    }

    @Test func findEverywhereAlsoWorksFromTheTextPaneAndCompanion() async throws {
        let data = FakeData()
        let controller = HUDPanelController(data: data, capture: DetachedCapture())
        let model = controller.model
        defer { model.deactivate() }
        let companion = controller.content.companionFrameView
        companion.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        companion.show(image: picture(width: 160, height: 100), pixelSize: .zero, fidelity: .exact, note: nil)
        let text = "terminal"
        companion.setGeometry(
            FrameText(
                source: .visionOCR, body: text,
                lines: [LineBox(start: 0, length: 8, minX: 0.2, minY: 0.4, maxX: 0.8, maxY: 0.5)]))
        #expect(companion.selectAllLiveText())
        let event = try pointer(.rightMouseDown, in: companion, x: 0.5, y: 0.45)
        let menu = try #require(companion.menu(for: event))
        let index = try #require(menu.items.firstIndex { $0.title == "Find Everywhere" })
        menu.performActionForItem(at: index)
        await model.searchTask?.value
        #expect(model.query == text)

        let pane = controller.content.inspector.selectableTextView
        pane.string = "🍋 before שלום\nworld after"
        pane.setSelectedRange((pane.string as NSString).range(of: "שלום\nworld"))
        let paneMenu = try #require(pane.menu(for: event))
        let item = try #require(paneMenu.items.firstIndex { $0.title == "Find Everywhere" })
        paneMenu.performActionForItem(at: item)
        await model.searchTask?.value
        #expect(model.query == "שלום world")
        #expect(!model.findEverywhere(String(repeating: "hello ", count: 65)))
        #expect(model.query == "שלום world")
    }

    @Test func commandCCopiesTheCompanionSelection() throws {
        let controller = HUDPanelController(data: FakeData(), capture: DetachedCapture())
        let board = NSPasteboard.withUniqueName()
        controller.model.pasteboard = board
        defer { board.releaseGlobally() }
        let companion = controller.content.companionFrameView
        companion.isHidden = false
        companion.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        companion.show(image: picture(width: 160, height: 100), pixelSize: .zero, fidelity: .exact, note: nil)
        companion.setGeometry(
            FrameText(
                source: .visionOCR, body: "output",
                lines: [
                    LineBox(start: 0, length: 6, minX: 0.4, minY: 0.4, maxX: 0.6, maxY: 0.45)
                ]))
        #expect(companion.selectAllLiveText())
        let copy = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: controller.panel.windowNumber, context: nil, characters: "c",
                charactersIgnoringModifiers: "c", isARepeat: false, keyCode: UInt16(kVK_ANSI_C)))
        #expect(controller.handleKey(copy))
        #expect(board.string(forType: .string) == "output")
    }
}
