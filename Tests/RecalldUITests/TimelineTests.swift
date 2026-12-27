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
        #expect(
            TimelineLayout(centerMS: 0, secondsPerPoint: 1e9, width: 10).secondsPerPoint
                == TimelineLayout.maxSecondsPerPoint)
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

    @Test func calendarMarkersEmitDayWeekAndMonthBoundariesAcrossZoomLevels() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        cal.firstWeekday = 1  // Sunday starts week

        func ms(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) throws -> Int64 {
            let comps = DateComponents(timeZone: cal.timeZone, year: year, month: month, day: day, hour: hour)
            let date = try #require(cal.date(from: comps))
            return Int64((date.timeIntervalSince1970 * 1000).rounded())
        }

        // 1. Multi-day zoom (~4 days across 1,000pt): shows Day, Week, and relative Today/Yesterday markers.
        let now = try ms(2026, 12, 27, 11)  // Sun Dec 27 2026 11:00 UTC (week start + Today)
        let center4d = try ms(2026, 12, 26, 12)
        let layout4d = TimelineLayout(centerMS: Double(center4d), secondsPerPoint: 360, width: 1000)
        let markers4d = layout4d.calendarMarkers(calendar: cal, nowMS: now)
        #expect(markers4d.contains { $0.kind == .day && $0.label == "Yesterday" })
        #expect(markers4d.contains { $0.kind == .week && $0.label.contains("Today") && $0.label.contains("W") })
        #expect(markers4d.contains { $0.kind == .day && $0.label.contains("25") })

        // 2. Multi-week zoom (~21 days across 1,000pt): shows Month boundary (Jan 1) + Week + Day markers.
        let center3w = try ms(2026, 12, 28, 0)
        let layout3w = TimelineLayout(centerMS: Double(center3w), secondsPerPoint: 1800, width: 1000)
        let markers3w = layout3w.calendarMarkers(calendar: cal, nowMS: now)
        #expect(markers3w.contains { $0.kind == .month && $0.label.contains("Jan") })
        #expect(markers3w.contains { $0.kind == .week && $0.label.contains("W") })
        #expect(layout3w.spanLabel.hasSuffix("w"))

        // 3. Multi-month zoom (~90 days across 1,000pt): steps directly by Month and Week with compact labels.
        let center3m = try ms(2026, 12, 15, 0)
        let layout3m = TimelineLayout(centerMS: Double(center3m), secondsPerPoint: 7800, width: 1000)
        let markers3m = layout3m.calendarMarkers(calendar: cal, nowMS: now)
        let monthLabels = markers3m.filter { $0.kind == .month }.map(\.label)
        #expect(monthLabels.contains("Dec"))
        #expect(monthLabels.contains { $0.hasPrefix("Jan") })
        #expect(markers3m.contains { $0.kind == .week && $0.label.hasPrefix("W") })
        #expect(markers3m.allSatisfy { $0.kind != .day })
        #expect(layout3m.spanLabel.hasSuffix("mo"))
    }

    @Test func calendarMarkersHandleDSTLeapYearLocaleWeekStartAndUltrawideDisplays() throws {
        // 1. DST spring-forward in America/New_York (Mar 8, 2026 — 23-hour day) and fall-back (Nov 1, 2026 — 25-hour day):
        // Every day marker must remain at exact local 00:00 (zero 01:00 drift).
        var ny = Calendar(identifier: .gregorian)
        ny.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        ny.firstWeekday = 2  // Monday starts week
        let springCenter = try #require(ny.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 12)))
        let springLayout = TimelineLayout(
            centerMS: springCenter.timeIntervalSince1970 * 1000, secondsPerPoint: 360, width: 1000)
        let springMarkers = springLayout.calendarMarkers(calendar: ny)
        #expect(!springMarkers.isEmpty)
        for marker in springMarkers {
            let d = Date(timeIntervalSince1970: Double(marker.timeMS) / 1000)
            let c = ny.dateComponents([.hour, .minute, .second, .weekday], from: d)
            #expect(c.hour == 0 && c.minute == 0 && c.second == 0)
            if marker.kind == .week { #expect(c.weekday == 2) }  // Monday week start respected
        }

        // 2. Leap year (2024-02-28 -> 2024-02-29 -> 2024-03-01): Feb 29 and Mar 1 both land cleanly.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        utc.firstWeekday = 1
        let leapCenter = try #require(utc.date(from: DateComponents(year: 2024, month: 2, day: 29, hour: 12)))
        let leapLayout = TimelineLayout(
            centerMS: leapCenter.timeIntervalSince1970 * 1000, secondsPerPoint: 360, width: 1000)
        let leapMarkers = leapLayout.calendarMarkers(calendar: utc)
        #expect(leapMarkers.contains { $0.label.contains("29") })
        #expect(leapMarkers.contains { $0.kind == .month && $0.label == "Mar 1" })

        // 3. Ultrawide 3,000pt display at daySpacing ~27pt (111 days): must NEVER truncate the right edge!
        let ultraCenter = try #require(utc.date(from: DateComponents(year: 2026, month: 12, day: 15)))
        let ultraLayout = TimelineLayout(
            centerMS: ultraCenter.timeIntervalSince1970 * 1000, secondsPerPoint: 3_200, width: 3_000)
        let ultraMarkers = ultraLayout.calendarMarkers(calendar: utc)
        let rightMostX = try #require(ultraMarkers.last?.x)
        #expect(rightMostX > 2_900, "Ultrawide right-edge markers truncated at x=\(rightMostX)")

        // 4. Calendar-aligned minor ticks at multi-week zoom land on exact local midnights.
        let minor3w = TimelineLayout(
            centerMS: ultraCenter.timeIntervalSince1970 * 1000, secondsPerPoint: 1_800, width: 1000
        ).calendarMinorTicks(calendar: ny)
        #expect(minor3w.count >= 18)
        for tick in minor3w {
            let d = Date(timeIntervalSince1970: Double(tick.timeMS) / 1000)
            let c = ny.dateComponents([.hour, .minute, .second], from: d)
            #expect(c.hour == 0 && c.minute == 0 && c.second == 0)
        }
    }

    @Test func randomizedCalendarMarkersSatisfyOrderingBoundsAndUniquenessInvariants() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        var seed: UInt64 = 0xCA1E_D47E
        func next(_ bound: UInt64) -> UInt64 {
            seed = seed &* 6364136223846793005 &+ 1
            return (seed >> 16) % bound
        }
        let baseMS: Int64 = 1_767_225_600_000  // 2026-01-01 00:00:00 UTC
        let sppGrid: [Double] = [0.02, 1.5, 60, 400, 1_200, 3_300, 8_640]
        for trial in 0..<250 {
            utc.firstWeekday = (trial % 2 == 0) ? 1 : 2
            let center = baseMS + Int64(next(365 * 86_400)) * 1_000
            let spp = sppGrid[trial % sppGrid.count]
            let width = Double(400 + next(2_200))
            let layout = TimelineLayout(centerMS: Double(center), secondsPerPoint: spp, width: width)
            let markers = layout.calendarMarkers(calendar: utc, nowMS: center + 43_200_000)
            let range = layout.visibleRange
            #expect(markers.count <= 256)
            for (idx, m) in markers.enumerated() {
                #expect(m.timeMS >= range.lowerBound && m.timeMS <= range.upperBound)
                #expect(m.x >= -0.01 && m.x <= width + 0.01)
                #expect(!m.label.isEmpty)
                if idx > 0 { #expect(m.timeMS > markers[idx - 1].timeMS) }
            }
        }
    }

    @Test func calendarMarkersFollowMachineTimeZoneAndRedrawOnSystemTimeZoneChange() throws {
        var jerusalem = Calendar(identifier: .gregorian)
        jerusalem.timeZone = try #require(TimeZone(identifier: "Asia/Jerusalem"))
        var losAngeles = Calendar(identifier: .gregorian)
        losAngeles.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))

        // 2026-12-27 12:00 UTC across 2 days: local midnights differ by exactly 10 hours (UTC+2 vs UTC-8).
        let centerMS: Int64 = 1_798_372_800_000
        let layout = TimelineLayout(centerMS: Double(centerMS), secondsPerPoint: 200, width: 1000)
        let ilMidnight = try #require(
            layout.calendarMarkers(calendar: jerusalem).first(where: { $0.label.contains("27") }))
        let laMidnight = try #require(
            layout.calendarMarkers(calendar: losAngeles).first(where: { $0.label.contains("27") }))
        #expect(laMidnight.timeMS - ilMidnight.timeMS == 10 * 3_600_000)

        // Posting NSSystemTimeZoneDidChange clears the cached ruler/timecode labels and schedules redraw.
        let view = TimelineScrubView(frame: NSRect(x: 0, y: 0, width: 800, height: 86))
        _ = view.meetingLabel("Standup", active: true)
        #expect(view.labelCacheCount > 0)
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        #expect(view.labelCacheCount == 0)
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

    @Test func quietTailsNeverExtendPastCeilingOverlapGapsOrCoverActiveSegments() {
        // Reproduces the live-edge bug: playhead centered at 100s (bounds.upperBound = now = 100s),
        // with segments ending right at 100s. Nothing may draw into the future (> 100s).
        let layout = TimelineLayout(centerMS: 100_000, secondsPerPoint: 1, width: 400)
        let segments = [
            TimelineSegment(id: 1, startMS: 20_000, endMS: 40_000, bundleID: "a", appName: "A"),
            // Overlapping inner segment inside A (25s..30s) must not emit a quiet tail over A (30s..40s).
            TimelineSegment(id: 2, startMS: 25_000, endMS: 30_000, bundleID: "b", appName: "B"),
            // Segment whose end is overlapped by an already-started capture gap (55s..80s).
            TimelineSegment(id: 3, startMS: 50_000, endMS: 60_000, bundleID: "c", appName: "C"),
            // Live-edge segment ending at ceilingMS = 100_000.
            TimelineSegment(id: 4, startMS: 90_000, endMS: 100_000, bundleID: "d", appName: "D"),
        ]
        let gaps = [TimelineGap(startMS: 55_000, endMS: 80_000, reason: "locked")]
        let spans = layout.spans(segments, gaps: gaps, ceilingMS: 100_000)
        let ceilingX = layout.x(forTimeMS: 100_000)
        #expect(spans.allSatisfy { $0.x1 <= ceilingX + 0.001 })
        // Overlapping gap suppresses quiet tail for segment 3 (no quiet span starting near 60s).
        let gapStartX = layout.x(forTimeMS: 55_000)
        let gapEndX = layout.x(forTimeMS: 80_000)
        #expect(spans.filter(\.quiet).allSatisfy { $0.x1 <= gapStartX + 0.001 || $0.x0 >= gapEndX - 0.001 })
        // Inner overlapping segment 2 emits no quiet tail over segment 1 (20s..40s).
        let seg1StartX = layout.x(forTimeMS: 20_000)
        let seg1EndX = layout.x(forTimeMS: 40_000)
        #expect(spans.filter(\.quiet).allSatisfy { $0.x1 <= seg1StartX + 0.001 || $0.x0 >= seg1EndX - 0.001 })
    }

    @Test func anchoredZoomClampsCenterInsideArchiveBounds() {
        let view = TimelineScrubView(frame: NSRect(x: 0, y: 0, width: 800, height: 86))
        view.data = TimelineData(range: 0...2_000_000, bounds: 1_000_000...1_200_000)
        view.setCenter(1_200_000, animated: false)
        view.setVisibleSeconds(600, animated: false)
        // Zooming out anchored near the far right edge must never pull centerMS past bounds.upperBound.
        view.setVisibleSeconds(3600, animated: false, anchorX: 760)
        #expect(view.layout.centerMS >= 1_000_000 && view.layout.centerMS <= 1_200_000)
        view.setCenter(1_000_000, animated: false)
        view.setVisibleSeconds(3600, animated: false, anchorX: 40)
        #expect(view.layout.centerMS >= 1_000_000 && view.layout.centerMS <= 1_200_000)
    }

    @Test func randomizedTimelineSpansRespectCeilingAndGapInvariants() {
        var seed: UInt64 = 0x5EED_CAFE
        func nextInt(_ bound: UInt64) -> Int64 {
            seed = seed &* 6364136223846793005 &+ 1
            return Int64((seed >> 16) % bound)
        }
        for trial in 0..<500 {
            let ceilingMS: Int64 = 200_000 + nextInt(400_000)
            var segments: [TimelineSegment] = []
            for id in 0..<Int(nextInt(25) + 1) {
                let start = nextInt(UInt64(ceilingMS + 40_000))
                let dur = nextInt(60_000)
                segments.append(
                    TimelineSegment(id: Int64(id), startMS: start, endMS: start + dur, bundleID: "app", appName: "App"))
            }
            segments.sort { ($0.startMS, $0.id) < ($1.startMS, $1.id) }
            var gaps: [TimelineGap] = []
            for _ in 0..<Int(nextInt(12)) {
                let start = nextInt(UInt64(ceilingMS + 20_000))
                let end: Int64? = nextInt(6) == 0 ? nil : start + nextInt(90_000)
                gaps.append(TimelineGap(startMS: start, endMS: end, reason: "paused"))
            }
            let spp = [0.1, 0.5, 1.0, 2.0, 10.0][trial % 5]
            let layout = TimelineLayout(centerMS: Double(ceilingMS), secondsPerPoint: spp, width: 900)
            let spans = layout.spans(segments, gaps: gaps, ceilingMS: ceilingMS)
            let ceilingX = min(layout.width, layout.x(forTimeMS: ceilingMS))
            for span in spans {
                #expect(span.x0 >= 0 && span.x1 <= layout.width && span.x1 >= span.x0)
                if span.quiet {
                    // Quiet tails must never extend past ceilingMS.
                    #expect(span.x1 <= ceilingX + 0.001)
                    // Quiet tails must never overlap any gap interval.
                    for gap in gaps {
                        let gx0 = layout.x(forTimeMS: gap.startMS)
                        let gx1 = layout.x(forTimeMS: gap.endMS ?? (ceilingMS + 1_000_000))
                        #expect(span.x1 <= gx0 + 0.001 || span.x0 >= gx1 - 0.001)
                    }
                } else {
                    // Active segments may receive at most the 1.5pt hairline minimum when 0ms long.
                    #expect(span.x1 <= ceilingX + 1.501)
                }
            }
        }
    }
}
