import AppKit
import CoreGraphics
import Darwin
import Foundation
import RecalldCore
import ScreenCaptureKit
import Synchronization

public struct AvailableWindowInfo: Sendable, Equatable, Identifiable, Hashable {
    public let windowID: Int64
    public let bundleID: String
    public let appName: String
    public let title: String
    public let width: Int
    public let height: Int
    public var id: Int64 { windowID }

    public init(windowID: Int64, bundleID: String, appName: String, title: String, width: Int, height: Int) {
        self.windowID = windowID
        self.bundleID = bundleID
        self.appName = appName
        self.title = title
        self.width = width
        self.height = height
    }
}

public struct BackgroundWindowSnapshot: Sendable {
    public let image: CGImage
    public let windowID: Int64
    public let bundleID: String
    public let appName: String
    public let title: String
    public let scale: Double
    public let watchedWindowID: Int64?
    public let slideChangeScore: Double
    public let isSlideKeyframe: Bool

    public init(
        image: CGImage, windowID: Int64, bundleID: String, appName: String, title: String, scale: Double,
        watchedWindowID: Int64? = nil, slideChangeScore: Double = 0, isSlideKeyframe: Bool = false
    ) {
        self.image = image
        self.windowID = windowID
        self.bundleID = bundleID
        self.appName = appName
        self.title = title
        self.scale = scale
        self.watchedWindowID = watchedWindowID
        self.slideChangeScore = slideChangeScore
        self.isSlideKeyframe = isSlideKeyframe
    }
}

public protocol CallWindowCapturing: Sendable {
    func captureIfBackground(callBundle: String, exclusions: CaptureExclusions) async -> BackgroundWindowSnapshot?
    /// Captures a running meeting app's window (Zoom, Teams, FaceTime, Webex, Google Meet tab,
    /// Slack Huddle) whenever it is open in the background behind another frontmost app.
    func captureAnyBackgroundMeetingWindow(exclusions: CaptureExclusions) async -> BackgroundWindowSnapshot?
    func captureWatchedWindows(
        targets: [WatchedWindowRecord], exclusions: CaptureExclusions
    ) async -> [BackgroundWindowSnapshot]
    func listAvailableWindows() async -> [AvailableWindowInfo]
    func invalidateBlankWindowCache() async
    func reset() async
}

extension CallWindowCapturing {
    public func captureAnyBackgroundMeetingWindow(exclusions: CaptureExclusions) async -> BackgroundWindowSnapshot? {
        nil
    }
    public func captureWatchedWindows(
        targets: [WatchedWindowRecord], exclusions: CaptureExclusions
    ) async -> [BackgroundWindowSnapshot] { [] }
    public func listAvailableWindows() async -> [AvailableWindowInfo] { [] }
    public func invalidateBlankWindowCache() async {}
}

public struct NoCallWindowCapturer: CallWindowCapturing {
    public init() {}
    public func captureIfBackground(callBundle: String, exclusions: CaptureExclusions) async
        -> BackgroundWindowSnapshot?
    { nil }
    public func reset() async {}
}

