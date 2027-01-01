import AppKit
import ApplicationServices
import EventKit
import Foundation
import RecalldCore
import RecalldMedia

public struct CalendarAttendee: Sendable, Equatable {
    public let name: String
    public let email: String?

    public init(name: String, email: String? = nil) {
        self.name = name
        self.email = email
    }
}

/// Live metadata observed from an active meeting app (even while it sits in the background on
/// another display or Space) and/or macOS's local Calendar store.
public struct MeetingContextSnapshot: Sendable, Equatable {
    public let title: String?
    public let activeSpeaker: String?
    public let calendarUID: String?
    public let calendarAttendees: [String]
    /// Structured calendar attendees including local EventKit `mailto:` email addresses when present.
    public let calendarAttendeeDetails: [CalendarAttendee]
    /// Remote participant names observed directly in the meeting app UI (e.g. Zoom gallery tiles).
    public let participants: [String]
    /// True when the meeting app's live call window is still open even if mic input briefly paused.
    public let callWindowOpen: Bool

    public init(
        title: String? = nil, activeSpeaker: String? = nil, calendarUID: String? = nil,
        calendarAttendees: [String] = [], calendarAttendeeDetails: [CalendarAttendee] = [],
        participants: [String] = [], callWindowOpen: Bool = false
    ) {
        self.title = title
        self.activeSpeaker = activeSpeaker
        self.calendarUID = calendarUID
        self.calendarAttendees = calendarAttendees.isEmpty ? calendarAttendeeDetails.map(\.name) : calendarAttendees
        self.calendarAttendeeDetails =
            calendarAttendeeDetails.isEmpty
            ? calendarAttendees.map { CalendarAttendee(name: $0, email: nil) } : calendarAttendeeDetails
        self.participants = participants
        self.callWindowOpen = callWindowOpen
    }
}

public protocol MeetingContextObserving: Sendable {
    func observe(pid: pid_t, bundle: String, at nowMS: Int64) async -> MeetingContextSnapshot?
    func observe(pid: pid_t, bundle: String, at nowMS: Int64, pinnedCalendarUID: String?) async
        -> MeetingContextSnapshot?
}

extension MeetingContextObserving {
    public func observe(pid: pid_t, bundle: String, at nowMS: Int64, pinnedCalendarUID: String?) async
        -> MeetingContextSnapshot?
    {
        await observe(pid: pid, bundle: bundle, at: nowMS)
    }
}

public struct NoMeetingContextObserver: MeetingContextObserving {
    public init() {}
    public func observe(pid: pid_t, bundle: String, at nowMS: Int64) async -> MeetingContextSnapshot? { nil }
}

/// Queries a running call app directly by PID via macOS Accessibility (works even when the user
/// switches windows, apps, displays, or Spaces) and optionally enriches from macOS's local
/// EventKit Calendar without ever prompting for Calendar permission.
public final class MacMeetingContextObserver: MeetingContextObserving, Sendable {
    private let queue = DispatchQueue(label: "recalld.meeting.context", qos: .utility)

    public init() {}

    public func observe(pid: pid_t, bundle: String, at nowMS: Int64) async -> MeetingContextSnapshot? {
        await observe(pid: pid, bundle: bundle, at: nowMS, pinnedCalendarUID: nil)
    }

    public func observe(pid: pid_t, bundle: String, at nowMS: Int64, pinnedCalendarUID: String?) async
        -> MeetingContextSnapshot?
    {
        guard !Task.isCancelled else { return nil }
        return await withCheckedContinuation { continuation in
            queue.async {
                let calendar = Self.readLocalCalendar(at: nowMS, pinnedUID: pinnedCalendarUID)
                let ax: (title: String?, speaker: String?, participants: [String], inCall: Bool) =
                    if pid > 0, AXIsProcessTrusted(), Self.isSupportedCallApp(bundle) {
                        Self.readCallAppAX(pid: pid, bundle: bundle)
                    } else {
                        (nil, nil, [], false)
                    }
                let title = Self.preferredTitle(calendar: calendar?.title, ax: ax.title)
                if title == nil, ax.speaker == nil, ax.participants.isEmpty, calendar == nil, !ax.inCall {
                    continuation.resume(returning: nil)
                } else {
                    let details = calendar?.attendees ?? []
                    continuation.resume(
                        returning: MeetingContextSnapshot(
                            title: title, activeSpeaker: ax.speaker, calendarUID: calendar?.uid,
                            calendarAttendees: details.map(\.name), calendarAttendeeDetails: details,
                            participants: ax.participants, callWindowOpen: ax.inCall))
                }
            }
        }
    }

