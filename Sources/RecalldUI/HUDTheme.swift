import AppKit
import SwiftUI
import Synchronization

/// What kind of app a moment came from. Colors the timeline and the dots of the result list.
enum AppCategory: CaseIterable, Sendable {
    case developer, browser, conversation, document, other

    /// Lowercase bundle ID prefixes, so helpers and beta builds land with their app.
    private static let prefixes: [(AppCategory, [String])] = [
        (
            .developer,
            [
                "com.apple.terminal", "com.apple.dt.", "com.mitchellh.ghostty", "com.googlecode.iterm2",
                "net.kovidgoyal.kitty", "org.alacritty", "dev.warp.", "com.microsoft.vscode", "com.vscodium",
                "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf", "dev.zed.", "com.jetbrains.",
                "com.sublimetext.", "com.google.android.studio", "org.vim.", "com.github.",
            ]
        ),
        (
            .browser,
            [
                "com.apple.safari", "com.google.chrome", "company.thebrowser.", "org.mozilla.", "org.chromium.",
                "com.microsoft.edgemac", "com.brave.browser", "com.operasoftware.", "com.vivaldi.", "app.zen-browser.",
                "com.duckduckgo.", "com.kagi.",
            ]
        ),
        (
            .conversation,
            [
                "us.zoom.", "com.tinyspeck.slackmacgap", "net.whatsapp.", "com.microsoft.teams",
                "ru.keepcoder.telegram",
                "org.telegram.", "com.apple.mobilesms", "com.apple.facetime", "com.hnc.discord", "com.cisco.webex",
                "org.whispersystems.",
            ]
        ),
        (
            .document,
            [
                "com.apple.mail", "com.apple.notes", "com.apple.iwork.", "com.apple.preview", "com.apple.textedit",
                "com.apple.ical", "com.apple.reminders", "com.microsoft.word", "com.microsoft.excel",
                "com.microsoft.powerpoint", "com.microsoft.outlook", "notion.id", "md.obsidian", "com.linear",
                "com.superhuman.", "com.readdle.", "net.shinyfrog.bear",
            ]
        ),
    ]

    init(bundle: String) {
        let id = bundle.lowercased()
        self = Self.prefixes.first { $0.1.contains { id.hasPrefix($0) } }?.0 ?? .other
    }
}

/// The visual tokens of the HUD, the menu and the windows. Two layers: Liquid Glass for the
/// chassis and floating controls, near-opaque cards for anything that is read.
@MainActor
enum HUDTheme {
    // MARK: Accessibility

    struct DisplayOptions: Equatable, Sendable {
        var reduceMotion = false
        var highContrast = false
        var reduceTransparency = false
    }

    /// Fixed settings for tests and snapshots. Nil follows System Settings.
    static var overrides: DisplayOptions? {
        get { fixedOptions.withLock { $0 } }
        set { fixedOptions.withLock { $0 = newValue } }
    }
    /// Behind a lock because AppKit and SwiftUI may resolve a dynamic color on any thread.
    nonisolated private static let fixedOptions = Mutex<DisplayOptions?>(nil)

