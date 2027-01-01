import AVFAudio
import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import RecalldCore
import RecalldMedia
import ScreenCaptureKit
import Synchronization

public struct VisualCaptureTelemetry: Sendable, Equatable {
    public let streamRestartsLastMinute: Int
    public let totalStreamRestarts: Int
    public let shareableContentQueries: Int
    public let throttled: Bool

    public init(
        streamRestartsLastMinute: Int = 0, totalStreamRestarts: Int = 0,
        shareableContentQueries: Int = 0, throttled: Bool = false
    ) {
        self.streamRestartsLastMinute = streamRestartsLastMinute
        self.totalStreamRestarts = totalStreamRestarts
        self.shareableContentQueries = shareableContentQueries
        self.throttled = throttled
    }
}

public protocol VisualCapturing: Sendable {
    func start(exclusions: CaptureExclusions) async throws -> AsyncStream<CapturedFrame>
    func refresh() async throws
    func stop() async
    var telemetry: VisualCaptureTelemetry { get async }
}

public extension VisualCapturing {
    var telemetry: VisualCaptureTelemetry { VisualCaptureTelemetry() }
}

public struct VisualWindowDescriptor: Sendable, Equatable {
    public let windowID: CGWindowID
    public let ownerPID: pid_t
    public let bundleID: String
    public let title: String
    public let layer: Int
    public let bounds: CGRect

    public init(
        windowID: CGWindowID, ownerPID: pid_t, bundleID: String, title: String,
        layer: Int = 0, bounds: CGRect = .zero
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.bundleID = bundleID
        self.title = title
        self.layer = layer
        self.bounds = bounds
    }
}

public struct VisualFilterSelection: Sendable, Equatable {
    public let display: CGDirectDisplayID
    public let pixels: CGSize
    public let scale: Double
    public let blockedPIDs: Set<pid_t>
    public let excludedWindows: Set<CGWindowID>

    public init(
        display: CGDirectDisplayID, pixels: CGSize, scale: Double,
        blockedPIDs: Set<pid_t>, excludedWindows: Set<CGWindowID>
    ) {
        self.display = display
        self.pixels = pixels
        self.scale = scale
        self.blockedPIDs = blockedPIDs
        self.excludedWindows = excludedWindows
    }
}

public enum VisualFilterMode: Sendable, Equatable {
    case excludeApplications(Set<pid_t>)
    case excludeApplicationsAndWindows(blockedPIDs: Set<pid_t>, excludedWindows: Set<CGWindowID>)
    @available(*, deprecated, message: "The planner now uses exclusion filters only.")
    case includeApplicationsExceptWindows(allowedPIDs: Set<pid_t>, excludedWindows: Set<CGWindowID>)
}

/// Pure, deterministic planning for `SCContentFilter` and `SCShareableContent` throttling.
/// Keeps background helper PID churn from ever triggering `SCStream` tear-down storms.
public enum VisualFilterPlanner: Sendable {
    /// A display can keep its ID through a resolution or Retina scale change.
    struct DisplayLayout: Equatable {
        let id: CGDirectDisplayID
        let points: CGSize
        let scale: CGFloat

        /// A hot-plug snapshot can temporarily lack the active display. Capturing
        /// the first item in the list would silently switch to a different screen.
        func target<D>(in displays: [D], idOf: (D) -> CGDirectDisplayID) throws -> D {
            guard let active = displays.first(where: { idOf($0) == id }) else { throw VisualCaptureError.noDisplay }
            return active
        }
    }

    struct DisplayCache {
        private var layout: DisplayLayout?
        private var recheck = false

        func canReuse(_ next: DisplayLayout) -> Bool { layout == next && !recheck }

        mutating func record(_ next: DisplayLayout, applied: VisualFilterSelection) {
            // AppKit can change one refresh before ScreenCaptureKit. Recheck once
            // without polling forever for a fractional or virtual display.
            let pixels = CGSize(
                width: (next.points.width * next.scale).rounded(),
                height: (next.points.height * next.scale).rounded())
            recheck = layout != next && (pixels != applied.pixels || next.scale != applied.scale)
            layout = next
        }
    }

