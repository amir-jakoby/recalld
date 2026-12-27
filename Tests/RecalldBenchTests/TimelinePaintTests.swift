import AppKit
import RecalldMedia
import Testing

@testable import RecalldUI

@MainActor
struct TimelinePaintTests {
    @Test func quietTailsResumeAfterWideVisits() throws {
        let view = TimelineScrubView(frame: NSRect(x: 0, y: 0, width: 800, height: 86))
        let range: ClosedRange<Int64> = 0...800_000
        view.nowMS = { range.upperBound }
        // Narrow visit and quiet tail, wide visit, narrow quiet tail, adjacent visits.
        view.data = TimelineData(
            range: range, bounds: range,
            segments: [
                TimelineSegment(id: 1, startMS: 10_000, endMS: 13_000, bundleID: "a", appName: "App"),
                TimelineSegment(id: 2, startMS: 16_000, endMS: 38_000, bundleID: "b", appName: "א"),
                TimelineSegment(id: 3, startMS: 40_000, endMS: 42_000, bundleID: "a", appName: "App"),
                TimelineSegment(id: 4, startMS: 42_000, endMS: 45_000, bundleID: "b", appName: "א"),
            ])
        view.setCenter(400_000, animated: false)
        view.setVisibleSeconds(800)
        let canvas = try StillStore.canvas(width: 800, height: 86)
        canvas.translateBy(x: 0, y: 86)
        canvas.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: canvas, flipped: true)
        view.draw(view.bounds)
        canvas.flush()
        let row = try #require(canvas.data).assumingMemoryBound(to: UInt8.self) + 43 * canvas.bytesPerRow
        func rgb(_ x: Int) -> [UInt8] {
            (0..<3).map { row[4 * x + $0] }
        }
        let visit = rgb(11)
        let quiet = rgb(14)
        #expect(visit != quiet)
        #expect(visit == rgb(26))
        #expect(quiet == rgb(38))
        #expect(visit == rgb(41) && visit == rgb(43))
    }

    @Test func liveEdgeDrawsZeroGhostBoxesToTheRightOfPlayhead() throws {
        let view = TimelineScrubView(frame: NSRect(x: 0, y: 0, width: 800, height: 86))
        let now: Int64 = 500_000
        let bounds: ClosedRange<Int64> = 460_000...now
        view.nowMS = { now }
        view.data = TimelineData(
            range: 300_000...700_000, bounds: bounds,
            segments: [
                TimelineSegment(id: 1, startMS: 460_000, endMS: 470_000, bundleID: "a", appName: "Screen Sharing"),
                TimelineSegment(id: 2, startMS: 475_000, endMS: 485_000, bundleID: "a", appName: "Screen Sharing"),
                TimelineSegment(id: 3, startMS: 490_000, endMS: now, bundleID: "b", appName: "Herdr"),
            ])
        view.setCenter(now, animated: false)
        view.setVisibleSeconds(300)
        let canvas = try StillStore.canvas(width: 800, height: 86)
        canvas.translateBy(x: 0, y: 86)
        canvas.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: canvas, flipped: true)
        view.draw(view.bounds)
        canvas.flush()
        let base = try #require(canvas.data).assumingMemoryBound(to: UInt8.self)
        func rgb(_ x: Int, _ y: Int) -> [UInt8] {
            let row = base + y * canvas.bytesPerRow
            return (0..<3).map { row[4 * x + $0] }
        }
        // Sample well-right empty lane (x=780) and compare across the region right of playhead (x=408...760),
        // skipping vertical 1px major ruler hairlines by checking that NO rounded box border or quiet-tail fill appears.
        let emptyLane = rgb(780, 48)
        var nonLanePixels = 0
        for x in 410..<750 {
            if rgb(x, 48) != emptyLane { nonLanePixels += 1 }
        }
        // At 300s across 800px, tickSeconds=60s -> at most 3 major 1px ruler hairlines fall inside x=410..<750.
        #expect(nonLanePixels <= 6, "Unexpected ghost box or quiet-tail pixels past now: \(nonLanePixels)")
    }

    @Test func multiDayAndMultiMonthRulerPaintsCalendarMarkersCleanlyWithoutCrashOrOverlap() throws {
        let now: Int64 = 1_798_362_735_000  // 2026-12-27 ~09:12 UTC
        for visibleSeconds in [4 * 86_400.0, 21 * 86_400.0, 80 * 86_400.0] {
            let view = TimelineScrubView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 86))
            view.nowMS = { now }
            let start = now - Int64(visibleSeconds * 1000)
            view.data = TimelineData(
                range: start...now, bounds: start...now,
                segments: [
                    TimelineSegment(
                        id: 1, startMS: now - 7_200_000, endMS: now, bundleID: "a", appName: "Herdr")
                ])
            view.setCenter(now - Int64(visibleSeconds * 500), animated: false)
            view.setVisibleSeconds(visibleSeconds)
            let canvas = try StillStore.canvas(width: 1_000, height: 86)
            canvas.translateBy(x: 0, y: 86)
            canvas.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: canvas, flipped: true)
            view.draw(view.bounds)
            canvas.flush()
            // Ruler band (y=6..20) must contain rendered calendar marker pixels across the strip.
            let base = try #require(canvas.data).assumingMemoryBound(to: UInt8.self)
            let bg = (0..<3).map { base[2 * canvas.bytesPerRow + 4 * 2 + $0] }
            var rulerInk = 0
            for y in 6..<20 {
                let row = base + y * canvas.bytesPerRow
                for x in 10..<990 where (0..<3).contains(where: { row[4 * x + $0] != bg[$0] }) {
                    rulerInk += 1
                }
            }
            #expect(rulerInk > 100, "Expected visible calendar marker labels for span=\(visibleSeconds)s")
        }
    }
}

