import AppKit
import QuartzCore

/// Pure timeline math. The playhead is fixed at the horizontal center and time moves under
/// it, so `centerMS` is the scrubbed instant and one number, `secondsPerPoint`, is the zoom.
public struct TimelineLayout: Equatable, Sendable {
    /// 20 ms per point: a 1,000-point strip shows 20 seconds.
    public static let minSecondsPerPoint = 0.02
    /// 8,640 s per point (2.4 h/pt): a 1,000-point strip spans 100 days (~3.3 months).
    public static let maxSecondsPerPoint = 8_640.0
    /// A static screen produces no frames. Tint that long past the last one, then stop claiming.
    public static let quietTailMS: Int64 = 120_000

    public var centerMS: Double
    public private(set) var secondsPerPoint: Double
    public var width: Double

    public init(centerMS: Double, secondsPerPoint: Double = 1.5, width: Double) {
        self.centerMS = centerMS
        self.secondsPerPoint = Self.clamp(secondsPerPoint)
        self.width = width
    }

    private static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 1.5 }
        return min(maxSecondsPerPoint, max(minSecondsPerPoint, value))
    }

    private var msPerPoint: Double { secondsPerPoint * 1000 }

    public func timeMS(atX x: Double) -> Int64 { Int64((centerMS + (x - width / 2) * msPerPoint).rounded()) }
    public func x(forTimeMS time: Int64) -> Double { width / 2 + (Double(time) - centerMS) / msPerPoint }
    public var visibleRange: ClosedRange<Int64> { timeMS(atX: 0)...max(timeMS(atX: 0), timeMS(atX: width)) }

    /// A positive delta drags the strip to the right, which brings earlier time to the playhead.
    public mutating func scroll(byPoints delta: Double) { centerMS -= delta * msPerPoint }

    public mutating func setZoom(secondsPerPoint value: Double) { secondsPerPoint = Self.clamp(value) }

    /// Normalized logarithmic zoom position: `0` at max zoom-in (20s), `1` at max zoom-out (100d).
    public var zoomProgress: Double {
        let lo = log(Self.minSecondsPerPoint)
        let hi = log(Self.maxSecondsPerPoint)
        return min(1, max(0, (log(secondsPerPoint) - lo) / (hi - lo)))
    }

    /// Continuous `0...1` progress within the current ruler step, for smoothly emerging sub-ticks.
    public var vernierProgress: Double {
        guard let idx = Self.steps.firstIndex(of: tickSeconds), idx > 0 else { return 1 }
        let stepSpacing = tickSeconds / secondsPerPoint
        let ratio = tickSeconds / Self.steps[idx - 1]
        // At stepSpacing == 96 we just switched to this step (0.0); at 96 * ratio we are about to subdivide (1.0).
        return min(1, max(0, (stepSpacing - 96) / max(1, 96 * (ratio - 1))))
    }

    /// Human-readable label of the currently visible time window (e.g. `"45s"`, `"12m"`, `"2.5h"`, `"7d"`, `"3w"`, `"2.5mo"`).
    public var spanLabel: String {
        let seconds = secondsPerPoint * max(1, width)
        if seconds < 90 { return "\(Int(seconds.rounded()))s" }
        if seconds < 5400 { return "\(Int((seconds / 60).rounded()))m" }
        if seconds < 129_600 {
            let hours = seconds / 3600
            return hours < 10 ? String(format: "%.1fh", hours) : "\(Int(hours.rounded()))h"
        }
        let days = seconds / 86400
        if days < 14 {
            return days < 10 ? String(format: "%.1fd", days) : "\(Int(days.rounded()))d"
        }
        if days < 60 {
            let weeks = days / 7
            return weeks < 5 ? String(format: "%.1fw", weeks) : "\(Int(weeks.rounded()))w"
        }
        let months = days / 30
        return String(format: "%.1fmo", months)
    }

    /// Pinch gesture. The instant under `anchorX` stays under the fingers.
    public mutating func zoom(magnification: Double, anchorX: Double) {
        let anchor = centerMS + (anchorX - width / 2) * msPerPoint
        secondsPerPoint = Self.clamp(secondsPerPoint / max(0.2, 1 + magnification))
        centerMS = anchor - (anchorX - width / 2) * msPerPoint
    }

    /// Sets `secondsPerPoint` while keeping the instant under `anchorX` pinned in place.
    public mutating func setZoomAnchored(secondsPerPoint value: Double, anchorX: Double) {
        let anchor = centerMS + (anchorX - width / 2) * msPerPoint
        secondsPerPoint = Self.clamp(value)
        centerMS = anchor - (anchorX - width / 2) * msPerPoint
    }

    public mutating func clampCenter(to bounds: ClosedRange<Int64>?) {
        guard let bounds else { return }
        centerMS = min(Double(bounds.upperBound), max(Double(bounds.lowerBound), centerMS))
    }

    public struct Span: Equatable, Sendable {
        public let x0, x1: Double
        public let bundleID, appName: String
        /// The app stayed in front with nothing new to capture.
        public let quiet: Bool
    }

    /// App-colored spans clipped to the strip. Several segments inside one point collapse into
    /// the first, so the result never grows past a few entries per point however far zoomed out.
    /// When `ceilingMS` is provided (e.g. `min(now, bounds.upperBound)`), neither active segments
    /// nor quiet tails ever project past `ceilingMS` into uncaptured future time.
    public func spans(
        _ segments: [TimelineSegment], gaps: [TimelineGap], ceilingMS: Int64? = nil
    ) -> [Span] {
        var result: [Span] = []
        var column = -Double.infinity
        func append(_ span: Span) {
            // Active spans are at least a point and a half wide, so "narrow" means under two.
            if span.x1 - span.x0 < 2 {
                guard span.x0.rounded(.down) > column else { return }
                column = span.x0.rounded(.down)
            }
            result.append(span)
        }
        let orderedGaps =
            gaps.count <= 1 || zip(gaps, gaps.dropFirst()).allSatisfy { $0.startMS <= $1.startMS }
            ? gaps : gaps.sorted { $0.startMS < $1.startMS }
        // Track running gap/segment envelopes in O(N + G) so overlapping gaps and outer
        // active segments never get painted over by a quiet tail.
        var gapCursor = 0
        var maxOverlappingGapEnd = Int64.min
        var coveredEndMS = Int64.min
        for (index, segment) in segments.enumerated() {
            if let ceilingMS, segment.startMS > ceilingMS { break }
            let start = x(forTimeMS: segment.startMS)
            guard start <= width else { break }
            let segEndMS = ceilingMS.map { min(segment.endMS, $0) } ?? segment.endMS
            let clampedEndMS = max(segment.startMS, segEndMS)
            let end = max(x(forTimeMS: clampedEndMS), start + 1.5)
            // Advance gap cursor through every gap that starts on or before this segment's end.
            while gapCursor < orderedGaps.count && orderedGaps[gapCursor].startMS <= clampedEndMS {
                let gapEnd = orderedGaps[gapCursor].endMS ?? Int64.max
                if gapEnd > maxOverlappingGapEnd { maxOverlappingGapEnd = gapEnd }
                gapCursor += 1
            }
            let alreadyCoveredByOuter = coveredEndMS > clampedEndMS
            if clampedEndMS > coveredEndMS { coveredEndMS = clampedEndMS }
            // The tint ends at the next visit, at a known gap (including an overlapping one),
            // at `ceilingMS`, or after the quiet limit.
            var limit: Int64
            if alreadyCoveredByOuter || maxOverlappingGapEnd > clampedEndMS {
                limit = clampedEndMS
            } else {
                limit = clampedEndMS + Self.quietTailMS
                if index + 1 < segments.count { limit = min(limit, segments[index + 1].startMS) }
                if gapCursor < orderedGaps.count { limit = min(limit, orderedGaps[gapCursor].startMS) }
                if let ceilingMS { limit = min(limit, ceilingMS) }
            }
            let tail = x(forTimeMS: limit)
            if end >= 0 {
                append(
                    Span(
                        x0: max(0, start), x1: min(width, end), bundleID: segment.bundleID,
                        appName: segment.appName, quiet: false))
            }
            if limit > clampedEndMS, tail - end >= 1, tail >= 0, end <= width {
                append(
                    Span(
                        x0: max(0, end), x1: min(width, tail), bundleID: segment.bundleID,
                        appName: segment.appName, quiet: true))
            }
        }
        return result
    }

    public struct Band: Equatable, Sendable {
        public let x0, x1: Double
        public let reason: String
    }

    /// Hatched intervals in which capture was off. An open gap runs to `nowMS`.
    public func bands(_ gaps: [TimelineGap], nowMS: Int64) -> [Band] {
        gaps.compactMap { gap in
            let x0 = max(0, x(forTimeMS: gap.startMS))
            let x1 = min(width, x(forTimeMS: max(gap.startMS, gap.endMS ?? nowMS)))
            return x1 - x0 >= 0.5 ? Band(x0: x0, x1: x1, reason: gap.reason) : nil
        }
    }

    /// Merges consecutive gaps that have no captured segment between them (e.g. a brief restart
    /// between two low-battery or paused gaps) and any bands within 2 pt horizontally, so each
    /// continuous capture-off stretch draws a single centered `"Capture off"` label.
    public func mergedGapBands(_ gaps: [TimelineGap], segments: [TimelineSegment], nowMS: Int64) -> [Band] {
        guard gaps.count > 1 else { return bands(gaps, nowMS: nowMS) }
        // HUDArchive orders both streams by start. Other callers can supply
        // shuffled data, including overlapping segments with nonmonotonic ends.
        let sorted =
            zip(gaps, gaps.dropFirst()).allSatisfy { $0.startMS <= $1.startMS }
            ? gaps : gaps.sorted { $0.startMS < $1.startMS }
        let visits =
            zip(segments, segments.dropFirst()).allSatisfy { $0.startMS <= $1.startMS }
            ? segments : segments.sorted { $0.startMS < $1.startMS }
        var index = 0
        var latestEnd = Int64.min
        var coalesced: [(startMS: Int64, endMS: Int64, reason: String)] = []
        for gap in sorted {
            let start = gap.startMS
            let end = max(start, gap.endMS ?? nowMS)
            if let last = coalesced.last {
                while index < visits.count && visits[index].startMS < start {
                    latestEnd = max(latestEnd, visits[index].endMS)
                    index += 1
                }
                let hasSegmentBetween = start > last.endMS && latestEnd > last.endMS
                if !hasSegmentBetween, (last.reason == TimelineGap.screenRemoval) == gap.screensRemoved {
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
            if let last = projected.last, x0 <= last.x1 + 2,
                (last.reason == TimelineGap.screenRemoval) == (item.reason == TimelineGap.screenRemoval)
            {
                projected[projected.count - 1] = Band(x0: last.x0, x1: max(last.x1, x1), reason: last.reason)
            } else {
                projected.append(Band(x0: x0, x1: x1, reason: item.reason))
            }
        }
        return projected
    }

    /// The first start strictly beyond the clipped label anchor plus one point.
    /// Use every start (even an offscreen meeting) and preserve original paint order.
    func nextMeetingStarts(_ meetings: [TimelineMeeting]) -> [Double?] {
        let starts = meetings.map { x(forTimeMS: $0.startMS) }
        var order = Array(starts.indices)
        if !zip(starts, starts.dropFirst()).allSatisfy({ $0 <= $1 }) {
            order.sort { starts[$0] < starts[$1] }
        }
        var result = [Double?](repeating: nil, count: starts.count)
        var next = 0
        for i in order {
            let threshold = max(0, starts[i]) + 1
            while next < order.count && starts[order[next]] <= threshold { next += 1 }
            if next == order.count { break }
            result[i] = starts[order[next]]
        }
        return result
    }

    static let steps: [Double] = [
        1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200, 86400, 172_800, 604_800,
        1_209_600, 2_592_000,
    ]

    /// The smallest round step that keeps labels at least 96 points apart.
    public var tickSeconds: Double { Self.steps.first { $0 / secondsPerPoint >= 96 } ?? 2_592_000 }

    public struct Tick: Equatable, Sendable {
        public let x: Double
        public let timeMS: Int64
    }

    public enum CalendarMarkerKind: Int, Equatable, Comparable, Sendable {
        case day = 1
        case week = 2
        case month = 3
        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public struct CalendarMarker: Equatable, Sendable {
        public let x: Double
        public let timeMS: Int64
        public let kind: CalendarMarkerKind
        public let label: String
    }

    private static let monthShortNames = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]
    private static let weekdayShortNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]

    /// Calendar-aligned Day, Week, and Month boundary markers inside `visibleRange`.
    /// Uses true local `Calendar` midnights (honoring DST, week start, and variable month lengths)
    /// so scrubbing back across days, weeks, or months always shows clear date landmarks instead
    /// of anonymous `00:00` ticks.
    public func calendarMarkers(
        calendar: Calendar = .autoupdatingCurrent, nowMS: Int64? = nil
    ) -> [CalendarMarker] {
        guard width > 0 else { return [] }
        let range = visibleRange
        let visibleSeconds = secondsPerPoint * width
        let daySpacing = 86_400.0 / secondsPerPoint
        let weekSpacing = 604_800.0 / secondsPerPoint
        let includeDays = daySpacing >= 26
        let includeWeeks = weekSpacing >= 28

        let nowDate = nowMS.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        let todayStart = nowDate.map { calendar.startOfDay(for: $0) }
        let yesterdayStart = todayStart.flatMap { calendar.date(byAdding: .day, value: -1, to: $0) }

        func formatMarker(date: Date, kind: CalendarMarkerKind) -> String {
            let comps = calendar.dateComponents([.year, .month, .day, .weekday, .weekOfYear], from: date)
            let monthIdx = max(1, min(12, comps.month ?? 1)) - 1
            let monthName = Self.monthShortNames[monthIdx]
            let dayNum = comps.day ?? 1
            let wdIdx = max(1, min(7, comps.weekday ?? 1)) - 1
            let wdName = Self.weekdayShortNames[wdIdx]
            let weekNum = comps.weekOfYear ?? 1
            let shortYear = String(format: "'%02d", abs(comps.year ?? 0) % 100)

            switch kind {
            case .month:
                if let todayStart, date == todayStart, visibleSeconds <= 7 * 86_400 {
                    return "Today · \(monthName) 1"
                }
                if visibleSeconds >= 10 * 86_400 {
                    return monthIdx == 0 ? "\(monthName) \(shortYear)" : monthName
                }
                return monthIdx == 0 ? "\(monthName) 1 \(shortYear)" : "\(monthName) 1"
            case .week:
                if let todayStart, date == todayStart {
                    return "Today · W\(weekNum)"
                }
                if visibleSeconds <= 7 * 86_400 {
                    return "W\(weekNum) · \(wdName) \(dayNum)"
                }
                if weekSpacing >= 72 {
                    return "W\(weekNum) · \(monthName) \(dayNum)"
                }
                return "W\(weekNum)"
            case .day:
                if let todayStart, date == todayStart { return "Today" }
                if let yesterdayStart, date == yesterdayStart {
                    return daySpacing >= 68 ? "Yesterday" : "Yest"
                }
                if visibleSeconds >= 36 * 3600 {
                    return "\(wdName) \(dayNum)"
                }
                return "\(wdName) \(dayNum) \(monthName)"
            }
        }

        var markers: [CalendarMarker] = []
        let lowerDate = Date(timeIntervalSince1970: Double(range.lowerBound) / 1000)
        let upperDate = Date(timeIntervalSince1970: Double(range.upperBound) / 1000)

        if includeDays {
            let maxDays = min(256, max(64, Int((width / 26.0).rounded(.up)) + 4))
            var cursor = calendar.startOfDay(for: lowerDate)
            if cursor < lowerDate,
                let nextRaw = calendar.date(byAdding: .day, value: 1, to: cursor)
            {
                cursor = calendar.startOfDay(for: nextRaw)
            }
            var guardCount = 0
            while cursor <= upperDate && guardCount < maxDays {
                guardCount += 1
                let ms = Int64((cursor.timeIntervalSince1970 * 1000).rounded())
                if ms >= range.lowerBound && ms <= range.upperBound {
                    let comps = calendar.dateComponents([.day, .weekday], from: cursor)
                    let kind: CalendarMarkerKind
                    if comps.day == 1 {
                        kind = .month
                    } else if comps.weekday == calendar.firstWeekday {
                        kind = .week
                    } else {
                        kind = .day
                    }
                    markers.append(
                        CalendarMarker(
                            x: x(forTimeMS: ms), timeMS: ms, kind: kind,
                            label: formatMarker(date: cursor, kind: kind)))
                }
                guard let nextRaw = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
                let next = calendar.startOfDay(for: nextRaw)
                guard next > cursor else { break }
                cursor = next
            }
            return markers
        }

        // Zoomed out to multi-week / multi-month spans: step directly by month and week boundaries
        // so work stays O(visible weeks + months) even across a 100-day strip on ultrawide displays.
        var byTimeMS: [Int64: CalendarMarker] = [:]

        // 1. Month starts (1st of each month at local midnight).
        var monthComps = calendar.dateComponents([.year, .month], from: lowerDate)
        monthComps.day = 1
        if var monthCursor = calendar.date(from: monthComps).map({ calendar.startOfDay(for: $0) }) {
            if monthCursor < lowerDate,
                let nextRaw = calendar.date(byAdding: .month, value: 1, to: monthCursor)
            {
                monthCursor = calendar.startOfDay(for: nextRaw)
            }
            var guardCount = 0
            while monthCursor <= upperDate && guardCount < 48 {
                guardCount += 1
                let ms = Int64((monthCursor.timeIntervalSince1970 * 1000).rounded())
                if ms >= range.lowerBound && ms <= range.upperBound {
                    byTimeMS[ms] = CalendarMarker(
                        x: x(forTimeMS: ms), timeMS: ms, kind: .month,
                        label: formatMarker(date: monthCursor, kind: .month))
                }
                guard let nextRaw = calendar.date(byAdding: .month, value: 1, to: monthCursor) else { break }
                let next = calendar.startOfDay(for: nextRaw)
                guard next > monthCursor else { break }
                monthCursor = next
            }
        }

        // 2. Week starts (firstWeekday at local midnight), skipped where a month marker already sits.
        if includeWeeks {
            let maxWeeks = min(128, max(32, Int((width / 28.0).rounded(.up)) + 4))
            var weekCursor = calendar.startOfDay(for: lowerDate)
            let wd = calendar.component(.weekday, from: weekCursor)
            let deltaToFirst = (calendar.firstWeekday - wd + 7) % 7
            if let aligned = calendar.date(byAdding: .day, value: deltaToFirst, to: weekCursor) {
                weekCursor = calendar.startOfDay(for: aligned)
            }
            if weekCursor < lowerDate,
                let nextRaw = calendar.date(byAdding: .day, value: 7, to: weekCursor)
            {
                weekCursor = calendar.startOfDay(for: nextRaw)
            }
            var guardCount = 0
            while weekCursor <= upperDate && guardCount < maxWeeks {
                guardCount += 1
                let ms = Int64((weekCursor.timeIntervalSince1970 * 1000).rounded())
                if ms >= range.lowerBound && ms <= range.upperBound && byTimeMS[ms] == nil {
                    byTimeMS[ms] = CalendarMarker(
                        x: x(forTimeMS: ms), timeMS: ms, kind: .week,
                        label: formatMarker(date: weekCursor, kind: .week))
                }
                guard let nextRaw = calendar.date(byAdding: .day, value: 7, to: weekCursor) else { break }
                let next = calendar.startOfDay(for: nextRaw)
                guard next > weekCursor else { break }
                weekCursor = next
            }
        }

        return byTimeMS.values.sorted { $0.timeMS < $1.timeMS }
    }

    /// Calendar-aligned minor ticks for multi-day / week / month zoom: each tiny tick lands on
    /// an exact local day (when days are >= 6 pt apart) or local week boundary instead of a
    /// fixed-offset UTC modulo division.
    public func calendarMinorTicks(calendar: Calendar = .autoupdatingCurrent) -> [Tick] {
        guard width > 0 else { return [] }
        let range = visibleRange
        let daySpacing = 86_400.0 / secondsPerPoint
        let stepDays = daySpacing >= 6 ? 1 : 7
        let lowerDate = Date(timeIntervalSince1970: Double(range.lowerBound) / 1000)
        let upperDate = Date(timeIntervalSince1970: Double(range.upperBound) / 1000)
        var cursor = calendar.startOfDay(for: lowerDate)
        if stepDays == 7 {
            let wd = calendar.component(.weekday, from: cursor)
            let deltaToFirst = (calendar.firstWeekday - wd + 7) % 7
            if let aligned = calendar.date(byAdding: .day, value: deltaToFirst, to: cursor) {
                cursor = calendar.startOfDay(for: aligned)
            }
        }
        if cursor < lowerDate,
            let nextRaw = calendar.date(byAdding: .day, value: stepDays, to: cursor)
        {
            cursor = calendar.startOfDay(for: nextRaw)
        }
        var ticks: [Tick] = []
        let limit = 448
        while cursor <= upperDate && ticks.count < limit {
            let ms = Int64((cursor.timeIntervalSince1970 * 1000).rounded())
            if ms >= range.lowerBound && ms <= range.upperBound {
                ticks.append(Tick(x: x(forTimeMS: ms), timeMS: ms))
            }
            guard let nextRaw = calendar.date(byAdding: .day, value: stepDays, to: cursor) else { break }
            let next = calendar.startOfDay(for: nextRaw)
            guard next > cursor else { break }
            cursor = next
        }
        return ticks
    }

    /// How many unlabeled marks divide one labeled step, so that each lands on a round time too.
    public var tickDivisions: Int {
        switch tickSeconds {
        case 15, 30, 900, 1800, 10800: 3
        case 60, 3600, 21600: 6
        case 2, 120, 7200, 43200, 86400, 172_800: 4
        case 604_800, 1_209_600: 7
        case 2_592_000: 4
        default: 5
        }
    }

    /// Ticks on round local times. Hour and day steps align to the zone, not to UTC.
    public func ticks(zoneOffsetSeconds: Int = TimeZone.autoupdatingCurrent.secondsFromGMT()) -> [Tick] {
        marks(every: tickSeconds, zoneOffsetSeconds: zoneOffsetSeconds, limit: 64)
    }

    /// The marks between two labels. Labeled instants are part of the result.
    public func minorTicks(zoneOffsetSeconds: Int = TimeZone.autoupdatingCurrent.secondsFromGMT()) -> [Tick] {
        marks(every: tickSeconds / Double(tickDivisions), zoneOffsetSeconds: zoneOffsetSeconds, limit: 448)
    }

    private func marks(every seconds: Double, zoneOffsetSeconds: Int, limit: Int) -> [Tick] {
        let step = max(1, Int64(seconds * 1000))
        let offset = Int64(zoneOffsetSeconds) * 1000
        let range = visibleRange
        var time = ((range.lowerBound + offset) / step) * step - offset
        var ticks: [Tick] = []
        while time <= range.upperBound && ticks.count < limit {
            if time >= range.lowerBound { ticks.append(Tick(x: x(forTimeMS: time), timeMS: time)) }
            time += step
        }
        return ticks
    }
}

