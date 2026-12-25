import AppKit
import Testing

@testable import RecalldUI

@MainActor
struct TimelineTests {
    @Test func coordinatesAndTimestampsRoundTrip() {
        var layout = TimelineLayout(centerMS: 1_000_000, secondsPerPoint: 2, width: 800)
        // The playhead is the center. One point is two seconds.
        #expect(layout.timeMS(atX: 400) == 1_000_000)
        #expect(layout.timeMS(atX: 0) == 200_000)
        #expect(layout.timeMS(atX: 800) == 1_800_000)
        #expect(layout.x(forTimeMS: 1_100_000) == 450)
        #expect(layout.visibleRange == 200_000...1_800_000)
        for x in [0.0, 13.5, 400, 799.25] {
            #expect(abs(layout.x(forTimeMS: layout.timeMS(atX: x)) - x) < 0.001)
        }
        // Dragging the strip right brings earlier time under the playhead.
        layout.scroll(byPoints: 50)
        #expect(layout.centerMS == 900_000)
        layout.scroll(byPoints: -150)
        #expect(layout.centerMS == 1_200_000)
        layout.clampCenter(to: 0...1_000_000)
        #expect(layout.centerMS == 1_000_000)
        layout.centerMS = -5
        layout.clampCenter(to: 0...1_000_000)
        #expect(layout.centerMS == 0)
    }

    @Test func zoomKeepsTheAnchorAndClampsFromSecondsToDays() {
        var layout = TimelineLayout(centerMS: 0, secondsPerPoint: 1, width: 1000)
        let anchored = layout.timeMS(atX: 250)
        layout.zoom(magnification: 1, anchorX: 250)
        #expect(layout.secondsPerPoint == 0.5)
        // The instant under the fingers stays under the fingers.
        #expect(layout.timeMS(atX: 250) == anchored)
        for _ in 0..<40 { layout.zoom(magnification: 3, anchorX: 250) }
        #expect(layout.secondsPerPoint == TimelineLayout.minSecondsPerPoint)
        #expect(layout.timeMS(atX: 250) == anchored)
        // Fully in: the strip shows 20 seconds. Fully out: more than four days.
        #expect(layout.visibleRange.upperBound - layout.visibleRange.lowerBound == 20_000)
        for _ in 0..<40 { layout.zoom(magnification: -0.5, anchorX: 250) }
        #expect(layout.secondsPerPoint == TimelineLayout.maxSecondsPerPoint)
        #expect(layout.visibleRange.upperBound - layout.visibleRange.lowerBound > 4 * 86_400_000)
        // A wild gesture value cannot invert or break the scale.
        layout.zoom(magnification: -50, anchorX: 0)
        #expect(layout.secondsPerPoint == TimelineLayout.maxSecondsPerPoint)
        layout.setZoom(secondsPerPoint: .nan)
        #expect(layout.secondsPerPoint == 1.5)
        #expect(TimelineLayout(centerMS: 0, secondsPerPoint: 1e9, width: 10).secondsPerPoint == 400)
        #expect(TimelineLayout(centerMS: 0, secondsPerPoint: 0, width: 10).secondsPerPoint == 0.02)
    }

    @Test func segmentsGetQuietTailsThatStopAtTheNextVisitOrGap() {
        // 200 points showing 0...200 s.
        let layout = TimelineLayout(centerMS: 100_000, secondsPerPoint: 1, width: 200)
        let segments = [
            TimelineSegment(id: 1, startMS: 10_000, endMS: 40_000, bundleID: "a", appName: "A"),
            TimelineSegment(id: 2, startMS: 50_000, endMS: 60_000, bundleID: "b", appName: "B"),
            TimelineSegment(id: 3, startMS: 150_000, endMS: 160_000, bundleID: "c", appName: "C"),
        ]
        let gaps = [TimelineGap(startMS: 70_000, endMS: 120_000, reason: "user_paused")]
        let spans = layout.spans(segments, gaps: gaps).map { [$0.x0, $0.x1, $0.quiet ? 1 : 0] }
        #expect(
            spans == [
                [10, 40, 0], [40, 50, 1],  // A, then quiet until B takes over
                [50, 60, 0], [60, 70, 1],  // B, then quiet until capture pauses
                [150, 160, 0], [160, 200, 1],  // C, quiet for at most two minutes, clipped to the strip
            ])
        #expect(layout.spans(segments, gaps: gaps).map(\.bundleID) == ["a", "a", "b", "b", "c", "c"])

