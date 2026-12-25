import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// One node of another app's accessibility tree. Two values are equal when they name the same
/// node, which is what lets a search stop at a node it has already seen.
struct Element: Hashable {
    let raw: AXUIElement

    static func == (left: Element, right: Element) -> Bool { CFEqual(left.raw, right.raw) }
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(raw)) }
}

/// Every call below is a message to the other app, answered on the main thread.
@MainActor
extension Element {
    static func application(_ pid: pid_t) -> Element {
        let app = AXUIElementCreateApplication(pid)
        // The default of six seconds would turn one unanswered call into a stalled run.
        AXUIElementSetMessagingTimeout(app, 2)
        return Element(raw: app)
    }

    func attribute(_ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(raw, name as CFString, &value) == .success ? value : nil
    }

    private func string(_ name: String) -> String { attribute(name) as? String ?? "" }
    private func elements(_ name: String) -> [Element] {
        (attribute(name) as? [AXUIElement] ?? []).map(Element.init)
    }

    var role: String { string(kAXRoleAttribute) }
    var subrole: String { string(kAXSubroleAttribute) }
    var identifier: String { string(kAXIdentifierAttribute) }
    var title: String { string(kAXTitleAttribute) }
    var label: String { string(kAXDescriptionAttribute) }
    var value: String { (attribute(kAXValueAttribute)).map { "\($0)" } ?? "" }
    /// nil when the element does not say.
    var isEnabled: Bool? { attribute(kAXEnabledAttribute) as? Bool }
    var children: [Element] { elements(kAXChildrenAttribute) }
    var windows: [Element] { elements(kAXWindowsAttribute) }
    var extrasMenuBar: Element? {
        guard let raw = attribute("AXExtrasMenuBar"), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return Element(raw: unsafeDowncast(raw, to: AXUIElement.self))
    }

    /// Everything a person could read on this element.
    var words: [String] { [title, value, label].filter { !$0.isEmpty } }

    /// Breadth first, each node once. The tree of a real app has loops: an application lists
    /// itself among its children.
    func descendants(limit: Int = 4000) -> [Element] {
        var seen: Set<Element> = [self]
        var queue = [self]
        var next = 0
        while next < queue.count, queue.count < limit {
            for child in queue[next].children where seen.insert(child).inserted { queue.append(child) }
            next += 1
        }
        return queue
    }

    func first(_ identifier: String) -> Element? { descendants().first { $0.identifier == identifier } }

    /// Every piece of text below this element.
    var text: [String] { descendants().flatMap(\.words) }

    @discardableResult
    func press() -> Bool { AXUIElementPerformAction(raw, kAXPressAction as CFString) == .success }

    /// The red button of a window.
    func close() -> Bool {
        guard let button = attribute(kAXCloseButtonAttribute), CFGetTypeID(button) == AXUIElementGetTypeID() else {
            return false
        }
        return Element(raw: unsafeDowncast(button, to: AXUIElement.self)).press()
    }

    /// For a failure message: the top of the tree as roles, identifiers and text.
    func outline(depth: Int = 6, limit: Int = 120) -> String {
        var seen: Set<Element> = []
        var lines: [String] = []
        func visit(_ element: Element, _ level: Int) {
            guard lines.count < limit, seen.insert(element).inserted else { return }
            let words = element.words.joined(separator: " | ")
            lines.append(
                String(repeating: "  ", count: level) + "\(element.role) #\(element.identifier) \(words)")
            if level < depth { for child in element.children { visit(child, level + 1) } }
        }
        visit(self, 0)
        return lines.joined(separator: "\n")
    }
}

/// What the session allows right now. A locked screen shows no popover and must never get keys.
@MainActor
struct Desktop {
    let locked: Bool
    let asleep: Bool
    let onConsole: Bool
    let accessibility: Bool
    let secureInput: Bool

    static func inspect() -> Desktop {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        return Desktop(
            locked: session["CGSSessionScreenIsLocked"] as? Bool ?? false,
            asleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0,
            onConsole: session["kCGSSessionOnConsoleKey"] as? Bool ?? false,
            accessibility: AXIsProcessTrusted(), secureInput: IsSecureEventInputEnabled())
    }

    /// nil when another app's interface can be driven, else the reason it cannot.
    var blocker: String? {
        if !onConsole { return "no console session" }
        if locked { return "the screen is locked" }
        if asleep { return "the display is asleep" }
        if !accessibility { return "Accessibility is not granted to the process that runs recalld-e2e" }
        return nil
    }

    /// Keys go to whatever has focus, so this needs more than reading a tree does.
    var keyBlocker: String? { blocker ?? (secureInput ? "Secure Input is on" : nil) }

    var summary: String {
        "locked=\(locked) asleep=\(asleep) console=\(onConsole) accessibility=\(accessibility) secure_input=\(secureInput)"
    }
}