extension PerformanceTests {
    @MainActor @Test func denseLane() throws {
        let lane = CGRect(x: 0, y: 0, width: 2_000, height: 34)
        let view = TimelineScrubView(frame: CGRect(x: 0, y: 0, width: 2_000, height: 86))
        var data = TimelineData(range: 0...6_000_000, bounds: 0...6_000_000)
        for index: Int64 in 0..<6_000 {
            data.segments.append(
                TimelineSegment(
                    id: index, startMS: index * 1_000, endMS: index * 1_000 + 500, bundleID: "app", appName: "App"))
        }
        view.data = data
        view.setCenter(3_000_000, animated: false)
        view.setVisibleSeconds(6_000)
        let spans = view.layout.spans(data.segments, gaps: data.gaps)
        try #require(spans.count == 2_000 && spans.allSatisfy { !$0.quiet && $0.x1 - $0.x0 < 3 })
        let canvas = try StillStore.canvas(width: 2_000, height: 34)
        let buffer = try #require(canvas.data)
        func draw(baseline: Bool) -> Data {
            canvas.setFillColor(HUDTheme.lane.cgColor)
            canvas.fill([lane])
            if baseline {
                // Every block takes the original narrow, active-visit path.
                let x = view.bounds.width / 2
                for span in view.layout.spans(data.segments, gaps: data.gaps) {
                    let rect = CGRect(x: span.x0, y: lane.minY, width: span.x1 - span.x0, height: lane.height)
                    let color = rect.minX <= x && x <= rect.maxX ? HUDTheme.timelineBlockActive : HUDTheme.timelineBlock
                    canvas.setFillColor(color.cgColor)
                    canvas.fill([rect])
                }
            } else {
                view.drawSegments(canvas, lane: lane, data: data)
            }
            canvas.flush()
            return Data(bytes: buffer, count: canvas.bytesPerRow * canvas.height)
        }
        try Bench.compare("paint-6000", before: { draw(baseline: true) }, after: { draw(baseline: false) })
    }
}

@MainActor
private struct MeetingLabels {
    let canvas: CGContext
    let view = TimelineScrubView(frame: CGRect(x: 0, y: 0, width: 2_000, height: 86))
    let slots: [(CGRect, NSAttributedString, NSAttributedString)]

    init(_ titles: [String], scale: Int = 1, width: CGFloat = 68) throws {
        canvas = try StillStore.canvas(width: 2_000 * scale, height: 28 * scale)
        canvas.translateBy(x: 0, y: CGFloat(canvas.height))
        canvas.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
        let view = view
        slots = titles.enumerated().map { i, title in
            let active = i.isMultiple(of: 2)
            let rect = CGRect(x: 1.25 + CGFloat(i) * 80.125, y: active ? 5 : 4.5, width: width, height: 12)
            let original = NSAttributedString(
                string: HUDTheme.isolate(title),
                attributes: [
                    .font: HUDTheme.font(9.5, active ? .medium : .regular),
                    .foregroundColor: active ? HUDTheme.primaryText : HUDTheme.secondaryText,
                ])
            return (rect, original, view.meetingLabel(title, active: active))
        }
    }

    func paint(original: Bool) throws -> Data {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: canvas, flipped: true)
        canvas.setFillColor(HUDTheme.shellSolid.cgColor)
        canvas.fill(view.bounds)
        for (rect, before, after) in slots {
            (original ? before : after).draw(with: rect, options: [.truncatesLastVisibleLine, .usesLineFragmentOrigin])
        }
        canvas.flush()
        return try Data(bytes: #require(canvas.data), count: canvas.bytesPerRow * canvas.height)
    }
}

extension PerformanceTests {
    @MainActor @Test func timelineTitles() throws {
        let labels = try MeetingLabels((1...24).map { "שלום Zoom \($0)" })
        try Bench.compare(
            "meeting-labels-24", before: { try labels.paint(original: true) },
            after: { try labels.paint(original: false) })
    }
}

extension TimelinePaintTests {
    @Test func titlePixelsPreserveBidiTruncationAndFallbackFonts() throws {
        let titles = [
            "Zoom", "בוקר טוב", "שלום Zoom", "Review מס׳ 123", "א", "ערב טוב 123",
            "שם פגישה ארוך מאוד שלא נכנס לשורה אחת", "Zoom: 123 (פגישה) — #4", "zoom שלום",
            "תִּקְוָה", "שגיאה: ERROR", "🙂 אב", "A\nב", "A\u{0301} א", "مرحبا שלום", "परिणाम", "יציאה / go",
        ]
        for scale in [1, 2] {
            for width in [60.0, 75.5] {
                let labels = try MeetingLabels(titles, scale: scale, width: width)
                for (_, original, candidate) in labels.slots {
                    #expect(Array(original.string.utf8) == Array(candidate.string.utf8))
                }
                for dark in [true, false] {
                    let appearance = try #require(HUDTheme.appearance(dark: dark, highContrast: !dark))
                    var original: Data?
                    var candidate: Data?
                    appearance.performAsCurrentDrawingAppearance {
                        original = try? labels.paint(original: true)
                        candidate = try? labels.paint(original: false)
                    }
                    let matches = original != nil && original == candidate
                    #expect(matches)
                }
            }
        }
    }
}
