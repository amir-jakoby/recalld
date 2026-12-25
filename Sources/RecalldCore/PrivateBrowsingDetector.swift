import Foundation

/// Identifies private / incognito browser windows across common macOS browsers
/// (Dia, Chrome, Safari, Arc, Brave, Edge, Firefox, Zen, Comet, Opera, Vivaldi, Orion, etc.)
/// using both window titles and native Accessibility chrome labels (never webpage body content).
public enum PrivateBrowsingDetector: Sendable {
    /// Lowercase bundle ID prefixes for macOS browsers whose private/incognito windows should be detected.
    public static let knownBrowserBundlePrefixes: [String] = [
        "company.thebrowser.dia",
        "company.thebrowser.browser",
        "company.thebrowser.",
        "com.google.chrome",
        "com.apple.safari",
        "com.brave.browser",
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
        "org.mozilla.nightly",
        "app.zen-browser.",
        "ai.perplexity.comet",
        "com.operasoftware.opera",
        "com.vivaldi.vivaldi",
        "com.kagi.kagimacos",
        "org.chromium.chromium",
        "com.duckduckgo.macos.browser",
        "com.openai.atlas",
    ]

    public static func isKnownBrowser(bundleID: String) -> Bool {
        let lower = bundleID.lowercased()
        guard !lower.isEmpty else { return false }
        return knownBrowserBundlePrefixes.contains { lower.hasPrefix($0) }
    }

    private static let exactPrivateTitles: Set<String> = [
        "incognito",
        "inprivate",
        "private",
        "private browsing",
        "private window",
        "incognito window",
        "new incognito tab",
        "new incognito window",
        "new private tab",
        "new private window",
        "new inprivate tab",
        "new inprivate window",
        "you've gone incognito",
        "גלישה פרטית",
        "חלון גלישה בסתר",
        "גלישה בסתר",
    ]

    private static let privateTitleSuffixes: [String] = [
        "- incognito",
        "— incognito",
        "– incognito",
        "(incognito)",
        "[incognito]",
        "- inprivate",
        "— inprivate",
        "– inprivate",
        "(inprivate)",
        "[inprivate]",
        "- private",
        "— private",
        "– private",
        "(private)",
        "[private]",
        "- private browsing",
        "— private browsing",
        "– private browsing",
        "(private browsing)",
        "[private browsing]",
        "- private window",
        "— private window",
        "– private window",
        "(private window)",
        "- גלישה פרטית",
        "— גלישה פרטית",
        "– גלישה פרטית",
        "(גלישה פרטית)",
        "- גלישה בסתר",
        "— גלישה בסתר",
        "(גלישה בסתר)",
    ]

    private static let privateTitlePrefixes: [String] = [
        "private browsing —",
        "private browsing –",
        "private browsing -",
        "incognito —",
        "incognito –",
        "incognito -",
        "inprivate —",
        "inprivate –",
        "inprivate -",
        "גלישה פרטית —",
        "גלישה פרטית -",
    ]

    /// Fast, title-only check used by `SCContentFilter`, `CGWindowList`, and `CaptureExclusions`.
    /// Scoped strictly to known browsers and chrome-delimited markers so normal pages or non-browser
    /// apps mentioning the word "incognito" are never falsely excluded.
    public static func isPrivateWindowTitle(bundleID: String, title: String) -> Bool {
        guard isKnownBrowser(bundleID: bundleID) else { return false }
        let normalized = normalize(title)
        guard !normalized.isEmpty else { return false }
        if exactPrivateTitles.contains(normalized) { return true }
        if privateTitleSuffixes.contains(where: { normalized.hasSuffix($0) }) { return true }
        if privateTitlePrefixes.contains(where: { normalized.hasPrefix($0) }) { return true }
        // Browser-branded titles like "Page - Google Chrome - Incognito" or "Page — Mozilla Firefox (Private Browsing)"
        if normalized.contains(" (private browsing)") || normalized.contains(" — private browsing")
            || normalized.contains(" - private browsing") || normalized.contains(" [inprivate]")
            || normalized.contains(" (incognito)") || normalized.contains(" - incognito")
            || normalized.contains(" — incognito")
        {
            return true
        }
        return false
    }

    private static let ignoredActionPrefixes: [String] = [
        "new ",
        "open ",
        "create ",
        "switch to ",
        "close ",
        "exit ",
        "leave ",
    ]

    private static let exactChromeBadges: Set<String> = [
        "incognito",
        "inprivate",
        "private",
        "private browsing",
        "incognito mode",
        "incognito window",
        "private window",
        "inprivate window",
        "גלישה פרטית",
        "גלישה בסתר",
    ]

    private static let chromeBadgePrefixes: [String] = [
        "incognito (",
        "incognito ",
        "inprivate (",
        "inprivate ",
        "private browsing",
        "גלישה פרטית",
    ]

    /// Evaluates a native Accessibility chrome element (outside `AXWebArea` and `AXMenuBar`) on a
    /// known browser window. Catches Dia, Arc, Safari, Chrome, Brave, and Edge even when the active
    /// tab title omits any "Incognito" or "Private" text.
    public static func isPrivateChromeElement(
        role: String,
        identifier: String = "",
        title: String = "",
        description: String = "",
        help: String = "",
        value: String = ""
    ) -> Bool {
        let lowerID = identifier.lowercased()
        if !lowerID.isEmpty,
            !lowerID.contains("newincognito"), !lowerID.contains("new_incognito"), !lowerID.contains("new-incognito"),
            !lowerID.contains("newprivate"), !lowerID.contains("new_private"), !lowerID.contains("new-private")
        {
            if lowerID.contains("incognito") || lowerID.contains("inprivate")
                || lowerID.contains("privatebrowsing") || lowerID.contains("private_browsing")
                || lowerID.contains("private-browsing") || lowerID == "privatebadge" || lowerID == "private_badge"
            {
                return true
            }
        }

        // For AXWindow itself, reuse the strict window-title check on title/description.
        if role == "AXWindow" {
            for candidate in [title, description] where !candidate.isEmpty {
                let norm = normalize(candidate)
                if exactPrivateTitles.contains(norm)
                    || privateTitleSuffixes.contains(where: { norm.hasSuffix($0) })
                    || privateTitlePrefixes.contains(where: { norm.hasPrefix($0) })
                    || norm.contains("private browsing") || norm.contains("(incognito)") || norm.contains("[inprivate]")
                {
                    return true
                }
            }
            return false
        }

        let candidates =
            role == "AXStaticText"
            ? [title, description, help, value]
            : [title, description, help]

        for raw in candidates {
            let norm = normalize(raw)
            guard !norm.isEmpty else { continue }
            if ignoredActionPrefixes.contains(where: { norm.hasPrefix($0) }) { continue }
            if exactChromeBadges.contains(norm) { return true }
            if chromeBadgePrefixes.contains(where: { norm.hasPrefix($0) }) { return true }
            // Dia/Chrome profile indicator descriptions such as "You're browsing in Incognito" or "Incognito profile".
            if norm.contains("in incognito") || norm.contains("incognito window") || norm.contains("incognito profile")
                || norm.contains("private browsing") || norm.contains("inprivate browsing")
                || norm.contains("browsing privately")
            {
                return true
            }
        }
        return false
    }

    private static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .lowercased()
    }
}
