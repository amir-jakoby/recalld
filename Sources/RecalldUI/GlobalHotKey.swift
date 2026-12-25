import AppKit
import Carbon.HIToolbox

/// A system-wide hotkey through Carbon `RegisterEventHotKey`. Unlike an event tap or a global
/// `NSEvent` monitor it needs no Accessibility or Input Monitoring permission, and the system
/// swallows the key so it never reaches the app in front.
@MainActor
public final class GlobalHotKey {
    public struct Combo: Codable, Hashable, Sendable {
        public var keyCode: UInt32
        /// Carbon modifier mask: `cmdKey`, `shiftKey`, `optionKey`, `controlKey`.
        public var modifiers: UInt32
        public init(keyCode: UInt32, modifiers: UInt32) {
            self.keyCode = keyCode
            self.modifiers = modifiers
        }
        /// ⌥⇧Space (avoids macOS 27 Siri symbolic hotkey on ⌘⇧Space).
        public static let standard = Combo(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | shiftKey))
        /// ⌥⇧R for on-demand 45s live call Instant Rewind pill.
        public static let instantRewind = Combo(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(optionKey | shiftKey))
        /// Ordered conflict-free alternatives tried at launch if the configured shortcut is reserved by macOS.
        public static let fallbacks: [Combo] = [
            Combo(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey)),
            Combo(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(optionKey | cmdKey)),
        ]
    }

    static let signature: OSType = 0x5243_4C44  // 'RCLD'
    private static var nextID: UInt32 = 1
    /// Looked up by hotkey ID, so the C callback never dereferences an object pointer.
    private static var actions: [UInt32: () -> Void] = [:]

    public let combo: Combo
    public let id: UInt32
    public private(set) var isRegistered = false
    private let action: () -> Void
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    public init(_ combo: Combo = .standard, action: @escaping () -> Void) {
        self.combo = combo
        self.action = action
        id = Self.nextID
        Self.nextID += 1
    }

    isolated deinit { unregister() }

    /// Returns the Carbon status. `eventHotKeyExistsErr` means another app owns the combination.
    /// Only an exclusive registration can fail that way: without the option Carbon accepts a
    /// second owner in silence.
    @discardableResult
    public func register() -> OSStatus {
        guard !isRegistered else { return noErr }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var status = InstallEventHandler(GetApplicationEventTarget(), Self.pressed, 1, &spec, nil, &handler)
        guard status == noErr else { return status }
        status = RegisterEventHotKey(
            combo.keyCode, combo.modifiers, EventHotKeyID(signature: Self.signature, id: id),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &hotKey)
        guard status == noErr, hotKey != nil else {
            unregister()
            return status == noErr ? OSStatus(eventInternalErr) : status
        }
        Self.actions[id] = action
        isRegistered = true
        return noErr
    }

    public func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
        Self.actions[id] = nil
        isRegistered = false
    }

    private static let pressed: EventHandlerUPP = { _, event, _ in
        guard let event else { return OSStatus(eventNotHandledErr) }
        var key = EventHotKeyID()
        let status = GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
            MemoryLayout<EventHotKeyID>.size, nil, &key)
        guard status == noErr, key.signature == GlobalHotKey.signature else { return OSStatus(eventNotHandledErr) }
        let id = key.id
        // Carbon dispatches application events on the main thread.
        return MainActor.assumeIsolated {
            guard let action = GlobalHotKey.actions[id] else { return OSStatus(eventNotHandledErr) }
            action()
            return noErr
        }
    }
}
