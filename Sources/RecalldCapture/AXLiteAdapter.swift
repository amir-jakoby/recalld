import AppKit
import ApplicationServices
import Foundation
import RecalldCore
import Synchronization

public struct AXSnapshot: Sendable {
    public let title: String?
    public let url: String?
    public let text: String?
    public let isPrivateWindow: Bool
    /// False when a known browser's private-window check could not complete within the AX budget
    /// (e.g. page-load stall or transient nil window) so capture fails closed instead of leaking.
    public let privateCheckComplete: Bool
    public init(
        title: String? = nil, url: String? = nil, text: String? = nil,
        isPrivateWindow: Bool = false, privateCheckComplete: Bool = true
    ) {
        self.title = title
        self.url = url
        self.text = text
        self.isPrivateWindow = isPrivateWindow
        self.privateCheckComplete = privateCheckComplete
    }
}

public protocol AXInspecting: Sendable {
    var isTrusted: Bool { get }
    func read(pid: pid_t) async -> AXSnapshot?
    func cancel()
}

extension AXInspecting {
    public var isTrusted: Bool { true }
}

/// Read-only accessibility queries. A slow or changing target must never
/// hold up ingestion or publish text under another app's frame.
public final class AXLiteAdapter: AXInspecting, Sendable {
    static let byteLimit = 64 * 1024
    static let budgetNS: UInt64 = 50_000_000
    static let browserBudgetNS: UInt64 = 120_000_000
    private let queue = DispatchQueue(label: "recalld.ax.visible", qos: .utility)
    private let active = Mutex<Request?>(nil)

    public init() {}

    public var isTrusted: Bool { Self.trusted }
    public static var trusted: Bool { AXIsProcessTrusted() }
    public static var idleSeconds: TimeInterval {
        guard let any = CGEventType(rawValue: UInt32.max) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    /// Fast top-level AXWindow scan for running known browsers so `SCContentFilter` can mask
    /// visible private/incognito browser windows even when another app is frontmost.
    /// Uses only public Accessibility APIs (`kAXWindowsAttribute` + batched attribute read).
    public static func privateBrowserWindowBounds(forPIDs bundlesByPID: [pid_t: String]) -> [pid_t: [CGRect]] {
        browserWindowScan(forPIDs: bundlesByPID).bounds
    }

    struct BrowserWindowScan {
        var bounds: [pid_t: [CGRect]] = [:]
        var incomplete: Set<pid_t> = []
    }

    static func browserWindowScan(forPIDs bundlesByPID: [pid_t: String]) -> BrowserWindowScan {
        guard !bundlesByPID.isEmpty else { return BrowserWindowScan() }
        guard trusted else { return BrowserWindowScan(incomplete: Set(bundlesByPID.keys)) }
        var result = BrowserWindowScan()
        let attrs =
            [
                kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                kAXPositionAttribute, kAXSizeAttribute,
            ] as CFArray
        for (pid, bundleID) in bundlesByPID where pid > 0 && PrivateBrowsingDetector.isKnownBrowser(bundleID: bundleID)
        {
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(axApp, 0.025)
            var winsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
                let wins = winsRef as? [AXUIElement]
            else {
                result.incomplete.insert(pid)
                continue
            }
            if wins.isEmpty || wins.count > 24 { result.incomplete.insert(pid) }
            var matched: [CGRect] = []
            for win in wins.prefix(24) {
                AXUIElementSetMessagingTimeout(win, 0.015)
                var valuesRef: CFArray?
                guard
                    AXUIElementCopyMultipleAttributeValues(win, attrs, [], &valuesRef) == .success,
                    let values = valuesRef as? [AnyObject], values.count == 5
                else {
                    result.incomplete.insert(pid)
                    continue
                }
                let id = (values[0] as? String) ?? ""
                let title = (values[1] as? String) ?? ""
                let desc = (values[2] as? String) ?? ""
                let isPrivate =
                    PrivateBrowsingDetector.isPrivateWindowTitle(bundleID: bundleID, title: title)
                    || PrivateBrowsingDetector.isPrivateChromeElement(
                        role: "AXWindow", identifier: id, title: title, description: desc)
                guard isPrivate else { continue }
                var origin = CGPoint.zero
                var size = CGSize.zero
                if CFGetTypeID(values[3]) == AXValueGetTypeID(), CFGetTypeID(values[4]) == AXValueGetTypeID(),
                    AXValueGetValue(unsafeDowncast(values[3], to: AXValue.self), .cgPoint, &origin),
                    AXValueGetValue(unsafeDowncast(values[4], to: AXValue.self), .cgSize, &size),
                    size.width > 0, size.height > 0
                {
                    matched.append(CGRect(origin: origin, size: size))
                } else {
                    result.incomplete.insert(pid)
                }
            }
            if !matched.isEmpty { result.bounds[pid] = matched }
        }
        return result
    }

    public func cancel() {
        active.withLock { state in
            state?.complete(nil)
            state = nil
        }
    }

    public func read(pid: pid_t) async -> AXSnapshot? {
        guard pid > 0, !Task.isCancelled else { return nil }
        let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        let isBrowser = PrivateBrowsingDetector.isKnownBrowser(bundleID: bundleID)
        EnergyCounters.shared.increment(isBrowser ? \.axBrowserReads : \.axNonBrowserReads)
        let budget = isBrowser ? Self.browserBudgetNS : Self.budgetNS
        let request = Request(budgetNS: budget, bundleID: bundleID)
        active.withLock { current in
            current?.complete(nil)
            current = request
        }
        defer {
            active.withLock { if $0 === request { $0 = nil } }
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                request.install(continuation)
                queue.async {
                    guard request.remaining > 0, Self.trusted else {
                        request.complete(nil)
                        return
                    }
                    request.complete(request.snapshot(pid: pid))
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: request.deadline) {
                    request.complete(nil)
                }
            }
        } onCancel: {
            request.complete(nil)
        }
    }

