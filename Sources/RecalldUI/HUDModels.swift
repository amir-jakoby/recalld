import CoreGraphics
import Foundation
import RecalldCore
import RecalldMedia

public enum SearchMode: String, Sendable, CaseIterable {
    case substring, words, semantic
    public var title: String {
        switch self {
        case .substring: "Substring"
        case .words: "Words"
        case .semantic: "Meaning"
        }
    }
}

public enum SourceFilter: String, Sendable, CaseIterable {
    case all, screen, meetings
    public var title: String { ["all": "All", "screen": "Screen", "meetings": "Meetings"][rawValue] ?? rawValue }
}

public enum LanguageFilter: String, Sendable, CaseIterable {
    case all, he, en
    public var title: String { self == .all ? "All" : rawValue.uppercased() }
}

/// Summary of recorded material inside a time window, used for live feedback in the industrial
/// time range picker and rail scope header.
public struct TimeRangeSummary: Sendable, Equatable {
    public let frameCount: Int
    public let segmentCount: Int
    public let meetingCount: Int
    public let firstMS: Int64?
    public let lastMS: Int64?
    public init(
        frameCount: Int = 0, segmentCount: Int = 0, meetingCount: Int = 0,
        firstMS: Int64? = nil, lastMS: Int64? = nil
    ) {
        self.frameCount = frameCount
        self.segmentCount = segmentCount
        self.meetingCount = meetingCount
        self.firstMS = firstMS
        self.lastMS = lastMS
    }
}

/// Narrowed duration filter for HUD search results, recent history, and timeline framing.
public enum TimeRangeFilter: Sendable, Equatable {
    case any
    case last5Minutes
    case last15Minutes
    case last30Minutes
    case lastHour
    case last3Hours
    case last6Hours
    case last12Hours
    case last24Hours
    case today
    case yesterday
    case last7Days
    case custom(startMS: Int64, endMS: Int64)

    public var isActive: Bool { self != .any }

    /// Full industrial observability preset ladder (Grafana / Datadog style).
    public static let presets: [TimeRangeFilter] = [
        .last5Minutes, .last15Minutes, .last30Minutes, .lastHour,
        .last3Hours, .last6Hours, .last12Hours, .last24Hours,
        .today, .yesterday, .last7Days, .any,
    ]

    public var presetTitle: String {
        switch self {
        case .any: "All time"
        case .last5Minutes: "Last 5m"
        case .last15Minutes: "Last 15m"
        case .last30Minutes: "Last 30m"
        case .lastHour: "Last 1h"
        case .last3Hours: "Last 3h"
        case .last6Hours: "Last 6h"
        case .last12Hours: "Last 12h"
        case .last24Hours: "Last 24h"
        case .today: "Today"
        case .yesterday: "Yesterday"
        case .last7Days: "Last 7d"
        case .custom: "Custom"
        }
    }

    public var codeBadge: String {
        switch self {
        case .any: "ALL"
        case .last5Minutes: "5m"
        case .last15Minutes: "15m"
        case .last30Minutes: "30m"
        case .lastHour: "1h"
        case .last3Hours: "3h"
        case .last6Hours: "6h"
        case .last12Hours: "12h"
        case .last24Hours: "24h"
        case .today: "DAY"
        case .yesterday: "YDY"
        case .last7Days: "7d"
        case .custom: "RNG"
        }
    }

    /// Resolves this filter into concrete epoch-millisecond bounds `[startMS, endMS]`.
    public func resolvedBounds(nowMS: Int64, calendar: Calendar = .autoupdatingCurrent) -> ClosedRange<Int64>? {
        switch self {
        case .any:
            return nil
        case .last5Minutes:
            return (nowMS - 5 * 60_000)...nowMS
        case .last15Minutes:
            return (nowMS - 15 * 60_000)...nowMS
        case .last30Minutes:
            return (nowMS - 30 * 60_000)...nowMS
        case .lastHour:
            return (nowMS - 60 * 60_000)...nowMS
        case .last3Hours:
            return (nowMS - 3 * 3_600_000)...nowMS
        case .last6Hours:
            return (nowMS - 6 * 3_600_000)...nowMS
        case .last12Hours:
            return (nowMS - 12 * 3_600_000)...nowMS
        case .last24Hours:
            return (nowMS - 24 * 3_600_000)...nowMS
        case .today:
            let nowDate = Date(timeIntervalSince1970: Double(nowMS) / 1000)
            let start = Int64((calendar.startOfDay(for: nowDate).timeIntervalSince1970 * 1000).rounded())
            return min(start, nowMS)...nowMS
        case .yesterday:
            let nowDate = Date(timeIntervalSince1970: Double(nowMS) / 1000)
            let todayStart = calendar.startOfDay(for: nowDate)
            let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
            let start = Int64((yesterdayStart.timeIntervalSince1970 * 1000).rounded())
            let end = max(start, Int64((todayStart.timeIntervalSince1970 * 1000).rounded()) - 1)
            return start...end
        case .last7Days:
            return (nowMS - 7 * 86_400_000)...nowMS
        case .custom(let startMS, let endMS):
            return min(startMS, endMS)...max(startMS, endMS)
        }
    }

