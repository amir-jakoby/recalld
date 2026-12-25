import AppKit
import Carbon.HIToolbox

/// A key with its Carbon modifier mask. The names are written out here on purpose: this
/// program does not ask the app under test what its own shortcuts are called.
struct Combo: Hashable, Sendable {
    let keyCode: UInt32
    let modifiers: UInt32

    static let space = UInt32(kVK_Space)
    /// What Recalld asks for when nothing is saved.
    static let standard = Combo(keyCode: space, modifiers: UInt32(optionKey | shiftKey))
    /// What Recalld tries next, in this order.
    static let fallbacks = [
        Combo(keyCode: space, modifiers: UInt32(controlKey | optionKey)),
        Combo(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(optionKey | cmdKey)),
    ]
    /// Siri on macOS 27. The shortcut Recalld shipped with, and lost.
    static let commandShiftSpace = Combo(keyCode: space, modifiers: UInt32(cmdKey | shiftKey))

    private static let keys = [space: "Space", UInt32(kVK_ANSI_R): "R"]

    /// As the app prints it, for example `⌥⇧Space`. nil for a key this program has no name for.
    var title: String? {
        guard let key = Self.keys[keyCode] else { return nil }
        let marks = [(controlKey, "⌃"), (optionKey, "⌥"), (cmdKey, "⌘"), (shiftKey, "⇧")]
        return marks.filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined() + key
    }

    /// The app refuses a Space shortcut without ⌘, ⌥ or ⌃, and would fall back to its default.
    var isUsableOnSpace: Bool { keyCode == Self.space && modifiers & UInt32(cmdKey | optionKey | controlKey) != 0 }

    var flags: CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers & UInt32(cmdKey) != 0 { flags.insert(.maskCommand) }
        if modifiers & UInt32(shiftKey) != 0 { flags.insert(.maskShift) }
        if modifiers & UInt32(optionKey) != 0 { flags.insert(.maskAlternate) }
        if modifiers & UInt32(controlKey) != 0 { flags.insert(.maskControl) }
        return flags
    }
}

@MainActor
enum HotKeys {
    /// The shortcuts switched on in System Settings right now, read from macOS itself.
    static func enabledSystemShortcuts() -> Set<Combo> {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let entries = list?.takeRetainedValue() as? [[String: Any]]
        else { return [] }
        return entries.reduce(into: []) { found, entry in
            guard entry[kHISymbolicHotKeyEnabled as String] as? Bool == true,
                let code = entry[kHISymbolicHotKeyCode as String] as? Int,
                let modifiers = entry[kHISymbolicHotKeyModifiers as String] as? Int,
                (0..<128).contains(code), modifiers >= 0
            else { return }
            found.insert(Combo(keyCode: UInt32(code), modifiers: UInt32(modifiers)))
        }
    }

    /// An exclusive registration held by this process. Carbon reports a conflict only between
    /// two exclusive owners, which is how the app registers too.
    final class Hold {
        private var reference: EventHotKeyRef?
        /// `noErr` when this process now owns the keys.
        let status: OSStatus

        @MainActor init(_ combo: Combo) {
            status = RegisterEventHotKey(
                combo.keyCode, combo.modifiers, EventHotKeyID(signature: 0x4532_4548, id: 1),  // 'E2EH'
                GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &reference)
        }

        var held: Bool { status == noErr && reference != nil }
        /// Someone else owns the keys exclusively.
        var taken: Bool { status == OSStatus(eventHotKeyExistsErr) }

        @MainActor func release() {
            if let reference { UnregisterEventHotKey(reference) }
            reference = nil
        }
    }

    /// True when no other process holds `combo` exclusively at this moment.
    static func isFree(_ combo: Combo) -> Bool {
        let hold = Hold(combo)
        defer { hold.release() }
        return hold.held
    }

    /// A real key press, as if typed. It reaches whatever owns the keys, so the caller checks
    /// first that the screen is unlocked and Secure Input is off.
    static func press(keyCode: UInt32, flags: CGEventFlags = []) {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }

    static func press(_ combo: Combo) { press(keyCode: combo.keyCode, flags: combo.flags) }
}