    static var reduceMotion: Bool {
        overrides?.reduceMotion ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
    nonisolated static var highContrast: Bool {
        fixedOptions.withLock { $0?.highContrast } ?? NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }
    static var reduceTransparency: Bool {
        overrides?.reduceTransparency ?? NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }
    /// Glass bends what is behind it, which works against both settings.
    static var solidSurfaces: Bool { reduceTransparency || highContrast }

    /// The HUD follows the system between its dark and its light studio look. Dark is the
    /// answer whenever the system does not say.
    static var appearance: NSAppearance? {
        let light =
            NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua
        return appearance(dark: !light, highContrast: highContrast)
    }

    static func appearance(dark: Bool, highContrast: Bool) -> NSAppearance? {
        switch (dark, highContrast) {
        case (true, false): NSAppearance(named: .darkAqua)
        case (true, true): NSAppearance(named: .accessibilityHighContrastDarkAqua)
        case (false, false): NSAppearance(named: .aqua)
        case (false, true): NSAppearance(named: .accessibilityHighContrastAqua)
        }
    }

    nonisolated static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    // MARK: Colors

    static func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    /// One token, resolved against the appearance it is drawn in. The strong variants answer
    /// Increase Contrast, so no view has to be rebuilt for it. They follow the setting and not
    /// the name of the appearance: `NSAppearance(named:)` hands back plain Aqua for the
    /// high-contrast names.
    private static func token(
        dark: NSColor, light: NSColor, strongDark: NSColor? = nil, strongLight: NSColor? = nil
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            switch (isDark(appearance), highContrast) {
            case (true, false): dark
            case (true, true): strongDark ?? dark
            case (false, false): light
            case (false, true): strongLight ?? light
            }
        }
    }

    private static func white(_ alpha: CGFloat) -> NSColor { NSColor(white: 1, alpha: alpha) }
    private static func black(_ alpha: CGFloat) -> NSColor { NSColor(white: 0, alpha: alpha) }

    // Surfaces, from the glass outward — calibrated industrial graphite.
    /// Over the glass of the chassis. Keeps labels legible on any wallpaper.
    static let shellWash = token(dark: rgb(0x0E1013, 0.84), light: rgb(0xF5F5F7, 0.84))
    static let shellSolid = token(dark: rgb(0x0E1013), light: rgb(0xF5F5F7))
    static let canvas = token(
        dark: rgb(0x13161B, 0.96), light: rgb(0xFAFAFC, 0.96), strongDark: rgb(0x13161B), strongLight: rgb(0xFFFFFF))
    static let elevated = token(dark: rgb(0x181B21), light: rgb(0xFFFFFF))
    static let inset = token(
        dark: rgb(0x0E1013, 0.94), light: rgb(0xEFEFF3, 0.94), strongDark: rgb(0x000000), strongLight: rgb(0xEFEFF3))
    /// The fill of the active thumb and of controls that lift off an inset well.
    static let raised = token(
        dark: rgb(0x232730), light: rgb(0xFFFFFF), strongDark: rgb(0x363B46), strongLight: rgb(0xFFFFFF))
    /// Behind grouped forms, whose own cards are a faint tint: white under them in light.
    static let pane = token(dark: rgb(0x13161B), light: rgb(0xFFFFFF))
    /// Beside the panes of Settings, one step off the window.
    static let sidebar = token(dark: rgb(0x111317), light: rgb(0xEBECF1))
    /// The face of a quiet button on a card.
    static let button = token(
        dark: rgb(0x232730), light: rgb(0xECEDF2), strongDark: rgb(0x363B46), strongLight: rgb(0xE0E2E8))
    /// Inside floating glass: a palette or a tooltip over a screenshot.
    static let floating = token(
        dark: rgb(0x181B21, 0.96), light: rgb(0xFFFFFF, 0.96), strongDark: rgb(0x181B21), strongLight: rgb(0xFFFFFF))
    /// Subtle row hover and selected rail fills.
    static let rowHover = token(
        dark: white(0.035), light: black(0.035), strongDark: white(0.10), strongLight: black(0.10))
    static let rowSelected = token(
        dark: rgb(0x1B2230), light: rgb(0xE8EEF9), strongDark: rgb(0x1F2B42), strongLight: rgb(0xDCE6FA))

    static let hairline = token(
        dark: white(0.08), light: black(0.09), strongDark: white(0.24), strongLight: black(0.24))
    /// Light surfaces keep a white sheen under Increase Contrast too: a dark one would double
    /// the hairline just outside it.
    static let specularTop = token(dark: white(0.12), light: white(0.85), strongDark: white(0.24))
    static let specularBottom = token(dark: white(0.02), light: white(0), strongDark: white(0.24))
    /// The lower lip of a keycap.
    static let keycapEdge = token(
        dark: white(0.16), light: black(0.16), strongDark: white(0.4), strongLight: black(0.4))