    public static func blockedPIDs(
        runningApps: [pid_t: String], selfPID: pid_t, exclusions: CaptureExclusions
    ) -> Set<pid_t> {
        var blocked: Set<pid_t> = [selfPID]
        for (pid, bundle) in runningApps where exclusions.bundles.contains(bundle) {
            blocked.insert(pid)
        }
        return blocked
    }

    static func matchesFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        guard a.width > 0, a.height > 0, b.width > 0, b.height > 0 else { return false }
        let tol: CGFloat = 6
        return abs(a.minX - b.minX) <= tol && abs(a.minY - b.minY) <= tol
            && abs(a.width - b.width) <= tol && abs(a.height - b.height) <= tol
    }

    /// An AX timeout is not evidence that an excluded browser window became
    /// public. Carry forward only a confirmed match with the same owner and ID.
    static func browserMatches(
        windows: [VisualWindowDescriptor], scan: AXLiteAdapter.BrowserWindowScan,
        prior: [CGWindowID: pid_t]
    ) -> (matches: [CGWindowID: pid_t], retained: Bool) {
        var matches: [CGWindowID: pid_t] = [:]
        var retained = false
        guard !scan.bounds.isEmpty || !prior.isEmpty else { return (matches, false) }
        for window in windows {
            let pid = window.ownerPID
            if scan.bounds[pid]?.contains(where: { matchesFrame(window.bounds, $0) }) == true {
                matches[window.windowID] = pid
            } else if scan.incomplete.contains(pid) && prior[window.windowID] == pid {
                retained = true
                matches[window.windowID] = pid
            }
        }
        return (matches, retained)
    }

    public static func excludedWindowIDs(
        windows: [VisualWindowDescriptor],
        exclusions: CaptureExclusions,
        privateWindowBounds: [pid_t: [CGRect]] = [:]
    ) -> Set<CGWindowID> {
        guard exclusions.hasWindowFilters else { return [] }
        var excluded: Set<CGWindowID> = []
        for window in windows {
            // Floating panels and sheets can also match user title rules. Match the
            // publication check, including explicit regular expressions for empty titles.
            if exclusions.excludes(bundle: window.bundleID, title: window.title) {
                excluded.insert(window.windowID)
                continue
            }
            if exclusions.excludePrivateBrowsing,
                let rects = privateWindowBounds[window.ownerPID],
                rects.contains(where: { matchesFrame(window.bounds, $0) })
            {
                excluded.insert(window.windowID)
            }
        }
        return excluded
    }

    /// ScreenCaptureKit toggles membership for every exception. Supplying an already blocked
    /// application's window would make that window visible. Only toggle windows of other apps.
    struct Mask: Equatable {
        let blockedPIDs: Set<pid_t>
        let excludedWindows: Set<CGWindowID>

        func matches(_ current: VisualFilterSelection?, display: CGDirectDisplayID) -> Bool {
            guard let current else { return false }
            return current.display == display && current.blockedPIDs == blockedPIDs
                && current.excludedWindows == excludedWindows
        }

        /// Workspace also lists windowless apps. Compare successive *local* masks, then
        /// check that every visible block is actually enforced in the native snapshot.
        func needsRefresh(
            previous: Mask?, applied: VisualFilterSelection?, display: CGDirectDisplayID,
            windows: [VisualWindowDescriptor]
        ) -> Bool {
            guard let applied, applied.display == display, previous == self else { return true }
            guard excludedWindows.isSubset(of: applied.excludedWindows) else { return true }
            let missing = blockedPIDs.subtracting(applied.blockedPIDs)
            return !missing.isEmpty && windows.contains { missing.contains($0.ownerPID) }
        }

        func selection(display: CGDirectDisplayID, pixels: CGSize, scale: Double) -> VisualFilterSelection {
            VisualFilterSelection(
                display: display, pixels: pixels, scale: scale,
                blockedPIDs: blockedPIDs, excludedWindows: excludedWindows)
        }
    }

    static func mask(
        runningApps: [pid_t: String], windows: [VisualWindowDescriptor], selfPID: pid_t,
        exclusions: CaptureExclusions, privateWindowBounds: [pid_t: [CGRect]],
        browserMatches: [CGWindowID: pid_t] = [:]
    ) -> Mask {
        var blocked = blockedPIDs(runningApps: runningApps, selfPID: selfPID, exclusions: exclusions)
        for w in windows where w.ownerPID > 0 && exclusions.bundles.contains(w.bundleID) {
            blocked.insert(w.ownerPID)
        }
        var excluded = excludedWindowIDs(
            windows: windows.filter { !blocked.contains($0.ownerPID) },
            exclusions: exclusions, privateWindowBounds: privateWindowBounds)
        if exclusions.excludePrivateBrowsing {
            for (id, pid) in browserMatches where !blocked.contains(pid) { excluded.insert(id) }
        }
        return Mask(blockedPIDs: blocked, excludedWindows: excluded)
    }

    /// Avoid shareable-content IPC on unrelated helper churn and on changes to windows that
    /// ScreenCaptureKit already hides at the application level.
    public static func shouldQueryShareableContent(
        currentSelection: VisualFilterSelection?,
        activeDisplay: CGDirectDisplayID,
        runningApps: [pid_t: String],
        windows: [VisualWindowDescriptor],
        selfPID: pid_t,
        exclusions: CaptureExclusions,
        privateWindowBounds: [pid_t: [CGRect]] = [:]
    ) -> Bool {
        !mask(
            runningApps: runningApps, windows: windows, selfPID: selfPID,
            exclusions: exclusions, privateWindowBounds: privateWindowBounds
        ).matches(currentSelection, display: activeDisplay)
    }

    public static func planFilter(
        display: CGDirectDisplayID,
        pixels: CGSize,
        scale: Double,
        runningApps: [pid_t: String],
        windows: [VisualWindowDescriptor],
        selfPID: pid_t,
        exclusions: CaptureExclusions,
        privateWindowBounds: [pid_t: [CGRect]] = [:]
    ) -> (selection: VisualFilterSelection, mode: VisualFilterMode) {
        let mask = mask(
            runningApps: runningApps, windows: windows, selfPID: selfPID,
            exclusions: exclusions, privateWindowBounds: privateWindowBounds)
        let selection = mask.selection(display: display, pixels: pixels, scale: scale)
        let mode: VisualFilterMode =
            mask.excludedWindows.isEmpty
            ? .excludeApplications(mask.blockedPIDs)
            : .excludeApplicationsAndWindows(blockedPIDs: mask.blockedPIDs, excludedWindows: mask.excludedWindows)
        return (selection, mode)
    }

    /// Reject a sample if a newly blocked owner, a changed title, or an AX-only private
    /// window is visible before the stream has a matching native filter.
    static func safeToPublish(
        windowID: CGWindowID, ownerPID: pid_t, bundle: String, title: String,
        nativeBlockedPIDs: Set<pid_t>, excludedWindows: Set<CGWindowID>,
        pendingWindows: Set<CGWindowID>, exclusions: CaptureExclusions, selfPID: pid_t
    ) -> Bool {
        if nativeBlockedPIDs.contains(ownerPID) { return !excludedWindows.contains(windowID) }
        if ownerPID == selfPID || exclusions.bundles.contains(bundle) { return false }
        if excludedWindows.contains(windowID) { return true }
        return !pendingWindows.contains(windowID) && !exclusions.excludes(bundle: bundle, title: title)
    }
}

