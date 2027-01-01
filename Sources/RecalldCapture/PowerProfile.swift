import AppKit
import CoreAudio
import CoreGraphics
import Foundation
import IOKit.ps
import RecalldCore

public enum PowerProfile: String, Sendable { case performance, balanced, saver, paused }

public struct CaptureConditions: PowerSource, Sendable {
    /// nil means external power, or no battery reported.
    public var batteryPercent: Int?
    public var lowPowerMode: Bool
    public var thermalState: ProcessInfo.ThermalState
    public var freeBytes: Int64
    public var accessibility: Bool
    public var screenAccess: Bool
    public var userIdleSeconds: TimeInterval
    public var inExternalCall: Bool
    public var screenLocked: Bool

    public init(
        batteryPercent: Int? = nil, lowPowerMode: Bool = false, thermalState: ProcessInfo.ThermalState = .nominal,
        freeBytes: Int64, accessibility: Bool = false, screenAccess: Bool = false, userIdleSeconds: TimeInterval = 0,
        inExternalCall: Bool = false, screenLocked: Bool = false
    ) {
        self.batteryPercent = batteryPercent
        self.lowPowerMode = lowPowerMode
        self.thermalState = thermalState
        self.freeBytes = freeBytes
        self.accessibility = accessibility
        self.screenAccess = screenAccess
        self.userIdleSeconds = userIdleSeconds
        self.inExternalCall = inExternalCall
        self.screenLocked = screenLocked
    }

    public var pauseReason: String? {
        if freeBytes < 5 * RetentionWorker.gib { return "low_disk" }
        if thermalState == .critical { return "thermal_critical" }
        if let batteryPercent, batteryPercent <= 10 { return "low_battery" }
        return nil
    }

    public var profile: PowerProfile {
        if pauseReason != nil { return .paused }
        if thermalState == .serious || (batteryPercent.map { $0 <= 25 } ?? false) { return .saver }
        if lowPowerMode || batteryPercent != nil || freeBytes < 20 * RetentionWorker.gib || thermalState == .fair {
            return .balanced
        }
        return .performance
    }
}

public protocol CaptureEnvironment: RecalldCore.Clock {
    func conditions() -> CaptureConditions
    /// Lightweight probe used by callers that only need external-call state without
    /// querying disk capacity, IOKit battery, or display session dictionaries.
    func hasExternalCall() -> Bool
    /// Lightweight probe used by idle-on-AC background workers to abort immediately
    /// when external power is removed or the user resumes typing/pointing.
    func isOnACPower() -> Bool
    func userIdleSeconds() -> TimeInterval
}

extension CaptureEnvironment {
    public func hasExternalCall() -> Bool { conditions().inExternalCall }
    public func isOnACPower() -> Bool { conditions().batteryPercent == nil }
    public func userIdleSeconds() -> TimeInterval { conditions().userIdleSeconds }
}

public struct MacCaptureEnvironment: CaptureEnvironment {
    private let paths: RecalldPaths
    public init(paths: RecalldPaths) { self.paths = paths }
    public var nowMS: Int64 { Timestamp.now }
    public var monotonicNS: Int64 { Int64(DispatchTime.now().uptimeNanoseconds) }

    private var battery: Int? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue(),
            source as String == kIOPSBatteryPowerValue,
            let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for item in sources {
            guard let values = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any],
                values[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                let current = values[kIOPSCurrentCapacityKey] as? Int,
                let maxValue = values[kIOPSMaxCapacityKey] as? Int, maxValue > 0
            else { continue }
            return min(100, max(0, current * 100 / maxValue))
        }
        return nil
    }

    /// Fast read-only check for whether macOS is currently at the lock screen or switched away
    /// from the console user, complementing `com.apple.screenIsLocked` notifications.
    private static func isSessionLocked() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if (info["CGSSessionScreenIsLocked"] as? Bool) == true { return true }
        if let onConsole = info[kCGSessionOnConsoleKey as String] as? Bool, !onConsole { return true }
        return false
    }

    /// Fast read-only Core Audio HAL check for whether another app (Zoom, Meet, Teams, Slack,
    /// FaceTime, etc.) is currently in a live call, even while Recalld capture is paused.
    private static func hasActiveExternalCall() -> Bool {
        guard let objects = try? HAL.processes() else { return false }
        return hasActiveExternalCall(
            objects, ownPID: ProcessInfo.processInfo.processIdentifier, hardware: HAL.self,
            hasCallWindow: MacMeetingContextObserver.hasOpenCallWindow)
    }

    static func hasActiveExternalCall<Hardware: AudioProcessReading>(
        _ objects: [AudioObjectID], ownPID: pid_t, hardware: Hardware.Type,
        hasCallWindow: (pid_t, String) -> Bool
    ) -> Bool {
        for id in objects {
            if hardware.knownIdle(id) { continue }
            guard let pid = try? hardware.processID(id),
                pid > 0, pid != ownPID
            else { continue }
            let bundle = (try? hardware.bundleID(id)) ?? ""
            if MeetingDetector.systemInputDaemons.contains(bundle) { continue }
            let inputRunning = (try? hardware.read(id, kAudioProcessPropertyIsRunningInput, initial: UInt32(0))) ?? 0
            if inputRunning != 0 { return true }
            if MacMeetingContextObserver.isSupportedCallApp(bundle) {
                let outputRunning =
                    (try? hardware.read(id, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0))) ?? 0
                if outputRunning != 0 && hasCallWindow(pid, bundle) {
                    return true
                }
            }
        }
        return false
    }

    public static func availableDiskBytes(at url: URL) -> Int64? {
        if let important = (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage, important > 0
        {
            return important
        }
        return (try? FileManager.default.attributesOfFileSystem(forPath: url.path)[.systemFreeSize] as? NSNumber)?
            .int64Value
    }

    public func hasExternalCall() -> Bool {
        Self.hasActiveExternalCall()
    }

    public func isOnACPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue()
        else { return true }
        return (source as String) != kIOPSBatteryPowerValue
    }

    public func userIdleSeconds() -> TimeInterval {
        AXLiteAdapter.idleSeconds
    }

    public func conditions() -> CaptureConditions {
        let free = Self.availableDiskBytes(at: paths.home)
        return CaptureConditions(
            batteryPercent: battery, lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalState: ProcessInfo.processInfo.thermalState,
            freeBytes: free ?? Int64.max, accessibility: AXLiteAdapter.trusted,
            screenAccess: CGPreflightScreenCaptureAccess(), userIdleSeconds: AXLiteAdapter.idleSeconds,
            inExternalCall: Self.hasActiveExternalCall(), screenLocked: Self.isSessionLocked())
    }
}