    static let primaryText = token(
        dark: rgb(0xF2F4F8), light: rgb(0x111317), strongDark: rgb(0xFFFFFF), strongLight: rgb(0x000000))
    static let secondaryText = token(
        dark: rgb(0x98A1B0), light: rgb(0x565F6D), strongDark: rgb(0xD6D9E0), strongLight: rgb(0x2E3138))
    static let tertiaryText = token(
        dark: rgb(0x667080), light: rgb(0x868E9C), strongDark: rgb(0xB4B9C4), strongLight: rgb(0x474D58))

    // The one accent, and the colors that carry meaning.
    static let accent = token(dark: rgb(0x4F8CFF), light: rgb(0x2563EB), strongDark: rgb(0x7DAAFF))
    static let accentWash = token(
        dark: rgb(0x4F8CFF, 0.13), light: rgb(0x2563EB, 0.08), strongDark: rgb(0x4F8CFF, 0.34),
        strongLight: rgb(0x2563EB, 0.20))
    static let onAccent = rgb(0xFFFFFF)
    /// A cobalt that carries white text at AA contrast. The dark accent is too bright for that.
    static let accentFill = token(
        dark: rgb(0x2F6FEB), light: rgb(0x2563EB), strongDark: rgb(0x1D4ED8), strongLight: rgb(0x1D4ED8))
    /// A query hit inside running text.
    static let match = token(dark: rgb(0xFFD166), light: rgb(0xB45309), strongLight: rgb(0x7C3A06))
    static let matchWash = token(dark: rgb(0xFFC440, 0.26), light: rgb(0xFFC440, 0.38))
    static let success = token(dark: rgb(0x34D399), light: rgb(0x047857), strongLight: rgb(0x065F46))
    static let warning = token(dark: rgb(0xFBBF24), light: rgb(0xB45309), strongLight: rgb(0x7C3A06))
    static let danger = token(dark: rgb(0xF87171), light: rgb(0xDC2626), strongLight: rgb(0x991B1B))
    static let me = token(dark: rgb(0x34D399), light: rgb(0x059669), strongLight: rgb(0x065F46))
    static let system = accent
    static let meeting = token(dark: rgb(0xE58585), light: rgb(0xC24B4B), strongLight: rgb(0x991B1B))

    // Line boxes sit on captured pixels, which are dark or white whatever the HUD looks like.
    static let highlight = rgb(0xFFC440)
    static let highlightEdge = rgb(0xFFD166)
    static let activeLine = rgb(0x38BDF8)

    /// The knob of the playhead: crisp system blue over dark and light.
    static let playhead = token(dark: rgb(0x4F8CFF), light: rgb(0x2563EB))
    static let playheadGlow = rgb(0x4F8CFF)
    /// The bed of the segment lane. Opaque, because a trace of white over a dark well picks up a
    /// color cast when it is composited.
    static let lane = token(
        dark: rgb(0x0E1013), light: rgb(0xECEEF2), strongDark: rgb(0x0E1013), strongLight: rgb(0xE0E2E8))
    static let timelineBlock = token(
        dark: rgb(0x20242C), light: rgb(0xDFE3EC), strongDark: rgb(0x282D37), strongLight: rgb(0xCED5E3))
    static let timelineBlockQuiet = token(
        dark: rgb(0x161920), light: rgb(0xE9ECF2), strongDark: rgb(0x1E222B), strongLight: rgb(0xDCE1EB))
    static let timelineBlockActive = token(
        dark: rgb(0x282E3A), light: rgb(0xD2DAE9), strongDark: rgb(0x323A4A), strongLight: rgb(0xC0CCE2))
    static let timelineBorder = token(
        dark: white(0.09), light: black(0.11), strongDark: white(0.28), strongLight: black(0.32))
    static let waveformMe = token(
        dark: rgb(0xD5DBE6), light: rgb(0x252B36), strongDark: rgb(0xFFFFFF), strongLight: rgb(0x000000))
    static let waveformSystem = token(
        dark: rgb(0x6C7689), light: rgb(0x8C95A6), strongDark: rgb(0xAAB2C2), strongLight: rgb(0x525A69))
    static let hatch = token(dark: white(0.06), light: black(0.07), strongDark: white(0.3), strongLight: black(0.3))
    static let tickMinor = token(
        dark: white(0.10), light: black(0.11), strongDark: white(0.35), strongLight: black(0.35))
    static let tickMajor = token(
        dark: white(0.22), light: black(0.24), strongDark: white(0.65), strongLight: black(0.65))