/// Captures occluded or off-Space call windows (Zoom, MS Teams, Slack Huddle, Google Meet)
/// and user-pinned Watch Windows via `SCContentFilter(desktopIndependentWindow:)` +
/// `SCScreenshotManager.captureImage` without raising windows or switching Spaces.
public actor MacCallWindowCapturer: CallWindowCapturing {
    /// Pixel grid change ratio (`0...1`) above which a call-window capture is flagged as a Slide / Share Keyframe.
    public static let slideKeyframeThreshold: Double = 0.14

    /// Dedicated meeting apps whose background windows should be captured whenever the app is open
    /// behind another frontmost app.
    private static let dedicatedMeetingBundles: Set<String> = [
        "us.zoom.xos",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.apple.facetime",
        "com.cisco.webexmeetingsapp",
        "cisco-systems.spark",
    ]

    private final class ProcessCacheBox: Sendable {
        let mutex = Mutex(ProcessBundleCache())
    }

    private final class StaleFlag: Sendable {
        let dirty = Mutex(false)
        func markStale() { dirty.withLock { $0 = true } }
        func consume() -> Bool {
            dirty.withLock { flag in
                let was = flag
                flag = false
                return was
            }
        }
    }

    private var lastFingerprint: VisualFingerprint?
    private var lastWindowID: Int64?
    private var lastCaptureTime: ContinuousClock.Instant?
    private var watchedFingerprints: [Int64: VisualFingerprint] = [:]
    private let processCache = ProcessCacheBox()
    private var blankCache = BlankWindowResolutionCache()
    private let workspaceStale = StaleFlag()
    private var workspaceObserversInstalled = false

    public init() {}

    public func invalidateBlankWindowCache() {
        blankCache.invalidateAll()
    }

    public func reset() {
        lastFingerprint = nil
        lastWindowID = nil
        lastCaptureTime = nil
        processCache.mutex.withLock { $0.invalidateAll() }
        blankCache.invalidateAll()
    }

    private func ensureWorkspaceObservers() async {
        guard !workspaceObserversInstalled else { return }
        workspaceObserversInstalled = true
        let flag = workspaceStale
        await MainActor.run {
            let center = NSWorkspace.shared.notificationCenter
            for name in [
                NSWorkspace.activeSpaceDidChangeNotification,
                NSWorkspace.didLaunchApplicationNotification,
                NSWorkspace.didTerminateApplicationNotification,
            ] {
                _ = center.addObserver(forName: name, object: nil, queue: nil) { _ in
                    flag.markStale()
                }
            }
        }
    }

    struct BlankWindowKey: Hashable, Sendable {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let startSec: UInt64
        let startUsec: UInt64
        let layer: Int
        let width: Int
        let height: Int
        let isOnScreen: Bool
        let canonicalBundle: String
    }

    enum ScanDecision: Equatable, Sendable {
        case skipNoCandidates
        case skipResolvedBlanks
        case fullScan(blankKeys: [BlankWindowKey], isReconciliation: Bool, isShadowCheck: Bool)
    }

    /// Amendment A1 per-window blank-title resolution cache.
    /// Keyed per window (never by global window order or unrelated focus) so active work benefits
    /// equally with idle sessions. Never adds extra scans; triggers only mark entries stale and
    /// reconciliation runs at most every 60 s on existing poll ticks.
    struct BlankWindowResolutionCache: Sendable {
        static let reconcileIntervalNS: Int64 = 60_000_000_000
        private(set) var resolvedBlanks: Set<BlankWindowKey> = []
        private(set) var disabledApps: Set<String> = []
        private(set) var lastReconcileNS: Int64?

        mutating func invalidateAll() {
            resolvedBlanks.removeAll()
            lastReconcileNS = nil
        }

        mutating func invalidateOwner(pid: pid_t) {
            guard pid > 0, !resolvedBlanks.isEmpty else { return }
            resolvedBlanks = resolvedBlanks.filter { $0.ownerPID != pid }
        }

        mutating func evaluate(
            windows: [[String: Any]]?,
            candidates: [pid_t: String],
            tokensByPID: [pid_t: ProcessStartToken],
            frontPID: pid_t,
            nowNS: Int64,
            cacheEnabled: Bool,
            shadowEnabled: Bool
        ) -> ScanDecision {
            invalidateOwner(pid: frontPID)
            guard let windows, !windows.isEmpty else {
                return .fullScan(blankKeys: [], isReconciliation: false, isShadowCheck: false)
            }
            var blankKeys: [BlankWindowKey] = []
            var forceFull = false

            for info in windows {
                guard let pid = info[kCGWindowOwnerPID as String] as? pid_t else {
                    return .fullScan(blankKeys: [], isReconciliation: false, isShadowCheck: false)
                }
                guard let bundle = candidates[pid] else { continue }
                let layerVal = info[kCGWindowLayer as String] as? Int
                if let layerVal, layerVal != 0 { continue }
                let bounds = info[kCGWindowBounds as String] as? [String: Any]
                let widthVal = bounds?["Width"] as? Double
                let heightVal = bounds?["Height"] as? Double
                if let widthVal, let heightVal, widthVal < 320 || heightVal < 200 { continue }

                guard let name = info[kCGWindowName as String] as? String else {
                    return .fullScan(blankKeys: [], isReconciliation: false, isShadowCheck: false)
                }
                let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty {
                    if MacMeetingContextObserver.looksLikeMeetingWindow(title: title, bundle: bundle) {
                        return .fullScan(blankKeys: [], isReconciliation: false, isShadowCheck: false)
                    }
                    continue
                }
                // Explicit blank title on an eligible candidate window.
                if disabledApps.contains(bundle) {
                    forceFull = true
                    continue
                }
                let winNumber: CGWindowID? =
                    (info[kCGWindowNumber as String] as? UInt32)
                    ?? (info[kCGWindowNumber as String] as? Int).flatMap { $0 > 0 ? CGWindowID($0) : nil }
                if let winNumber,
                    let token = tokensByPID[pid],
                    let layer = layerVal,
                    let w = widthVal, let h = heightVal
                {
                    let isOnScreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
                    blankKeys.append(
                        BlankWindowKey(
                            windowID: winNumber,
                            ownerPID: pid,
                            startSec: token.startSec,
                            startUsec: token.startUsec,
                            layer: layer,
                            width: Int(w.rounded()),
                            height: Int(h.rounded()),
                            isOnScreen: isOnScreen,
                            canonicalBundle: bundle))
                } else {
                    forceFull = true
                }
            }

            if blankKeys.isEmpty && !forceFull {
                return .skipNoCandidates
            }
            if !cacheEnabled || forceFull {
                return .fullScan(blankKeys: blankKeys, isReconciliation: false, isShadowCheck: false)
            }
            let allResolved = blankKeys.allSatisfy { resolvedBlanks.contains($0) }
            if !allResolved {
                return .fullScan(blankKeys: blankKeys, isReconciliation: false, isShadowCheck: false)
            }
            if let last = lastReconcileNS, nowNS >= last, nowNS - last < Self.reconcileIntervalNS {
                if shadowEnabled {
                    return .fullScan(blankKeys: blankKeys, isReconciliation: false, isShadowCheck: true)
                }
                return .skipResolvedBlanks
            }
            return .fullScan(blankKeys: blankKeys, isReconciliation: true, isShadowCheck: false)
        }

        mutating func recordScanResult(
            blankKeys: [BlankWindowKey],
            sckTitlesByWindowID: [CGWindowID: String],
            eligibleCandidateBundles: Set<String>,
            wasReconciliation: Bool,
            wasShadowCheck: Bool,
            nowNS: Int64
        ) {
            lastReconcileNS = nowNS
            if wasReconciliation || wasShadowCheck {
                if !eligibleCandidateBundles.isEmpty {
                    // Fail back automatically for any app where reconciliation/shadow discovered
                    // a meeting window that the blank cache would have hidden.
                    disabledApps.formUnion(eligibleCandidateBundles)
                    resolvedBlanks = resolvedBlanks.filter { !disabledApps.contains($0.canonicalBundle) }
                    EnergyCounters.shared.increment(\.meetingPollAutoFallbacks)
                    if wasShadowCheck {
                        EnergyCounters.shared.increment(\.meetingPollShadowMismatches)
                    }
                } else if wasShadowCheck {
                    EnergyCounters.shared.increment(\.meetingPollShadowMatches)
                }
            }
            // Keep cache strictly bounded to currently live SCK windows.
            resolvedBlanks = resolvedBlanks.filter { sckTitlesByWindowID[$0.windowID] != nil }
            for key in blankKeys where !disabledApps.contains(key.canonicalBundle) {
                if let sckTitle = sckTitlesByWindowID[key.windowID],
                    sckTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    resolvedBlanks.insert(key)
                }
            }
        }
    }

    struct ProcessStartToken: Hashable, Sendable {
        let pid: pid_t
        let startSec: UInt64
        let startUsec: UInt64

        static func current(pid: pid_t) -> ProcessStartToken? {
            guard pid > 0 else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
            let returned = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
            guard returned == size, info.pbi_pid == UInt32(pid),
                info.pbi_start_tvsec != 0 || info.pbi_start_tvusec != 0
            else { return nil }
            return ProcessStartToken(pid: pid, startSec: info.pbi_start_tvsec, startUsec: info.pbi_start_tvusec)
        }
    }

    struct ProcessBundleCache: Sendable {
        struct Entry: Equatable, Sendable {
            let token: ProcessStartToken
            let rawBundle: String
            let canonicalLower: String
        }

        private var byPID: [pid_t: Entry] = [:]

        mutating func invalidateAll() {
            guard !byPID.isEmpty else { return }
            EnergyCounters.shared.increment(\.processCacheInvalidations, by: Int64(byPID.count))
            byPID.removeAll()
        }

        /// Caches verified `(pid, startTime) -> bundle` mappings for meeting-app discovery only.
        /// Never used for privacy decisions. Falls back to uncached reads when identity is unavailable
        /// or bundle ID is nil/empty.
        mutating func resolve(
            pid: pid_t,
            token: ProcessStartToken?,
            enabled: Bool,
            readBundle: () -> String?
        ) -> (raw: String, canonicalLower: String)? {
            guard pid > 0 else { return nil }
            if enabled, let token, let cached = byPID[pid] {
                if cached.token == token {
                    EnergyCounters.shared.increment(\.processCacheHits)
                    return (cached.rawBundle, cached.canonicalLower)
                }
                byPID.removeValue(forKey: pid)
                EnergyCounters.shared.increment(\.processCacheInvalidations)
            }
            EnergyCounters.shared.increment(\.processCacheMisses)
            guard let raw = readBundle(), !raw.isEmpty else {
                byPID.removeValue(forKey: pid)
                return nil
            }
            let canonicalLower = MacMeetingContextObserver.canonicalAppBundle(for: raw).lowercased()
            if enabled, let token {
                byPID[pid] = Entry(token: token, rawBundle: raw, canonicalLower: canonicalLower)
            }
            return (raw, canonicalLower)
        }

        mutating func prune(livePIDs: Set<pid_t>) {
            let before = byPID.count
            byPID = byPID.filter { livePIDs.contains($0.key) }
            let removed = before - byPID.count
            if removed > 0 {
                EnergyCounters.shared.increment(\.processCacheInvalidations, by: Int64(removed))
            }
        }
    }

    struct RunningAppProbe {
        let pid: pid_t
        let token: ProcessStartToken?
        let readBundle: () -> String?
        let isTerminated: () -> Bool
    }

    struct CandidateInventory: Equatable, Sendable {
        let frontCanonical: String
        let frontPID: pid_t
        let bundles: Set<String>
        let pidMap: [pid_t: String]
        let tokensByPID: [pid_t: ProcessStartToken]
    }

    /// Pure candidate-collection core shared by live workspace polls and deterministic unit tests.
    /// Applies dedicated/supported bundle filtering before checking `isTerminated` on matching apps only.
    nonisolated static func collectCandidates(
        frontBundle: String,
        frontPID: pid_t,
        apps: [RunningAppProbe],
        cache: inout ProcessBundleCache,
        cacheEnabled: Bool
    ) -> CandidateInventory {
        let frontCanon = MacMeetingContextObserver.canonicalAppBundle(for: frontBundle).lowercased()
        var bundles: Set<String> = []
        var pidMap: [pid_t: String] = [:]
        var tokensByPID: [pid_t: ProcessStartToken] = [:]
        var livePIDs: Set<pid_t> = []
        livePIDs.reserveCapacity(apps.count)

        for app in apps {
            guard app.pid > 0 else { continue }
            livePIDs.insert(app.pid)
            guard
                let resolved = cache.resolve(
                    pid: app.pid, token: app.token, enabled: cacheEnabled, readBundle: app.readBundle)
            else { continue }
            let canon = resolved.canonicalLower
            let qualifies: Bool
            if !MacMeetingContextObserver.hasGeneralMeetingTitleMatcher(for: canon) {
                qualifies = false
            } else if Self.dedicatedMeetingBundles.contains(canon) {
                qualifies = canon != frontCanon
            } else if MacMeetingContextObserver.isSupportedCallApp(canon) {
                // Browsers and Slack can have a meeting/huddle window in the background even
                // while another window of the same app is frontmost.
                qualifies = true
            } else {
                qualifies = false
            }
            guard qualifies else { continue }
            // Late termination check: only inspect `isTerminated` on apps that actually matched.
            guard !app.isTerminated() else { continue }
            bundles.insert(canon)
            pidMap[app.pid] = canon
            if let token = app.token {
                tokensByPID[app.pid] = token
            }
        }
        if cacheEnabled {
            cache.prune(livePIDs: livePIDs)
        } else {
            cache.invalidateAll()
        }
        return CandidateInventory(
            frontCanonical: frontCanon, frontPID: frontPID, bundles: bundles, pidMap: pidMap, tokensByPID: tokensByPID)
    }

    public func captureAnyBackgroundMeetingWindow(
        exclusions: CaptureExclusions
    ) async -> BackgroundWindowSnapshot? {
        guard !Task.isCancelled else { return nil }
        EnergyCounters.shared.increment(\.meetingPollTotal)
        await ensureWorkspaceObservers()
        if workspaceStale.consume() {
            blankCache.invalidateAll()
        }
        let switches = EnergySwitches.current
        let cacheEnabled = switches.processLookupCache
        let blankCacheEnabled = switches.blankWindowCache
        let blankShadowEnabled = switches.blankWindowShadow
        let cacheBox = processCache

        let inventory: CandidateInventory = await MainActor.run {
            let frontApp = NSWorkspace.shared.frontmostApplication
            let frontBundle = frontApp?.bundleIdentifier ?? ""
            let frontPID = frontApp?.processIdentifier ?? 0
            let running = NSWorkspace.shared.runningApplications
            let probes = running.map { app in
                let pid = app.processIdentifier
                let token = (cacheEnabled || blankCacheEnabled) ? ProcessStartToken.current(pid: pid) : nil
                return RunningAppProbe(
                    pid: pid,
                    token: token,
                    readBundle: { app.bundleIdentifier },
                    isTerminated: { app.isTerminated }
                )
            }
            return cacheBox.mutex.withLock { cache in
                Self.collectCandidates(
                    frontBundle: frontBundle, frontPID: frontPID, apps: probes, cache: &cache,
                    cacheEnabled: cacheEnabled)
            }
        }
        let frontCanonical = inventory.frontCanonical
        let candidateBundles = inventory.bundles
        let candidatePIDs = inventory.pidMap
        guard !candidateBundles.isEmpty else {
            EnergyCounters.shared.increment(\.meetingPollSkippedNoApps)
            return nil
        }

        let nowNS = Int64(DispatchTime.now().uptimeNanoseconds)
        let windows = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        let decision = blankCache.evaluate(
            windows: windows,
            candidates: candidatePIDs,
            tokensByPID: inventory.tokensByPID,
            frontPID: inventory.frontPID,
            nowNS: nowNS,
            cacheEnabled: blankCacheEnabled,
            shadowEnabled: blankShadowEnabled)

        let blankKeys: [BlankWindowKey]
        let isReconciliation: Bool
        let isShadowCheck: Bool
        switch decision {
        case .skipNoCandidates:
            EnergyCounters.shared.increment(\.meetingPollSkippedCG)
            return nil
        case .skipResolvedBlanks:
            EnergyCounters.shared.increment(\.meetingPollSkippedBlankCache)
            return nil
        case .fullScan(let keys, let reconcile, let shadow):
            blankKeys = keys
            isReconciliation = reconcile
            isShadowCheck = shadow
            if reconcile { EnergyCounters.shared.increment(\.meetingPollReconciliations) }
        }

        EnergyCounters.shared.increment(\.meetingPollSCKScans)
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        else { return nil }

        // In SCShareableContent, windows are ordered front-to-back; skip the active frontmost window itself.
        let frontWindowID: CGWindowID? = content.windows.first { window in
            guard window.windowLayer == 0, let owner = window.owningApplication else { return false }
            let canon = MacMeetingContextObserver.canonicalAppBundle(for: owner.bundleIdentifier).lowercased()
            return canon == frontCanonical && window.frame.width >= 320 && window.frame.height >= 200
        }?.windowID

        let candidates = content.windows.filter { window in
            guard let owner = window.owningApplication else { return false }
            let rawBundle = owner.bundleIdentifier
            let canon = MacMeetingContextObserver.canonicalAppBundle(for: rawBundle).lowercased()
            guard candidateBundles.contains(canon) else { return false }
            guard window.windowLayer == 0 else { return false }
            if window.windowID == frontWindowID { return false }
            guard window.frame.width >= 320, window.frame.height >= 200 else { return false }
            let title = (window.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return false }
            guard !Self.isUtilityWindowTitle(title) else { return false }
            guard !exclusions.excludes(bundle: rawBundle, title: title) else { return false }
            let isActiveCall = MacMeetingContextObserver.looksLikeMeetingWindow(title: title, bundle: canon)
            // Only capture actual active call/meeting/huddle windows when no audio meeting has
            // started yet — never capture idle Teams Chat, Zoom Workplace lobby, or FaceTime home.
            guard isActiveCall else { return false }
            if Self.dedicatedMeetingBundles.contains(canon) {
                return canon != frontCanonical
            }
            return true
        }
        if blankCacheEnabled {
            var sckTitles: [CGWindowID: String] = [:]
            sckTitles.reserveCapacity(content.windows.count)
            for win in content.windows {
                sckTitles[win.windowID] = win.title ?? ""
            }
            let eligibleBundles: Set<String> = Set(
                candidates.compactMap { win in
                    win.owningApplication.map {
                        MacMeetingContextObserver.canonicalAppBundle(for: $0.bundleIdentifier).lowercased()
                    }
                })
            blankCache.recordScanResult(
                blankKeys: blankKeys,
                sckTitlesByWindowID: sckTitles,
                eligibleCandidateBundles: eligibleBundles,
                wasReconciliation: isReconciliation,
                wasShadowCheck: isShadowCheck,
                nowNS: nowNS)
        }
        guard !candidates.isEmpty else { return nil }

        let ranked = candidates.sorted { a, b in
            let aCanon = MacMeetingContextObserver.canonicalAppBundle(for: a.owningApplication?.bundleIdentifier ?? "")
            let bCanon = MacMeetingContextObserver.canonicalAppBundle(for: b.owningApplication?.bundleIdentifier ?? "")
            let aCall = MacMeetingContextObserver.looksLikeMeetingWindow(title: a.title ?? "", bundle: aCanon)
            let bCall = MacMeetingContextObserver.looksLikeMeetingWindow(title: b.title ?? "", bundle: bCanon)
            if aCall != bCall { return aCall && !bCall }
            if a.isOnScreen != b.isOnScreen { return a.isOnScreen && !b.isOnScreen }
            return (a.frame.width * a.frame.height) > (b.frame.width * b.frame.height)
        }
        guard let (window, shot) = await firstNonBlankCapture(from: ranked) else { return nil }

        let winID = Int64(window.windowID)
        let fp = VisualFingerprint(image: shot.image, segmentID: winID, hebrewHint: true)
        let nowInstant = ContinuousClock.now
        let diff: Double
        let isKeyframe: Bool
        if let fp, let prev = lastFingerprint, lastWindowID == winID {
            diff = prev.changedRatio(against: fp)
            let heartbeatDue = lastCaptureTime.map { nowInstant - $0 >= .seconds(60) } ?? true
            if diff < 0.02 && !heartbeatDue {
                return nil
            }
            isKeyframe = diff >= Self.slideKeyframeThreshold
        } else {
            diff = 1.0
            isKeyframe = true
        }
        lastFingerprint = fp
        lastWindowID = winID
        lastCaptureTime = nowInstant

        let owner = window.owningApplication
        let canonical = MacMeetingContextObserver.canonicalAppBundle(for: owner?.bundleIdentifier ?? "")
        return BackgroundWindowSnapshot(
            image: shot.image,
            windowID: winID,
            bundleID: owner?.bundleIdentifier ?? canonical,
            appName: owner?.applicationName ?? canonical,
            title: window.title ?? "",
            scale: shot.scale,
            watchedWindowID: nil,
            slideChangeScore: diff,
            isSlideKeyframe: isKeyframe)
    }

    public func listAvailableWindows() async -> [AvailableWindowInfo] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        else { return [] }
        let ownBundle = Bundle.main.bundleIdentifier ?? ""
        var seen: Set<String> = []
        var items: [AvailableWindowInfo] = []
        for window in content.windows {
            guard let owner = window.owningApplication else { continue }
            let bundle = owner.bundleIdentifier
            guard !bundle.isEmpty, bundle != ownBundle, bundle != "com.apple.WindowServer",
                bundle != "com.apple.dock", bundle != "com.apple.controlcenter",
                bundle != "com.apple.notificationcenterui"
            else { continue }
            let w = Int(window.frame.width.rounded())
            let h = Int(window.frame.height.rounded())
            guard w >= 360, h >= 220 else { continue }
            let title = (window.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let key = "\(bundle)|\(title)"
            guard seen.insert(key).inserted else { continue }
            items.append(
                AvailableWindowInfo(
                    windowID: Int64(window.windowID), bundleID: bundle, appName: owner.applicationName,
                    title: title, width: w, height: h))
        }
        return items.sorted {
            if $0.appName != $1.appName {
                return $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending
            }
            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
    }

    public func captureIfBackground(
        callBundle: String, exclusions: CaptureExclusions
    ) async -> BackgroundWindowSnapshot? {
        guard !Task.isCancelled else { return nil }
        let canonical = MacMeetingContextObserver.canonicalAppBundle(for: callBundle)
        guard !canonical.isEmpty, !exclusions.excludes(bundle: canonical, title: "") else { return nil }

        // If the call app is already frontmost, the main display SCStream is already recording it.
        let frontBundle = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        }
        if !frontBundle.isEmpty,
            MacMeetingContextObserver.canonicalAppBundle(for: frontBundle).caseInsensitiveCompare(canonical)
                == .orderedSame
        {
            return nil
        }

        EnergyCounters.shared.increment(\.inCallSCKScans)
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        else { return nil }

        let candidates = content.windows.filter { window in
            guard let owner = window.owningApplication else { return false }
            let winBundle = MacMeetingContextObserver.canonicalAppBundle(for: owner.bundleIdentifier)
            guard winBundle.caseInsensitiveCompare(canonical) == .orderedSame else { return false }
            guard window.windowLayer == 0 else { return false }
            guard window.frame.width >= 320, window.frame.height >= 200 else { return false }
            let title = (window.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !Self.isUtilityWindowTitle(title) else { return false }
            guard !exclusions.excludes(bundle: owner.bundleIdentifier, title: title) else { return false }
            let isActiveCall = MacMeetingContextObserver.looksLikeMeetingWindow(title: title, bundle: canonical)
            if MacMeetingContextObserver.isSupportedBrowser(canonical) {
                return isActiveCall
            }
            if Self.isIdleMeetingAppWindow(title: title, bundle: canonical) {
                return false
            }
            return isActiveCall || window.isOnScreen
        }
        guard !candidates.isEmpty else { return nil }

        // Prefer active call/meeting windows, then on-screen windows, breaking ties by largest area.
        let ranked = candidates.sorted { a, b in
            let aCall = MacMeetingContextObserver.looksLikeMeetingWindow(title: a.title ?? "", bundle: canonical)
            let bCall = MacMeetingContextObserver.looksLikeMeetingWindow(title: b.title ?? "", bundle: canonical)
            if aCall != bCall { return aCall && !bCall }
            if a.isOnScreen != b.isOnScreen { return a.isOnScreen && !b.isOnScreen }
            return (a.frame.width * a.frame.height) > (b.frame.width * b.frame.height)
        }
        guard let (window, shot) = await firstNonBlankCapture(from: ranked) else { return nil }

        let winID = Int64(window.windowID)
        let fp = VisualFingerprint(image: shot.image, segmentID: winID, hebrewHint: true)
        let nowInstant = ContinuousClock.now
        let diff: Double
        let isKeyframe: Bool
        if let fp, let prev = lastFingerprint, lastWindowID == winID {
            diff = prev.changedRatio(against: fp)
            let heartbeatDue = lastCaptureTime.map { nowInstant - $0 >= .seconds(60) } ?? true
            if diff < 0.02 && !heartbeatDue {
                // Static call window — skip writing duplicate HEIC bytes until heartbeat.
                return nil
            }
            isKeyframe = diff >= Self.slideKeyframeThreshold
        } else {
            diff = 1.0
            isKeyframe = true
        }
        lastFingerprint = fp
        lastWindowID = winID
        lastCaptureTime = nowInstant

        let owner = window.owningApplication
        return BackgroundWindowSnapshot(
            image: shot.image,
            windowID: winID,
            bundleID: owner?.bundleIdentifier ?? canonical,
            appName: owner?.applicationName ?? canonical,
            title: window.title ?? "",
            scale: shot.scale,
            watchedWindowID: nil,
            slideChangeScore: diff,
            isSlideKeyframe: isKeyframe)
    }

    public func captureWatchedWindows(
        targets: [WatchedWindowRecord], exclusions: CaptureExclusions
    ) async -> [BackgroundWindowSnapshot] {
        guard !Task.isCancelled, !targets.isEmpty else { return [] }
        let frontBundle = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        else { return [] }

        var results: [BackgroundWindowSnapshot] = []
        let activeIDs = Set(targets.map(\.id))
        watchedFingerprints = watchedFingerprints.filter { activeIDs.contains($0.key) }

        for target in targets where target.enabled {
            guard !Task.isCancelled else { break }
            let targetCanonical = MacMeetingContextObserver.canonicalAppBundle(for: target.bundleID)
            if !frontBundle.isEmpty,
                MacMeetingContextObserver.canonicalAppBundle(for: frontBundle).caseInsensitiveCompare(targetCanonical)
                    == .orderedSame
            {
                // Already visible in front on the main display stream.
                continue
            }
            guard !exclusions.excludes(bundle: target.bundleID, title: target.windowTitle) else { continue }

            // Match by exact windowID first, then fallback to bundle + title so pins survive window reopen.
            let window =
                content.windows.first { win in
                    if let wid = target.windowID, Int64(win.windowID) == wid,
                        let owner = win.owningApplication,
                        MacMeetingContextObserver.canonicalAppBundle(for: owner.bundleIdentifier)
                            .caseInsensitiveCompare(targetCanonical) == .orderedSame
                    {
                        return true
                    }
                    return false
                }
                ?? content.windows.first { win in
                    guard let owner = win.owningApplication else { return false }
                    guard
                        MacMeetingContextObserver.canonicalAppBundle(for: owner.bundleIdentifier)
                            .caseInsensitiveCompare(targetCanonical) == .orderedSame
                    else { return false }
                    guard win.frame.width >= 320, win.frame.height >= 200 else { return false }
                    let title = win.title ?? ""
                    return target.windowTitle.isEmpty || title == target.windowTitle
                        || title.localizedCaseInsensitiveContains(target.windowTitle)
                }
            guard let window, let shot = await capture(window: window) else { continue }
            let winID = Int64(window.windowID)
            let fp = VisualFingerprint(image: shot.image, segmentID: winID, hebrewHint: true)
            let diff: Double
            if let fp, let prev = watchedFingerprints[target.id] {
                diff = prev.changedRatio(against: fp)
                if diff < 0.025 { continue }
            } else {
                diff = 1.0
            }
            watchedFingerprints[target.id] = fp
            let owner = window.owningApplication
            results.append(
                BackgroundWindowSnapshot(
                    image: shot.image,
                    windowID: winID,
                    bundleID: owner?.bundleIdentifier ?? target.bundleID,
                    appName: owner?.applicationName ?? target.appName,
                    title: window.title ?? target.windowTitle,
                    scale: shot.scale,
                    watchedWindowID: target.id,
                    slideChangeScore: diff,
                    isSlideKeyframe: diff >= Self.slideKeyframeThreshold))
        }
        return results
    }

    /// Only a conclusive negative can bypass ScreenCaptureKit. WindowServer can withhold
    /// titles and other metadata even when the window is present in SCShareableContent.
    nonisolated static func needsWindowScan(_ windows: [[String: Any]]?, candidates: [pid_t: String]) -> Bool {
        guard let windows, !windows.isEmpty else { return true }
        return windows.contains { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t else { return true }
            guard let bundle = candidates[pid] else { return false }
            if let layer = info[kCGWindowLayer as String] as? Int, layer != 0 { return false }
            if let bounds = info[kCGWindowBounds as String] as? [String: Any],
                let w = bounds["Width"] as? Double, let h = bounds["Height"] as? Double,
                w < 320 || h < 200
            {
                return false
            }
            guard let name = info[kCGWindowName as String] as? String else { return true }
            let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return title.isEmpty || MacMeetingContextObserver.looksLikeMeetingWindow(title: title, bundle: bundle)
        }
    }

    private static func isUtilityWindowTitle(_ title: String) -> Bool {
        let lower = title.lowercased()
        return lower == "zoom client healthcheck"
            || lower == "zm_hud_toast_window"
            || lower.hasPrefix("invite people to join")
    }

    /// Rejects non-call lobby/chat windows of meeting apps (e.g. Zoom Workplace home or Teams Chat)
    /// so grace-window polling never captures an idle app after a call window closes.
    public nonisolated static func isIdleMeetingAppWindow(title: String, bundle: String) -> Bool {
        let lower = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let canon = MacMeetingContextObserver.canonicalAppBundle(for: bundle).lowercased()
        if canon == "us.zoom.xos" {
            return lower == "zoom workplace" || lower == "zoom" || lower == "zoom cloud meetings"
                || lower.contains("recap of your meeting") || lower.contains("you have left")
                || lower.contains("you have ended")
        }
        if canon.hasPrefix("com.microsoft.teams") {
            return lower == "microsoft teams" || lower.hasPrefix("chat |") || lower.hasPrefix("activity |")
                || lower.hasPrefix("calendar |") || lower.hasPrefix("teams |") || lower.hasPrefix("files |")
        }
        if canon == "com.apple.facetime" {
            return lower == "facetime"
        }
        return false
    }

    private func firstNonBlankCapture(
        from ranked: [SCWindow]
    ) async -> (SCWindow, (image: CGImage, scale: Double))? {
        for window in ranked.prefix(4) {
            guard !Task.isCancelled else { return nil }
            guard let shot = await capture(window: window) else { continue }
            if !Self.isBlankInterior(shot.image) {
                return (window, shot)
            }
        }
        return nil
    }

    /// Returns true if the window interior (below the macOS titlebar) is a flat uniform color,
    /// which filters out hidden/closed app backing-store zombie windows.
    public nonisolated static func isBlankInterior(_ image: CGImage) -> Bool {
        let w = 16
        let h = 16
        var pixels = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard
            let ctx = CGContext(
                data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return false }
        ctx.interpolationQuality = .low
        // Sample the lower 88% so top-left window traffic lights don't fool the variance check.
        let cropY = max(1, Int(Double(image.height) * 0.12))
        let cropH = max(1, image.height - cropY)
        let crop = image.cropping(to: CGRect(x: 0, y: cropY, width: image.width, height: cropH)) ?? image
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        var lo: UInt8 = 255
        var hi: UInt8 = 0
        for v in pixels {
            if v < lo { lo = v }
            if v > hi { hi = v }
        }
        return Int(hi) - Int(lo) < 8
    }

    private func capture(window: SCWindow) async -> (image: CGImage, scale: Double)? {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = Double(max(1, filter.pointPixelScale))
        let rawW = Int((window.frame.width * scale).rounded())
        let rawH = Int((window.frame.height * scale).rounded())
        guard rawW >= 320, rawH >= 200 else { return nil }
        let capRatio = rawW > 2048 ? 2048.0 / Double(rawW) : 1.0

        let config = SCStreamConfiguration()
        config.width = max(320, Int((Double(rawW) * capRatio).rounded()))
        config.height = max(200, Int((Double(rawH) * capRatio).rounded()))
        config.showsCursor = false
        config.scalesToFit = true

        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        else { return nil }
        return (image, scale * capRatio)
    }
}
