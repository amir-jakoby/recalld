import AppKit
import RecalldCore
import Testing

@testable import RecalldUI

@MainActor
struct FrameGeometryTests {
    @Test func aspectFitLetterboxesAndPillarboxesOnPixelBoundaries() {
        // A 16:10 Retina capture in a wider view: bars left and right.
        let wide = FrameGeometry.aspectFit(
            imageSize: CGSize(width: 3456, height: 2160), in: CGRect(x: 0, y: 0, width: 1000, height: 500), scale: 2)
        #expect(wide == CGRect(x: 100, y: 0, width: 800, height: 500))
        // The same capture in a taller view: bars above and below.
        let tall = FrameGeometry.aspectFit(
            imageSize: CGSize(width: 3456, height: 2160), in: CGRect(x: 10, y: 20, width: 400, height: 600), scale: 2)
        #expect(tall == CGRect(x: 10, y: 195, width: 400, height: 250))
        // Odd sizes land on half points at 2x, which are whole device pixels, and never between.
        let odd = FrameGeometry.aspectFit(
            imageSize: CGSize(width: 1000, height: 333), in: CGRect(x: 0, y: 0, width: 301, height: 301), scale: 2)
        for value in [odd.minX, odd.minY, odd.width, odd.height] { #expect((value * 2).rounded() == value * 2) }
        #expect(odd.width == 301 && odd.height == 100)
        #expect(FrameGeometry.aspectFit(imageSize: .zero, in: CGRect(x: 0, y: 0, width: 10, height: 10)) == .zero)
    }

    @Test func boxesProjectFromTopLeftNormalizedCoordinates() {
        let fitted = CGRect(x: 100, y: 50, width: 800, height: 500)
        let box = LineBox(start: 0, length: 4, minX: 0.25, minY: 0.1, maxX: 0.75, maxY: 0.2)
        // AppKit's origin is bottom-left, so a box near the top of the image has a high y.
        let rect = FrameGeometry.rect(for: box, in: fitted)
        #expect(abs(rect.minX - 300) < 0.01 && abs(rect.width - 400) < 0.02)
        #expect(abs(rect.minY - 450) < 0.02 && abs(rect.height - 50) < 0.02)
        let flipped = FrameGeometry.rect(for: box, in: fitted, flipped: true)
        #expect(abs(flipped.minY - 100) < 0.02 && abs(flipped.height - 50) < 0.02)
        // The same box at any view size or backing scale covers the same share of the image.
        let small = FrameGeometry.rect(for: box, in: CGRect(x: 0, y: 0, width: 80, height: 50))
        #expect(abs(small.width / 80 - rect.width / 800) < 0.001)
    }

    @Test func hitTestingFindsEnglishAndHebrewLines() {
        let text = "error[E0382]: borrow of moved value\nשלום עולם"
        let hebrewStart = UInt32(text.utf8.count - "שלום עולם".utf8.count)
        let lines = [
            LineBox(start: 0, length: 35, minX: 0.05, minY: 0.10, maxX: 0.60, maxY: 0.14),
            // A Hebrew line hangs from the right margin.
            LineBox(start: hebrewStart, length: 17, minX: 0.70, minY: 0.16, maxX: 0.95, maxY: 0.20),
        ]
        let fitted = CGRect(x: 0, y: 0, width: 1000, height: 500)
        func hit(_ x: CGFloat, top: CGFloat) -> Int? {
            FrameGeometry.hitTest(CGPoint(x: x, y: 500 - top), lines: lines, in: fitted)
        }
        #expect(hit(100, top: 60) == 0)
        #expect(hit(900, top: 90) == 1)
        #expect(hit(100, top: 90) == nil)
        #expect(hit(650, top: 60) == nil)
        // A near miss on a thin line still counts. A larger box around it does not win.
        #expect(hit(599, top: 71.5) == 0)
        let nested = lines + [LineBox(start: 0, length: 52, minX: 0, minY: 0, maxX: 1, maxY: 1)]
        #expect(FrameGeometry.hitTest(CGPoint(x: 100, y: 440), lines: nested, in: fitted) == 0)
        #expect(FrameGeometry.hitTest(CGPoint(x: 500, y: 100), lines: nested, in: fitted) == 2)
    }

    @Test func matchSpansGrowFromTheReadingEdge() throws {
        let english = "let claim = parse()"
        let line = LineBox(start: 10, length: UInt32(english.utf8.count), minX: 0.2, minY: 0.5, maxX: 0.6, maxY: 0.55)
        // "claim" is bytes 4..<9 of the line, which starts at byte 10 of the body.
        let ltr = try #require(FrameGeometry.span(of: 14..<19, in: line, text: english))
        let unit = 0.4 / Double(english.count)
        #expect(abs(ltr.minX - (0.2 + 4 * unit)) < 0.001 && abs(ltr.width - 5 * unit) < 0.001)

        let hebrew = "שלום עולם"
        let rtl = LineBox(start: 0, length: UInt32(hebrew.utf8.count), minX: 0.5, minY: 0.1, maxX: 0.9, maxY: 0.15)
        // The first word of a Hebrew line is at its right end.
        let first = try #require(FrameGeometry.span(of: 0..<8, in: rtl, text: hebrew))
        #expect(abs(first.maxX - 0.9) < 0.001)
        #expect(abs(first.width - 0.4 * 4 / 9) < 0.001)
        let last = try #require(FrameGeometry.span(of: 9..<17, in: rtl, text: hebrew))
        #expect(abs(last.minX - 0.5) < 0.001)

        // Mixed direction: visual order differs from logical order, so only the line is marked.
        let mixed = "האם ה-deploy מוכן?"
        let both = LineBox(start: 0, length: UInt32(mixed.utf8.count), minX: 0.1, minY: 0.1, maxX: 0.9, maxY: 0.2)
        #expect(FrameGeometry.span(of: 9..<17, in: both, text: mixed) == nil)
        #expect(FrameGeometry.span(of: 400..<410, in: line, text: english) == nil)
    }

    @Test func frameViewOnlyOffersBoxesOnTheExactFrame() {
        let view = HistoricalFrameView(frame: NSRect(x: 0, y: 0, width: 812, height: 512))
        let lines = [LineBox(start: 0, length: 5, minX: 0.1, minY: 0.1, maxX: 0.5, maxY: 0.2)]
        view.setOverlay(.init(lines: lines, matched: [0]))
        view.show(
            image: picture(width: 160, height: 100), pixelSize: CGSize(width: 3200, height: 2000), fidelity: .exact,
            note: nil)
        // 800 x 500 inside a 6 point inset.
        #expect(view.fittedRect == CGRect(x: 6, y: 6, width: 800, height: 500))
        let inside = CGPoint(x: 6 + 240, y: 6 + 500 - 75)
        #expect(view.lineIndex(at: inside) == 0)
        #expect(view.lineIndex(at: CGPoint(x: 700, y: 100)) == nil)
        // A thumbnail of another frame is dimmed and none of its pixels are clickable.
        view.show(
            image: picture(width: 48, height: 30), pixelSize: CGSize(width: 3200, height: 2000), fidelity: .approximate,
            note: "Seeking exact frame…")
        #expect(view.fittedRect == CGRect(x: 6, y: 6, width: 800, height: 500))
        #expect(view.lineIndex(at: inside) == nil)
        #expect(view.note == "Seeking exact frame…")
        view.show(
            image: picture(width: 320, height: 200), pixelSize: CGSize(width: 3200, height: 2000), fidelity: .preview,
            note: nil)
        #expect(view.lineIndex(at: inside) == 0)

        var clicked: [Int] = []
        view.onLineClick = { clicked.append($0) }
        var doubles = 0
        view.onDoubleClick = { doubles += 1 }
        func click(_ count: Int) -> NSEvent {
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: inside, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: count, pressure: 1)!
        }
        view.mouseDown(with: click(1))
        view.mouseDown(with: click(2))
        #expect(clicked == [0] && doubles == 1)
    }