    static func color(_ category: AppCategory) -> NSColor {
        switch category {
        case .developer: developer
        case .browser: browser
        case .conversation: conversation
        case .document: document
        case .other: other
        }
    }
    private static let developer = token(dark: rgb(0x6B7FD7), light: rgb(0x5567C9))
    private static let browser = token(dark: rgb(0x3FA7A3), light: rgb(0x2B8F8B))
    private static let conversation = token(dark: rgb(0xD97373), light: rgb(0xC75B5B))
    private static let document = token(dark: rgb(0xC99A5B), light: rgb(0xA97B3C))
    private static let other = token(dark: rgb(0x6B7280), light: rgb(0x8E95A2))

    private static var categories: [String: AppCategory] = [:]

    /// Remembered per bundle: the strip asks for hundreds of these on every display refresh.
    static func color(forBundle bundle: String) -> NSColor {
        if let known = categories[bundle] { return color(known) }
        let category = AppCategory(bundle: bundle)
        categories[bundle] = category
        return color(category)
    }

    /// Crisp monochrome SF Symbol representing an app or meeting in the left rail and header.
    static func appSymbol(forBundle bundle: String, isMeeting: Bool = false) -> String {
        if isMeeting { return "video" }
        let lower = bundle.lowercased()
        if lower.hasPrefix("us.zoom.") || lower.hasPrefix("com.apple.facetime") { return "video" }
        if lower.contains("terminal") || lower.contains("iterm") || lower.contains("ghostty")
            || lower.contains("kitty") || lower.contains("warp") || lower.contains("herdr")
        {
            return "terminal"
        }
        switch AppCategory(bundle: bundle) {
        case .developer: return "chevron.left.forwardslash.chevron.right"
        case .browser: return "globe"
        case .conversation: return "bubble.left"
        case .document: return "doc.text"
        case .other: return "macwindow"
        }
    }

    // MARK: Metrics

    static let shellRadius: CGFloat = 22
    static let shellMargin: CGFloat = 10
    /// Concentric with the chassis: 22 minus the 10 point margin.
    static let cardRadius: CGFloat = shellRadius - shellMargin