/// The scrub strip. Trackpad scroll events only accumulate a delta. One display-link tick per
/// refresh applies it, redraws the handful of visible spans and reports a single scrub
/// position, so a 120 Hz display gets 120 updates and a burst of events never queues work.
///
/// The playhead is the committed instant. A pointer that only hovers moves the skimmer, a ghost
/// line with its own report, and leaves the playhead alone until a click or a drag.
public final class TimelineScrubView: NSView {
    /// Ruler, segment lane and meeting row.
    public static let preferredHeight: CGFloat = 86
    private static let laneTop: CGFloat = 31
    private static let laneHeight: CGFloat = 34
    private static let badgeFrame = (y: CGFloat(5), height: CGFloat(18))

    public struct Skim: Equatable, Sendable {
        /// Where the ghost line stands, in view coordinates.
        public let x: Double
        /// The instant a click there would open.
        public let timeMS: Int64
    }

    public var onScrub: ((_ timeMS: Int64, _ direction: Int) -> Void)?
    public var onJump: ((Int64) -> Void)?
    public var onSkim: ((Skim?) -> Void)?
    /// Fired when the user clicks the center playhead timecode badge ("Go to Time…").
    public var onPlayheadBadgeClick: (() -> Void)?
    /// Fired when the user Shift+drags a time window on the timeline strip or drags a range bracket handle.
    public var onBrushRange: ((ClosedRange<Int64>) -> Void)?
    var onEditTimeRange: (() -> Void)?
    var onDeleteRange: (() -> Void)?
    var onExportRange: (() -> Void)?
    /// When narrowed by a HUD time filter, dims outside the range and brackets its edges.
    public var highlightedRange: ClosedRange<Int64>? {
        didSet {
            if highlightedRange != oldValue { needsDisplay = true }
        }
    }
    /// Where the pointer really is. The ghost stops at the ends of the archive, the pointer does not.
    private var pointerX: Double?
    public private(set) var skim: Skim? {
        didSet {
            guard skim != oldValue else { return }
            ghost.isHidden = skim == nil
            if let skim {
                ghost.frame = CGRect(
                    x: (skim.x - 0.5).rounded(), y: Self.laneTop - 8, width: 1, height: Self.laneHeight + 12)
            }
            onSkim?(skim)
        }
    }
    public var onVisibleRange: ((ClosedRange<Int64>) -> Void)?
    public private(set) var layout = TimelineLayout(centerMS: 0, width: 0)
    /// Longest main-thread tick since the strip last went idle, in milliseconds.
    public private(set) var worstTickMS = 0.0
    public var data: TimelineData? {
        didSet {
            layout.clampCenter(to: data?.bounds)
            needsDisplay = true
        }
    }
    public var nowMS: () -> Int64 = { Int64(Date.now.timeIntervalSince1970 * 1000) }

