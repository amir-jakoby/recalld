import AppKit
import Carbon.HIToolbox
import Testing

@testable import RecalldUI

@MainActor
struct PanelTests {
    @Test func panelIsBorderlessNonActivatingAndKeyOnly() {
        let panel = HUDPanel(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560))
        #expect(panel.styleMask.contains(.borderless))
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.styleMask.contains(.fullSizeContentView))
        #expect(!panel.styleMask.contains(.titled))
        #expect(panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(panel.level == .floating)
        #expect(panel.isFloatingPanel)
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        // Hidden on dismiss and shown again, never rebuilt.
        #expect(!panel.isReleasedWhenClosed)
        #expect(!panel.hidesOnDeactivate)
        #expect(!panel.isOpaque)
        #expect(!panel.isVisible)
    }

    @Test func controllerBuildsThePanelOnceAndKeepsItHidden() {
        let controller = HUDPanelController(data: FakeData(), capture: DetachedCapture())
        #expect(!controller.isVisible)
        #expect(controller.panel.contentView === controller.content)
        // Laid out before the first show, so showing only orders the window front.
        #expect(controller.content.frameView.frame.width > 300)
        #expect(controller.content.timeline.layout.width > 300)
        // Hiding a panel that is not showing does nothing and touches no other app.
        controller.hide(restoreFocus: true)
        #expect(controller.previousApp == nil)
    }

    @Test func panelFrameFitsTheScreenItOpensOn() {
        let laptop = HUDPanelController.frame(in: CGRect(x: 0, y: 0, width: 1512, height: 944))
        #expect(laptop.width == 1280 && laptop.height == 793)
        #expect(laptop.midX == 756)
        let wide = HUDPanelController.frame(in: CGRect(x: 1512, y: -200, width: 3008, height: 1692))
        #expect(wide.size == CGSize(width: 1280, height: 800))
        #expect(CGRect(x: 1512, y: -200, width: 3008, height: 1692).contains(wide))
        let small = HUDPanelController.frame(in: CGRect(x: 0, y: 0, width: 800, height: 500))
        #expect(small.width == 768 && small.height == 468)
    }

    @Test func keysMapToHUDCommands() {
        func key(_ code: Int, _ flags: NSEvent.ModifierFlags = [], _ character: String? = nil) -> HUDKey? {
            HUDPanelController.key(keyCode: UInt16(code), modifiers: flags, commandCharacter: character)
        }
        #expect(key(kVK_UpArrow, [.numericPad, .function]) == .up)
        #expect(key(kVK_DownArrow) == .down)
        #expect(key(kVK_LeftArrow) == .left)
        #expect(key(kVK_RightArrow) == .right)
        #expect(key(kVK_Tab) == .tab)
        #expect(key(kVK_Space) == .space)
        #expect(key(kVK_Return) == .enter)
        #expect(key(kVK_Escape) == .escape)
        #expect(key(kVK_Return, .command) == .open)
        #expect(key(kVK_ANSI_C, .command, "c") == .copy)
        #expect(key(kVK_ANSI_K, .command, "k") == .actions)
        #expect(key(kVK_ANSI_L, .command, "l") == .cycleLanguage)
        #expect(key(kVK_ANSI_2, .command, "2") == .source(.screen))
        #expect(key(kVK_ANSI_F, [.command, .shift], "f") == .toggleFullScreen)
        #expect(key(kVK_ANSI_F, [.command, .control], "f") == .toggleFullScreen)
        // The hotkey combination itself and plain typing are not HUD commands.
        #expect(key(kVK_Space, [.command, .shift], " ") == nil)
        #expect(key(kVK_ANSI_C, [], "c") == nil)
        #expect(key(kVK_ANSI_C, [.command, .shift], "c") == nil)
        // With a Hebrew layout the same physical key types ב, yet ⌘ still yields "c".
        #expect(key(kVK_ANSI_C, .command, "C") == .copy)
        #expect(key(kVK_ANSI_C, .command, "ב") == nil)
    }

    /// Registers a combination no app uses, delivers the Carbon event the system would send,
    /// and checks that unregistering really stops delivery. No permission is involved.
    @Test func hotKeyFiresOnlyWhileRegistered() throws {
        var fired = 0
        let combo = GlobalHotKey.Combo(
            keyCode: UInt32(kVK_F19), modifiers: UInt32(cmdKey | shiftKey | optionKey | controlKey))
        let hotKey = GlobalHotKey(combo) { fired += 1 }
        #expect(
            GlobalHotKey.Combo.standard == .init(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | shiftKey)))
        guard hotKey.register() == noErr else { return }  // No window server on this host.
        #expect(hotKey.isRegistered)
        #expect(hotKey.register() == noErr)

        func press(_ id: UInt32) -> OSStatus {
            var event: EventRef?
            CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &event)
            var key = EventHotKeyID(signature: GlobalHotKey.signature, id: id)
            SetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                MemoryLayout<EventHotKeyID>.size, &key)
            defer { ReleaseEvent(event) }
            return SendEventToEventTarget(event, GetApplicationEventTarget())
        }
        #expect(press(hotKey.id) == noErr)
        #expect(fired == 1)
        #expect(press(hotKey.id &+ 1000) != noErr)
        #expect(fired == 1)
        hotKey.unregister()
        #expect(!hotKey.isRegistered)
        #expect(press(hotKey.id) != noErr)
        #expect(fired == 1)
    }
}