/// Self-protection circuit breaker preventing `SCStream` restart storms from pegging
/// `WindowServer` and `replayd`.
public struct StreamRestartWatchdog: Sendable, Equatable {
    public let windowNS: Int64
    public let maxRestartsInWindow: Int
    public let cooldownNS: Int64
    private var restartTimesNS: [Int64] = []
    private var throttledUntilNS: Int64?
    public private(set) var totalRestarts = 0

    public init(
        windowNS: Int64 = 60_000_000_000,
        maxRestartsInWindow: Int = 6,
        cooldownNS: Int64 = 30_000_000_000
    ) {
        self.windowNS = windowNS
        self.maxRestartsInWindow = maxRestartsInWindow
        self.cooldownNS = cooldownNS
    }

    private mutating func prune(nowNS: Int64) {
        let cutoff = nowNS - windowNS
        restartTimesNS.removeAll { $0 < cutoff }
        if let until = throttledUntilNS, nowNS >= until {
            throttledUntilNS = nil
        }
    }

    public mutating func isThrottled(nowNS: Int64) -> Bool {
        prune(nowNS: nowNS)
        return throttledUntilNS != nil
    }

    public mutating func restartsInWindow(nowNS: Int64) -> Int {
        prune(nowNS: nowNS)
        return restartTimesNS.count
    }

