import AppKit
import Carbon.HIToolbox

extension GlobalHotKey.Combo {
    private static let named: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Escape: "Esc", kVK_Delete: "Delete",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "Home",
        kVK_End: "End", kVK_PageUp: "Page Up", kVK_PageDown: "Page Down", kVK_ForwardDelete: "Forward Delete",
    ]
    private static let functions: [Int: Int] = [
        kVK_F1: 1, kVK_F2: 2, kVK_F3: 3, kVK_F4: 4, kVK_F5: 5, kVK_F6: 6, kVK_F7: 7, kVK_F8: 8, kVK_F9: 9,
        kVK_F10: 10, kVK_F11: 11, kVK_F12: 12, kVK_F13: 13, kVK_F14: 14, kVK_F15: 15, kVK_F16: 16, kVK_F17: 17,
        kVK_F18: 18, kVK_F19: 19, kVK_F20: 20,
    ]

    public init(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        var mask = 0
        if flags.contains(.command) { mask |= cmdKey }
        if flags.contains(.shift) { mask |= shiftKey }
        if flags.contains(.option) { mask |= optionKey }
        if flags.contains(.control) { mask |= controlKey }
        self.init(keyCode: UInt32(keyCode), modifiers: UInt32(mask))
    }

    private func holds(_ mask: Int) -> Bool { modifiers & UInt32(mask) != 0 }

    /// A global hotkey takes its keys away from every other app. ⌘C alone would end copying
    /// everywhere, so ordinary keys need two modifiers, one of them ⌘ or ⌃.
    public var isUsable: Bool {
        if Self.functions[Int(keyCode)] != nil { return true }
        if Int(keyCode) == kVK_Space { return holds(cmdKey | optionKey | controlKey) }
        let count = [cmdKey, shiftKey, optionKey, controlKey].count { holds($0) }
        return keyCode < 128 && Int(keyCode) != kVK_Escape && count >= 2 && holds(cmdKey | controlKey)
    }

    /// For example `⌥⇧Space`.
    @MainActor public var title: String {
        [(controlKey, "⌃"), (optionKey, "⌥"), (cmdKey, "⌘"), (shiftKey, "⇧")].filter { holds($0.0) }.map(\.1).joined()
            + keyName
    }

    @MainActor private var keyName: String {
        if let name = Self.named[Int(keyCode)] { return name }
        if let number = Self.functions[Int(keyCode)] { return "F\(number)" }
        // The ASCII-capable layout keeps Latin names while a Hebrew layout is active.
        if let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
            let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        {
            let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
            var dead: UInt32 = 0
            var count = 0
            var characters = [UniChar](repeating: 0, count: 4)
            let status = data.withUnsafeBytes { bytes -> OSStatus in
                guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else {
                    return OSStatus(paramErr)
                }
                return UCKeyTranslate(
                    layout, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, characters.count, &count, &characters)
            }
            let name = String(utf16CodeUnits: characters, count: count).trimmingCharacters(in: .whitespacesAndNewlines)
            if status == noErr, !name.isEmpty { return name.uppercased() }
        }
        return "Key \(keyCode)"
    }
}

/// Switches the HUD's global shortcut and says what went wrong when it cannot. The working
/// shortcut is released only after its replacement is registered, so a conflict never leaves
/// the user without one.
@MainActor
public final class HotKeyController: ObservableObject {
    public typealias Registrar =
        @MainActor (GlobalHotKey.Combo, @escaping () -> Void) -> (
            key: GlobalHotKey, status: OSStatus
        )
    public typealias Shortcuts = @MainActor () -> Set<GlobalHotKey.Combo>

    /// The combination that works right now. nil when none could be registered.
    @Published public private(set) var active: GlobalHotKey.Combo?
    /// Why the last choice was refused.
    @Published public private(set) var conflict: String?
    /// The shortcut is registered, but macOS lists one of its own on the same keys and may act first.
    @Published public private(set) var notice: String?
    private var key: GlobalHotKey?
    private var suspended = false
    private let action: () -> Void
    private let registrar: Registrar
    private let systemShortcuts: Shortcuts

    public init(
        action: @escaping () -> Void, registrar: @escaping Registrar = HotKeyController.register,
        systemShortcuts: @escaping Shortcuts = HotKeyController.enabledSystemShortcuts
    ) {
        self.action = action
        self.registrar = registrar
        self.systemShortcuts = systemShortcuts
    }

    /// Registers `preferred` at startup, automatically stepping to the first conflict-free
    /// fallback if macOS already owns `preferred` as an enabled symbolic shortcut (such as Siri
    /// on ⌘⇧Space in macOS 27) or another app holds it exclusively.
    @discardableResult
    public func applyInitial(
        _ preferred: GlobalHotKey.Combo, fallbacks: [GlobalHotKey.Combo] = GlobalHotKey.Combo.fallbacks
    ) -> Bool {
        let reserved = systemShortcuts()
        if !reserved.contains(preferred), apply(preferred) { return true }
        for candidate in fallbacks where candidate != preferred && !reserved.contains(candidate) {
            if apply(candidate) {
                notice = "\(preferred.title) is reserved by macOS or another app. Using \(candidate.title) instead."
                return true
            }
        }
        return apply(preferred)
    }

    /// Returns false, and keeps the previous shortcut, when `combo` cannot be used.
    @discardableResult
    public func apply(_ combo: GlobalHotKey.Combo) -> Bool {
        guard combo.isUsable else {
            conflict = "\(combo.title) is needed by other apps. Add ⌘ or ⌃ and one more modifier."
            return false
        }
        if combo != active || suspended {
            // One process cannot register the same combination twice, so a suspended key is replaced.
            let (next, status) = registrar(combo, action)
            guard status == noErr else {
                let owner = status == OSStatus(eventHotKeyExistsErr) ? "in use by another app" : "not available"
                let fallback = active.flatMap { $0 == combo ? nil : " Still using \($0.title)." } ?? ""
                conflict = "\(combo.title) is \(owner)." + fallback
                if active == combo { active = nil }
                return false
            }
            key?.unregister()
            key = next
            suspended = false
            active = combo
        }
        conflict = nil
        notice =
            systemShortcuts().contains(combo)
            ? "macOS also lists a shortcut on \(combo.title). If the HUD does not open, choose another one." : nil
        return true
    }

    /// While the user records a new shortcut, the current one must reach the recorder. Call
    /// `resume` before `apply`, so a refused choice leaves the current one working.
    public func suspend() {
        key?.unregister()
        suspended = key != nil
    }

    public func resume() {
        guard suspended, let active else { return }
        apply(active)
    }

    public func unregister() {
        key?.unregister()
        key = nil
        active = nil
        suspended = false
    }

    public static func register(_ combo: GlobalHotKey.Combo, _ action: @escaping () -> Void) -> (
        key: GlobalHotKey, status: OSStatus
    ) {
        let key = GlobalHotKey(combo, action: action)
        return (key, key.register())
    }

    /// Shortcuts switched on in System Settings, Keyboard.
    public static func enabledSystemShortcuts() -> Set<GlobalHotKey.Combo> {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let entries = list?.takeRetainedValue() as? [[String: Any]]
        else { return [] }
        return entries.reduce(into: []) { found, entry in
            guard entry[kHISymbolicHotKeyEnabled as String] as? Bool == true,
                let code = entry[kHISymbolicHotKeyCode as String] as? Int,
                let modifiers = entry[kHISymbolicHotKeyModifiers as String] as? Int,
                (0..<128).contains(code), modifiers >= 0
            else { return }
            found.insert(.init(keyCode: UInt32(code), modifiers: UInt32(modifiers)))
        }
    }
}