    /// Maps Electron/Chromium audio helper bundles (e.g. `com.tinyspeck.slackmacgap.helper`,
    /// `com.google.Chrome.helper.renderer`) back to their main GUI application bundle so AX and
    /// ScreenCaptureKit can inspect the visible/occluded call window.
    public static func canonicalAppBundle(for bundle: String) -> String {
        let lower = bundle.lowercased()
        if lower.hasPrefix("us.zoom.") { return "us.zoom.xos" }
        if lower.hasPrefix("com.tinyspeck.slackmacgap") { return "com.tinyspeck.slackmacgap" }
        if lower.hasPrefix("com.microsoft.teams2") { return "com.microsoft.teams2" }
        if lower.hasPrefix("com.microsoft.teams") { return "com.microsoft.teams" }
        if lower.hasPrefix("com.apple.facetime") { return "com.apple.FaceTime" }
        for prefix in browserAppBundles where lower.hasPrefix(prefix.lowercased()) {
            return prefix
        }
        return bundle
    }

    private static let browserAppBundles: [String] = [
        "com.google.Chrome",
        "company.thebrowser.dia",
        "company.thebrowser.Browser",
        "com.apple.Safari",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "app.zen-browser.zen",
        "org.mozilla.firefox",
        "com.vivaldi.Vivaldi",
        "org.chromium.Chromium",
    ]

    public static func isSupportedBrowser(_ bundle: String) -> Bool {
        let lower = bundle.lowercased()
        return browserAppBundles.contains { lower.hasPrefix($0.lowercased()) }
    }

    public static func isSupportedCallApp(_ bundle: String) -> Bool {
        let lower = bundle.lowercased()
        return lower.hasPrefix("us.zoom.")
            || lower.hasPrefix("com.microsoft.teams")
            || lower.hasPrefix("com.tinyspeck.slackmacgap")
            || lower.hasPrefix("com.apple.facetime")
            || isSupportedBrowser(bundle)
    }

    /// Resolves the main GUI application PID when Core Audio reports an Electron/Chromium helper PID.
    static func windowOwnerPID(pid: pid_t, bundle: String) -> pid_t {
        let canonical = canonicalAppBundle(for: bundle)
        if canonical.caseInsensitiveCompare(bundle) != .orderedSame,
            let main = NSRunningApplication.runningApplications(withBundleIdentifier: canonical).first
        {
            return main.processIdentifier
        }
        return pid
    }

    static func preferredTitle(calendar: String?, ax: String?) -> String? {
        if let calendar = cleaned(calendar), !calendar.isEmpty { return calendar }
        if let ax = cleaned(ax), !isIgnoredTitle(ax) { return cleanMeetingTitle(ax) }
        return nil
    }

    /// Strips trailing browser suffixes (e.g. `"Daily - Google Meet - Dia"` -> `"Daily - Google Meet"`).
    static func cleanMeetingTitle(_ raw: String) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes = [
            " - Google Chrome", " — Google Chrome", " - Dia", " — Dia", " - Arc", " — Arc",
            " - Safari", " — Safari", " - Brave", " — Brave", " - Microsoft Edge", " — Microsoft Edge",
            " - Firefox", " — Firefox", " - Zen Browser",
        ]
        for suffix in suffixes where result.hasSuffix(suffix) {
            result = String(result.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }

    static func isIgnoredTitle(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if genericTitles.contains(lower) { return true }
        let transientPhrases = [
            "you have left", "you have ended", "this meeting has been ended",
            "the host has ended", "leaving meeting", "meeting ended",
            "here's a recap of your meeting", "recap of your meeting",
            "waiting for the host", "reconnecting", "connecting...",
        ]
        return transientPhrases.contains { lower.contains($0) }
    }

    private static let genericTitles: Set<String> = [
        "zoom", "zoom workplace", "zoom meeting", "zoom cloud meetings", "microsoft teams", "slack",
        "google chrome", "dia", "arc", "safari", "brave", "firefox", "facetime",
    ]

    /// Fast non-blocking check for whether a call app currently has a live meeting window open.
    static func hasOpenCallWindow(pid: pid_t, bundle: String) -> Bool {
        guard pid > 0, AXIsProcessTrusted(), isSupportedCallApp(bundle) else { return false }
        let ownerPID = windowOwnerPID(pid: pid, bundle: bundle)
        let canonical = canonicalAppBundle(for: bundle)
        let app = AXUIElementCreateApplication(ownerPID)
        guard AXUIElementSetMessagingTimeout(app, 0.04) == .success else { return false }
        var rawWindows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &rawWindows) == .success,
            let windows = rawWindows as? [AXUIElement]
        else { return false }
        for window in windows.prefix(8) {
            if let title = copyString(window, kAXTitleAttribute),
                looksLikeMeetingWindow(title: title, bundle: canonical)
            {
                return true
            }
        }
        return false
    }