    /// Records a stream restart attempt. Returns `true` if allowed, or `false` if the restart budget
    /// was exceeded and cooldown throttling is now active.
    public mutating func recordRestart(nowNS: Int64) -> Bool {
        prune(nowNS: nowNS)
        if throttledUntilNS != nil { return false }
        if restartTimesNS.count >= maxRestartsInWindow {
            throttledUntilNS = nowNS + cooldownNS
            return false
        }
        restartTimesNS.append(nowNS)
        totalRestarts += 1
        return true
    }

    public mutating func reset() {
        restartTimesNS.removeAll()
        throttledUntilNS = nil
    }
}

public enum VisualCaptureError: Error { case noDisplay, alreadyRunning, unavailable }

/// Display selection and frontmost-process metadata are MainActor operations.
/// ScreenCaptureKit calls the delegate on a dedicated serial sample queue.
@MainActor
public final class VisualCaptureAdapter: VisualCapturing {
    private let fps: Double
    private let queue = DispatchQueue(label: "recalld.screen", qos: .userInitiated)
    private var current: SCStream?
    private var output: ScreenOutput?
    private var pump: Task<Void, Never>?
    private var sink: AsyncStream<CapturedFrame>.Continuation?
    private var exclusions = CaptureExclusions()
    private var filterState = VisualStreamFilter()
    private var browserMatches: [CGWindowID: pid_t] = [:]
    private var bundleByPID: [pid_t: String] = [:]
    private var pendingWindows: Set<CGWindowID> = []
    private var previousLocalMask: VisualFilterPlanner.Mask?
    private var displayCache = VisualFilterPlanner.DisplayCache()
    private var unresolvedOwner = false
    private var watchdog = StreamRestartWatchdog()
    private var refreshGate = VisualRefreshGate()
    private var counts = VisualFilterCounts()
    private var shareableContentQueries = 0
    private var generation: UInt64 = 0
    private var visionStream = UUID()

    public nonisolated init(framesPerSecond: Double = 0.5) {
        self.fps = Self.effectiveRate(framesPerSecond)
    }

    nonisolated static func effectiveRate(_ fps: Double) -> Double {
        fps.isFinite && fps > 0 ? min(fps, 1) : 0.5
    }

    public var telemetry: VisualCaptureTelemetry {
        let nowNS = Int64(DispatchTime.now().uptimeNanoseconds)
        let throttled = watchdog.isThrottled(nowNS: nowNS)
        let recent = watchdog.restartsInWindow(nowNS: nowNS)
        return VisualCaptureTelemetry(
            streamRestartsLastMinute: recent, totalStreamRestarts: watchdog.totalRestarts,
            shareableContentQueries: shareableContentQueries, throttled: throttled)
    }

    public func start(exclusions: CaptureExclusions) async throws -> AsyncStream<CapturedFrame> {
        guard sink == nil else { throw VisualCaptureError.alreadyRunning }
        let pair = AsyncStream<CapturedFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        sink = pair.continuation
        self.exclusions = exclusions
        let session = refreshGate
        do { try await refresh() } catch {
            if refreshGate === session { await stop() }
            throw error
        }
        return pair.stream
    }

    private func runningBundleMap() -> [pid_t: String] {
        var map: [pid_t: String] = [:]
        for app in NSWorkspace.shared.runningApplications {
            if let bundle = app.bundleIdentifier {
                map[app.processIdentifier] = bundle
            }
        }
        return map
    }