    /// Shifts the active window backward (`delta < 0`) or forward (`delta > 0`) by its own width,
    /// clamping the upper bound to `nowMS` so forward stepping never sails into empty future time.
    public func shifted(byWindows delta: Int, nowMS: Int64, calendar: Calendar = .autoupdatingCurrent)
        -> TimeRangeFilter
    {
        guard delta != 0, let bounds = resolvedBounds(nowMS: nowMS, calendar: calendar) else { return self }
        let width = max(60_000, bounds.upperBound - bounds.lowerBound)
        let offset = Int64(delta) * width
        var nextEnd = bounds.upperBound + offset
        var nextStart = bounds.lowerBound + offset
        if nextEnd > nowMS {
            nextEnd = nowMS
            nextStart = nextEnd - width
        }
        return .custom(startMS: nextStart, endMS: nextEnd)
    }

    /// Doubles the active duration symmetrically around its center (Grafana "Zoom out 2×"),
    /// clamping the upper bound to `nowMS`.
    public func zoomedOut(nowMS: Int64, calendar: Calendar = .autoupdatingCurrent) -> TimeRangeFilter {
        guard let bounds = resolvedBounds(nowMS: nowMS, calendar: calendar) else { return self }
        let width = max(60_000, bounds.upperBound - bounds.lowerBound)
        let maxWidth: Int64 = 30 * 86_400_000
        let targetWidth = min(maxWidth, width * 2)
        let expand = (targetWidth - width) / 2
        var nextEnd = bounds.upperBound + expand
        var nextStart = bounds.lowerBound - expand
        if nextEnd > nowMS {
            let overflow = nextEnd - nowMS
            nextEnd = nowMS
            nextStart -= overflow
        }
        return .custom(startMS: nextStart, endMS: nextEnd)
    }

    /// Concise badge label for the HUD top bar button.
    public func shortLabel(nowMS: Int64, calendar: Calendar = .autoupdatingCurrent) -> String {
        switch self {
        case .any, .last5Minutes, .last15Minutes, .last30Minutes, .lastHour,
            .last3Hours, .last6Hours, .last12Hours, .last24Hours, .today, .yesterday, .last7Days:
            return presetTitle
        case .custom(let rawStart, let rawEnd):
            return Self.compactSpanLabel(startMS: rawStart, endMS: rawEnd, nowMS: nowMS, calendar: calendar)
        }
    }

    public static func compactSpanLabel(
        startMS rawStart: Int64, endMS rawEnd: Int64, nowMS: Int64, calendar: Calendar = .autoupdatingCurrent
    ) -> String {
        let startMS = min(rawStart, rawEnd)
        let endMS = max(rawStart, rawEnd)
        let start = Date(timeIntervalSince1970: Double(startMS) / 1000)
        let end = Date(timeIntervalSince1970: Double(endMS) / 1000)
        let nowDate = Date(timeIntervalSince1970: Double(nowMS) / 1000)
        let clock = DateFormatter()
        clock.calendar = calendar
        clock.timeZone = calendar.timeZone
        if startMS / 1000 == endMS / 1000 {
            clock.dateFormat = "HH:mm:ss.SSS"
        } else if end.timeIntervalSince(start) < 60 {
            clock.dateFormat = "HH:mm:ss"
        } else {
            clock.dateFormat = "HH:mm"
        }
        let day = DateFormatter()
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        day.dateFormat = "d MMM"
        if calendar.isDate(start, inSameDayAs: end) {
            let times = "\(clock.string(from: start))–\(clock.string(from: end))"
            if calendar.isDate(start, inSameDayAs: nowDate) { return times }
            return "\(day.string(from: start)) · \(times)"
        }
        return
            "\(day.string(from: start)) \(clock.string(from: start)) – \(day.string(from: end)) \(clock.string(from: end))"
    }

    /// Crisp 24-hour industrial ISO timestamp (`2026-12-25 14:21:46`) immune to AM/PM locale quirks.
    public static func formatISO(_ ms: Int64, calendar: Calendar = .autoupdatingCurrent) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = ms.isMultiple(of: 1000) ? "yyyy-MM-dd HH:mm:ss" : "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// Compact human duration (`45s`, `30m`, `1h 30m`, `2d 4h`).
    public static func formatDuration(_ durationMS: Int64) -> String {
        if durationMS > 0, durationMS < 1000 { return "\(durationMS) ms" }
        if durationMS > 0, durationMS < 10_000, !durationMS.isMultiple(of: 1000) {
            return String(format: "%.3fs", Double(durationMS) / 1000)
        }
        let sec = max(0, durationMS / 1000)
        if sec < 60 { return "\(sec)s" }
        if sec < 3600 {
            let m = sec / 60
            let s = sec % 60
            return s == 0 ? "\(m)m" : "\(m)m \(s)s"
        }
        if sec < 86_400 {
            let h = sec / 3600
            let m = (sec % 3600) / 60
            return m == 0 ? "\(h)h" : "\(h)h \(m)m"
        }
        let d = sec / 86_400
        let h = (sec % 86_400) / 3600
        return h == 0 ? "\(d)d" : "\(d)d \(h)h"
    }
}

/// Unified parsed action from the industrial time command bar: either narrow to a duration range
/// (`30m`, `14:00 - 14:30`, `now-1h to now`) or jump directly to an instant (`14:22`, `-15m`).
public enum TimeCommand: Sendable, Equatable {
    case range(TimeRangeFilter)
    case instant(Int64)
}

