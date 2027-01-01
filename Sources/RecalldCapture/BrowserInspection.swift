import ApplicationServices
import Foundation
import RecalldCore

/// A proof for exactly one frame. There is deliberately no cache of public windows.
enum BrowserInspection {
    enum Node {
        case privateWindow, skip, inspect
    }

    /// Walk the native UI only, breadth first. Dense toolbars and sidebars
    /// can have more than 48 items. Neither a partial read nor exhausting
    /// the bounded queue counts as a completed inspection.
    static func scan<Element>(
        _ window: Element, classify: (Element, Int) -> Node?, children: (Element) -> [Element]?
    ) -> (isPrivate: Bool, complete: Bool) {
        let maxNodes = 128
        var queue = [(window, 0)]
        var index = 0
        while index < queue.count {
            let (node, depth) = queue[index]
            index += 1
            switch classify(node, depth) {
            case .privateWindow: return (true, true)
            case .skip: continue
            case nil: return (false, false)
            case .inspect: break
            }
            guard depth < 4 else { continue }
            guard let next = children(node), depth > 0 || !next.isEmpty, next.count <= maxNodes - queue.count
            else { return (false, false) }
            for child in next { queue.append((child, depth + 1)) }
        }
        return (false, true)
    }

    /// AX batch reads can succeed while an individual entry contains an
    /// AXError. Missing optional attributes are normal. IPC errors are not.
    static func missing(_ value: AnyObject) -> Bool {
        if CFGetTypeID(value) == CFNullGetTypeID() { return true }
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        let wrapped = unsafeDowncast(value, to: AXValue.self)
        var error = AXError.failure
        return AXValueGetType(wrapped) == .axError && AXValueGetValue(wrapped, .axError, &error)
            && (error == .noValue || error == .attributeUnsupported)
    }

    static func optionalLabel(_ value: AnyObject) -> String? {
        if let text = value as? String { return text }
        return missing(value) ? "" : nil
    }

    /// Never substitute a main window for an error, a sheet or another
    /// focused window. Some browsers report no key window while a menu is up.
    static func selectedWindow(focused: AnyObject, main: AnyObject) -> AXUIElement? {
        let candidate = missing(focused) ? main : focused
        guard CFGetTypeID(candidate) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(candidate, to: AXUIElement.self)
    }

    struct Focus<Window: Equatable>: Equatable {
        let window: Window
        let title: String
        let bounds: CGRect
        let isPrivate: Bool
        var usingMain = false
    }

    struct Enrichment {
        let url: String?
        let text: String?
    }

    /// Page metadata is optional. A new, complete check of the foreground app
    /// and window after that work is mandatory, even if the page has timed out.
    static func read<Window>(
        focus: () -> Focus<Window>?,
        chrome: (Window) -> (isPrivate: Bool, complete: Bool),
        enrichment: (Window) -> Enrichment?,
        confirm: (Focus<Window>) -> Bool
    ) -> AXSnapshot? {
        guard let first = focus() else { return .unverified(.focus) }
        if first.isPrivate { return AXSnapshot(isPrivateWindow: true) }
        let verdict = chrome(first.window)
        if verdict.isPrivate { return AXSnapshot(isPrivateWindow: true) }
        guard verdict.complete else { return .unverified(.chrome) }
        let page = first.usingMain ? nil : enrichment(first.window)
        guard let last = focus() else { return .unverified(.focus) }
        if last.isPrivate { return AXSnapshot(isPrivateWindow: true) }
        guard first == last, first.title.utf8.elementsEqual(last.title.utf8), confirm(last) else {
            return .unverified(.window)
        }
        var snapshot = AXSnapshot(
            title: first.title.isEmpty ? nil : AXLiteAdapter.capped(first.title),
            url: page?.url, text: page?.text)
        snapshot.omittedPage = page == nil
        return snapshot
    }

    /// The system returns windows front-to-back. Match the same layer and owner
    /// used by VisualCaptureAdapter.publish. Geometry alone is ambiguous for
    /// stacked maximized windows, so require a unique title in that case.
    static func matches<Window>(
        _ windows: [VisualWindowDescriptor], pid: pid_t, windowID: Int, title: String, focus: Focus<Window>
    ) -> Bool {
        let owned = windows.filter { $0.ownerPID == pid && $0.layer == 0 }
        guard pid > 0, windowID > 0, let front = owned.first,
            Int(front.windowID) == windowID, front.title.utf8.elementsEqual(title.utf8),
            VisualFilterPlanner.matchesFrame(front.bounds, focus.bounds)
        else { return false }
        let overlapping = owned.dropFirst().filter { VisualFilterPlanner.matchesFrame($0.bounds, focus.bounds) }
        if overlapping.isEmpty { return true }
        return !title.isEmpty && title.utf8.elementsEqual(focus.title.utf8)
            && overlapping.allSatisfy { !$0.title.isEmpty && !$0.title.utf8.elementsEqual(title.utf8) }
    }
}