    nonisolated static func localWindowDescriptors(
        from bundlesByPID: [pid_t: String], owner: pid_t? = nil
    ) -> [VisualWindowDescriptor]? {
        guard
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]
        else { return nil }
        return windows.compactMap { window in
            guard let id = window[kCGWindowNumber as String] as? Int else { return nil }
            let ownerPID = window[kCGWindowOwnerPID as String] as? pid_t ?? 0
            if let owner, ownerPID != owner { return nil }
            let name = (window[kCGWindowName as String] as? String) ?? ""
            let layer = window[kCGWindowLayer as String] as? Int ?? 0
            var rect = CGRect.zero
            if let dict = window[kCGWindowBounds as String] as? NSDictionary {
                _ = CGRectMakeWithDictionaryRepresentation(dict as CFDictionary, &rect)
            }
            return VisualWindowDescriptor(
                windowID: CGWindowID(clamping: id), ownerPID: ownerPID,
                bundleID: bundlesByPID[ownerPID] ?? "", title: name, layer: layer, bounds: rect)
        }
    }

    /// Called on activation, display changes and changes to window exclusions.
    public func refresh() async throws {
        let session = refreshGate
        try await session.run {
            guard self.refreshGate === session, self.sink != nil else { return }
            try await self.refreshOnce()
        }
    }

    private func refreshOnce() async throws {
        let refreshGeneration = generation
        defer { counts.tick() }
        let main = NSScreen.main
        let mainID = main?.cgDirectDisplayID
        let active = mainID ?? CGMainDisplayID()
        filterState.requestedDisplay = active
        let matchedScreen = mainID == nil ? NSScreen.screens.first(where: { $0.cgDirectDisplayID == active }) : main
        guard let screen = matchedScreen else { throw VisualCaptureError.noDisplay }
        let layout = VisualFilterPlanner.DisplayLayout(
            id: active, points: screen.frame.size, scale: screen.backingScaleFactor)
        let bundles = runningBundleMap()
        bundleByPID = bundles
        let selfPID = getpid()
        guard let localWindows = Self.localWindowDescriptors(from: bundles) else {
            // A failed snapshot must not silently clear every window exemption.
            unresolvedOwner = true
            if current == nil { throw VisualCaptureError.unavailable }
            return
        }
        let visibleBrowserPIDs: [pid_t: String] =
            if exclusions.excludePrivateBrowsing {
                Dictionary(
                    uniqueKeysWithValues: Set(localWindows.filter { $0.layer == 0 }.map(\.ownerPID)).compactMap { pid in
                        guard let b = bundles[pid], PrivateBrowsingDetector.isKnownBrowser(bundleID: b) else {
                            return nil
                        }
                        return (pid, b)
                    })
            } else {
                [:]
            }
        let scan = AXLiteAdapter.browserWindowScan(forPIDs: visibleBrowserPIDs)
        let (matched, retained) = VisualFilterPlanner.browserMatches(
            windows: localWindows, scan: scan, prior: browserMatches)
        if !scan.incomplete.isEmpty { counts.incomplete += 1 }
        if retained { counts.retained += 1 }
        if matched != browserMatches { counts.boundsChanges += 1 }
        browserMatches = matched
        let localMask = VisualFilterPlanner.mask(
            runningApps: bundles, windows: localWindows, selfPID: selfPID,
            exclusions: exclusions, privateWindowBounds: [:], browserMatches: matched)
        if localMask != previousLocalMask || pendingWindows != localMask.excludedWindows { visionStream = UUID() }
        pendingWindows = localMask.excludedWindows
        if current != nil, !unresolvedOwner, !filterState.needsReplacement, displayCache.canReuse(layout),
            !localMask.needsRefresh(
                previous: previousLocalMask, applied: filterState.selection, display: active, windows: localWindows)
        {
            return
        }
        let nowNS = Int64(DispatchTime.now().uptimeNanoseconds)
        if current != nil, watchdog.isThrottled(nowNS: nowNS) {
            return
        }
        shareableContentQueries += 1
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard sink != nil, generation == refreshGeneration else { return }
        let display = try layout.target(in: content.displays) { $0.displayID }
        // Some window owners are absent from the application list during launch.
        var apps = Dictionary(content.applications.map { ($0.processID, $0) }, uniquingKeysWith: { first, _ in first })
        for window in content.windows {
            if let owner = window.owningApplication { apps[owner.processID] = owner }
        }
        // Either source can already know an app is blocked while the other is still
        // missing its bundle ID. Never use a window exception to override either one.
        var appMap = apps.mapValues(\.bundleIdentifier)
        for pid in localMask.blockedPIDs where pid != selfPID && apps[pid] != nil {
            if let bundle = bundles[pid] { appMap[pid] = bundle }
        }
        let scWindows = content.windows.map { window in
            VisualWindowDescriptor(
                windowID: window.windowID, ownerPID: window.owningApplication?.processID ?? 0,
                bundleID: window.owningApplication?.bundleIdentifier ?? "",
                title: window.title ?? "", layer: window.windowLayer, bounds: window.frame)
        }
        let scMask = VisualFilterPlanner.mask(
            runningApps: appMap, windows: scWindows, selfPID: selfPID, exclusions: exclusions,
            privateWindowBounds: scan.bounds)
        let blocked = scMask.blockedPIDs.compactMap { apps[$0] }
        let nativeBlockedPIDs = Set(blocked.map(\.processID))
        let requiredIDs = scMask.excludedWindows.union(localMask.excludedWindows)
        if pendingWindows != requiredIDs || unresolvedOwner { visionStream = UUID() }
        pendingWindows = requiredIDs
        var exceptions: [SCWindow] = []
        unresolvedOwner = false
        for window in content.windows where requiredIDs.contains(window.windowID) {
            guard let pid = window.owningApplication?.processID, pid > 0 else {
                // Keep the stream alive but withhold samples until the next refresh
                // resolves an ambiguous exception. Never guess at its toggle direction.
                unresolvedOwner = true
                continue
            }
            if !nativeBlockedPIDs.contains(pid) { exceptions.append(window) }
        }
        let mask = VisualFilterPlanner.Mask(
            blockedPIDs: nativeBlockedPIDs, excludedWindows: Set(exceptions.map(\.windowID)))
        let filter = SCContentFilter(display: display, excludingApplications: blocked, exceptingWindows: exceptions)
        let scale = Double(filter.pointPixelScale)
        let size = CGSize(
            width: (filter.contentRect.width * scale).rounded(),
            height: (filter.contentRect.height * scale).rounded())
        let next = mask.selection(display: display.displayID, pixels: size, scale: scale)
        let action = filterState.action(for: next)
        guard action != .keep else {
            previousLocalMask = localMask
            displayCache.record(layout, applied: next)
            return
        }
        if let selected = filterState.selection {
            if selected.blockedPIDs != next.blockedPIDs { counts.ownerChanges += 1 }
            if selected.excludedWindows != next.excludedWindows { counts.windowChanges += 1 }
        }
        if action == .update, let stream = current {
            guard filterState.beginUpdate(nowNS: Int64(DispatchTime.now().uptimeNanoseconds)) else { return }
            visionStream = UUID()
            do {
                try await stream.updateContentFilter(filter)
                guard current === stream, generation == refreshGeneration, sink != nil else { return }
                // SCStreamFrameInfo.displayTime is raw mach absolute time. Ignore
                // every frame displayed before the new filter was acknowledged.
                let boundary = mach_absolute_time()
                filterState.commit(next, after: boundary)
                output?.filterBoundary.store(boundary, ordering: .releasing)
                previousLocalMask = localMask
                displayCache.record(layout, applied: next)
                counts.updates += 1
                return
            } catch {
                guard current === stream, generation == refreshGeneration, sink != nil else { return }
                filterState.failUpdate()
                counts.failures += 1
                // The native selection is unknown. Never resume on the old mask.
                // Fall through to the watchdog-protected clean start.
            }
        }
        if current != nil, !watchdog.recordRestart(nowNS: Int64(DispatchTime.now().uptimeNanoseconds)) {
            return
        }
        if current != nil { counts.replacements += 1 }
        await disconnect()
        guard sink != nil, generation == refreshGeneration &+ 1 else { return }
        let configuration = SCStreamConfiguration()
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.captureResolution = .best
        configuration.minimumFrameInterval = CMTime(seconds: 1 / fps, preferredTimescale: 600)
        configuration.queueDepth = 3
        configuration.showsCursor = false
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.capturesAudio = false
        let frames = AsyncStream<ScreenSample>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let delegate = ScreenOutput(sink: frames.continuation)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: delegate)
        try stream.addStreamOutput(delegate, type: .screen, sampleHandlerQueue: queue)
        current = stream
        output = delegate
        let token = generation
        try await stream.startCapture()
        guard current === stream, generation == token, sink != nil else { return }
        filterState.start(next)
        previousLocalMask = localMask
        displayCache.record(layout, applied: next)
        pump = Task { [weak self] in
            for await sample in frames.stream {
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.publish(sample)
            }
            guard let self, self.generation == token else { return }
            self.sink?.finish()
        }
    }

    private func publish(_ sample: ScreenSample) {
        guard !refreshGate.running, let selection = filterState.selectionForSample(displayTime: sample.displayTime)
        else {
            counts.late += 1
            return
        }
        let selfPID = getpid()
        guard !unresolvedOwner, let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != selfPID
        else { return }
        let bundle = app.bundleIdentifier ?? ""
        guard !exclusions.bundles.contains(bundle) else { return }
        let pid = app.processIdentifier
        guard
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]
        else { return }
        var windowID = 0
        var title = ""
        for window in windows {
            let id = window[kCGWindowNumber as String] as? Int ?? 0
            let name = window[kCGWindowName as String] as? String ?? ""
            let ownerPID = window[kCGWindowOwnerPID as String] as? pid_t ?? 0
            if ownerPID > 0, ownerPID != pid, !selection.blockedPIDs.contains(ownerPID), bundleByPID[ownerPID] == nil {
                // Cache even missing bundle IDs until the next workspace snapshot.
                bundleByPID[ownerPID] = NSRunningApplication(processIdentifier: ownerPID)?.bundleIdentifier ?? ""
            }
            let ownerBundle = ownerPID == pid ? bundle : (bundleByPID[ownerPID] ?? "")
            guard
                VisualFilterPlanner.safeToPublish(
                    windowID: CGWindowID(clamping: id), ownerPID: ownerPID, bundle: ownerBundle, title: name,
                    nativeBlockedPIDs: selection.blockedPIDs, excludedWindows: selection.excludedWindows,
                    pendingWindows: pendingWindows, exclusions: exclusions, selfPID: selfPID)
            else { return }
            if windowID == 0, ownerPID == pid,
                window[kCGWindowLayer as String] as? Int == 0
            {
                windowID = id
                title = name
            }
        }
        guard !selection.excludedWindows.contains(CGWindowID(clamping: windowID)),
            !exclusions.excludes(bundle: bundle, title: title)
        else { return }
        let id = selection.display
        let serial = CGDisplaySerialNumber(id)
        let uuid =
            "\(CGDisplayVendorNumber(id))-\(CGDisplayModelNumber(id))-\(serial)-\(serial == 0 ? CGDisplayUnitNumber(id) : 0)"
        let frame = Frame(
            timeMS: sample.timeMS, monotonicNS: sample.monotonicNS,
            display: Display(
                uuid: uuid, width: sample.pixels.size.width,
                height: sample.pixels.size.height, scale: selection.scale),
            bundle: bundle, app: app.localizedName ?? bundle, title: title, window: windowID)
        var captured = CapturedFrame(
            frame: frame, displayID: id, pid: pid, pixels: sample.pixels,
            dirtyRects: sample.dirtyRects, hebrewKeyboard: OCRHints.currentKeyboardIsHebrew())
        captured.visionStream = visionStream
        sink?.yield(captured)
        counts.published += 1
    }

    private func disconnect() async {
        generation &+= 1
        visionStream = UUID()
        pump?.cancel()
        pump = nil
        filterState.start(nil)
        previousLocalMask = nil
        displayCache = VisualFilterPlanner.DisplayCache()
        let stream = current
        let delegate = output
        output = nil
        current = nil
        if let stream {
            try? await stream.stopCapture()
            if let delegate { try? stream.removeStreamOutput(delegate, type: .screen) }
        }
        delegate?.sink.finish()
    }

    public func stop() async {
        sink?.finish()
        sink = nil
        watchdog.reset()
        refreshGate = VisualRefreshGate()
        browserMatches.removeAll()
        filterState = VisualStreamFilter()
        pendingWindows.removeAll()
        unresolvedOwner = false
        await disconnect()
    }
}