    // MARK: - Background AX inspection (by PID, independent of frontmost screen/app)

    private static func readCallAppAX(
        pid: pid_t, bundle: String
    ) -> (title: String?, speaker: String?, participants: [String], inCall: Bool) {
        let ownerPID = windowOwnerPID(pid: pid, bundle: bundle)
        let canonical = canonicalAppBundle(for: bundle)
        let app = AXUIElementCreateApplication(ownerPID)
        guard AXUIElementSetMessagingTimeout(app, 0.06) == .success else { return (nil, nil, [], false) }

        var rawWindows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &rawWindows) == .success,
            let windows = rawWindows as? [AXUIElement], !windows.isEmpty
        else { return (nil, nil, [], false) }

        var bestTitle: String?
        var detectedSpeaker: String?
        var participants: [String] = []
        var seenParticipants: Set<String> = []
        var inCall = false
        var visited = 0
        let maxNodes = 160
        let deadline = DispatchTime.now().uptimeNanoseconds + 60_000_000  // strict 60 ms cap
        let localUserLower = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        for window in windows.prefix(8) {
            if DispatchTime.now().uptimeNanoseconds >= deadline || visited >= maxNodes { break }
            _ = AXUIElementSetMessagingTimeout(window, 0.03)
            let title = copyString(window, kAXTitleAttribute)
            let windowLooksLikeCall = title.map { Self.looksLikeMeetingWindow(title: $0, bundle: canonical) } ?? false
            if windowLooksLikeCall { inCall = true }
            if let title, bestTitle == nil, !isIgnoredTitle(title), !title.isEmpty,
                (!isSupportedBrowser(canonical) || windowLooksLikeCall)
            {
                bestTitle = cleanMeetingTitle(title)
            }
            if detectedSpeaker == nil || windowLooksLikeCall {
                let scan = inspectMeetingWindow(
                    root: window, bundle: canonical, needTitle: windowLooksLikeCall && bestTitle == nil,
                    collectParticipants: windowLooksLikeCall, localUserLower: localUserLower,
                    visited: &visited, maxNodes: maxNodes, deadline: deadline)
                if detectedSpeaker == nil, let speaker = scan.speaker {
                    detectedSpeaker = speaker
                    inCall = true
                }
                if bestTitle == nil, let topic = scan.title {
                    bestTitle = topic
                }
                for name in scan.participants where seenParticipants.insert(name.lowercased()).inserted {
                    participants.append(name)
                }
            }
        }
        return (bestTitle, detectedSpeaker, participants, inCall)
    }

    /// Whether `looksLikeMeetingWindow(title:bundle:)` has any accepting branch for `bundle`.
    /// Derived directly from the matcher so unsupported dedicated apps (e.g. Webex/Spark) never
    /// force futile general background SCK scans.
    public static func hasGeneralMeetingTitleMatcher(for bundle: String) -> Bool {
        let canonical = canonicalAppBundle(for: bundle).lowercased()
        return canonical == "us.zoom.xos"
            || canonical == "com.tinyspeck.slackmacgap"
            || canonical.hasPrefix("com.microsoft.teams")
            || canonical == "com.apple.facetime"
            || isSupportedBrowser(canonical)
    }

    public static func looksLikeMeetingWindow(title: String, bundle: String) -> Bool {
        let lower = title.lowercased()
        if isIgnoredTitle(title) && !genericTitles.contains(lower) { return false }
        let canonical = canonicalAppBundle(for: bundle).lowercased()
        if canonical == "us.zoom.xos" {
            return lower.contains("zoom meeting") || lower.contains("zoom webinar")
                || lower.contains("zoom floating") || lower.contains("meeting")
        }
        if canonical == "com.tinyspeck.slackmacgap" { return lower.contains("huddle") }
        if canonical.hasPrefix("com.microsoft.teams") {
            return lower.contains("meeting") || lower.contains("call")
        }
        if canonical == "com.apple.facetime" { return !lower.isEmpty && lower != "facetime" }
        if isSupportedBrowser(canonical) {
            return lower.contains("google meet") || lower.contains("meet - ") || lower.contains("meet.google.com")
                || lower.contains("zoom meeting") || lower.contains("microsoft teams") || lower.contains("huddle")
        }
        return false
    }

    private static func inspectMeetingWindow(
        root: AXUIElement, bundle: String, needTitle: Bool, collectParticipants: Bool,
        localUserLower: String, visited: inout Int, maxNodes: Int, deadline: UInt64
    ) -> (title: String?, speaker: String?, participants: [String]) {
        var queue: [(element: AXUIElement, depth: Int)] = [(root, 0)]
        var head = 0
        var foundTitle: String?
        var foundSpeaker: String?
        var participants: [String] = []
        var previousPlainButtonDesc: String?
        while head < queue.count, visited < maxNodes, DispatchTime.now().uptimeNanoseconds < deadline {
            let (node, depth) = queue[head]
            head += 1
            visited += 1
            if depth > 6 { continue }
            _ = AXUIElementSetMessagingTimeout(node, 0.015)

            let role = copyString(node, kAXRoleAttribute)
            let desc = copyString(node, kAXDescriptionAttribute)
            let titleAttr = copyString(node, kAXTitleAttribute)
            let helpAttr = copyString(node, kAXHelpAttribute)

            if foundSpeaker == nil {
                for text in [copyString(node, kAXValueAttribute), titleAttr, desc, helpAttr].compactMap({ $0 }) {
                    if let speaker = parseActiveSpeaker(from: text, bundle: bundle, localUserLower: localUserLower) {
                        foundSpeaker = speaker
                        break
                    }
                }
            }
            if collectParticipants && bundle == "us.zoom.xos" && role == "AXTabGroup",
                let desc, let participant = parseZoomGalleryParticipant(from: desc, localUserLower: localUserLower)
            {
                participants.append(participant)
            }
            if needTitle && foundTitle == nil && bundle == "us.zoom.xos" && role == "AXButton" {
                if let desc, let topic = parseZoomMeetingTopic(from: desc) {
                    foundTitle = topic
                } else if let prev = previousPlainButtonDesc,
                    Self.isZoomTopicAnchorButton(title: titleAttr, description: desc)
                {
                    foundTitle = prev
                }
                if let desc, (titleAttr ?? "").isEmpty, (helpAttr ?? "").isEmpty,
                    Self.looksLikeZoomTopicCandidate(desc)
                {
                    previousPlainButtonDesc = desc.trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    previousPlainButtonDesc = nil
                }
            }
            if depth < 6 {
                var rawChildren: CFTypeRef?
                if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &rawChildren) == .success,
                    let children = rawChildren as? [AXUIElement]
                {
                    for child in children.prefix(32) {
                        queue.append((child, depth + 1))
                    }
                }
            }
        }
        return (foundTitle, foundSpeaker, participants)
    }

    private static func isZoomTopicAnchorButton(title: String?, description: String?) -> Bool {
        let t = (title ?? "").lowercased()
        let d = (description ?? "").lowercased()
        return t == "start ai notes" || d.contains("open notes pop-up") || d.contains("open zoom ai pop-up")
    }

    private static func looksLikeZoomTopicCandidate(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2, text.count <= 120 else { return false }
        let lower = text.lowercased()
        guard !isIgnoredTitle(text) else { return false }
        let controlPrefixes = [
            "mute", "unmute", "audio", "video", "stop video", "start video", "leave", "end",
            "open ", "view ", "share", "react", "participants", "more ", "host ", "my notes",
        ]
        if controlPrefixes.contains(where: { lower.hasPrefix($0) }) { return false }
        return text.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) })
    }

    /// Parses Zoom Workplace 6.x gallery `AXTabGroup` descriptions such as:
    /// `"Alex Rivera, Computer audio unmuted, Video on"` or `"Sam Chen, Computer audio muted, Video off"`.
    /// Rejects bots/notetakers (including mixed Cyrillic/Latin homoglyphs), conference rooms,
    /// generic placeholders, and the local user.
    public static func parseZoomGalleryParticipant(from raw: String, localUserLower: String = "") -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 4, text.count <= 180 else { return nil }
        let parts = text.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 2 else { return nil }
        let tail = parts.dropFirst().joined(separator: ", ").lowercased()
        guard tail.contains("audio") || tail.contains("video") || tail.contains("muted") else { return nil }
        let first = parts[0]
        let firstLower = first.lowercased()
        if firstLower.contains("(me)") || firstLower.contains("(you)") { return nil }
        guard let name = normalizeSpeakerName(first, localUserLower: localUserLower) else { return nil }
        return name
    }

    /// Zoom Workplace 6.x puts `"Zoom Meeting"` on the window title and exposes the real topic
    /// (e.g. `"Jordan Lee's Zoom Meeting"` or `"Daily"`) on its meeting-info button.
    public static func parseZoomMeetingTopic(from raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 4, text.count <= 120 else { return nil }
        let lower = text.lowercased()
        guard !genericTitles.contains(lower) else { return nil }
        if lower.hasSuffix("zoom meeting") || lower.hasSuffix("zoom webinar") {
            return text
        }
        return nil
    }

    /// Extracts a remote participant name from Zoom / Teams / Slack AX labels such as:
    /// - `"Talking: Daniel Cohen"`
    /// - `"Speaking: Noa Levi"`
    /// - `"Daniel Cohen is talking"`
    /// - `"Daniel Cohen, active speaker, unmuted"`
    /// - `"Daniel Cohen, Computer audio unmuted, talking"` (Zoom Workplace 6.x AXTabGroup)
    public static func parseActiveSpeaker(
        from raw: String, bundle: String = "us.zoom.xos", localUserLower: String = ""
    ) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 160 else { return nil }
        let lower = text.lowercased()

        // Pattern 1: "Talking: <Name>" / "Speaking: <Name>" / "Active Speaker: <Name>"
        for prefix in ["talking:", "speaking:", "active speaker:"] {
            if lower.hasPrefix(prefix) {
                let name = String(text.dropFirst(prefix.count))
                return normalizeSpeakerName(name, localUserLower: localUserLower)
            }
        }

        // Pattern 2: "<Name> is talking" / "<Name> is speaking"
        for suffix in [" is talking", " is speaking"] {
            if lower.hasSuffix(suffix) {
                let name = String(text.dropLast(suffix.count))
                return normalizeSpeakerName(name, localUserLower: localUserLower)
            }
        }

        // Pattern 3: Zoom / Teams gallery tile AXDescription containing speaking status token
        let parts = text.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        if parts.count >= 2 {
            // Substrings also accept "inactive speaker", "not currently speaking"
            // and menu actions such as "show active speaker".
            let isSpeaking = parts.dropFirst().contains { token in
                switch token.lowercased() {
                case "talking", "speaking", "currently speaking", "is currently speaking", "active speaker",
                    "is active speaker", "is the active speaker":
                    true
                default: false
                }
            }
            if isSpeaking, let first = parts.first {
                // Skip the local user's own tile when explicitly tagged "(Me)" or "(You)".
                let firstLower = first.lowercased()
                if firstLower.contains("(me)") || firstLower.contains("(you)") { return nil }
                let stripped = first.replacingOccurrences(
                    of: #"\s*\(.*?\)\s*"#, with: " ", options: .regularExpression)
                return normalizeSpeakerName(stripped, localUserLower: localUserLower)
            }
        }

        return nil
    }

    static func normalizeSpeakerName(_ raw: String, localUserLower: String = "") -> String? {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip common Zoom role/status suffixes: "(Host)", "(Co-host)", "(Guest)", "(Me)", ", muted"
        if let comma = name.firstIndex(of: ",") { name = String(name[..<comma]) }
        let beforeRoleStripLower = name.lowercased()
        if beforeRoleStripLower.contains("(me)") || beforeRoleStripLower.contains("(you)") { return nil }
        name = name.replacingOccurrences(
            of: #"\s*\((?i:host|co-host|guest|me|you|muted|unmuted)\)\s*"#, with: "", options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count >= 2, name.count <= 60 else { return nil }
        let lower = name.lowercased()
        if ignoredSpeakerLabels.contains(lower) { return nil }
        let owners = localUserLower.isEmpty ? [] : [localUserLower]
        guard SpeakerIdentitySanitizer.classify(name, ownerNames: owners) == .human else { return nil }
        return name
    }

    private static let ignoredSpeakerLabels: Set<String> = [
        "you", "me", "host", "co-host", "mute", "unmute", "stop video", "start video",
        "participants", "share", "share screen", "chat", "record", "leave", "end",
        "more", "reactions", "security", "view", "speaker", "gallery", "zoom", "zoom meeting",
        "talking", "speaking", "active speaker", "unknown", "none", "connecting",
    ]

    private static func copyString(_ element: AXUIElement, _ attribute: String) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success else { return nil }
        return raw as? String
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    // MARK: - Local EventKit Calendar (strictly read-only, never prompts)

    private struct CalendarMatch {
        let uid: String
        let title: String
        let attendees: [CalendarAttendee]
    }

    static func email(from participantURL: URL) -> String? {
        guard participantURL.scheme?.lowercased() == "mailto" else { return nil }
        let raw =
            participantURL.absoluteString.dropFirst("mailto:".count)
            .split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
        let trimmed = (raw.removingPercentEncoding ?? raw)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.contains("@"), !trimmed.contains(where: \.isWhitespace) else { return nil }
        return trimmed
    }

    private static func readLocalCalendar(at nowMS: Int64, pinnedUID: String? = nil) -> CalendarMatch? {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        let store = EKEventStore()
        let event: EKEvent?
        if let pinnedUID, !pinnedUID.isEmpty, let pinned = store.event(withIdentifier: pinnedUID), !pinned.isAllDay {
            event = pinned
        } else {
            let now = Date(timeIntervalSince1970: Double(nowMS) / 1000.0)
            let predicate = store.predicateForEvents(
                withStart: now.addingTimeInterval(-300), end: now.addingTimeInterval(300), calendars: nil)
            let candidates = store.events(matching: predicate).filter {
                !$0.isAllDay && $0.startDate <= now.addingTimeInterval(300)
                    && $0.endDate >= now.addingTimeInterval(-300)
            }
            // Prefer events already in progress so a back-to-back call starting in <5 min
            // never hijacks the current meeting's title or attendees.
            let sorted = candidates.sorted { a, b in
                let aActive = a.startDate <= now && a.endDate >= now
                let bActive = b.startDate <= now && b.endDate >= now
                if aActive != bActive { return aActive }
                return abs(a.startDate.timeIntervalSince(now)) < abs(b.startDate.timeIntervalSince(now))
            }
            event = sorted.first
        }
        guard let event, let title = cleaned(event.title) else { return nil }
        let localUserLower = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let owners = localUserLower.isEmpty ? [] : [localUserLower]
        let attendees = (event.attendees ?? []).compactMap { participant -> CalendarAttendee? in
            if participant.isCurrentUser { return nil }
            if participant.participantStatus == .declined { return nil }
            if participant.participantType != .person && participant.participantType != .unknown { return nil }
            let email = Self.email(from: participant.url)
            let rawName = (participant.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let cleanName = normalizeSpeakerName(rawName, localUserLower: localUserLower) {
                guard SpeakerIdentitySanitizer.classify(cleanName, email: email, ownerNames: owners) == .human else {
                    return nil
                }
                return CalendarAttendee(name: cleanName, email: email)
            }
            if let email,
                SpeakerIdentitySanitizer.classify(email, email: email, ownerNames: owners) == .emailOnly
            {
                return CalendarAttendee(name: email, email: email)
            }
            return nil
        }
        return CalendarMatch(uid: event.eventIdentifier ?? "", title: title, attendees: attendees)
    }
}
