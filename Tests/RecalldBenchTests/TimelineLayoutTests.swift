import Testing

@testable import RecalldUI

private extension TimelineLayout {
    func oldBands(_ gaps: [TimelineGap], segments: [TimelineSegment], nowMS: Int64) -> [Band] {
        let sorted = gaps.sorted { $0.startMS < $1.startMS }
        var coalesced: [(startMS: Int64, endMS: Int64, reason: String)] = []
        for gap in sorted {
            let start = gap.startMS
            let end = max(start, gap.endMS ?? nowMS)
            if let last = coalesced.last {
                let hasSegmentBetween =
                    start > last.endMS
                    && segments.contains { $0.endMS > last.endMS && $0.startMS < start }
                if !hasSegmentBetween {
                    coalesced[coalesced.count - 1].endMS = max(last.endMS, end)
                    continue
                }
            }
            coalesced.append((start, end, gap.reason))
        }
        var projected: [Band] = []
        for item in coalesced {
            let x0 = max(0, x(forTimeMS: item.startMS))
            let x1 = min(width, x(forTimeMS: item.endMS))
            guard x1 - x0 >= 0.5 else { continue }
            if let last = projected.last, x0 <= last.x1 + 2 {
                projected[projected.count - 1] = Band(x0: last.x0, x1: max(last.x1, x1), reason: last.reason)
            } else {
                projected.append(Band(x0: x0, x1: x1, reason: item.reason))
            }
        }
        return projected
    }

    func oldBoundaries(_ meetings: [TimelineMeeting]) -> [Double?] {
        meetings.map { meeting in
            let x0 = max(0, x(forTimeMS: meeting.startMS))
            return meetings.lazy.map { x(forTimeMS: $0.startMS) }.filter { $0 > x0 + 1 }.min()
        }
    }
}

private struct DrawGeometry: Equatable {
    let bands: [TimelineLayout.Band]
    let next: [Double?]
}

private func geometry(_ layout: TimelineLayout, _ data: TimelineData, now: Int64, baseline: Bool) -> DrawGeometry {
    if baseline {
        return DrawGeometry(
            bands: layout.oldBands(data.gaps, segments: data.segments, nowMS: now),
            next: layout.oldBoundaries(data.meetings))
    }
    return DrawGeometry(
        bands: layout.mergedGapBands(data.gaps, segments: data.segments, nowMS: now),
        next: layout.nextMeetingStarts(data.meetings))
}

private func segment(_ start: Int64, _ end: Int64) -> TimelineSegment {
    TimelineSegment(id: start, startMS: start, endMS: end, bundleID: "app.test", appName: "Test")
}

private func meeting(_ start: Int64, _ end: Int64?) -> TimelineMeeting {
    TimelineMeeting(id: start, startMS: start, endMS: end, title: "שלום Zoom")
}

extension PerformanceTests {
    @Test func timelineLayout() throws {
        for count in [20, 200, 2_000] {
            let end = Int64(count * 10_000)
            var data = TimelineData(range: 0...end)
            for i in 0..<count {
                let start = Int64(i * 10_000)
                for offset: Int64 in [0, 2_000, 4_000] {
                    data.segments.append(segment(start + offset, start + offset + 1_000))
                }
                data.gaps.append(
                    TimelineGap(startMS: start + 5_000, endMS: i + 1 == count ? nil : start + 9_000, reason: "paused"))
                if i.isMultiple(of: 4) { data.meetings.append(meeting(start, start + 30_000)) }
            }
            let layout = TimelineLayout(centerMS: Double(end) / 2, secondsPerPoint: Double(count) / 200, width: 2_000)
            try Bench.compare(
                "layout-\(count)", before: { geometry(layout, data, now: end, baseline: true) },
                after: { geometry(layout, data, now: end, baseline: false) })
            if Bench.stress {
                var tick = layout
                var now = end
                try Bench.compare(
                    "layout-motion-\(count)", samples: 7_200,
                    prepare: { i in
                        let phase = Double(i % 720) / 720
                        now = end + Int64(i) * 1_000 / 120
                        tick = TimelineLayout(
                            centerMS: Double(end) * (0.1 + 0.8 * phase),
                            secondsPerPoint: Double(count) / 200 * (0.1 + phase * 2), width: 2_000)
                    },
                    before: { geometry(tick, data, now: now, baseline: true) },
                    after: { geometry(tick, data, now: now, baseline: false) })
            }
        }
    }
}

struct TimelineLayoutParityTests {
    @Test func overlapClippingTiesAndShuffledIntervals() {
        var seed: UInt64 = 0xA5DE
        func number(_ bound: UInt64) -> Int64 {
            seed = seed &* 6364136223846793005 &+ 1
            return Int64((seed >> 16) % bound)
        }
        for i in 0..<1_000 {
            var data = TimelineData(range: 0...80_000)
            for _ in 0..<number(32) {
                let start = number(100) * 1000
                data.segments.append(segment(start, start + number(8_000)))
            }
            for _ in 0..<number(21) {
                let start = number(100) * 1000
                data.gaps.append(
                    TimelineGap(
                        startMS: start, endMS: number(11) == 1 ? nil : start + number(9_000),
                        reason: "gap-\(number(4))"))
            }
            for _ in 0..<number(20) {
                let start = number(100) * 1000
                data.meetings.append(meeting(start, number(8) == 1 ? nil : start + number(6_000)))
            }
            if i.isMultiple(of: 2) {
                data.segments.sort { $0.startMS < $1.startMS }
                data.gaps.sort { $0.startMS < $1.startMS }
                data.meetings.sort { $0.startMS < $1.startMS }
            }
            let layout = TimelineLayout(
                centerMS: Double(number(100_000)), secondsPerPoint: [0.02, 0.1, 1.0, 3.0, 400][i % 5],
                width: Double(number(1_600)))
            let now = number(110_000)
            let expected = geometry(layout, data, now: now, baseline: true)
            let actual = geometry(layout, data, now: now, baseline: false)
            #expect(actual == expected)
        }
    }
}