    // MARK: Type

    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        .systemFont(ofSize: size, weight: weight)
    }

    static func digits(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        .monospacedDigitSystemFont(ofSize: size, weight: weight)
    }

    static func mono(_ size: CGFloat, _ weight: NSFont.Weight = .medium) -> NSFont {
        .monospacedSystemFont(ofSize: size, weight: weight)
    }

    /// Wraps a run of unknown direction in a Unicode isolate, so a Hebrew title cannot reorder
    /// the timestamps and separators beside it.
    static func isolate(_ text: String) -> String { text.isEmpty ? "" : "\u{2068}" + text + "\u{2069}" }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
    private static let shortClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
    private static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "EEE d MMM"
        return formatter
    }()

    static func time(_ ms: Int64) -> String { clock.string(from: Date(timeIntervalSince1970: Double(ms) / 1000)) }
    static func shortTime(_ ms: Int64) -> String {
        shortClock.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// Date section header for the left rail: e.g. `("Today", "Thu 24 Dec")`, `("Yesterday", "Wed 23 Dec")`.
    static func dateGroupHeader(_ ms: Int64, now: Date = .now) -> (title: String, detail: String) {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let cal = Calendar.autoupdatingCurrent
        let formatted = day.string(from: date)
        if cal.isDate(date, inSameDayAs: now) { return ("Today", formatted) }
        if let yesterday = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(date, inSameDayAs: yesterday) {
            return ("Yesterday", formatted)
        }
        return (formatted, "")
    }

    static func meetingTimeRange(startMS: Int64, endMS: Int64) -> String {
        let start = Date(timeIntervalSince1970: Double(startMS) / 1000)
        let end = Date(timeIntervalSince1970: Double(endMS) / 1000)
        return "\(day.string(from: start)), \(shortClock.string(from: start)) to \(shortClock.string(from: end))"
    }

    /// Compact enough to fit beside both selection controls. Keep seconds on
    /// short cuts where the minute-only filter chip would show identical ends.
    static func selectionSpan(_ range: ClosedRange<Int64>) -> String {
        let start = Date(timeIntervalSince1970: Double(range.lowerBound) / 1000)
        let end = Date(timeIntervalSince1970: Double(range.upperBound) / 1000)
        if range.lowerBound / 1000 != range.upperBound / 1000,
            Calendar.autoupdatingCurrent.isDate(start, inSameDayAs: end)
        {
            return "\(clock.string(from: start)) – \(clock.string(from: end))"
        }
        return TimeRangeFilter.compactSpanLabel(
            startMS: range.lowerBound, endMS: range.upperBound, nowMS: range.upperBound)
    }

    /// Today's moments show only a clock. Older ones lead with the day.
    static func stamp(_ ms: Int64, now: Date = .now) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        if Calendar.autoupdatingCurrent.isDate(date, inSameDayAs: now) { return clock.string(from: date) }
        return day.string(from: date) + " · " + clock.string(from: date)
    }

    static func duration(_ ms: Int64) -> String {
        let seconds = Int(max(0, ms / 1000))
        return seconds >= 3600
            ? String(format: "%ld:%02ld:%02ld", seconds / 3600, seconds % 3600 / 60, seconds % 60)
            : String(format: "%ld:%02ld", seconds / 60, seconds % 60)
    }

    // MARK: Drawing

    /// A rounded rectangle with the continuous corners of the system's own shapes.
    static func squircle(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
        Path(roundedRect: rect, cornerRadius: min(radius, rect.width / 2, rect.height / 2), style: .continuous).cgPath
    }

    /// Fills a rounded shape and draws its one-point rim, brighter along the top edge. For
    /// flipped views, where the top is the smaller y.
    static func drawSurface(
        _ rect: CGRect, radius: CGFloat, fill: NSColor, rim: NSColor = hairline, lit: Bool = false,
        light: NSColor = specularTop, in context: CGContext
    ) {
        guard rect.width > 1, rect.height > 1 else { return }
        context.addPath(squircle(rect, radius))
        context.setFillColor(fill.cgColor)
        context.fillPath()
        let edge = squircle(rect.insetBy(dx: 0.5, dy: 0.5), radius - 0.5)
        context.setLineWidth(1)
        context.addPath(edge)
        context.setStrokeColor(rim.cgColor)
        context.strokePath()
        // Increase Contrast wants an unbroken rim, and a sheen would fade its top.
        guard lit, !highContrast else { return }
        let shine = light.cgColor
        let colors = [shine, shine.copy(alpha: 0) ?? shine] as CFArray
        guard let gradient = CGGradient(colorsSpace: nil, colors: colors, locations: [0, 1]) else { return }
        context.saveGState()
        context.addPath(edge)
        context.replacePathWithStrokedPath()
        context.clip()
        context.drawLinearGradient(
            gradient, start: CGPoint(x: 0, y: rect.minY), end: CGPoint(x: 0, y: rect.minY + min(rect.height, 10)),
            options: [])
        context.restoreGState()
    }
}