    /// Stop at a complete UTF-8 scalar without normalizing or changing text.
    static func capped(_ text: String) -> String {
        let bytes = text.utf8
        guard let boundary = bytes.index(bytes.startIndex, offsetBy: byteLimit, limitedBy: bytes.endIndex),
            boundary != bytes.endIndex
        else { return text }
        var end = boundary
        while end != bytes.startIndex && bytes[end] & 0xc0 == 0x80 { end = bytes.index(before: end) }
        return String(decoding: bytes[..<end], as: UTF8.self)
    }

    private final class Request: Sendable {
        let deadline: DispatchTime
        let bundleID: String
        private struct State {
            var reply: CheckedContinuation<AXSnapshot?, Never>?
            var finished = false
        }
        private let state = Mutex(State())

        init(budgetNS: UInt64, bundleID: String) {
            self.deadline = DispatchTime.now() + .nanoseconds(Int(budgetNS))
            self.bundleID = bundleID
        }

        func install(_ reply: CheckedContinuation<AXSnapshot?, Never>) {
            state.withLock {
                if $0.finished { reply.resume(returning: nil) } else { $0.reply = reply }
            }
        }

        func complete(_ result: AXSnapshot?) {
            state.withLock {
                guard !$0.finished else { return }
                $0.finished = true
                $0.reply?.resume(returning: DispatchTime.now() < deadline ? result : nil)
                $0.reply = nil
            }
        }

        var remaining: Float {
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadline.uptimeNanoseconds > now, !state.withLock({ $0.finished }) else { return 0 }
            return Float(deadline.uptimeNanoseconds - now) / 1e9
        }

        private func ready(_ element: AXUIElement) -> Bool {
            let timeout = remaining
            return timeout > 0 && AXUIElementSetMessagingTimeout(element, timeout) == .success
        }

        private func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            guard ready(element) else { return nil }
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
            return result
        }