    private var link: CADisplayLink?
    private var pendingScroll = 0.0
    private var pendingZoom = 0.0
    private var zoomAnchor = 0.0
    private var zoomTargetLogSPP: Double?
    private var zoomVelocity = 0.0
    private var zoomActive = false
    private var zoomIdleTimer = 0.0
    private var lastGestureTimestamp = -1.0
    /// Optical zoom feedback intensity (`0...1`), driving anchor reticle, focal sheen, and scale pill.
    private var zoomVisual = 0.0
    private var zoomHold = 0.0
    private var lastDetentStep: Double?
    private var target: Double?
    private var direction = 0
    private var idle = 0
    private var lastTick = 0.0
    private var dragOrigin: CGFloat?
    private var dragged = false
    private enum DragMode {
        case scrub
        case brush(anchorMS: Int64)
        case resizeStart(fixedEndMS: Int64)
        case resizeEnd(fixedStartMS: Int64)
    }
    private var dragMode: DragMode = .scrub
    private var brushPreviewRange: ClosedRange<Int64>? {
        didSet { if brushPreviewRange != oldValue { needsDisplay = true } }
    }
    private var labels: [String: NSAttributedString] = [:]
    var labelCacheCount: Int { labels.count }
    private let ghost = NSView()
    /// Extra glow after a jump, from 1 down to 0.
    private var pulse = 0.0

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layout.width = frame.width
        ghost.wantsLayer = true
        ghost.isHidden = true
        addSubview(ghost)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel("Timeline")
        toolTip =
            "Shift-drag to select a time range. Adjust either edge, then right-click to export a clip or delete screens."
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleTimeZoneChange), name: .NSSystemTimeZoneDidChange, object: nil)
        viewDidChangeEffectiveAppearance()
    }

    deinit {
        NotificationCenter.default.removeObserver(self, name: .NSSystemTimeZoneDidChange, object: nil)
    }

    @objc private func handleTimeZoneChange() {
        labels.removeAll()
        needsDisplay = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override var isFlipped: Bool { true }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // The ghost line never takes a click from the strip.
    public override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        effectiveAppearance.performAsCurrentDrawingAppearance {
            ghost.layer?.backgroundColor = HUDTheme.primaryText.withAlphaComponent(0.45).cgColor
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate()
        link = nil
        guard let window else { return }
        let link = window.displayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    public override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        layout.width = size.width
        needsDisplay = true
    }

    /// Centers the playhead on an instant. A short hop glides unless motion is reduced. A
    /// jump of more than a strip and a half lands at once, since the content in between
    /// would only blur past. So does any move while the panel is hidden: it opens settled.
    public func setCenter(_ timeMS: Int64, animated: Bool) {
        let distance = abs(layout.x(forTimeMS: timeMS) - layout.width / 2)
        let glides = animated && !HUDTheme.reduceMotion && link != nil && window?.isVisible == true
        if glides && distance > 0.5 && distance < layout.width * 1.5 {
            target = Double(timeMS)
            wake()
        } else {
            target = nil
            layout.centerMS = Double(timeMS)
            layout.clampCenter(to: data?.bounds)
            needsDisplay = true
            refreshSkim()
            onVisibleRange?(layout.visibleRange)
        }
    }

    /// Shows `seconds` of history across the strip.
    public func setVisibleSeconds(_ seconds: Double, animated: Bool = false, anchorX: Double? = nil) {
        let targetSPP = min(
            TimelineLayout.maxSecondsPerPoint,
            max(TimelineLayout.minSecondsPerPoint, seconds / max(1, layout.width)))
        if animated && !HUDTheme.reduceMotion && link != nil && window?.isVisible == true {
            zoomAnchor = clampedAnchorX(anchorX ?? layout.width / 2)
            zoomTargetLogSPP = log(targetSPP)
            zoomVelocity = 0
            zoomHold = 0.55
            zoomVisual = max(zoomVisual, 0.85)
            wake()
            return
        }
        zoomTargetLogSPP = nil
        zoomVelocity = 0
        if let anchorX {
            layout.setZoomAnchored(secondsPerPoint: targetSPP, anchorX: clampedAnchorX(anchorX))
        } else {
            layout.setZoom(secondsPerPoint: targetSPP)
        }
        layout.clampCenter(to: data?.bounds)
        needsDisplay = true
        refreshSkim()
        onVisibleRange?(layout.visibleRange)
    }

    /// Smoothly zooms by a multiplicative factor (`> 1` zooms in, `< 1` zooms out).
    public func zoomBy(factor: Double, anchorX: Double? = nil) {
        guard factor > 0, factor.isFinite else { return }
        let baseSPP = zoomTargetLogSPP.map(exp) ?? layout.secondsPerPoint
        let nextSeconds = (baseSPP / factor) * max(1, layout.width)
        setVisibleSeconds(nextSeconds, animated: true, anchorX: anchorX ?? layout.width / 2)
    }

    /// Resets the timeline zoom to a comfortable 15-minute window centered on the playhead.
    public func resetZoom() {
        setVisibleSeconds(900, animated: true, anchorX: layout.width / 2)
    }

    /// Two-finger double-tap smart zoom: smoothly toggles between macro (2h) and micro (2m) views.
    public func smartZoom(atX x: Double? = nil) {
        let currentSpan = layout.secondsPerPoint * max(1, layout.width)
        let targetSpan: Double = currentSpan > 600 ? 120 : 7200
        setVisibleSeconds(targetSpan, animated: true, anchorX: x ?? layout.width / 2)
    }

    private func clampedAnchorX(_ x: Double) -> Double {
        min(max(0, layout.width), max(0, x))
    }

    private func anchorX(forWindowPoint windowPoint: NSPoint) -> Double {
        let localX = convert(windowPoint, from: nil).x
        if localX < 0 || localX > layout.width { return layout.width / 2 }
        return localX
    }

    private func anchorX(for event: NSEvent) -> Double {
        anchorX(forWindowPoint: event.locationInWindow)
    }

    /// Called by `HUDPanel` so trackpad pinch works anywhere over the HUD, not only inside the strip.
    func handlePanelMagnify(_ event: NSEvent) {
        guard event.timestamp != lastGestureTimestamp else { return }
        lastGestureTimestamp = event.timestamp
        applyZoomGesture(magnification: event.magnification, anchorX: anchorX(for: event), phase: event.phase)
    }

    /// Called by `HUDPanelController`'s global monitor when the HUD is non-activating over another app.
    func handleExternalMagnify(
        magnification: Double, windowPoint: NSPoint, phase: NSEvent.Phase, timestamp: TimeInterval
    ) {
        guard timestamp != lastGestureTimestamp else { return }
        lastGestureTimestamp = timestamp
        applyZoomGesture(
            magnification: magnification, anchorX: anchorX(forWindowPoint: windowPoint), phase: phase)
    }

    /// Called by `HUDPanel` for two-finger double-tap smart zoom anywhere over the HUD.
    func handlePanelSmartMagnify(_ event: NSEvent) {
        guard event.timestamp != lastGestureTimestamp else { return }
        lastGestureTimestamp = event.timestamp
        smartZoom(atX: anchorX(for: event))
    }

    /// Called by `HUDPanelController`'s global monitor for two-finger double-tap smart zoom.
    func handleExternalSmartMagnify(windowPoint: NSPoint, timestamp: TimeInterval) {
        guard timestamp != lastGestureTimestamp else { return }
        lastGestureTimestamp = timestamp
        smartZoom(atX: anchorX(forWindowPoint: windowPoint))
    }

    /// Called by `HUDPanel` for `Option + scroll` precision zooming anywhere over the HUD.
    func handleOptionScrollZoom(_ event: NSEvent) {
        guard event.momentumPhase.isEmpty else { return }
        let delta =
            abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
            ? event.scrollingDeltaY : event.scrollingDeltaX
        guard delta != 0 else { return }
        let mag = (event.hasPreciseScrollingDeltas ? delta * 0.008 : delta * 0.08)
        applyZoomGesture(magnification: mag, anchorX: anchorX(for: event), phase: event.phase)
    }

    private static let hapticScaleBoundaries: Set<Double> = [10, 30, 60, 300, 900, 3600, 21600, 86400]

    private func maybeFireZoomHaptic() {
        let step = layout.tickSeconds
        defer { lastDetentStep = step }
        guard let previous = lastDetentStep, previous != step,
            Self.hapticScaleBoundaries.contains(step) || Self.hapticScaleBoundaries.contains(previous),
            window?.isVisible == true
        else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    private func applyZoomGesture(magnification: Double, anchorX: Double, phase: NSEvent.Phase) {
        skim(toX: nil)
        zoomAnchor = clampedAnchorX(anchorX)
        zoomIdleTimer = 0
        if phase == .began {
            zoomActive = true
            zoomVelocity = 0
            zoomTargetLogSPP = log(layout.secondsPerPoint)
            lastDetentStep = layout.tickSeconds
        } else if phase == .changed {
            zoomActive = true
        }
        // Keep headless tests (`link == nil`) completely synchronous and exact.
        if link == nil || HUDTheme.reduceMotion {
            pendingZoom += magnification
            apply(elapsed: 0)
            return
        }
        let gain = 1.65
        let factor = max(0.25, 1 + magnification * gain)
        let deltaLog = -log(factor)
        let currentTarget = zoomTargetLogSPP ?? log(layout.secondsPerPoint)
        let minLog = log(TimelineLayout.minSecondsPerPoint)
        let maxLog = log(TimelineLayout.maxSecondsPerPoint)
        // Subtle rubber-band resistance beyond min/max limits, springing cleanly back on release.
        let overshootMargin = 0.22
        let proposed = currentTarget + deltaLog
        if proposed < minLog {
            let over = minLog - proposed
            zoomTargetLogSPP = minLog - min(overshootMargin, over * 0.35)
        } else if proposed > maxLog {
            let over = proposed - maxLog
            zoomTargetLogSPP = maxLog + min(overshootMargin, over * 0.35)
        } else {
            zoomTargetLogSPP = proposed
        }
        zoomVelocity = zoomVelocity * 0.5 + deltaLog * 14
        zoomVisual = min(1, zoomVisual + 0.35)
        zoomHold = 0.50
        if phase == .ended || phase == .cancelled {
            finishActiveZoom()
        }
        wake()
    }

    private func finishActiveZoom() {
        zoomActive = false
        let minLog = log(TimelineLayout.minSecondsPerPoint)
        let maxLog = log(TimelineLayout.maxSecondsPerPoint)
        let currentTarget = zoomTargetLogSPP ?? log(layout.secondsPerPoint)
        zoomTargetLogSPP = min(maxLog, max(minLog, currentTarget + zoomVelocity * 0.045))
        zoomVelocity = 0
        zoomHold = 0.48
    }

    private func wake() {
        idle = 0
        guard let link, link.isPaused else { return }
        lastTick = 0
        worstTickMS = 0
        link.isPaused = false
    }

    // MARK: Skimming

    /// Puts the ghost line at `x`, or removes it. It stops at the first and last captured
    /// instant, because that is where a click would land.
    func skim(toX x: Double?) {
        pointerX = x
        guard let x, layout.width > 0, data != nil else {
            skim = nil
            return
        }
        let time = clamped(layout.timeMS(atX: min(layout.width, max(0, x))))
        skim = Skim(x: min(layout.width, max(0, layout.x(forTimeMS: time))), timeMS: time)
    }

    /// The strip moved under a resting pointer.
    private func refreshSkim() { if skim != nil { skim(toX: pointerX) } }

    private func clamped(_ time: Int64) -> Int64 {
        guard let bounds = data?.bounds else { return time }
        return min(bounds.upperBound, max(bounds.lowerBound, time))
    }

    public override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if hitRangeHandle(at: pt) != nil {
            NSCursor.resizeLeftRight.set()
            skim(toX: nil)
            return
        }
        NSCursor.arrow.set()
        skim(toX: pt.x)
    }

    public override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    public override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
        skim(toX: nil)
    }

    private enum RangeHandle { case start, end }

    private func hitRangeHandle(at point: CGPoint) -> RangeHandle? {
        guard let range = highlightedRange,
            point.y >= Self.laneTop - 4 && point.y <= Self.laneTop + Self.laneHeight + 4
        else { return nil }
        let x0 = layout.x(forTimeMS: range.lowerBound)
        let x1 = layout.x(forTimeMS: range.upperBound)
        if abs(point.x - x0) <= 7 { return .start }
        if abs(point.x - x1) <= 7 { return .end }
        return nil
    }

    // MARK: Input

    public override func scrollWheel(with event: NSEvent) {
        var delta =
            abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        if !event.hasPreciseScrollingDeltas { delta *= 10 }
        guard delta != 0 else { return }
        skim(toX: nil)
        pendingScroll += delta
        if link == nil { apply(elapsed: 0) } else { wake() }
    }

    public override func magnify(with event: NSEvent) {
        applyZoomGesture(magnification: event.magnification, anchorX: anchorX(for: event), phase: event.phase)
    }

    public override func smartMagnify(with event: NSEvent) {
        smartZoom(atX: anchorX(for: event))
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        guard onEditTimeRange != nil else { return super.menu(for: event) }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let edit = menu.addItem(withTitle: "Set Time Range…", action: #selector(editRange), keyEquivalent: "")
        edit.target = self
        if onExportRange != nil {
            let export = menu.addItem(
                withTitle: "Export Selected Clip…", action: #selector(exportRange), keyEquivalent: "")
            export.target = self
        }
        if onDeleteRange != nil {
            let remove = menu.addItem(
                withTitle: "Delete Screens in Selection…", action: #selector(reviewRemoval), keyEquivalent: "")
            remove.target = self
        } else if onExportRange == nil {
            menu.addItem(withTitle: "Shift-drag to select a time range", action: nil, keyEquivalent: "").isEnabled =
                false
        }
        return menu
    }

    @objc private func editRange() { onEditTimeRange?() }
    @objc private func exportRange() { onExportRange?() }
    @objc private func reviewRemoval() { onDeleteRange?() }

    public override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let now = nowMS()
        let currentCaption = caption(gap: data?.gap(at: Int64(layout.centerMS), nowMS: now))
        if !event.modifierFlags.contains(.shift), currentCaption.bubble.insetBy(dx: -4, dy: -2).contains(point) {
            dragOrigin = nil
            dragged = false
            dragMode = .scrub
            onPlayheadBadgeClick?()
            return
        }
        if !event.modifierFlags.contains(.shift), let range = highlightedRange, let handle = hitRangeHandle(at: point) {
            dragOrigin = point.x
            dragged = true
            skim(toX: nil)
            switch handle {
            case .start:
                dragMode = .resizeStart(fixedEndMS: range.upperBound)
            case .end:
                dragMode = .resizeEnd(fixedStartMS: range.lowerBound)
            }
            brushPreviewRange = range
            return
        }
        if event.modifierFlags.contains(.shift) {
            let anchor = clamped(layout.timeMS(atX: point.x))
            dragOrigin = point.x
            dragged = true
            dragMode = .brush(anchorMS: anchor)
            skim(toX: nil)
            brushPreviewRange = anchor...anchor
            return
        }
        dragMode = .scrub
        dragOrigin = point.x
        dragged = false
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let origin = dragOrigin else { return }
        let x = convert(event.locationInWindow, from: nil).x
        switch dragMode {
        case .brush(let anchorMS):
            let current = clamped(layout.timeMS(atX: x))
            brushPreviewRange = min(anchorMS, current)...max(anchorMS, current)
            return
        case .resizeStart(let fixedEndMS):
            let current = clamped(layout.timeMS(atX: x))
            brushPreviewRange = min(current, fixedEndMS)...max(current, fixedEndMS)
            return
        case .resizeEnd(let fixedStartMS):
            let current = clamped(layout.timeMS(atX: x))
            brushPreviewRange = min(fixedStartMS, current)...max(fixedStartMS, current)
            return
        case .scrub:
            if !dragged && abs(x - origin) < 3 { return }
            dragged = true
            skim(toX: nil)
            pendingScroll += event.deltaX
            if link == nil { apply(elapsed: 0) } else { wake() }
        }
    }

    public override func mouseUp(with event: NSEvent) {
        defer {
            dragOrigin = nil
            dragMode = .scrub
            brushPreviewRange = nil
        }
        switch dragMode {
        case .brush, .resizeStart, .resizeEnd:
            if let range = brushPreviewRange, range.upperBound > range.lowerBound,
                let origin = dragOrigin, abs(convert(event.locationInWindow, from: nil).x - origin) >= 3
            {
                onBrushRange?(range)
            }
            return
        case .scrub:
            break
        }
        guard let origin = dragOrigin, !dragged else { return }
        let time = clamped(layout.timeMS(atX: origin))
        // Committed: the ghost becomes the playhead.
        skim(toX: nil)
        setCenter(time, animated: true)
        if link != nil, !HUDTheme.reduceMotion {
            pulse = 1
            wake()
        }
        onJump?(time)
    }

    // MARK: Display link

    @objc private func step(_ link: CADisplayLink) {
        let began = CACurrentMediaTime()
        let elapsed = lastTick == 0 ? link.duration : min(0.1, link.timestamp - lastTick)
        lastTick = link.timestamp
        if apply(elapsed: elapsed) {
            idle = 0
        } else {
            idle += 1
            if idle > 8 { link.isPaused = true }
        }
        worstTickMS = max(worstTickMS, (CACurrentMediaTime() - began) * 1000)
    }

    /// Applies everything that accumulated since the last refresh. Returns false when idle.
    @discardableResult
    private func apply(elapsed: Double) -> Bool {
        var moved = false
        var scrubbed = false
        var animatingVisual = false
        if pendingZoom != 0 {
            layout.zoom(magnification: pendingZoom, anchorX: zoomAnchor)
            pendingZoom = 0
            moved = true
        }
        if zoomActive && elapsed > 0 {
            zoomIdleTimer += elapsed
            // Safety release if a global gesture monitor never receives an `.ended` event.
            if zoomIdleTimer > 0.22 { finishActiveZoom() }
        }
        if let targetLog = zoomTargetLogSPP {
            let minLog = log(TimelineLayout.minSecondsPerPoint)
            let maxLog = log(TimelineLayout.maxSecondsPerPoint)
            let goalLog = zoomActive ? targetLog : min(maxLog, max(minLog, targetLog))
            let currentLog = log(layout.secondsPerPoint)
            let diff = goalLog - currentLog
            let ease = elapsed == 0 ? 1 : (1 - exp(-elapsed * 26))
            let nextLog: Double
            if abs(diff) < 0.0012 || elapsed == 0 {
                nextLog = min(maxLog, max(minLog, goalLog))
                if !zoomActive { zoomTargetLogSPP = nil }
            } else {
                nextLog = currentLog + diff * ease
            }
            let clampedNext = min(
                TimelineLayout.maxSecondsPerPoint, max(TimelineLayout.minSecondsPerPoint, exp(nextLog)))
            if clampedNext != layout.secondsPerPoint {
                layout.setZoomAnchored(secondsPerPoint: clampedNext, anchorX: zoomAnchor)
                maybeFireZoomHaptic()
                moved = true
            }
        }
        if zoomActive || zoomTargetLogSPP != nil {
            let next = min(1, zoomVisual + (elapsed == 0 ? 1 : elapsed * 8))
            if next != zoomVisual {
                zoomVisual = next
                animatingVisual = true
            }
        } else if zoomHold > 0 {
            zoomHold = max(0, zoomHold - elapsed)
            animatingVisual = true
        } else if zoomVisual > 0 {
            zoomVisual = max(0, zoomVisual - elapsed * 3.2)
            animatingVisual = true
        }
        if pendingScroll != 0 {
            direction = pendingScroll > 0 ? -1 : 1
            layout.scroll(byPoints: pendingScroll)
            pendingScroll = 0
            target = nil
            moved = true
            scrubbed = true
        }
        if let goal = target {
            let remaining = goal - layout.centerMS
            let ease = 1 - exp(-elapsed * 22)
            if abs(remaining) / (layout.secondsPerPoint * 1000) < 0.5 || elapsed == 0 {
                layout.centerMS = goal
                target = nil
            } else {
                layout.centerMS += remaining * ease
            }
            moved = true
        }
        if pulse > 0 {
            pulse = max(0, pulse - elapsed / 0.5)
            animatingVisual = true
        }
        if animatingVisual { needsDisplay = true }
        guard moved else { return animatingVisual || pulse > 0 }
        let before = layout.centerMS
        layout.clampCenter(to: data?.bounds)
        if layout.centerMS != before { target = nil }
        needsDisplay = true
        refreshSkim()
        if scrubbed { onScrub?(Int64(layout.centerMS.rounded()), direction) }
        onVisibleRange?(layout.visibleRange)
        return true
    }

    // MARK: Drawing

    private func label(
        _ content: String, _ color: NSColor, _ font: NSFont, meeting: Bool = false
    ) -> NSAttributedString {
        let text = meeting ? HUDTheme.isolate(content) : content
        let key = text + "\u{1}" + font.fontName + "\(font.pointSize)" + "\(ObjectIdentifier(color).hashValue)"
        if let cached = labels[key] { return cached }
        if labels.count > 400 { labels.removeAll(keepingCapacity: true) }
        var value = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        // Resolve the system font's Hebrew fallback once per cached meeting title.
        // Other scripts, controls and combining marks can change line metrics when
        // resolved ahead of layout. Leave them to AppKit at the actual draw width.
        if meeting, content.unicodeScalars.contains(where: { (0x05D0...0x05EA).contains($0.value) }),
            content.unicodeScalars.allSatisfy({ (32...126).contains($0.value) || (0x05D0...0x05EA).contains($0.value) })
        {
            let resolved = NSMutableAttributedString(attributedString: value)
            resolved.fixFontAttribute(in: NSRange(location: 0, length: resolved.length))
            value = NSAttributedString(attributedString: resolved)
        }
        labels[key] = value
        return value
    }

    private func tickLabel(_ time: Int64) -> String {
        let step = layout.tickSeconds
        let date = Date(timeIntervalSince1970: Double(time) / 1000)
        if step >= 86400 { return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)) }
        let clock = HUDTheme.time(time)
        return step >= 60 ? String(clock.prefix(5)) : clock
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, layout.width > 0 else { return }
        context.setFillColor(HUDTheme.shellSolid.cgColor)
        context.fill([bounds])
        let lane = CGRect(x: 1, y: Self.laneTop, width: max(0, bounds.width - 2), height: Self.laneHeight)
        context.setFillColor(HUDTheme.lane.cgColor)
        context.fill([lane])
        let now = nowMS()
        let caption = caption(gap: data?.gap(at: Int64(layout.centerMS), nowMS: now))
        if let data {
            drawRuler(context, lane: lane, avoiding: caption.bubble, now: now)
            drawGaps(context, lane: lane, data: data, now: now)
            drawSegments(context, lane: lane, data: data, now: now)
            drawMeetings(context, lane: lane, data: data, now: now)
        }
        if let activeRange = brushPreviewRange ?? highlightedRange {
            drawHighlightedRange(
                context, lane: lane, range: activeRange, isBrushing: brushPreviewRange != nil, now: now)
        }
        if zoomVisual > 0.01 {
            drawZoomLens(context, lane: lane, avoiding: caption.bubble)
        }
        drawPlayhead(context, lane: lane, caption: caption)
    }

    /// Visually brackets an active narrowed duration on the timeline strip, draws draggable edge
    /// grab-handles, and displays a live duration readout pill while Shift+dragging or resizing.
    private func drawHighlightedRange(
        _ context: CGContext, lane: CGRect, range: ClosedRange<Int64>, isBrushing: Bool, now: Int64
    ) {
        let x0 = layout.x(forTimeMS: range.lowerBound)
        let x1 = layout.x(forTimeMS: range.upperBound)
        let leftEdge = max(lane.minX, min(lane.maxX, x0))
        let rightEdge = max(lane.minX, min(lane.maxX, x1))

        context.setFillColor(HUDTheme.shellSolid.withAlphaComponent(isBrushing ? 0.62 : 0.52).cgColor)
        if leftEdge > lane.minX {
            context.fill([CGRect(x: lane.minX, y: lane.minY, width: leftEdge - lane.minX, height: lane.height)])
        }
        if rightEdge < lane.maxX {
            context.fill([CGRect(x: rightEdge, y: lane.minY, width: lane.maxX - rightEdge, height: lane.height)])
        }
        if rightEdge > leftEdge {
            if isBrushing {
                context.setFillColor(HUDTheme.accent.withAlphaComponent(0.18).cgColor)
                context.fill([CGRect(x: leftEdge, y: lane.minY, width: rightEdge - leftEdge, height: lane.height)])
            }
            context.setFillColor(HUDTheme.accent.withAlphaComponent(0.85).cgColor)
            context.fill([CGRect(x: leftEdge, y: lane.minY, width: rightEdge - leftEdge, height: 2)])
        }
        context.setFillColor(HUDTheme.accent.cgColor)
        for edgeX in [x0, x1] where edgeX >= lane.minX && edgeX <= lane.maxX {
            let rx = edgeX.rounded()
            context.fill([CGRect(x: rx - 0.75, y: lane.minY - 2, width: 1.5, height: lane.height + 4)])
            let handle = CGRect(x: rx - 2.5, y: lane.midY - 8, width: 5, height: 16)
            context.addPath(HUDTheme.squircle(handle, 2.5))
            context.fillPath()
        }
        if isBrushing && range.upperBound > range.lowerBound {
            let span = TimeRangeFilter.compactSpanLabel(
                startMS: range.lowerBound, endMS: range.upperBound, nowMS: now)
            let dur = TimeRangeFilter.formatDuration(range.upperBound - range.lowerBound)
            let badgeText = label("\(span) · \(dur)", HUDTheme.onAccent, HUDTheme.digits(10, .semibold))
            let sz = badgeText.size()
            let pillW = sz.width.rounded(.up) + 14
            let midX = (leftEdge + rightEdge) / 2
            let pillX = min(bounds.width - pillW - 8, max(8, (midX - pillW / 2).rounded()))
            let pillRect = CGRect(x: pillX, y: Self.badgeFrame.y, width: pillW, height: Self.badgeFrame.height)
            HUDTheme.drawSurface(pillRect, radius: 5, fill: HUDTheme.accentFill, rim: .clear, lit: false, in: context)
            badgeText.draw(at: CGPoint(x: pillRect.minX + 7, y: pillRect.midY - sz.height / 2))
        }
    }

    /// Optical vernier ruler with calendar-aligned Day, Week, and Month boundary markers.
    /// Minor ticks grow smoothly in height and opacity as you zoom in; calendar boundaries take
    /// visual priority over regular time ticks (Month > Week > Day > clock ticks) with zero overlap.
    private func drawRuler(_ context: CGContext, lane: CGRect, avoiding bubble: CGRect, now: Int64) {
        let edge = lane.minY - 3
        let vernier = layout.vernierProgress
        let minorHeight = (3.0 + 3.0 * vernier).rounded()
        let minorAlpha = 0.35 + 0.65 * vernier
        context.setFillColor(HUDTheme.tickMinor.withAlphaComponent(minorAlpha).cgColor)
        let minors = layout.tickSeconds >= 86_400 ? layout.calendarMinorTicks() : layout.minorTicks()
        context.fill(
            minors.map { CGRect(x: $0.x.rounded(), y: edge - minorHeight, width: 1, height: minorHeight) })

        let markers = layout.calendarMarkers(nowMS: now)
        var occupied: [ClosedRange<CGFloat>] = [(bubble.minX - 8)...(bubble.maxX + 8)]
        func fits(_ rect: CGRect) -> Bool {
            guard rect.minX > 8, rect.maxX < bounds.width - 8 else { return false }
            let candidate = (rect.minX - 6)...(rect.maxX + 6)
            return !occupied.contains { $0.overlaps(candidate) }
        }

        // 1. Draw vertical calendar boundary lines & ruler ticks first.
        for marker in markers {
            let x = marker.x.rounded()
            switch marker.kind {
            case .month:
                context.setFillColor(HUDTheme.accent.withAlphaComponent(0.75).cgColor)
                context.fill([CGRect(x: x - 0.5, y: edge - 9, width: 1.5, height: 9)])
                context.setFillColor(HUDTheme.accent.withAlphaComponent(0.28).cgColor)
                context.fill([CGRect(x: x - 0.5, y: lane.minY, width: 1.5, height: lane.height)])
            case .week:
                context.setFillColor(HUDTheme.tickMajor.cgColor)
                context.fill([CGRect(x: x, y: edge - 8, width: 1, height: 8)])
                context.setFillColor(HUDTheme.tickMajor.withAlphaComponent(0.55).cgColor)
                context.fill([CGRect(x: x, y: lane.minY, width: 1, height: lane.height)])
            case .day:
                context.setFillColor(HUDTheme.tickMajor.cgColor)
                context.fill([CGRect(x: x, y: edge - 7, width: 1, height: 7)])
                context.setFillColor(HUDTheme.tickMajor.withAlphaComponent(0.32).cgColor)
                context.fill([CGRect(x: x, y: lane.minY, width: 1, height: lane.height)])
            }
        }

        // 2. Place calendar labels in strict priority order: Month > Week > Day.
        for priority: TimelineLayout.CalendarMarkerKind in [.month, .week, .day] {
            for marker in markers where marker.kind == priority {
                let x = marker.x.rounded()
                switch priority {
                case .month:
                    let text = label(marker.label, HUDTheme.primaryText, HUDTheme.digits(9.5, .semibold))
                    let size = text.size()
                    let pillW = size.width.rounded(.up) + 10
                    let rect = CGRect(x: (x - pillW / 2).rounded(), y: 5, width: pillW, height: 15)
                    guard fits(rect) else { continue }
                    HUDTheme.drawSurface(
                        rect, radius: 4, fill: HUDTheme.raised,
                        rim: HUDTheme.accent.withAlphaComponent(0.55), lit: false, in: context)
                    text.draw(at: CGPoint(x: rect.minX + 5, y: rect.midY - size.height / 2))
                    occupied.append(rect.minX...rect.maxX)
                case .week:
                    let text = label(marker.label, HUDTheme.primaryText, HUDTheme.digits(9.5, .medium))
                    let size = text.size()
                    let pillW = size.width.rounded(.up) + 10
                    let rect = CGRect(x: (x - pillW / 2).rounded(), y: 5, width: pillW, height: 15)
                    guard fits(rect) else { continue }
                    HUDTheme.drawSurface(
                        rect, radius: 4, fill: HUDTheme.raised, rim: HUDTheme.timelineBorder, lit: false, in: context)
                    text.draw(at: CGPoint(x: rect.minX + 5, y: rect.midY - size.height / 2))
                    occupied.append(rect.minX...rect.maxX)
                case .day:
                    let text = label(marker.label, HUDTheme.primaryText, HUDTheme.font(10, .medium))
                    let size = text.size()
                    let rect = CGRect(x: (x - size.width / 2).rounded(), y: 6, width: size.width, height: 12)
                    guard fits(rect) else { continue }
                    text.draw(at: rect.origin)
                    occupied.append(rect.minX...rect.maxX)
                }
            }
        }

        // 3. Draw sub-day clock ticks (12:00, 06:00, 11:05...) wherever they don't collide with calendar boundaries.
        guard layout.tickSeconds < 86_400 else { return }
        let markerXs = markers.map { $0.x.rounded() }
        for tick in layout.ticks() {
            let x = tick.x.rounded()
            if markerXs.contains(where: { abs($0 - x) <= 4 }) { continue }
            context.setFillColor(HUDTheme.tickMajor.cgColor)
            context.fill([CGRect(x: x, y: edge - 7, width: 1, height: 7)])
            context.setFillColor(HUDTheme.hairline.cgColor)
            context.fill([CGRect(x: x, y: lane.minY, width: 1, height: lane.height)])
            let text = label(tickLabel(tick.timeMS), HUDTheme.secondaryText, HUDTheme.digits(10))
            let size = text.size()
            let frame = CGRect(x: (x - size.width / 2).rounded(), y: 6, width: size.width, height: 12)
            guard fits(frame) else { continue }
            text.draw(at: frame.origin)
            occupied.append(frame.minX...frame.maxX)
        }
    }

    /// Restrained industrial optical zoom feedback: focal lens sheen pinned under your fingers,
    /// razor-thin anchor reticle, and a sleek floating scale meter pill (`2m span`) that fades out cleanly.
    private func drawZoomLens(_ context: CGContext, lane: CGRect, avoiding bubble: CGRect) {
        let alpha = CGFloat(zoomVisual)
        let ax = clampedAnchorX(zoomAnchor).rounded()

        // 1. Subtle horizontal focal sheen expanding symmetrically from the pinch anchor
        let colors =
            [
                HUDTheme.accent.withAlphaComponent(0.14 * alpha).cgColor,
                HUDTheme.accent.withAlphaComponent(0.0).cgColor,
            ] as CFArray
        if let grad = CGGradient(colorsSpace: nil, colors: colors, locations: [0, 1]) {
            context.saveGState()
            context.clip(to: lane)
            let radius = max(56, min(140, lane.width * 0.16))
            context.drawRadialGradient(
                grad,
                startCenter: CGPoint(x: ax, y: lane.midY), startRadius: 0,
                endCenter: CGPoint(x: ax, y: lane.midY), endRadius: radius,
                options: [])
            context.restoreGState()
        }

        // 2. Optical anchor reticle hairline + top/bottom micro-caliper ticks (when away from center playhead)
        let centerX = (bounds.width / 2).rounded()
        if abs(ax - centerX) > 6 {
            context.setFillColor(HUDTheme.accent.withAlphaComponent(0.55 * alpha).cgColor)
            context.fill([CGRect(x: ax - 0.5, y: lane.minY - 4, width: 1, height: lane.height + 8)])
            context.setFillColor(HUDTheme.accent.withAlphaComponent(0.85 * alpha).cgColor)
            context.fill([
                CGRect(x: ax - 3, y: lane.minY - 4, width: 6, height: 1),
                CGRect(x: ax - 3, y: lane.maxY + 3, width: 6, height: 1),
            ])
        }

        // 3. Sleek floating Scale Pill at top-right of timeline (shows exact span + log zoom track)
        let spanText = label(
            layout.spanLabel + " span", HUDTheme.primaryText.withAlphaComponent(alpha), HUDTheme.digits(10, .semibold))
        let textSize = spanText.size()
        let meterW: CGFloat = 38
        let pillW = textSize.width.rounded(.up) + meterW + 22
        let pillH: CGFloat = 18
        let pillRect = CGRect(x: bounds.width - pillW - 10, y: Self.badgeFrame.y, width: pillW, height: pillH)
        guard !pillRect.intersects(bubble.insetBy(dx: -8, dy: 0)) else { return }

        context.saveGState()
        context.setAlpha(alpha)
        HUDTheme.drawSurface(
            pillRect, radius: 5, fill: HUDTheme.raised, rim: HUDTheme.accent.withAlphaComponent(0.45),
            lit: false, in: context)
        spanText.draw(at: CGPoint(x: pillRect.minX + 8, y: pillRect.midY - textSize.height / 2))

        // Tiny logarithmic scale track (left = 20s zoom-in, right = 4.5d zoom-out)
        let trackX = pillRect.maxX - meterW - 8
        let trackY = pillRect.midY
        context.setFillColor(HUDTheme.hairline.cgColor)
        context.fill([CGRect(x: trackX, y: trackY - 0.75, width: meterW, height: 1.5)])
        let pos = CGFloat(1.0 - layout.zoomProgress)  // right = zoomed in, left = zoomed out
        let fillW = max(2, meterW * pos)
        context.setFillColor(HUDTheme.accent.cgColor)
        context.fill([CGRect(x: trackX, y: trackY - 0.75, width: fillW, height: 1.5)])
        let dotX = trackX + fillW
        context.fillEllipse(in: CGRect(x: dotX - 2.5, y: trackY - 2.5, width: 5, height: 5))
        context.restoreGState()
    }

    /// Known capture gaps are shown as an honest quiet recess — no noisy diagonal hatch.
    /// Consecutive gaps with no captured segment between them are merged first so one continuous
    /// empty stretch never draws duplicate `"Capture off"` labels.
    private func drawGaps(_ context: CGContext, lane: CGRect, data: TimelineData, now: Int64) {
        let merged = layout.mergedGapBands(data.gaps, segments: data.segments, nowMS: now)
        let off = label("Capture off", HUDTheme.tertiaryText, HUDTheme.font(10, .regular))
        let removed =
            merged.contains { $0.reason == TimelineGap.screenRemoval }
            ? label(TimelineGap.removedLabel, HUDTheme.tertiaryText, HUDTheme.font(10, .regular)) : nil
        var lastLabelRight: CGFloat = -.infinity
        for band in merged {
            let text = band.reason == TimelineGap.screenRemoval ? removed ?? off : off
            let size = text.size()
            let rect = CGRect(x: band.x0, y: lane.minY, width: band.x1 - band.x0, height: lane.height)
            context.setFillColor(HUDTheme.shellSolid.cgColor)
            context.fill([rect])
            // Choose whichever side of the playhead (left or right) fits the label cleanly
            // without crossing the playhead needle or colliding with an earlier label.
            let playGap: CGFloat = 18
            let leftSpan = CGRect(
                x: rect.minX, y: 0, width: max(0, min(rect.maxX, bounds.midX - playGap) - rect.minX), height: 1)
            let rightStart = max(rect.minX, bounds.midX + playGap)
            let rightSpan = CGRect(x: rightStart, y: 0, width: max(0, rect.maxX - rightStart), height: 1)
            let candidate = leftSpan.width >= rightSpan.width ? leftSpan : rightSpan
            guard candidate.width >= size.width + 24 else { continue }
            let drawX = (candidate.midX - size.width / 2).rounded()
            guard drawX >= lastLabelRight + 16 else { continue }
            text.draw(at: CGPoint(x: drawX, y: lane.midY - size.height / 2))
            lastLabelRight = drawX + size.width
        }
    }

    /// Calm monochrome graphite blocks with 1px borders; the segment under the playhead
    /// lifts subtly with a crisp blue bottom hairline.
    func drawSegments(_ context: CGContext, lane: CGRect, data: TimelineData, now: Int64? = nil) {
        let playX = bounds.width / 2
        let ceilingMS: Int64? =
            switch (now, data.bounds) {
            case (let n?, let b?): min(n, b.upperBound)
            case (let n?, nil): n
            case (nil, let b?): b.upperBound
            case (nil, nil): nil
            }
        // Retain the current paint only within this draw. Dynamic colors
        // resolve again for each appearance, contrast or backing-scale change.
        var narrowFill: NSColor?
        for span in layout.spans(data.segments, gaps: data.gaps, ceilingMS: ceilingMS) {
            let width = span.x1 - span.x0
            let rect = CGRect(x: span.x0, y: lane.minY, width: width > 3 ? width - 1 : width, height: lane.height)
            let isUnderPlayhead = !span.quiet && rect.minX <= playX && playX <= rect.maxX
            let fill =
                span.quiet
                ? HUDTheme.timelineBlockQuiet
                : (isUnderPlayhead ? HUDTheme.timelineBlockActive : HUDTheme.timelineBlock)
            guard rect.width >= 6 else {
                if narrowFill !== fill {
                    context.setFillColor(fill.cgColor)
                    narrowFill = fill
                }
                // Preserve source-over order even for overlapping subpixel edges.
                context.fill(rect)
                continue
            }
            narrowFill = nil
            HUDTheme.drawSurface(rect, radius: 4, fill: fill, rim: HUDTheme.timelineBorder, lit: false, in: context)
            if isUnderPlayhead {
                context.setFillColor(HUDTheme.accent.cgColor)
                context.fill([CGRect(x: rect.minX + 1, y: rect.maxY - 2, width: max(0, rect.width - 2), height: 1.5)])
            }
            if !span.quiet && rect.width >= 44 {
                let text = label(
                    span.appName, isUnderPlayhead ? HUDTheme.primaryText : HUDTheme.secondaryText,
                    HUDTheme.font(10, .medium))
                text.draw(
                    with: CGRect(x: rect.minX + 7, y: lane.minY + 11, width: rect.width - 12, height: 14),
                    options: [.truncatesLastVisibleLine, .usesLineFragmentOrigin])
            }
        }
    }

    func meetingLabel(_ title: String, active: Bool) -> NSAttributedString {
        label(
            title, active ? HUDTheme.primaryText : HUDTheme.secondaryText,
            HUDTheme.font(9.5, active ? .medium : .regular), meeting: true)
    }

    /// Meetings run below the lane as a restrained blue hairline with their title.
    private func drawMeetings(_ context: CGContext, lane: CGRect, data: TimelineData, now: Int64) {
        let centerMS = Int64(layout.centerMS)
        let boundaries = layout.nextMeetingStarts(data.meetings)
        for (index, meeting) in data.meetings.enumerated() {
            guard meeting.startMS <= now else { continue }
            let meetingEndMS = min(now, max(meeting.startMS, meeting.endMS ?? now))
            let x0 = max(0, layout.x(forTimeMS: meeting.startMS))
            let x1 = min(bounds.width, layout.x(forTimeMS: meetingEndMS))
            guard x1 > x0 else { continue }
            let active = meeting.startMS <= centerMS && centerMS <= meetingEndMS
            let bar = CGRect(x: x0, y: lane.maxY + 4, width: max(3, x1 - x0 - 1), height: active ? 2 : 1.5)
            context.setFillColor((active ? HUDTheme.accent : HUDTheme.tertiaryText).cgColor)
            context.addPath(CGPath(roundedRect: bar, cornerWidth: 1, cornerHeight: 1, transform: nil))
            context.fillPath()
            let title = meeting.title.isEmpty ? "Recorded Call" : meeting.title
            let next = boundaries[index]
            let room = min(bounds.width, next ?? bounds.width) - x0 - 8
            guard room >= 60 else { continue }
            meetingLabel(title, active: active).draw(
                with: CGRect(x: x0 + 1, y: bar.maxY + 2, width: room, height: 12),
                options: [.truncatesLastVisibleLine, .usesLineFragmentOrigin])
        }
    }

    /// The instant under the playhead, and why nothing was captured there when that is known.
    private func caption(gap: TimelineGap?) -> (text: NSAttributedString, bubble: CGRect) {
        var string = HUDTheme.stamp(Int64(layout.centerMS))
        if let gap {
            string += gap.screensRemoved ? " · \(gap.displayReason)" : " · capture off (\(gap.displayReason))"
        }
        let text = label(string, HUDTheme.primaryText, HUDTheme.digits(11, .semibold))
        let width = text.size().width.rounded(.up) + 18
        return (
            text,
            CGRect(
                x: ((bounds.width - width) / 2).rounded(), y: Self.badgeFrame.y, width: width,
                height: Self.badgeFrame.height)
        )
    }

    /// Crisp industrial blue hairline needle + clean floating timecode badge (zero bloom).
    private func drawPlayhead(
        _ context: CGContext, lane: CGRect, caption: (text: NSAttributedString, bubble: CGRect)
    ) {
        let x = (bounds.width / 2).rounded()
        let top = caption.bubble.maxY
        context.setFillColor(HUDTheme.playhead.cgColor)
        context.fill([CGRect(x: x - 0.75, y: top, width: 1.5, height: lane.maxY + 4 - top)])

        HUDTheme.drawSurface(
            caption.bubble, radius: 5, fill: HUDTheme.raised, rim: HUDTheme.timelineBorder, lit: false, in: context)
        let size = caption.text.size()
        caption.text.draw(
            at: CGPoint(
                x: caption.bubble.midX - size.width / 2,
                y: caption.bubble.minY + ((caption.bubble.height - size.height) / 2).rounded()))
    }
}
