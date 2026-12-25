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
    public init(title: String? = nil, url: String? = nil, text: String? = nil, isPrivateWindow: Bool = false) {
        self.title = title
        self.url = url
        self.text = text
        self.isPrivateWindow = isPrivateWindow
    }
}

public protocol AXInspecting: Sendable {
    func read(pid: pid_t) async -> AXSnapshot?
    func cancel()
}

/// Read-only accessibility queries. A slow or changing target must never
/// hold up ingestion or publish text under another app's frame.
public final class AXLiteAdapter: AXInspecting, Sendable {
    static let byteLimit = 64 * 1024
    static let budgetNS: UInt64 = 50_000_000
    private let queue = DispatchQueue(label: "recalld.ax.visible", qos: .utility)
    private let active = Mutex<Request?>(nil)

    public init() {}

    public static var trusted: Bool { AXIsProcessTrusted() }
    public static var idleSeconds: TimeInterval {
        guard let any = CGEventType(rawValue: UInt32.max) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    public func cancel() {
        active.withLock { state in
            state?.complete(nil)
            state = nil
        }
    }

    public func read(pid: pid_t) async -> AXSnapshot? {
        guard pid > 0, !Task.isCancelled else { return nil }
        let request = Request()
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
        let deadline = DispatchTime.now() + .nanoseconds(Int(budgetNS))
        private struct State {
            var reply: CheckedContinuation<AXSnapshot?, Never>?
            var finished = false
        }
        private let state = Mutex(State())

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

        private func stringAttr(_ element: AXUIElement, _ key: String) -> String {
            (value(element, key) as? String) ?? ""
        }

        /// Shallow breadth-first inspection of native browser window chrome (`AXWindow`, `AXToolbar`,
        /// sidebar profile indicators) while skipping web content, tab strips, and menus so normal
        /// browsing never false-positives on page text or "New Incognito Window" menu items.
        private func detectPrivateBrowserChrome(window: AXUIElement) -> Bool {
            let skippedRoles: Set<String> = [
                "AXWebArea", "AXScrollArea", "AXMenuBar", "AXMenu", "AXMenuItem", "AXTabGroup", "AXRadioButton",
            ]
            var queue: [(AXUIElement, Int)] = [(window, 0)]
            var index = 0
            var visited = 0
            let maxNodes = 48
            let maxDepth = 4
            while index < queue.count, visited < maxNodes, remaining > 0.008 {
                let (node, depth) = queue[index]
                index += 1
                visited += 1
                let role = stringAttr(node, kAXRoleAttribute)
                if depth > 0, skippedRoles.contains(role) { continue }
                let identifier = stringAttr(node, kAXIdentifierAttribute)
                let title = stringAttr(node, kAXTitleAttribute)
                let desc = stringAttr(node, kAXDescriptionAttribute)
                let help = stringAttr(node, kAXHelpAttribute)
                let val = role == "AXStaticText" ? stringAttr(node, kAXValueAttribute) : ""
                if PrivateBrowsingDetector.isPrivateChromeElement(
                    role: role, identifier: identifier, title: title, description: desc, help: help, value: val)
                {
                    return true
                }
                guard depth < maxDepth else { continue }
                if let children = value(node, kAXChildrenAttribute) as? [AXUIElement] {
                    for child in children.prefix(24) where queue.count < maxNodes {
                        queue.append((child, depth + 1))
                    }
                }
            }
            return false
        }

        func snapshot(pid: pid_t) -> AXSnapshot? {
            let system = AXUIElementCreateSystemWide()
            guard let app = element(system, kAXFocusedApplicationAttribute) else { return nil }
            var actual: pid_t = 0
            guard AXUIElementGetPid(app, &actual) == .success, actual == pid else { return nil }
            let window = element(app, kAXFocusedWindowAttribute)
            let focused = element(app, kAXFocusedUIElementAttribute)
            let title = window.flatMap { value($0, kAXTitleAttribute) as? String }
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            if PrivateBrowsingDetector.isKnownBrowser(bundleID: bundleID) {
                if let title, PrivateBrowsingDetector.isPrivateWindowTitle(bundleID: bundleID, title: title) {
                    return AXSnapshot(title: AXLiteAdapter.capped(title), isPrivateWindow: true)
                }
                if let window, detectPrivateBrowserChrome(window: window) {
                    return AXSnapshot(title: title.map(AXLiteAdapter.capped), isPrivateWindow: true)
                }
            }
            let rawURL =
                focused.flatMap { value($0, kAXURLAttribute) }
                ?? window.flatMap { value($0, kAXDocumentAttribute) }
            let url = (rawURL as? URL)?.absoluteString ?? (rawURL as? String)
            let text = focused.flatMap { visible($0) }
            guard remaining > 0,
                let latest = element(system, kAXFocusedApplicationAttribute), CFEqual(app, latest),
                window == element(app, kAXFocusedWindowAttribute),
                focused == element(app, kAXFocusedUIElementAttribute)
            else { return nil }
            return AXSnapshot(title: title.map(AXLiteAdapter.capped), url: url.map(AXLiteAdapter.capped), text: text)
        }
    }
}