/// Parses industrial time expressions for both range filtering and exact instant navigation:
/// - Relative ranges: `5m`, `15m`, `30m`, `last 30m`, `last 30 minutes`, `2h`, `7d`, `today`, `yesterday`, `all`
/// - Explicit ranges: `14:00 - 14:30`, `14:00 to 14:45`, `14:00..15:00`, `now-30m to now`, `yesterday 15:00 - 16:00`
/// - Exact instants: `14:30`, `14:30:15`, `2:15pm`, `-45m`, `20m ago`, `yesterday 16:00`, `2026-12-24 10:15`, `now`
public enum TimeInputParser {
    public static func parseCommand(
        _ raw: String, nowMS: Int64, calendar: Calendar = .autoupdatingCurrent
    ) -> TimeCommand? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        // Explicit clear / all time
        if lower == "all" || lower == "any" || lower == "all time" || lower == "any time" {
            return .range(.any)
        }
        if lower == "today" { return .range(.today) }
        if lower == "yesterday" { return .range(.yesterday) }

        // Explicit instant prefix: "@14:22"
        if trimmed.hasPrefix("@") {
            let rest = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            return parse(rest, nowMS: nowMS, calendar: calendar).map { .instant($0) }
        }

        // Explicit range separator: " to ", "..", " – ", " - " (careful not to split ISO dates like "2026-12-25")
        if let (lhs, rhs) = splitRange(trimmed) {
            guard let startMS = parseEndpoint(lhs, nowMS: nowMS, calendar: calendar),
                let endMS = parseEndpoint(rhs, nowMS: nowMS, calendar: calendar)
            else { return nil }
            let lo = min(startMS, endMS)
            var hi = max(startMS, endMS)
            // If user wrote e.g. "yesterday 15:00 - 16:00", rhs resolved to today/yesterday depending on clock;
            // keep rhs on lhs's calendar day when rhs is a bare clock time!
            if isBareClock(rhs.lowercased()),
                let rhsClock = parseClock(rhs.lowercased()),
                let anchored = compose(
                    day: Date(timeIntervalSince1970: Double(startMS) / 1000), clock: rhsClock, calendar: calendar)
            {
                hi = anchored >= startMS ? anchored : anchored + 86_400_000
                return .range(.custom(startMS: startMS, endMS: hi))
            }
            return .range(.custom(startMS: lo, endMS: hi))
        }

        // Relative duration range: "30m", "last 30m", "last 30 minutes", "2h", "past 15m"
        if let durationMS = parseDurationRange(lower) {
            switch durationMS {
            case 5 * 60_000: return .range(.last5Minutes)
            case 15 * 60_000: return .range(.last15Minutes)
            case 30 * 60_000: return .range(.last30Minutes)
            case 3_600_000: return .range(.lastHour)
            case 3 * 3_600_000: return .range(.last3Hours)
            case 6 * 3_600_000: return .range(.last6Hours)
            case 12 * 3_600_000: return .range(.last12Hours)
            case 24 * 3_600_000: return .range(.last24Hours)
            case 7 * 86_400_000: return .range(.last7Days)
            default:
                return .range(.custom(startMS: nowMS - durationMS, endMS: nowMS))
            }
        }