        private func multiValues(_ element: AXUIElement, _ keys: [String]) -> [AnyObject]? {
            guard ready(element) else { return nil }
            var result: CFArray?
            guard
                AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &result) == .success,
                let array = result as? [AnyObject], array.count == keys.count
            else { return nil }
            return array
        }

        private func element(_ root: AXUIElement, _ name: String) -> AXUIElement? {
            guard let value = value(root, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return unsafeDowncast(value, to: AXUIElement.self)
        }

        private func visible(_ target: AXUIElement) -> String? {
            guard let raw = value(target, kAXVisibleCharacterRangeAttribute),
                CFGetTypeID(raw) == AXValueGetTypeID()
            else { return nil }
            var range = CFRange()
            guard AXValueGetValue(unsafeDowncast(raw, to: AXValue.self), .cfRange, &range), range.location >= 0,
                range.length > 0
            else { return nil }
            range.length = min(range.length, byteLimit)
            guard range.location <= Int.max - range.length,
                let parameter = AXValueCreate(.cfRange, &range), ready(target)
            else { return nil }
            var text: CFTypeRef?
            guard
                AXUIElementCopyParameterizedAttributeValue(
                    target, kAXStringForRangeParameterizedAttribute as CFString,
                    parameter, &text) == .success, let string = text as? String
            else { return nil }
            return AXLiteAdapter.capped(string)
        }

        /// Shallow breadth-first inspection of native browser window chrome (`AXWindow`, `AXToolbar`,
        /// sidebar profile indicators) using batched `AXUIElementCopyMultipleAttributeValues` IPC
        /// while skipping web content, tab strips, and menus.
        private func detectPrivateBrowserChrome(window: AXUIElement) -> (isPrivate: Bool, complete: Bool) {
            let skippedRoles: Set<String> = [
                "AXWebArea", "AXScrollArea", "AXMenuBar", "AXMenu", "AXMenuItem", "AXTabGroup", "AXRadioButton",
            ]
            let chromeAttrs = [
                kAXRoleAttribute, kAXIdentifierAttribute, kAXTitleAttribute,
                kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute,
            ]
            var queue: [(AXUIElement, Int)] = [(window, 0)]
            var index = 0
            var visited = 0
            let maxNodes = 48
            let maxDepth = 4
            var timedOut = false
            while index < queue.count, visited < maxNodes {
                guard remaining > 0.010 else {
                    timedOut = true
                    break
                }
                let (node, depth) = queue[index]
                index += 1
                visited += 1
                guard let vals = multiValues(node, chromeAttrs) else {
                    if depth == 0 { timedOut = true; break }
                    continue
                }
                let role = (vals[0] as? String) ?? ""
                if depth > 0, skippedRoles.contains(role) { continue }
                let identifier = (vals[1] as? String) ?? ""
                let title = (vals[2] as? String) ?? ""
                let desc = (vals[3] as? String) ?? ""
                let help = (vals[4] as? String) ?? ""
                let val = role == "AXStaticText" ? ((vals[5] as? String) ?? "") : ""
                if PrivateBrowsingDetector.isPrivateChromeElement(
                    role: role, identifier: identifier, title: title, description: desc, help: help, value: val)
                {
                    return (true, true)
                }
                guard depth < maxDepth else { continue }
                if let children = value(node, kAXChildrenAttribute) as? [AXUIElement] {
                    for child in children.prefix(24) where queue.count < maxNodes {
                        queue.append((child, depth + 1))
                    }
                }
            }
            return (false, !timedOut)
        }

        func snapshot(pid: pid_t) -> AXSnapshot? {
            let system = AXUIElementCreateSystemWide()
            guard let app = element(system, kAXFocusedApplicationAttribute) else { return nil }
            var actual: pid_t = 0
            guard AXUIElementGetPid(app, &actual) == .success, actual == pid else { return nil }
            let isKnownBrowser = PrivateBrowsingDetector.isKnownBrowser(bundleID: bundleID)
            let window = element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute)
            if isKnownBrowser {
                guard let window else {
                    return AXSnapshot(isPrivateWindow: false, privateCheckComplete: false)
                }
                // Fast-path top-level AXWindow check in 1 IPC call (catches Dia's `bigIncognitoBrowserWindow_*`,
                // Chrome Incognito, Safari Private, Firefox Private Browsing in < 1 ms).
                if let winVals = multiValues(
                    window, [kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute])
                {
                    let winID = (winVals[0] as? String) ?? ""
                    let winTitle = (winVals[1] as? String) ?? ""
                    let winDesc = (winVals[2] as? String) ?? ""
                    if PrivateBrowsingDetector.isPrivateWindowTitle(bundleID: bundleID, title: winTitle)
                        || PrivateBrowsingDetector.isPrivateChromeElement(
                            role: "AXWindow", identifier: winID, title: winTitle, description: winDesc)
                    {
                        return AXSnapshot(
                            title: winTitle.isEmpty ? nil : AXLiteAdapter.capped(winTitle),
                            isPrivateWindow: true, privateCheckComplete: true)
                    }
                }
                let chromeCheck = detectPrivateBrowserChrome(window: window)
                if chromeCheck.isPrivate {
                    let title = value(window, kAXTitleAttribute) as? String
                    return AXSnapshot(
                        title: title.map(AXLiteAdapter.capped), isPrivateWindow: true, privateCheckComplete: true)
                }
                if !chromeCheck.complete {
                    return AXSnapshot(isPrivateWindow: false, privateCheckComplete: false)
                }
            }
            let focused = element(app, kAXFocusedUIElementAttribute)
            let title = window.flatMap { value($0, kAXTitleAttribute) as? String }
            let rawURL =
                focused.flatMap { value($0, kAXURLAttribute) }
                ?? window.flatMap { value($0, kAXDocumentAttribute) }
            let url = (rawURL as? URL)?.absoluteString ?? (rawURL as? String)
            let text = focused.flatMap { visible($0) }
            guard remaining > 0,
                let latest = element(system, kAXFocusedApplicationAttribute), CFEqual(app, latest),
                window == (element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute)),
                focused == element(app, kAXFocusedUIElementAttribute)
            else { return nil }
            return AXSnapshot(
                title: title.map(AXLiteAdapter.capped), url: url.map(AXLiteAdapter.capped), text: text,
                isPrivateWindow: false, privateCheckComplete: true)
        }
    }
}