private struct ScreenSample: Sendable {
    let pixels: CVReadOnlyPixelBuffer
    let timeMS: Int64
    let monotonicNS: Int64
    let displayTime: UInt64
    let dirtyRects: [CGRect]
}

enum ScreenBuffer {
    // A new native mask can reveal a static area without dirty rectangles.
    // Discard stale frames before copying. The main actor checks the time
    // again, since a filter change can race with copying or queuing.
    static func shouldCopy(
        status: SCFrameStatus, dirty: [CGRect]?, displayTime: UInt64,
        boundary: UInt64, lastCopiedBoundary: UInt64?
    ) -> Bool {
        guard displayTime == 0 || displayTime > boundary else { return false }
        return changed(status: status, dirty: dirty, first: lastCopiedBoundary != boundary)
    }

    static func changed(status: SCFrameStatus, dirty: [CGRect]?, first: Bool) -> Bool {
        guard status == .complete || status == .started else { return false }
        return first || dirty == nil || dirty?.contains(where: { !$0.isEmpty }) == true
    }

    static func rects(_ attachment: Any?) -> [CGRect]? {
        if let values = attachment as? [CGRect] { return values }
        if let dictionaries = attachment as? [NSDictionary] {
            return dictionaries.compactMap { CGRect(dictionaryRepresentation: $0) }
        }
        return nil
    }