        // Otherwise parse as a single jump instant ("14:22", "-45m", "yesterday 16:00", "now")
        if let instant = parse(trimmed, nowMS: nowMS, calendar: calendar) {
            return .instant(instant)
        }
        return nil
    }

    public static func parse(_ raw: String, nowMS: Int64, calendar: Calendar = .autoupdatingCurrent) -> Int64? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        let nowDate = Date(timeIntervalSince1970: Double(nowMS) / 1000)

        if lower == "now" || lower == "live" { return nowMS }
        if lower == "today" || lower == "start of day" || lower == "start of today" {
            return Int64((calendar.startOfDay(for: nowDate).timeIntervalSince1970 * 1000).rounded())
        }
        if lower == "yesterday" {
            let target = calendar.date(byAdding: .day, value: -1, to: nowDate) ?? nowDate
            return Int64((target.timeIntervalSince1970 * 1000).rounded())
        }

        // Grafana relative syntax: "now-30m", "now - 2h", "now-1d"
        if lower.hasPrefix("now-") || lower.hasPrefix("now -") {
            let afterNow = lower.dropFirst(3).trimmingCharacters(in: .whitespaces)
            if let rel = parseRelative(afterNow, nowMS: nowMS) { return rel }
        }

        // Relative offsets: "-15m", "-2h", "-1d", "30m ago", "2 hours ago", "-90s"
        if let rel = parseRelative(lower, nowMS: nowMS) { return rel }

        // Optional leading day qualifier: "today 14:30", "yesterday 4:15pm"
        if lower.hasPrefix("today ") {
            let rest = String(lower.dropFirst("today ".count)).trimmingCharacters(in: .whitespaces)
            if let clock = parseClock(rest) {
                return compose(day: nowDate, clock: clock, calendar: calendar)
            }
        }
        if lower.hasPrefix("yesterday ") {
            let rest = String(lower.dropFirst("yesterday ".count)).trimmingCharacters(in: .whitespaces)
            if let clock = parseClock(rest),
                let yday = calendar.date(byAdding: .day, value: -1, to: nowDate)
            {
                return compose(day: yday, clock: clock, calendar: calendar)
            }
        }

        // Explicit ISO / date + time formats: "2026-12-24 14:30:00", "2026-12-24 14:30", "2026-12-24"
        let explicitFormats = [
            "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm",
            "yyyy-MM-dd h:mma", "yyyy-MM-dd h:mm a", "yyyy-MM-dd",
            "d MMM HH:mm:ss", "d MMM HH:mm", "MMM d HH:mm:ss", "MMM d HH:mm",
            "d MMM h:mma", "MMM d h:mma", "d MMM h:mm a", "MMM d h:mm a",
            "MM/dd HH:mm", "dd/MM HH:mm",
        ]
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // Omitted seconds and milliseconds must never come from the current clock.
        formatter.defaultDate = calendar.startOfDay(for: nowDate)
        if let dot = trimmed.lastIndex(of: ".") {
            let fraction = trimmed[trimmed.index(after: dot)...]
            guard (1...3).contains(fraction.count), fraction.utf8.allSatisfy({ (48...57).contains($0) })
            else { return nil }
            formatter.dateFormat = trimmed.contains("T") ? "yyyy-MM-dd'T'HH:mm:ss.SSS" : "yyyy-MM-dd HH:mm:ss.SSS"
            return formatter.date(from: trimmed).map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
        }
        for fmt in explicitFormats {
            formatter.dateFormat = fmt
            if let parsed = formatter.date(from: trimmed) {
                return Int64((parsed.timeIntervalSince1970 * 1000).rounded())
            }
        }

        // Bare clock time: "14:30", "14:30:15", "9:05am", "2pm"
        if let clock = parseClock(lower) {
            guard let todayMS = compose(day: nowDate, clock: clock, calendar: calendar) else { return nil }
            // If the typed clock time is in the future today (more than 1m ahead), assume yesterday.
            if todayMS > nowMS + 60_000,
                let yday = calendar.date(byAdding: .day, value: -1, to: nowDate),
                let ydayMS = compose(day: yday, clock: clock, calendar: calendar)
            {
                return ydayMS
            }
            return todayMS
        }
        return nil
    }

    private static func splitRange(_ text: String) -> (String, String)? {
        let separators = [" to ", " -> ", " → ", " – ", " — ", "..", " - ", "–", "—"]
        for sep in separators {
            if let range = text.range(of: sep, options: .caseInsensitive) {
                let lhs = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let rhs = String(text[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !lhs.isEmpty, !rhs.isEmpty { return (lhs, rhs) }
            }
        }
        // Compact clock-to-clock range without spaces: "14:00-14:30"
        if let dash = text.firstIndex(of: "-"), dash != text.startIndex {
            let lhs = String(text[..<dash]).trimmingCharacters(in: .whitespaces)
            let rhs = String(text[text.index(after: dash)...]).trimmingCharacters(in: .whitespaces)
            if isBareClock(lhs.lowercased()), isBareClock(rhs.lowercased()) {
                return (lhs, rhs)
            }
        }
        return nil
    }

    private static func parseEndpoint(_ text: String, nowMS: Int64, calendar: Calendar) -> Int64? {
        parse(text, nowMS: nowMS, calendar: calendar)
    }

    private static func isBareClock(_ lower: String) -> Bool {
        parseClock(lower) != nil
    }

    private static func parseDurationRange(_ lower: String) -> Int64? {
        var text = lower.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("-") || text.hasSuffix(" ago") { return nil }
        for prefix in ["last ", "past "] {
            if text.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        var digits = ""
        var unit = ""
        for ch in text {
            if ch.isNumber && unit.isEmpty {
                digits.append(ch)
            } else if !ch.isWhitespace {
                unit.append(ch)
            }
        }
        guard let amount = Int64(digits), amount > 0 else { return nil }
        let unitMS: Int64
        switch unit {
        case "s", "sec", "secs", "second", "seconds": unitMS = 1_000
        case "m", "min", "mins", "minute", "minutes": unitMS = 60_000
        case "h", "hr", "hrs", "hour", "hours": unitMS = 3_600_000
        case "d", "day", "days": unitMS = 86_400_000
        case "w", "wk", "wks", "week", "weeks": unitMS = 7 * 86_400_000
        default: return nil
        }
        let total = amount * unitMS
        return total <= 90 * 86_400_000 ? total : nil
    }

    private static func parseRelative(_ lower: String, nowMS: Int64) -> Int64? {
        var text = lower
        let hasSign = text.hasPrefix("-")
        let hasAgo = text.hasSuffix(" ago")
        guard hasSign || hasAgo else { return nil }
        if hasSign { text = String(text.dropFirst()) }
        if hasAgo { text = String(text.dropLast(" ago".count)) }
        text = text.trimmingCharacters(in: .whitespaces)
        var digits = ""
        var unit = ""
        for ch in text {
            if ch.isNumber && unit.isEmpty {
                digits.append(ch)
            } else if !ch.isWhitespace {
                unit.append(ch)
            }
        }
        guard let amount = Int64(digits), amount >= 0 else { return nil }
        let unitMS: Int64
        switch unit {
        case "s", "sec", "secs", "second", "seconds": unitMS = 1_000
        case "m", "min", "mins", "minute", "minutes": unitMS = 60_000
        case "h", "hr", "hrs", "hour", "hours": unitMS = 3_600_000
        case "d", "day", "days": unitMS = 86_400_000
        default: return nil
        }
        return nowMS - amount * unitMS
    }

    private static func parseClock(_ text: String) -> (hour: Int, minute: Int, second: Int)? {
        var work = text.trimmingCharacters(in: .whitespaces)
        var meridiem: String?
        if work.hasSuffix("am") {
            meridiem = "am"
            work = String(work.dropLast(2)).trimmingCharacters(in: .whitespaces)
        } else if work.hasSuffix("pm") {
            meridiem = "pm"
            work = String(work.dropLast(2)).trimmingCharacters(in: .whitespaces)
        }
        let parts = work.split(separator: ":")
        guard (1...3).contains(parts.count) else { return nil }
        // Require either a colon or am/pm so plain numbers like "42" don't accidentally parse as times.
        if parts.count == 1 && meridiem == nil { return nil }
        guard var hour = Int(parts[0]) else { return nil }
        let minute = parts.count >= 2 ? Int(parts[1]) : 0
        let second = parts.count == 3 ? Int(parts[2]) : 0
        guard let minute, let second, (0...59).contains(minute), (0...59).contains(second) else { return nil }
        if let meridiem {
            guard (1...12).contains(hour) else { return nil }
            if meridiem == "am" {
                hour = hour == 12 ? 0 : hour
            } else {
                hour = hour == 12 ? 12 : hour + 12
            }
        } else {
            guard (0...23).contains(hour) else { return nil }
        }
        return (hour, minute, second)
    }

    private static func compose(
        day: Date, clock: (hour: Int, minute: Int, second: Int), calendar: Calendar
    ) -> Int64? {
        var comps = calendar.dateComponents([.year, .month, .day], from: day)
        comps.hour = clock.hour
        comps.minute = clock.minute
        comps.second = clock.second
        guard let date = calendar.date(from: comps) else { return nil }
        return Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}

public enum HUDLayoutMode: String, Sendable, CaseIterable {
    case split, transcript, screen
    public var title: String {
        switch self {
        case .split: "Split"
        case .transcript: "Transcript"
        case .screen: "Screen"
        }
    }
}

public enum HUDMeetingVisualSource: String, Sendable, CaseIterable {
    case both, myScreen, callWindow
    public var title: String {
        switch self {
        case .both: "Both"
        case .myScreen: "My Screen"
        case .callWindow: "Call Window"
        }
    }
}

/// One distinct captured screen frame that occurred during a meeting, shown in Visual Moments.
public struct MeetingVisualMoment: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let timeMS: Int64
    public let appName: String
    public let title: String
    public let bundleID: String
    public let isSlideKeyframe: Bool
    public let slideChangeScore: Double
    public init(
        id: Int64, timeMS: Int64, appName: String, title: String, bundleID: String = "",
        isSlideKeyframe: Bool = false, slideChangeScore: Double = 0
    ) {
        self.id = id
        self.timeMS = timeMS
        self.appName = appName
        self.title = title
        self.bundleID = bundleID
        self.isSlideKeyframe = isSlideKeyframe
        self.slideChangeScore = slideChangeScore
    }
}

/// The sync sample that starts the GOP of a frame. `frameID` keys `media/thumbs.db`.
public struct SyncRef: Sendable, Equatable {
    public let frameID: Int64
    public let index: Int
    public let ptsNS: Int64
    public init(frameID: Int64, index: Int, ptsNS: Int64) {
        self.frameID = frameID
        self.index = index
        self.ptsNS = ptsNS
    }
}

public struct MediaRef: Sendable, Equatable {
    public let chunkID: Int64
    public let file: URL
    public let isMovie: Bool
    public let frameIndex: Int
    public let ptsNS: Int64?
    public let sync: SyncRef?
    /// False while the writer still owns the chunk. The tail may not be readable yet.
    public let sealed: Bool

    public init(
        chunkID: Int64, file: URL, isMovie: Bool, frameIndex: Int, ptsNS: Int64? = nil, sync: SyncRef? = nil,
        sealed: Bool = true
    ) {
        self.chunkID = chunkID
        self.file = file
        self.isMovie = isMovie
        self.frameIndex = frameIndex
        self.ptsNS = ptsNS
        self.sync = sync
        self.sealed = sealed
    }

    var syncPoint: HEVCDecoder.SyncPoint? {
        guard let sync, sync.index <= frameIndex, sync.ptsNS >= 0 else { return nil }
        return HEVCDecoder.SyncPoint(index: sync.index, ptsNS: sync.ptsNS)
    }
}

/// One captured frame with everything the scrubber needs, so a scrub tick never reads the database.
public struct Moment: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let timeMS: Int64
    public let segmentID: Int64
    public let media: MediaRef?
    public init(id: Int64, timeMS: Int64, segmentID: Int64 = 0, media: MediaRef? = nil) {
        self.id = id
        self.timeMS = timeMS
        self.segmentID = segmentID
        self.media = media
    }
}

public enum FrameFidelity: Sendable, Equatable {
    /// A different frame (the preceding sync thumbnail). Always drawn dimmed, never with boxes.
    case approximate
    /// The requested frame at reduced resolution.
    case preview
    /// The requested frame at capture resolution.
    case exact
}

public struct FrameDisplay: Sendable {
    public enum Note: Sendable, Equatable { case seeking, recording, unavailable }
    public let frameID: Int64
    public let image: CGImage?
    public let fidelity: FrameFidelity
    public let note: Note?
    public init(frameID: Int64, image: CGImage?, fidelity: FrameFidelity, note: Note? = nil) {
        self.frameID = frameID
        self.image = image
        self.fidelity = fidelity
        self.note = note
    }
}

public struct FrameText: Sendable, Equatable {
    public let source: TextSource
    public let body: String
    public let lines: [LineBox]
    /// Word locations for the paused viewer only, keyed by the line's UTF-8 start.
    var wordRects: [UInt32: [CGRect]] = [:]
    /// A skipped frame may borrow a neighbor's overlay. Never publish it as this frame's text.
    var isBorrowed = false
    public init(source: TextSource, body: String, lines: [LineBox] = []) {
        self.source = source
        self.body = body
        self.lines = lines
    }

    public func text(of line: LineBox) -> String? {
        body.utf8Slice(Int(line.start)..<(Int(line.start) + Int(line.length)))
    }
}

public struct FrameContext: Sendable, Equatable {
    public let frameID: Int64
    public let timeMS: Int64
    public let appName, bundleID, title, url, filePath: String
    public let pixelWidth, pixelHeight: Int
    public let texts: [FrameText]

    public init(
        frameID: Int64, timeMS: Int64, appName: String = "", bundleID: String = "", title: String = "",
        url: String = "", filePath: String = "", pixelWidth: Int = 0, pixelHeight: Int = 0, texts: [FrameText] = []
    ) {
        self.frameID = frameID
        self.timeMS = timeMS
        self.appName = appName
        self.bundleID = bundleID
        self.title = title
        self.url = url
        self.filePath = filePath
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.texts = texts
    }

    public func text(_ source: TextSource) -> FrameText? { texts.first { $0.source == source && !$0.body.isEmpty } }

    /// Merges Vision Latin lines with non-overlapping Hebrew/mixed lines from `paddleOCRHe`
    /// into a single reading-order `FrameText` so partial Hebrew overlays (e.g. a WhatsApp
    /// toast on an English app) never erase the rest of the page's selectable boxes or text.
    public var geometry: FrameText? {
        let vision = texts.first { $0.source == .visionOCR && !$0.lines.isEmpty }
        let hebrew = texts.first { $0.source == .paddleOCRHe && !$0.lines.isEmpty }
        guard let vision, let hebrew else { return hebrew ?? vision }
        return Self.mergeBilingualGeometry(vision: vision, hebrew: hebrew)
    }

    /// Clean merged OCR text combining Vision English/Latin with genuine Hebrew lines from
    /// `paddleOCRHe` (falling back gracefully when only one OCR source exists).
    public var mergedOCRText: FrameText? {
        if let geom = geometry { return geom }
        let vision = text(.visionOCR)
        let hebrew = text(.paddleOCRHe)
        guard let vision, let hebrew else { return hebrew ?? vision }
        let heLines = hebrew.body.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { Self.containsHebrew($0) }
        let visionLines = vision.body.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let allHeLines = hebrew.body.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // If Hebrew has zero Hebrew letters AND Vision has substantially more lines, Vision owns the page.
        if heLines.isEmpty {
            return visionLines.count > allHeLines.count * 2 ? vision : hebrew
        }
        // If Hebrew dominates (e.g. WhatsApp/Telegram), keep full Hebrew text.
        if heLines.count >= max(3, visionLines.count / 2) { return hebrew }
        let combined = (visionLines + heLines).joined(separator: "\n")
        return FrameText(source: .paddleOCRHe, body: combined)
    }

    private static func mergeBilingualGeometry(vision: FrameText, hebrew: FrameText) -> FrameText {
        struct Entry {
            let text: String
            let rect: CGRect
            let isHebrew: Bool
            var words: [CGRect]?
        }
        func rect(of box: LineBox) -> CGRect {
            CGRect(
                x: Double(box.minX) / 65535.0, y: Double(box.minY) / 65535.0,
                width: max(0, Double(box.maxX) - Double(box.minX)) / 65535.0,
                height: max(0, Double(box.maxY) - Double(box.minY)) / 65535.0)
        }
        func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
            let inter = a.intersection(b)
            guard !inter.isNull, !inter.isEmpty else { return false }
            let minArea = min(a.width * a.height, b.width * b.height)
            guard minArea > 0 else { return false }
            return (inter.width * inter.height) / minArea >= 0.35
        }

        let heEntries: [Entry] = hebrew.lines.compactMap { box in
            guard let t = hebrew.text(of: box)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else {
                return nil
            }
            let hasHe = Self.containsHebrew(t)
            return Entry(text: t, rect: rect(of: box), isHebrew: hasHe)
        }
        let visEntries: [Entry] = vision.lines.compactMap { box in
            guard let t = vision.text(of: box)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else {
                return nil
            }
            return Entry(text: t, rect: rect(of: box), isHebrew: false, words: vision.wordRects[box.start])
        }

        // Keep genuine Hebrew lines from Rivok (winning over garbled Vision boxes at the same spot),
        // plus all Vision lines not covered by a Hebrew line, plus any Rivok non-Hebrew lines in areas
        // Vision didn't cover at all (e.g. mixed-script chat lines).
        let realHe = heEntries.filter(\.isHebrew)
        var merged: [Entry] = realHe
        for v in visEntries {
            if realHe.contains(where: { overlaps($0.rect, v.rect) }) { continue }
            merged.append(v)
        }
        for h in heEntries where !h.isHebrew {
            // Only keep non-Hebrew Rivok fragments if they are substantive (>= 3 alnum chars) and
            // completely uncovered by Vision (avoids noisy 2-char artifacts like "C o 7" or "2w").
            let alnum = h.text.unicodeScalars.count(where: {
                $0.properties.isAlphabetic || CharacterSet.decimalDigits.contains($0)
            })
            guard alnum >= 3 else { continue }
            if merged.contains(where: { overlaps($0.rect, h.rect) }) { continue }
            merged.append(h)
        }

        merged.sort { a, b in
            if abs(a.rect.minY - b.rect.minY) > 0.008 { return a.rect.minY < b.rect.minY }
            return a.rect.minX < b.rect.minX
        }
        var body = ""
        var boxes: [LineBox] = []
        var offset: UInt32 = 0
        var words: [UInt32: [CGRect]] = [:]
        for item in merged {
            if !boxes.isEmpty {
                body.append("\n")
                offset += 1
            }
            let len = UInt32(item.text.utf8.count)
            if let locations = item.words { words[offset] = locations }
            boxes.append(
                LineBox(
                    start: offset, length: len,
                    minX: item.rect.minX, minY: item.rect.minY,
                    maxX: item.rect.maxX, maxY: item.rect.maxY))
            body.append(item.text)
            offset += len
        }
        let source: TextSource = realHe.isEmpty ? .visionOCR : .paddleOCRHe
        var result = FrameText(source: source, body: body, lines: boxes)
        result.wordRects = words
        result.isBorrowed = vision.isBorrowed || hebrew.isBorrowed
        return result
    }

    private static func containsHebrew(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x0590...0x05FF).contains($0.value) }
    }
}

