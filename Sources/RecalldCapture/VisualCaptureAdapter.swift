import AVFAudio
import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import RecalldCore
import RecalldMedia
import ScreenCaptureKit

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
    case includeApplicationsExceptWindows(allowedPIDs: Set<pid_t>, excludedWindows: Set<CGWindowID>)
}

/// Pure, deterministic planning for `SCContentFilter` and `SCShareableContent` throttling.
/// Keeps background helper PID churn from ever triggering `SCStream` tear-down storms.
public enum VisualFilterPlanner: Sendable {
    public static func blockedPIDs(
        runningApps: [pid_t: String], selfPID: pid_t, exclusions: CaptureExclusions
    ) -> Set<pid_t> {
        var blocked: Set<pid_t> = [selfPID]
        for (pid, bundle) in runningApps where exclusions.bundles.contains(bundle) {
            blocked.insert(pid)
        }
        return blocked
    }

    private static func matchesFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        guard a.width > 0, a.height > 0, b.width > 0, b.height > 0 else { return false }
        let tol: CGFloat = 6
        return abs(a.minX - b.minX) <= tol && abs(a.minY - b.minY) <= tol
            && abs(a.width - b.width) <= tol && abs(a.height - b.height) <= tol
    }

    public static func excludedWindowIDs(
        windows: [VisualWindowDescriptor],
        exclusions: CaptureExclusions,
        privateWindowBounds: [pid_t: [CGRect]] = [:]
    ) -> Set<CGWindowID> {
        guard exclusions.hasWindowFilters else { return [] }
        var excluded: Set<CGWindowID> = []
        for window in windows {
            guard window.layer == 0 else { continue }
            if !window.title.isEmpty, exclusions.excludes(bundle: window.bundleID, title: window.title) {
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

    /// Returns false when local `NSWorkspace` + `CGWindowList` state proves nothing affecting the
    /// active `SCContentFilter` changed, avoiding `SCShareableContent` IPC to WindowServer / replayd.
    public static func shouldQueryShareableContent(
        currentSelection: VisualFilterSelection?,
        activeDisplay: CGDirectDisplayID,
        runningApps: [pid_t: String],
        windows: [VisualWindowDescriptor],
        selfPID: pid_t,
        exclusions: CaptureExclusions,
        privateWindowBounds: [pid_t: [CGRect]] = [:]
    ) -> Bool {
        guard let currentSelection, currentSelection.display == activeDisplay else { return true }
        let nextBlocked = blockedPIDs(runningApps: runningApps, selfPID: selfPID, exclusions: exclusions)
        let nextExcluded = excludedWindowIDs(
            windows: windows, exclusions: exclusions, privateWindowBounds: privateWindowBounds)
        return nextBlocked != currentSelection.blockedPIDs || nextExcluded != currentSelection.excludedWindows
    }

    /// Plans the exact `SCContentFilter` mode and minimal `VisualFilterSelection` diff key.
    /// Uses `.excludeApplications` whenever zero excluded windows are visible, and tracks ONLY
    /// `blockedPIDs` + `excludedWindows` in `VisualFilterSelection`.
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
        let blocked = blockedPIDs(runningApps: runningApps, selfPID: selfPID, exclusions: exclusions)
        let excluded = excludedWindowIDs(
            windows: windows, exclusions: exclusions, privateWindowBounds: privateWindowBounds)
        let selection = VisualFilterSelection(
            display: display, pixels: pixels, scale: scale, blockedPIDs: blocked, excludedWindows: excluded)
        if excluded.isEmpty {
            return (selection, .excludeApplications(blocked))
        }
        let allowed = Set(runningApps.keys).subtracting(blocked)
        return (selection, .includeApplicationsExceptWindows(allowedPIDs: allowed, excludedWindows: excluded))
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
    private var selected: VisualFilterSelection?
    private var bundleByPID: [pid_t: String] = [:]
    private var watchdog = StreamRestartWatchdog()
    private var shareableContentQueries = 0
    private var generation: UInt64 = 0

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
        do { try await refresh() } catch {
            await stop()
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

    private func localWindowDescriptors(from bundlesByPID: [pid_t: String]) -> [VisualWindowDescriptor] {
        guard exclusions.hasWindowFilters else { return [] }
        let windows =
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.compactMap { window in
            guard let id = window[kCGWindowNumber as String] as? Int else { return nil }
            let name = (window[kCGWindowName as String] as? String) ?? ""
            let layer = window[kCGWindowLayer as String] as? Int ?? 0
            let ownerPID = window[kCGWindowOwnerPID as String] as? pid_t ?? 0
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
        guard sink != nil else { return }
        let active = NSScreen.main?.cgDirectDisplayID ?? CGMainDisplayID()
        let bundles = runningBundleMap()
        bundleByPID = bundles
        let selfPID = getpid()
        let localWindows = localWindowDescriptors(from: bundles)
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
        let privateBounds = AXLiteAdapter.privateBrowserWindowBounds(forPIDs: visibleBrowserPIDs)
        // Fast local pre-check: avoid hammering WindowServer / replayd with SCShareableContent
        // on every 5s tick or app switch when display, blocked apps, and excluded windows are unchanged.
        if current != nil,
            !VisualFilterPlanner.shouldQueryShareableContent(
                currentSelection: selected, activeDisplay: active, runningApps: bundles,
                windows: localWindows, selfPID: selfPID, exclusions: exclusions,
                privateWindowBounds: privateBounds)
        {
            return
        }
        let nowNS = Int64(DispatchTime.now().uptimeNanoseconds)
        if current != nil, watchdog.isThrottled(nowNS: nowNS) {
            return
        }
        shareableContentQueries += 1
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == active }) ?? content.displays.first
        else { throw VisualCaptureError.noDisplay }
        let appMap = Dictionary(
            content.applications.map { ($0.processID, $0.bundleIdentifier) },
            uniquingKeysWith: { first, _ in first })
        let scWindows = content.windows.map { window in
            VisualWindowDescriptor(
                windowID: window.windowID, ownerPID: window.owningApplication?.processID ?? 0,
                bundleID: window.owningApplication?.bundleIdentifier ?? "",
                title: window.title ?? "", layer: window.windowLayer, bounds: window.frame)
        }
        let blocked = content.applications.filter {
            $0.processID == selfPID || exclusions.bundles.contains($0.bundleIdentifier)
        }
        let excludedIDs = VisualFilterPlanner.excludedWindowIDs(
            windows: scWindows, exclusions: exclusions, privateWindowBounds: privateBounds)
        let titled = content.windows.filter { excludedIDs.contains($0.windowID) }
        let filter: SCContentFilter
        if titled.isEmpty {
            filter = SCContentFilter(display: display, excludingApplications: blocked, exceptingWindows: [])
        } else {
            // With an *excluding* application filter, exceptions re-include
            // windows. Use the including form only while excluded windows are actually on screen.
            let blockedPIDs = Set(blocked.map(\.processID))
            let allowed = content.applications.filter { !blockedPIDs.contains($0.processID) }
            filter = SCContentFilter(display: display, including: allowed, exceptingWindows: titled)
        }
        let scale = Double(filter.pointPixelScale)
        let size = CGSize(
            width: (filter.contentRect.width * scale).rounded(),
            height: (filter.contentRect.height * scale).rounded())
        let (next, _) = VisualFilterPlanner.planFilter(
            display: display.displayID, pixels: size, scale: scale,
            runningApps: appMap, windows: scWindows, selfPID: selfPID, exclusions: exclusions,
            privateWindowBounds: privateBounds)
        guard selected != next else { return }
        if current != nil, !watchdog.recordRestart(nowNS: Int64(DispatchTime.now().uptimeNanoseconds)) {
            return
        }
        await disconnect()
        guard sink != nil else { return }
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
        try await stream.startCapture()
        selected = next
        let token = generation
        pump = Task { [weak self] in
            for await sample in frames.stream {
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.publish(sample, selection: next)
            }
            guard let self, self.generation == token else { return }
            self.sink?.finish()
        }
    }

    private func publish(_ sample: ScreenSample, selection: VisualFilterSelection) {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return }
        let bundle = app.bundleIdentifier ?? ""
        guard !exclusions.bundles.contains(bundle) else { return }
        let pid = app.processIdentifier
        let windows =
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        var windowID = 0
        var title = ""
        for window in windows {
            let id = window[kCGWindowNumber as String] as? Int ?? 0
            let name = window[kCGWindowName as String] as? String ?? ""
            let ownerPID = window[kCGWindowOwnerPID as String] as? pid_t ?? 0
            let ownerBundle = ownerPID == pid ? bundle : (bundleByPID[ownerPID] ?? "")
            // A window may have just changed its title (or entered Incognito/Private mode).
            // Do not expose the intervening frame between a title change and filter refresh.
            if exclusions.hasWindowFilters && !selection.excludedWindows.contains(CGWindowID(clamping: id))
                && exclusions.excludes(bundle: ownerBundle, title: name)
            {
                return
            }
            if windowID == 0, ownerPID == pid,
                window[kCGWindowLayer as String] as? Int == 0
            {
                windowID = id
                title = name
            }
        }
        guard !exclusions.excludes(bundle: bundle, title: title) else { return }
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
        sink?.yield(
            CapturedFrame(
                frame: frame, displayID: id, pid: pid, pixels: sample.pixels,
                dirtyRects: sample.dirtyRects, hebrewKeyboard: OCRHints.currentKeyboardIsHebrew()))
    }

    private func disconnect() async {
        generation &+= 1
        pump?.cancel()
        pump = nil
        selected = nil
        if let current {
            try? await current.stopCapture()
            if let output { try? current.removeStreamOutput(output, type: .screen) }
        }
        output?.sink.finish()
        output = nil
        current = nil
    }

    public func stop() async {
        sink?.finish()
        sink = nil
        watchdog.reset()
        await disconnect()
    }
}

private struct ScreenSample: Sendable {
    let pixels: CVReadOnlyPixelBuffer
    let timeMS: Int64
    let monotonicNS: Int64
    let dirtyRects: [CGRect]
}

enum ScreenBuffer {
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
    private var first = true  // Only read/written on the serial screen queue.

    init(sink: AsyncStream<ScreenSample>.Continuation) { self.sink = sink }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]], let info = attachments.first,
            let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw)
        else { return }
        let dirty = ScreenBuffer.rects(info[.dirtyRects])
        guard ScreenBuffer.changed(status: status, dirty: dirty, first: first),
            let ready = ScreenBuffer.adopt(sampleBuffer)
        else { return }
        let now = Int64(DispatchTime.now().uptimeNanoseconds)
        let host = info[.displayTime] as? UInt64 ?? 0
        let ns = host == 0 ? now : Int64((AVAudioTime.seconds(forHostTime: host) * 1e9).rounded())
        let utc = Timestamp.now - (now - ns) / 1_000_000
        guard let pixels = try? ready.content.ownedCopy() else {
            sink.finish()
            return
        }
        first = false
        sink.yield(ScreenSample(pixels: pixels, timeMS: utc, monotonicNS: ns, dirtyRects: dirty ?? []))
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) { sink.finish() }
}