    static func adopt(_ sample: CMSampleBuffer) -> CMReadySampleBuffer<CVReadOnlyPixelBuffer>? {
        guard sample.isValid, sample.dataReadiness == .ready, sample.numSamples == 1, sample.imageBuffer != nil
        else { return nil }
        // The serial SCK callback retains this immutable sample for this call.
        // SAFETY: Adoption is read-only. Only an independent pixel copy leaves it.
        nonisolated(unsafe) let owned = sample
        return CMReadySampleBuffer<CVReadOnlyPixelBuffer>(unsafeWithPixelBuffer: owned)
    }
}

private final class ScreenOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let sink: AsyncStream<ScreenSample>.Continuation
    let filterBoundary = Atomic<UInt64>(0)
    private var lastCopiedBoundary: UInt64?  // Only touched on the serial screen queue.

    init(sink: AsyncStream<ScreenSample>.Continuation) { self.sink = sink }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]], let info = attachments.first,
            let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw)
        else { return }
        let dirty = ScreenBuffer.rects(info[.dirtyRects])
        let boundary = filterBoundary.load(ordering: .acquiring)
        let host = info[.displayTime] as? UInt64 ?? 0
        guard
            ScreenBuffer.shouldCopy(
                status: status, dirty: dirty, displayTime: host, boundary: boundary,
                lastCopiedBoundary: lastCopiedBoundary),
            let ready = ScreenBuffer.adopt(sampleBuffer)
        else { return }
        let now = Int64(DispatchTime.now().uptimeNanoseconds)
        let ns = host == 0 ? now : Int64((AVAudioTime.seconds(forHostTime: host) * 1e9).rounded())
        let utc = Timestamp.now - (now - ns) / 1_000_000
        guard let pixels = try? ready.content.ownedCopy() else {
            sink.finish()
            return
        }
        lastCopiedBoundary = boundary
        sink.yield(
            ScreenSample(pixels: pixels, timeMS: utc, monotonicNS: ns, displayTime: host, dirtyRects: dirty ?? []))
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) { sink.finish() }
}