public struct HUDResult: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case screen(frameID: Int64)
        case meeting(meetingID: Int64, chunkID: Int64?)
    }
    public let id: String
    public let kind: Kind
    public let appName: String
    public let bundleID: String
    public let title: String
    public let timeMS: Int64
    public let snippet: String
    /// UTF-16 ranges of `snippet` to emphasize.
    public let emphasis: [Range<Int>]
    public let badge: String
    public let durationMS: Int64?
    public let participantCount: Int

    public init(
        id: String, kind: Kind, appName: String, bundleID: String = "", title: String = "", timeMS: Int64,
        snippet: String = "", emphasis: [Range<Int>] = [], badge: String = "", durationMS: Int64? = nil,
        participantCount: Int = 0
    ) {
        self.id = id
        self.kind = kind
        self.appName = appName
        self.bundleID = bundleID
        self.title = title
        self.timeMS = timeMS
        self.snippet = snippet
        self.emphasis = emphasis
        self.badge = badge
        self.durationMS = durationMS
        self.participantCount = participantCount
    }
}

public struct SearchRequest: Sendable, Equatable {
    /// Selected screen text can look like an @person command or a local link.
    /// Search every occurrence, including repeated mentions in the same meeting.
    var fromSelection = false
    public var query: String
    public var mode: SearchMode
    public var source: SourceFilter
    public var language: LanguageFilter
    public var timeRange: ClosedRange<Int64>?
    public init(
        query: String, mode: SearchMode = .substring, source: SourceFilter = .all, language: LanguageFilter = .all,
        timeRange: ClosedRange<Int64>? = nil
    ) {
        self.query = query
        self.mode = mode
        self.source = source
        self.language = language
        self.timeRange = timeRange
    }
}

