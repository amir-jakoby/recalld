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