        let bands = layout.bands(gaps + [TimelineGap(startMS: 190_000, endMS: nil, reason: "sleep")], nowMS: 500_000)
        #expect(bands == [.init(x0: 70, x1: 120, reason: "user_paused"), .init(x0: 190, x1: 200, reason: "sleep")])
        // The hatched band and the quiet tail never overlap.
        #expect(spans.allSatisfy { $0[1] <= 70 || $0[0] >= 120 })
        let data = TimelineData(range: 0...200_000, segments: segments, gaps: gaps)
        #expect(data.gap(at: 90_000, nowMS: 500_000)?.reason == "user_paused")
        #expect(data.gap(at: 130_000, nowMS: 500_000) == nil)
    }

    @Test func aDenseArchiveStaysBoundedPerPoint() {
        // Six thousand short visits in a strip zoomed out to days.
        let segments = (0..<6000).map {
            TimelineSegment(
                id: $0, startMS: $0 * 30_000, endMS: $0 * 30_000 + 9_000, bundleID: "b\($0 % 7)", appName: "App")
        }
        let layout = TimelineLayout(centerMS: 90_000_000, secondsPerPoint: 400, width: 900)
        let spans = layout.spans(segments, gaps: [])
        #expect(!spans.isEmpty && spans.count <= 2 * 900)
        #expect(spans.allSatisfy { $0.x0 >= 0 && $0.x1 <= 900 && $0.x1 >= $0.x0 })
    }

    @Test func ticksLandOnRoundLocalTimes() {
        let layout = TimelineLayout(centerMS: 1_700_000_000_000, secondsPerPoint: 1.5, width: 900)
        #expect(layout.tickSeconds == 300)
        let ticks = layout.ticks(zoneOffsetSeconds: 7200)
        #expect(ticks.count >= 4)
        #expect(ticks.allSatisfy { ($0.timeMS + 7_200_000) % 300_000 == 0 && $0.x >= 0 && $0.x <= 900 })
        #expect(TimelineLayout(centerMS: 0, secondsPerPoint: 0.02, width: 900).tickSeconds == 2)
        #expect(TimelineLayout(centerMS: 0, secondsPerPoint: 400, width: 900).tickSeconds == 43200)
    }

    @Test func scrubViewReportsScrubsJumpsAndClampsToTheArchive() throws {
        let view = TimelineScrubView(frame: NSRect(x: 0, y: 0, width: 800, height: 64))
        view.data = TimelineData(range: 0...4_000_000, bounds: 1_000_000...3_000_000)
        view.setCenter(2_000_000, animated: true)
        #expect(view.layout.centerMS == 2_000_000)
        view.setVisibleSeconds(800)
        #expect(view.layout.secondsPerPoint == 1)

        var scrubs: [(time: Int64, direction: Int)] = []
        var jumps: [Int64] = []
        var visible: ClosedRange<Int64>?
        view.onScrub = { scrubs.append(($0, $1)) }
        view.onJump = { jumps.append($0) }
        view.onVisibleRange = { visible = $0 }

        // A trackpad scroll moves time under the fixed playhead and reports one scrub position.
        let wheel = try #require(
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 40, wheel3: 0))
        let event = try #require(NSEvent(cgEvent: wheel))
        view.scrollWheel(with: event)
        let scrub = try #require(scrubs.first)
        #expect(scrubs.count == 1 && scrub.time != 2_000_000)
        #expect(scrub.direction == (scrub.time > 2_000_000 ? 1 : -1))
        #expect(abs(scrub.time - 2_000_000) == 40_000)
        #expect(view.layout.centerMS == Double(scrub.time))
        #expect(visible == view.layout.visibleRange)

        // A click jumps to the instant under the pointer.
        view.setCenter(2_000_000, animated: false)
        func mouse(_ type: NSEvent.EventType, x: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x, y: 30), modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        view.mouseDown(with: mouse(.leftMouseDown, x: 500))
        view.mouseUp(with: mouse(.leftMouseUp, x: 500))
        #expect(jumps == [2_100_000])
        #expect(view.layout.centerMS == 2_100_000)
        // Nothing scrolls past the first or last captured instant.
        view.mouseDown(with: mouse(.leftMouseDown, x: 800))
        view.mouseUp(with: mouse(.leftMouseUp, x: 800))
        view.setCenter(9_000_000, animated: false)
        #expect(view.layout.centerMS == 3_000_000)
        #expect(jumps.allSatisfy { (1_000_000...3_000_000).contains($0) })
    }

    @Test func zoomHelpersSpanLabelVernierAndSmartZoomWork() {
        let view = TimelineScrubView(frame: NSRect(x: 0, y: 0, width: 1000, height: 86))
        view.data = TimelineData(range: 0...10_000_000, bounds: 0...10_000_000)
        view.setCenter(5_000_000, animated: false)
        view.setVisibleSeconds(900)
        #expect(view.layout.spanLabel == "15m")
        #expect((0...1).contains(view.layout.zoomProgress))
        #expect((0...1).contains(view.layout.vernierProgress))

        view.zoomBy(factor: 2.0)
        #expect(abs(view.layout.secondsPerPoint - 0.45) < 0.001)
        view.resetZoom()
        #expect(abs(view.layout.secondsPerPoint - 0.9) < 0.001)

        // Smart zoom toggles between micro (2m) and macro (2h).
        view.smartZoom()
        #expect(view.layout.spanLabel == "2m")
        view.smartZoom()
        #expect(view.layout.spanLabel == "2.0h")
    }

    @Test func consecutiveGapsWithoutInterveningSegmentMergeIntoOneCaptureOffBand() {
        let layout = TimelineLayout(centerMS: 500_000, secondsPerPoint: 0.5, width: 1000)
        let gaps = [
            TimelineGap(startMS: 300_000, endMS: 450_000, reason: "low_battery"),
            // 4.4s restart gap with zero frames captured between two low_battery stretches:
            TimelineGap(startMS: 454_400, endMS: 600_000, reason: "low_battery"),
            // Separated by a real captured segment (620_000...650_000):
            TimelineGap(startMS: 660_000, endMS: 740_000, reason: "user_paused"),
        ]
        let segments = [
            TimelineSegment(
                id: 1, startMS: 200_000, endMS: 295_000, bundleID: "com.example.terminal", appName: "Terminal"),
            TimelineSegment(
                id: 2, startMS: 620_000, endMS: 650_000, bundleID: "com.example.terminal", appName: "Terminal"),
        ]
        let merged = layout.mergedGapBands(gaps, segments: segments, nowMS: 800_000)
        #expect(merged.count == 2)
        #expect(abs(merged[0].x0 - layout.x(forTimeMS: 300_000)) < 0.01)
        #expect(abs(merged[0].x1 - layout.x(forTimeMS: 600_000)) < 0.01)
        #expect(abs(merged[1].x0 - layout.x(forTimeMS: 660_000)) < 0.01)
    }
}