public struct SearchPage: Sendable {
    public var results: [HUDResult]
    public var nextCursor: String?
    public var deadlineReached: Bool
    public init(results: [HUDResult] = [], nextCursor: String? = nil, deadlineReached: Bool = false) {
        self.results = results
        self.nextCursor = nextCursor
        self.deadlineReached = deadlineReached
    }
}

public struct TimelineSegment: Sendable, Equatable {
    public let id: Int64
    public let startMS, endMS: Int64
    public let bundleID, appName: String
    public init(id: Int64, startMS: Int64, endMS: Int64, bundleID: String, appName: String) {
        self.id = id
        self.startMS = startMS
        self.endMS = endMS
        self.bundleID = bundleID
        self.appName = appName
    }
}

public struct TimelineGap: Sendable, Equatable {
    static let screenRemoval = "screens_deleted"
    static let removedLabel = "Screens deleted"
    var screensRemoved: Bool { reason == Self.screenRemoval }
    var displayReason: String { screensRemoved ? Self.removedLabel : reason.replacingOccurrences(of: "_", with: " ") }
    public let startMS: Int64
    /// Nil while the gap is still open.
    public let endMS: Int64?
    public let pipeline, reason: String
    public init(startMS: Int64, endMS: Int64?, pipeline: String = "all", reason: String) {
        self.startMS = startMS
        self.endMS = endMS
        self.pipeline = pipeline
        self.reason = reason
    }
}