    @Test func cropRegionConvertsViewSelectionToTopLeftPixelsAndNormalizedRect() throws {
        // Fitted 800x500 frame at (6, 6) in non-flipped NSView (bottom-left origin), image 1600x1000.
        let fitted = CGRect(x: 6, y: 6, width: 800, height: 500)
        // Top-left quarter in view coords: x=[6, 406], y=[256, 506]
        let selection = CGRect(x: 6, y: 256, width: 400, height: 250)
        let region = try #require(
            FrameGeometry.cropRegion(selection: selection, in: fitted, imageSize: CGSize(width: 1600, height: 1000)))
        #expect(abs(region.normalized.minX - 0.0) < 0.001)
        #expect(abs(region.normalized.minY - 0.0) < 0.001)
        #expect(abs(region.normalized.width - 0.5) < 0.001)
        #expect(abs(region.normalized.height - 0.5) < 0.001)
        #expect(region.pixels == CGRect(x: 0, y: 0, width: 800, height: 500))
        // Too tiny returns nil.
        #expect(
            FrameGeometry.cropRegion(
                selection: CGRect(x: 10, y: 10, width: 2, height: 2), in: fitted,
                imageSize: CGSize(width: 1600, height: 1000)) == nil)
    }

    @Test func linesIntersectingReturnsReadingOrderForBilingualDragSelection() {
        let fitted = CGRect(x: 0, y: 0, width: 1000, height: 500)
        // Top-left normalized coordinates: line 0 at y=[0.1, 0.2], line 1 at y=[0.3, 0.4], line 2 at y=[0.7, 0.8].
        let lines = [
            LineBox(start: 0, length: 10, minX: 0.1, minY: 0.1, maxX: 0.6, maxY: 0.2),
            LineBox(start: 11, length: 12, minX: 0.2, minY: 0.3, maxX: 0.8, maxY: 0.4),
            LineBox(start: 24, length: 8, minX: 0.1, minY: 0.7, maxX: 0.5, maxY: 0.8),
        ]
        // In non-flipped NSView (bottom-left origin), y=[0.1..0.4] from top maps to y=[300..450].
        let dragRect = CGRect(x: 150, y: 290, width: 600, height: 170)
        #expect(FrameGeometry.linesIntersecting(dragRect, lines: lines, in: fitted) == [0, 1])
    }

    @Test func bilingualGeometryMergesVisionAndHebrewWithoutDroppingPage() {
        let l1 = "Vendor alerts"
        let l2 = "Completeness check"
        let visionLines = [
            LineBox(start: 0, length: UInt32(l1.utf8.count), minX: 0.10, minY: 0.20, maxX: 0.60, maxY: 0.25),
            LineBox(
                start: UInt32(l1.utf8.count + 1), length: UInt32(l2.utf8.count),
                minX: 0.10, minY: 0.35, maxX: 0.70, maxY: 0.40),
        ]
        let vision = FrameText(source: .visionOCR, body: "\(l1)\n\(l2)", lines: visionLines)
        // Simulate a Hebrew WhatsApp notification toast in the top-right + one noisy 2-char fragment.
        let heToast = "שלום נועה בדיקה"
        let heBody = "\(heToast)\n2w"
        let heLines = [
            LineBox(start: 0, length: UInt32(heToast.utf8.count), minX: 0.72, minY: 0.05, maxX: 0.96, maxY: 0.10),
            LineBox(
                start: UInt32(heToast.utf8.count + 1), length: 2, minX: 0.10, minY: 0.50, maxX: 0.14, maxY: 0.54),
        ]
        let hebrew = FrameText(source: .paddleOCRHe, body: heBody, lines: heLines)
        let ctx = FrameContext(frameID: 99, timeMS: 1000, texts: [vision, hebrew])
        let merged = ctx.geometry
        #expect(merged?.source == .paddleOCRHe)
        #expect(merged?.lines.count == 3)
        #expect(merged?.body.contains("Vendor alerts") == true)
        #expect(merged?.body.contains("Completeness check") == true)
        #expect(merged?.body.contains("שלום נועה בדיקה") == true)
        #expect(merged?.body.contains("2w") == false)
    }

    @Test func liveTextEngineSupportsBilingualCharacterWordAndMultiLineSelection() throws {
        let l1 = "Hello world from Recalld"
        let l2 = "שלום נועה בדיקה"
        let body = "\(l1)\n\(l2)"
        let lines = [
            LineBox(start: 0, length: UInt32(l1.utf8.count), minX: 0.1, minY: 0.2, maxX: 0.7, maxY: 0.26),
            LineBox(
                start: UInt32(l1.utf8.count + 1), length: UInt32(l2.utf8.count),
                minX: 0.2, minY: 0.4, maxX: 0.8, maxY: 0.46),
        ]
        let geom = FrameText(source: .paddleOCRHe, body: body, lines: lines)
        let engine = LiveTextEngine(geometry: geom)
        let fitted = CGRect(x: 0, y: 0, width: 1000, height: 500)

        // Character-level extraction across both English and Hebrew lines.
        let sel = LiveTextSelection(
            anchor: LiveTextPosition(lineIndex: 0, utf16Offset: 6),
            extent: LiveTextPosition(lineIndex: 1, utf16Offset: 9))
        #expect(engine.text(for: sel) == "world from Recalld\nשלום נועה")
        #expect(engine.highlightRects(for: sel, in: fitted).count == 2)

        // Word selection on English ("world") and Hebrew ("נועה").
        let enWord = try #require(engine.wordSelection(at: LiveTextPosition(lineIndex: 0, utf16Offset: 8)))
        #expect(engine.text(for: enWord) == "world")
        let heWord = try #require(engine.wordSelection(at: LiveTextPosition(lineIndex: 1, utf16Offset: 6)))
        #expect(engine.text(for: heWord) == "נועה")

        // Select All selects both lines cleanly.
        let all = try #require(engine.selectAll())
        #expect(engine.text(for: all) == body)
    }

    @Test func imageZoomAnchorsAndClampsPanInsideViewport() {
        let base = CGRect(x: 100, y: 50, width: 800, height: 500)
        let viewport = CGRect(x: 0, y: 0, width: 1000, height: 600)
        // At 1x zoom, pan clamps to zero.
        let z1 = FrameGeometry.zoomedRect(base: base, zoom: 1.0, pan: CGPoint(x: 99, y: -99), viewport: viewport)
        #expect(z1.rect == base && z1.clampedPan == .zero)
        // At 2x zoom (1600x1000 inside 1000x600), max pan is (300, 200).
        let z2 = FrameGeometry.zoomedRect(base: base, zoom: 2.0, pan: CGPoint(x: 999, y: -999), viewport: viewport)
        #expect(z2.rect.width == 1600 && z2.rect.height == 1000)
        #expect(z2.clampedPan == CGPoint(x: 300, y: -200))

        // HistoricalFrameView zoom API clamps and resets cleanly.
        let view = HistoricalFrameView(frame: viewport)
        view.show(
            image: picture(width: 160, height: 100), pixelSize: CGSize(width: 1600, height: 1000),
            fidelity: .exact, note: nil)
        view.setZoom(2.5, anchor: CGPoint(x: 600, y: 350))
        #expect(view.isZoomed && abs(view.zoomScale - 2.5) < 0.001)
        view.resetZoom()
        #expect(!view.isZoomed && view.zoomScale == 1.0 && view.panOffset == .zero)
    }
}
