import AVFAudio
import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import RecalldCore
import RecalldMedia
import ScreenCaptureKit

public protocol VisualCapturing: Sendable {
    func start(exclusions: CaptureExclusions) async throws -> AsyncStream<CapturedFrame>
    func refresh() async throws
    func stop() async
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
    private var selected: Selection?
    private var bundleByPID: [pid_t: String] = [:]
    private var generation: UInt64 = 0

    public nonisolated init(framesPerSecond: Double = 0.5) {
        self.fps = Self.effectiveRate(framesPerSecond)
    }

    nonisolated static func effectiveRate(_ fps: Double) -> Double {
        fps.isFinite && fps > 0 ? min(fps, 1) : 0.5
    }

    private struct Selection: Equatable {
        let display: CGDirectDisplayID
        let pixels: CGSize
        let scale: Double
        let processes: Set<pid_t>
        let windows: Set<CGWindowID>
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

    private func localBlockedPIDs(from bundlesByPID: [pid_t: String]) -> Set<pid_t> {
        var blocked: Set<pid_t> = [getpid()]
        for (pid, bundle) in bundlesByPID where exclusions.bundles.contains(bundle) {
            blocked.insert(pid)
        }
        return blocked
    }

    private func localExcludedWindowIDs(from bundlesByPID: [pid_t: String]) -> Set<CGWindowID> {
        guard exclusions.hasWindowFilters else { return [] }
        let windows =
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        var excluded: Set<CGWindowID> = []
        for window in windows {
            guard window[kCGWindowLayer as String] as? Int == 0,
                let id = window[kCGWindowNumber as String] as? Int,
                let name = window[kCGWindowName as String] as? String, !name.isEmpty
            else { continue }
            let ownerPID = window[kCGWindowOwnerPID as String] as? pid_t ?? 0
            let ownerBundle = bundlesByPID[ownerPID] ?? ""
            if exclusions.excludes(bundle: ownerBundle, title: name) {
                excluded.insert(CGWindowID(clamping: id))
            }
        }
        return excluded
    }

    /// Called on activation, display changes and changes to window exclusions.
    public func refresh() async throws {
        guard sink != nil else { return }
        let active = NSScreen.main?.cgDirectDisplayID ?? CGMainDisplayID()
        let bundles = runningBundleMap()
        bundleByPID = bundles
        // Fast local pre-check: avoid hammering WindowServer / replayd with SCShareableContent
        // on every 5s tick or app switch when display, blocked apps, and excluded windows are unchanged.
        if current != nil, let selected, selected.display == active {
            let blockedPIDs = localBlockedPIDs(from: bundles)
            let excludedWindows = localExcludedWindowIDs(from: bundles)
            if blockedPIDs == selected.processes, excludedWindows == selected.windows {
                return
            }
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == active }) ?? content.displays.first
        else { throw VisualCaptureError.noDisplay }
        let blocked = content.applications.filter {
            $0.processID == getpid() || exclusions.bundles.contains($0.bundleIdentifier)
        }
        let blockedPIDs = Set(blocked.map(\.processID))
        let titled = content.windows.filter { window in
            guard window.windowLayer == 0, let title = window.title, !title.isEmpty, exclusions.hasWindowFilters
            else { return false }
            let bundle = window.owningApplication?.bundleIdentifier ?? ""
            return exclusions.excludes(bundle: bundle, title: title)
        }
        let filter: SCContentFilter
        if titled.isEmpty {
            filter = SCContentFilter(display: display, excludingApplications: blocked, exceptingWindows: [])
        } else {
            // With an *excluding* application filter, exceptions re-include
            // windows. Use the including form only while excluded windows are actually on screen.
            let allowed = content.applications.filter { !blockedPIDs.contains($0.processID) }
            filter = SCContentFilter(display: display, including: allowed, exceptingWindows: titled)
        }
        let scale = Double(filter.pointPixelScale)
        let size = CGSize(
            width: (filter.contentRect.width * scale).rounded(),
            height: (filter.contentRect.height * scale).rounded())
        // Track only blockedPIDs + subtracted window IDs so unrelated background daemons
        // starting or exiting never tear down and restart SCStream.
        let next = Selection(
            display: display.displayID, pixels: size, scale: scale,
            processes: blockedPIDs, windows: Set(titled.map(\.windowID)))
        guard selected != next else { return }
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

    private func publish(_ sample: ScreenSample, selection: Selection) {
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
            if exclusions.hasWindowFilters && !selection.windows.contains(CGWindowID(clamping: id))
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