public struct TimelineMeeting: Sendable, Equatable {
    public let id: Int64
    public let startMS: Int64
    public let endMS: Int64?
    public let title: String
    public init(id: Int64, startMS: Int64, endMS: Int64?, title: String) {
        self.id = id
        self.startMS = startMS
        self.endMS = endMS
        self.title = title
    }
}

public struct TimelineData: Sendable, Equatable {
    /// The loaded window. Rows outside it are not in memory.
    public var range: ClosedRange<Int64>
    /// First and last captured instant of the whole archive.
    public var bounds: ClosedRange<Int64>?
    public var segments: [TimelineSegment]
    public var gaps: [TimelineGap]
    public var meetings: [TimelineMeeting]
    public init(
        range: ClosedRange<Int64>, bounds: ClosedRange<Int64>? = nil, segments: [TimelineSegment] = [],
        gaps: [TimelineGap] = [], meetings: [TimelineMeeting] = []
    ) {
        self.range = range
        self.bounds = bounds
        self.segments = segments
        self.gaps = gaps
        self.meetings = meetings
    }

    public func gap(at timeMS: Int64, nowMS: Int64) -> TimelineGap? {
        gaps.first { $0.startMS <= timeMS && timeMS < ($0.endMS ?? nowMS) }
    }

    public func meeting(at timeMS: Int64, nowMS: Int64) -> TimelineMeeting? {
        meetings.first { $0.startMS <= timeMS && timeMS <= ($0.endMS ?? nowMS) }
    }
}

public struct AudioTrack: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let channel: String
    /// Nil once retention removed the file.
    public let file: URL?
    public let startMS, endMS: Int64
    public init(id: Int64, channel: String, file: URL?, startMS: Int64, endMS: Int64) {
        self.id = id
        self.channel = channel
        self.file = file
        self.startMS = startMS
        self.endMS = endMS
    }
}

