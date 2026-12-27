import Foundation

/// Single source of truth for normalizing macOS application bundle identifiers and classifying
/// meeting apps, browsers, motion-media apps, and default bilingual Hebrew/English apps.
public enum KnownApps {
    /// Dedicated desktop conferencing apps (excluding general web browsers).
    public static let dedicatedMeetingBundles: [String] = [
        "us.zoom.xos",
        "com.microsoft.teams2",
        "com.microsoft.teams",
        "com.tinyspeck.slackmacgap",
        "com.apple.FaceTime",
    ]

    /// Browser bundle prefixes that may host browser-based meetings (e.g. Google Meet, Teams Web).
    public static let browserBundlePrefixes: [String] = [
        "com.google.chrome",
        "company.thebrowser.",
        "com.apple.safari",
        "com.brave.browser",
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
        "app.zen-browser.",
        "com.vivaldi.",
        "com.operasoftware.",
    ]

    /// Default messaging apps where Hebrew + English ("Hebrish") OCR runs automatically.
    public static let defaultHebrewBundles: [String] = [
        "net.whatsapp.WhatsApp",
        "ru.keepcoder.Telegram",
        "com.tinyspeck.slackmacgap",
    ]

    /// Transient macOS authentication, lock-screen, and notification overlay agents
    /// (e.g. Touch ID / Keychain prompts) excluded from default `activity_summary` totals
    /// so lingering auth sheets do not dominate foreground app time.
    public static let systemAuthOverlayBundles: [String] = [
        "com.apple.LocalAuthentication.UIAgent",
        "com.apple.SecurityAgent",
        "com.apple.loginwindow",
        "com.apple.ScreenSaver.Engine",
        "com.apple.UserNotificationCenter",
    ]

    /// Returns a canonical bundle key so Electron helper sub-processes and classic/new app variants
    /// normalize cleanly (e.g. `com.microsoft.teams2` -> `com.microsoft.teams`).
    public static func canonicalBundle(_ bundleID: String) -> String {
        let lower = bundleID.lowercased()
        if lower.hasPrefix("us.zoom.") { return "us.zoom.xos" }
        if lower.hasPrefix("com.microsoft.teams") { return "com.microsoft.teams" }
        if lower.hasPrefix("com.tinyspeck.slack") { return "com.tinyspeck.slackmacgap" }
        if lower.hasPrefix("com.apple.facetime") { return "com.apple.facetime" }
        if lower.hasPrefix("net.whatsapp.") { return "net.whatsapp.whatsapp" }
        if lower.hasPrefix("ru.keepcoder.telegram") { return "ru.keepcoder.telegram" }
        if lower.hasPrefix("com.google.chrome") { return "com.google.chrome" }
        if lower.hasPrefix("company.thebrowser.") { return "company.thebrowser.browser" }
        if lower.hasPrefix("com.apple.safari") { return "com.apple.safari" }
        if lower.hasPrefix("com.brave.browser") { return "com.brave.browser" }
        if lower.hasPrefix("com.microsoft.edgemac") { return "com.microsoft.edgemac" }
        if lower.hasPrefix("org.mozilla.firefox") { return "org.mozilla.firefox" }
        return lower
    }

    public static func isBrowser(_ bundleID: String) -> Bool {
        let lower = bundleID.lowercased()
        return browserBundlePrefixes.contains { lower.hasPrefix($0) }
    }

    public static func isDedicatedMeetingApp(_ bundleID: String) -> Bool {
        let lower = bundleID.lowercased()
        return lower.hasPrefix("us.zoom.") || lower.hasPrefix("com.microsoft.teams")
            || lower.hasPrefix("com.tinyspeck.slack") || lower.hasPrefix("com.apple.facetime")
    }

    public static func isSupportedCallApp(_ bundleID: String) -> Bool {
        isDedicatedMeetingApp(bundleID) || isBrowser(bundleID)
    }

    /// Friendly display name for a recorded meeting's source application.
    public static func meetingDisplayName(for bundleID: String) -> String {
        let lower = bundleID.lowercased()
        if lower.hasPrefix("us.zoom.") { return "Zoom" }
        if lower.hasPrefix("com.tinyspeck.slack") { return "Slack" }
        if lower.hasPrefix("com.microsoft.teams") { return "Teams" }
        if lower.hasPrefix("com.apple.facetime") { return "FaceTime" }
        if lower.hasPrefix("net.whatsapp.") { return "WhatsApp" }
        if isBrowser(lower) { return "Google Meet" }
        return "Meeting"
    }
}