public enum CaptureLifecycleEvent: Sendable {
    case sleep, wake, displaySleep, displayWake, lock, unlock, focusChanged, displayChanged, powerChanged
}

public protocol CaptureLifecycleObserving: Sendable {
    func events() async -> AsyncStream<CaptureLifecycleEvent>
    func stop() async
}

private final class PowerCallbackBox: Sendable {
    let continuation: AsyncStream<CaptureLifecycleEvent>.Continuation
    init(continuation: AsyncStream<CaptureLifecycleEvent>.Continuation) {
        self.continuation = continuation
    }
}

/// Observations outlive a stopped SCStream, so wake and unlock can re-arm it.
@MainActor
public final class MacCaptureLifecycle: CaptureLifecycleObserving {
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var continuation: AsyncStream<CaptureLifecycleEvent>.Continuation?
    private var powerRunLoopSource: CFRunLoopSource?
    private var powerContext: Unmanaged<PowerCallbackBox>?
    public nonisolated init() {}

    public func events() -> AsyncStream<CaptureLifecycleEvent> {
        stop()
        let pair = AsyncStream<CaptureLifecycleEvent>.makeStream()
        continuation = pair.continuation
        func observe(_ center: NotificationCenter, _ name: Notification.Name, _ event: CaptureLifecycleEvent) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                pair.continuation.yield(event)
            }
            observers.append((center, token))
        }
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification, .sleep)
        observe(workspace, NSWorkspace.didWakeNotification, .wake)
        observe(workspace, NSWorkspace.screensDidSleepNotification, .displaySleep)
        observe(workspace, NSWorkspace.screensDidWakeNotification, .displayWake)
        observe(workspace, NSWorkspace.didActivateApplicationNotification, .focusChanged)
        observe(workspace, NSWorkspace.didLaunchApplicationNotification, .displayChanged)
        observe(.default, NSApplication.didChangeScreenParametersNotification, .displayChanged)
        observe(.default, ProcessInfo.thermalStateDidChangeNotification, .powerChanged)
        observe(.default, Notification.Name.NSProcessInfoPowerStateDidChange, .powerChanged)
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, Notification.Name("com.apple.screenIsLocked"), .lock)
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked"), .unlock)

        // Register an immediate IOKit power-source run-loop callback so AC unplug emits
        // `.powerChanged` instantaneously instead of waiting for the 5-second coordinator timer.
        let box = PowerCallbackBox(continuation: pair.continuation)
        let unmanaged = Unmanaged.passRetained(box)
        let callback: IOPowerSourceCallbackType = { context in
            guard let context else { return }
            let holder = Unmanaged<PowerCallbackBox>.fromOpaque(context).takeUnretainedValue()
            holder.continuation.yield(.powerChanged)
        }
        if let source = IOPSNotificationCreateRunLoopSource(callback, unmanaged.toOpaque())?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            powerRunLoopSource = source
            powerContext = unmanaged
        } else {
            unmanaged.release()
        }
        return pair.stream
    }

    public func stop() {
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        if let source = powerRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
            CFRunLoopSourceInvalidate(source)
            powerRunLoopSource = nil
        }
        if let ctx = powerContext {
            ctx.release()
            powerContext = nil
        }
        continuation?.finish()
        continuation = nil
    }
}