/// One packed `word_timings_blob` record. Times are relative to the transcript chunk.
public struct WordTiming: Sendable, Equatable {
    public let utf8Start, utf8Length: Int
    public let startMS, endMS: Int64
    public init(utf8Start: Int, utf8Length: Int, startMS: Int64, endMS: Int64) {
        self.utf8Start = utf8Start
        self.utf8Length = utf8Length
        self.startMS = startMS
        self.endMS = endMS
    }
    public var utf8Range: Range<Int> { utf8Start..<(utf8Start + utf8Length) }
}

public struct TranscriptChunk: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let audioSegmentID: Int64?
    public let audioOffsetMS: Int64
    public let startMS, endMS: Int64
    public let channel, speaker, language, engine, text: String
    public let words: [WordTiming]

    public init(
        id: Int64, audioSegmentID: Int64?, audioOffsetMS: Int64 = 0, startMS: Int64, endMS: Int64,
        channel: String, speaker: String = "", language: String, engine: String = "", text: String,
        words: [WordTiming] = []
    ) {
        self.id = id
        self.audioSegmentID = audioSegmentID
        self.audioOffsetMS = audioOffsetMS
        self.startMS = startMS
        self.endMS = endMS
        self.channel = channel
        self.speaker = speaker
        self.language = language
        self.engine = engine
        self.text = text
        self.words = words
    }

    /// Hebrew and mixed Hebrew chunks lay out right to left. Unknown languages follow the first strong character.
    public var direction: TextDirection {
        switch language {
        case "he", "he-en": .rightToLeft
        case "en": .leftToRight
        default: TextDirection.paragraph(text)
        }
    }
    public var channelBadge: String {
        if channel == "mic" {
            return speaker.isEmpty || speaker == "me" ? "Me" : speaker
        }
        return speaker.isEmpty || speaker == "remote" ? "System" : speaker
    }
    public var languageBadge: String {
        ["he": "HE", "en": "EN", "he-en": "HE·EN"][language] ?? language.uppercased()
    }
    public var engineBadge: String {
        [
            "whisperkit_ivrit_turbo": "ivrit-ai turbo", "whisperkit_en_turbo": "whisper turbo",
            "speech_analyzer": "Apple Speech",
        ][engine] ?? engine
    }
}

public struct MeetingDetail: Sendable, Equatable, Identifiable {
    struct LinkTarget {
        let timeMS: Int64
        let chunk: Int?
        let word: WordRef?
        let clamped: Bool
    }

    /// Time and identity are independent. Preserve the exact instant inside a turn, even
    /// when its first aligned word starts later or two channels overlap.
    func linkTarget(offsetMS: Int64?, chunkID: Int64?, isoTimeMS: Int64?) -> LinkTarget? {
        let exact = chunkID.flatMap { id in chunks.firstIndex { $0.id == id } }
        if chunkID != nil, exact == nil { return nil }
        let requested: Int64
        if let offsetMS {
            let sum = startMS.addingReportingOverflow(offsetMS)
            requested = sum.overflow ? .max : sum.partialValue
        } else {
            requested = isoTimeMS ?? exact.map { chunks[$0].startMS } ?? startMS
        }
        let timeMS = max(startMS, min(endMS, requested))
        if let exact, timeMS < chunks[exact].startMS || timeMS > chunks[exact].endMS { return nil }
        let chunk =
            exact
            ?? chunks.indices.filter {
                chunks[$0].startMS <= timeMS && timeMS < chunks[$0].endMS
            }.max { chunks[$0].startMS < chunks[$1].startMS }
        let word = chunk.flatMap { index -> WordRef? in
            let turn = chunks[index]
            let local = timeMS - turn.startMS
            return turn.words.lastIndex(where: { $0.startMS <= local && local < $0.endMS })
                .map { WordRef(chunk: index, word: $0) }
        }
        return LinkTarget(timeMS: timeMS, chunk: chunk, word: word, clamped: timeMS != requested)
    }

    public let id: Int64
    public let title: String
    public let startMS, endMS: Int64
    public let languageMode: MeetingLanguageMode
    public let sourceBundleID: String
    public let tracks: [AudioTrack]
    public let chunks: [TranscriptChunk]
    public let participants: [String]
    public let visualMoments: [MeetingVisualMoment]
    public let callWindowMoments: [MeetingVisualMoment]
    public let brief: MeetingBriefRecord?
    public let transcriptRevision: Int64
    public init(
        id: Int64, title: String, startMS: Int64, endMS: Int64, languageMode: MeetingLanguageMode = .auto,
        sourceBundleID: String = "", tracks: [AudioTrack] = [], chunks: [TranscriptChunk] = [],
        participants: [String] = [], visualMoments: [MeetingVisualMoment] = [],
        callWindowMoments: [MeetingVisualMoment] = [], brief: MeetingBriefRecord? = nil, transcriptRevision: Int64 = 0
    ) {
        self.id = id
        self.title = title
        self.startMS = startMS
        self.endMS = endMS
        self.languageMode = languageMode
        self.sourceBundleID = sourceBundleID
        self.tracks = tracks
        self.chunks = chunks
        self.participants = participants
        self.visualMoments = visualMoments
        self.callWindowMoments = callWindowMoments
        self.brief = brief
        self.transcriptRevision = transcriptRevision
    }

    /// Slide / screen-share transitions detected in the background call window stream.
    public var slideMoments: [MeetingVisualMoment] {
        let keyframes = callWindowMoments.filter(\.isSlideKeyframe)
        return keyframes.isEmpty ? callWindowMoments : keyframes
    }
}
