import AppKit
import Carbon.HIToolbox
import QuartzCore
import RecalldCapture
import RecalldCore
import RecalldMedia

/// The one HUD window. Borderless and non-activating: it takes the keyboard without making
/// Recalld the active app, so the app in front keeps its windows and menu bar.
public final class HUDPanel: NSPanel {
    /// Returns true when the key was consumed.
    var keyRouter: ((NSEvent) -> Bool)?
    /// Routes trackpad pinch / smart-zoom / option-scroll gestures anywhere on the HUD to the timeline.
    var gestureRouter: ((NSEvent) -> Bool)?
    private var routed: (event: NSEvent, consumed: Bool)?

    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered, defer: false)
        level = .floating
        isFloatingPanel = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        isExcludedFromWindowsMenu = true
        title = "Recalld"
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    /// AppKit may offer one key press twice, as a key equivalent and as a key down. The model
    /// sees it once.
    private func route(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        if let routed, routed.event === event { return routed.consumed }
        let consumed = keyRouter?(event) ?? false
        routed = (event, consumed)
        return consumed
    }

    private static let editing: [String: Selector] = [
        "c": #selector(NSText.copy(_:)), "v": #selector(NSText.paste(_:)), "x": #selector(NSText.cut(_:)),
        "a": #selector(NSText.selectAll(_:)), "z": Selector(("undo:")),
    ]

    /// Runs before the main menu sees a ⌘ combination, so ⌘C and ⌘K reach the HUD first.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if route(event) || super.performKeyEquivalent(with: event) { return true }
        // An accessory app may have no Edit menu to supply the field's editing keys.
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard event.type == .keyDown, modifiers == .command,
            let action = Self.editing[event.characters(byApplyingModifiers: .command)?.lowercased() ?? ""]
        else { return false }
        return NSApplication.shared.sendAction(action, to: nil, from: self)
    }

    public override func sendEvent(_ event: NSEvent) {
        if route(event) { return }
        if !NSApplication.shared.isActive,
            event.type == .leftMouseDown || event.type == .scrollWheel || event.type == .keyDown
        {
            NSApplication.shared.activate()
        }
        if (event.type == .magnify || event.type == .smartMagnify
            || (event.type == .scrollWheel && event.modifierFlags.contains(.option))),
            gestureRouter?(event) == true
        {
            return
        }
        super.sendEvent(event)
    }
}

/// Owns the panel for the life of the app. The panel and its whole view tree are built and
/// laid out once. Showing only orders the window front. Dismissing hides it.
@MainActor
public final class HUDPanelController: NSObject, NSWindowDelegate {
    public let panel: HUDPanel
    public let model: HUDViewModel
    let content: HUDContentView
    /// The app that was in front when the HUD opened. Esc hands focus back to it.
    public private(set) var previousApp: NSRunningApplication?
    /// Milliseconds from the last `show()` call to the panel being ordered front.
    public private(set) var lastShowMS: Double?
    private var hiding = false
    private var localGestureMonitor: Any?
    private var appliedFullScreen = false
    private(set) var screenRemovalTask: Task<Void, Never>?
    let clipExporter = ClipExportController()
    private var confirmingScreenRemoval = false
    private var committingScreenRemoval = false
    var confirmScreenRemoval: @MainActor (NSAlert, NSWindow) async -> NSApplication.ModalResponse = { alert, panel in
        guard panel.isVisible, panel.attachedSheet == nil else { return .cancel }
        return await alert.beginSheetModal(for: panel)
    }

    public init(data: any HUDDataSource, capture: any HUDCaptureControlling) {
        model = HUDViewModel(data: data, capture: capture)
        content = HUDContentView(model: model)
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        panel = HUDPanel(contentRect: Self.frame(in: screen))
        super.init()
        panel.appearance = HUDTheme.appearance
        panel.contentView = content
        panel.delegate = self
        panel.keyRouter = { [weak self] in self?.handleKey($0) ?? false }
        panel.gestureRouter = { [weak self] in self?.handleGesture($0) ?? false }
        content.onFullScreenChange = { [weak self] full in self?.applyFullScreen(full) }
        model.onDismiss = { [weak self] in self?.hide(restoreFocus: $0) }
        if let archive = data as? HUDArchive {
            model.onExportClip = { [weak self] in
                guard let self, self.screenRemovalTask == nil else { return }
                self.clipExporter.start(
                    archive: ClipArchive(store: archive.store), model: self.model, panel: self.panel)
            }
            content.railRangeBanner.exportButton.onClick = model.onExportClip
        }
        if let archive = data as? HUDArchive, archive.store.thumbs != nil,
            capture is CaptureCoordinator || capture is DetachedCapture
        {
            content.railRangeBanner.deleteButton.onClick = { [weak self] in
                self?.reviewScreenRemoval(in: archive.store, coordinator: capture as? CaptureCoordinator)
            }
        }
        content.layoutSubtreeIfNeeded()
    }

    private func reviewScreenRemoval(in store: DatabaseStore, coordinator: CaptureCoordinator?) {
        guard screenRemovalTask == nil, clipExporter.task == nil, case .custom = model.timeRange,
            let selection = model.timeRangeBounds
        else {
            return
        }
        guard selection.lowerBound >= 0, selection.upperBound <= model.now(), selection.upperBound < Int64.max
        else { return model.showToast("Select a time range in the past.") }
        // The timeline's end is inclusive, even when a handle lands exactly on a frame.
        let range = selection.lowerBound..<(selection.upperBound + 1)
        screenRemovalTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.screenRemovalTask = nil
                self.committingScreenRemoval = false
            }
            do {
                let plan = try await ScreenRemoval.preview(in: store, range: range)
                guard !Task.isCancelled, self.model.timeRangeBounds == selection else { return }
                guard plan.frameCount > 0 else { return self.model.showToast("No screens in this selection") }
                self.confirmingScreenRemoval = true
                let reply = await self.confirmScreenRemoval(Self.screenRemovalAlert(plan), self.panel)
                self.confirmingScreenRemoval = false
                guard reply == .alertSecondButtonReturn, !Task.isCancelled,
                    case .custom = self.model.timeRange, self.model.timeRangeBounds == selection
                else { return }
                self.committingScreenRemoval = true
                self.model.prepareForScreenRemoval()
                self.model.showToast("Deleting selected screens…", succeeded: true)
                let outcome: ScreenRemoval.Outcome
                if let coordinator {
                    outcome = try await coordinator.deleteScreens(plan)
                } else {
                    outcome = try await plan.commit()
                }
                self.content.timeline.skim(toX: nil)
                self.model.screensRemoved(range, reload: self.isVisible)
                if outcome == .complete {
                    self.model.showToast("Screens deleted · Meetings kept", succeeded: true)
                } else {
                    self.model.showToast("Removed from search · File cleanup pending")
                }
            } catch {
                guard !Task.isCancelled else { return }
                switch error {
                case ArchiveError.invalid:
                    self.model.showToast("Select a time range in the past.")
                case ArchiveError.expired, ArchiveError.revisionChanged:
                    self.model.showToast("Selection changed or expired. Review it again.")
                case ArchiveError.pending, ArchiveError.unavailable:
                    self.model.showToast("Screen files are busy. Try again shortly.")
                default:
                    self.model.showToast("Couldn’t delete screens. Selection kept.")
                }
            }
        }
    }

    static func screenRemovalAlert(_ plan: ScreenRemoval) -> NSAlert {
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.calendar = Calendar(identifier: .gregorian)
        date.timeZone = .current
        let start = Date(timeIntervalSince1970: Double(plan.range.lowerBound) / 1000)
        let end = Date(timeIntervalSince1970: Double(plan.range.upperBound - 1) / 1000)
        let interval: String
        if Calendar.current.isDate(start, inSameDayAs: end),
            date.timeZone.secondsFromGMT(for: start) == date.timeZone.secondsFromGMT(for: end)
        {
            date.dateFormat = "EEE, MMM d, yyyy · zzz"
            let day = date.string(from: start)
            date.dateFormat = "HH:mm:ss.SSS"
            interval = "\(day)\n\(date.string(from: start)) – \(date.string(from: end))"
        } else {
            date.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS Z"
            interval = "\(date.string(from: start))\n\(date.string(from: end))"
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = plan.frameCount == 1 ? "Delete 1 screen frame?" : "Delete \(plan.frameCount) screen frames?"
        let watched =
            plan.watchedCount == 0
            ? "" : " Includes \(plan.watchedCount) watched-window \(plan.watchedCount == 1 ? "frame" : "frames")."
        alert.informativeText = """
            \(interval)

            This deletes screen recordings, thumbnails and indexed text for all apps, even with filters on.\(watched)

            Meetings, call windows, audio, transcripts, summaries and backups stay intact. You can’t undo this.
            """
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        let remove = alert.addButton(withTitle: "Delete Screens")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        return alert
    }

    public var isVisible: Bool { panel.isVisible }

    /// Most of the screen, a little above center, never larger than a comfortable reading size.
    public static func frame(in visible: CGRect) -> CGRect {
        let width = min(max(880, (visible.width * 0.86).rounded()), 1280, max(0, visible.width - 32))
        let height = min(max(540, (visible.height * 0.84).rounded()), 800, max(0, visible.height - 32))
        return CGRect(
            x: (visible.midX - width / 2).rounded(), y: (visible.minY + (visible.height - height) * 0.58).rounded(),
            width: width, height: height)
    }

    /// `commandCharacter` is what the active layout types with ⌘ held. A Hebrew layout still
    /// reports Latin letters there, so ⌘C works whichever language is being typed.
    public static func key(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, commandCharacter: String?) -> HUDKey? {
        let held = modifiers.intersection([.command, .shift, .option, .control])
        if held.isEmpty {
            switch Int(keyCode) {
            case kVK_UpArrow: return .up
            case kVK_DownArrow: return .down
            case kVK_LeftArrow: return .left
            case kVK_RightArrow: return .right
            case kVK_Tab: return .tab
            case kVK_Space: return .space
            case kVK_Return, kVK_ANSI_KeypadEnter: return .enter
            case kVK_Escape: return .escape
            default: return nil
            }
        }
        if held == [.command, .shift] || held == [.command, .control] {
            if commandCharacter?.lowercased() == "f" { return .toggleFullScreen }
            return nil
        }
        guard held == .command else { return nil }
        if [kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(keyCode)) { return .open }
        switch commandCharacter?.lowercased() {
        case "c": return .copy
        case "k": return .actions
        case "l": return .cycleLanguage
        case "t": return .openTimeRange
        case "g": return .openGoToTime
        case "1": return .source(.all)
        case "2": return .source(.screen)
        case "3": return .source(.meetings)
        case "\\": return .toggleSidebar
        default: return nil
        }
    }

    private func pointerIsOverFrame(_ event: NSEvent) -> Bool {
        guard !content.frameView.isHidden else { return false }
        let pt = content.frameView.convert(event.locationInWindow, from: nil)
        return content.frameView.bounds.contains(pt)
    }

    func handleGesture(_ event: NSEvent) -> Bool {
        let overFrame = pointerIsOverFrame(event)
        switch event.type {
        case .magnify:
            if overFrame {
                content.frameView.handleImageMagnify(event)
            } else {
                content.timeline.handlePanelMagnify(event)
            }
            return true
        case .smartMagnify:
            if overFrame {
                content.frameView.handleImageSmartMagnify(event)
            } else {
                content.timeline.handlePanelSmartMagnify(event)
            }
            return true
        case .scrollWheel where event.modifierFlags.contains(.option):
            if overFrame {
                return content.frameView.handleImageScroll(event)
            }
            content.timeline.handleOptionScrollZoom(event)
            return true
        default:
            return false
        }
    }

    private func installGestureMonitors() {
        removeGestureMonitors()
        localGestureMonitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify, .smartMagnify]) {
            [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            return self.handleGesture(event) ? nil : event
        }
    }

    private func removeGestureMonitors() {
        if let localGestureMonitor { NSEvent.removeMonitor(localGestureMonitor) }
        localGestureMonitor = nil
    }

    func handleKey(_ event: NSEvent) -> Bool {
        // An input method owns the keys while it composes.
        guard !content.isComposing else { return false }
        let held = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if content.isTimePanelOpen {
            if held.isEmpty && Int(event.keyCode) == kVK_Escape {
                model.closeTimePanel()
                return true
            }
            if held.isEmpty && [kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(event.keyCode)) {
                content.commitTimePanel()
                return true
            }
            if held == .command, let ch = event.characters(byApplyingModifiers: .command)?.lowercased() {
                if ch == "t" {
                    model.toggleTimePanel(.range)
                    return true
                }
                if ch == "g" {
                    model.toggleTimePanel(.jump)
                    return true
                }
            }
            // Let NSDatePicker and the quick-jump text field handle typing, arrows, and Tab natively.
            return false
        }
        if held == .command || held == [.command, .shift],
            let ch = event.characters(byApplyingModifiers: .command)
        {
            if ch == "=" || ch == "+" {
                if !content.frameView.isHidden {
                    content.frameView.zoomBy(factor: 1.35)
                } else {
                    content.timeline.zoomBy(factor: 2.0)
                }
                return true
            }
            if held == .command && ch == "-" {
                if !content.frameView.isHidden, content.frameView.isZoomed {
                    content.frameView.zoomBy(factor: 1.0 / 1.35)
                } else {
                    content.timeline.zoomBy(factor: 0.5)
                }
                return true
            }
            if held == .command && ch == "0" {
                if content.frameView.isZoomed {
                    content.frameView.resetZoom()
                } else {
                    content.timeline.resetZoom()
                }
                return true
            }
        }
        if held == .command, let ch = event.characters(byApplyingModifiers: .command)?.lowercased() {
            if ch == "c", (content.field.currentEditor()?.selectedRange.length ?? 0) > 0 { return false }
            if ch == "c", content.copyScreenSelection() { return true }
            if ch == "a", content.inspector.textHasFocus {
                content.inspector.selectableTextView.selectAll(nil)
                return true
            }
            if ch == "a", !content.frameView.isHidden, content.field.stringValue.isEmpty,
                content.frameView.selectAllLiveText()
            {
                return true
            }
        }
        if held.isEmpty, Int(event.keyCode) == kVK_Escape {
            if content.frameView.hasLiveTextSelection {
                content.frameView.clearLiveSelection(notify: true)
                return true
            }
            if content.frameView.isZoomed {
                content.frameView.resetZoom()
                return true
            }
        }
        guard
            let key = Self.key(
                keyCode: event.keyCode, modifiers: event.modifierFlags,
                commandCharacter: event.characters(byApplyingModifiers: .command))
        else { return false }
        return model.handle(key, fieldHasSelection: content.fieldHasSelection)
    }

    public func toggle() {
        if panel.isVisible { hide(restoreFocus: true) } else { show() }
    }

    private func applyFullScreen(_ full: Bool) {
        guard full != appliedFullScreen else { return }
        appliedFullScreen = full
        guard panel.isVisible else { return }
        let screen = panel.screen ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let targetFrame = full ? visible : Self.frame(in: visible)
        if HUDTheme.reduceMotion {
            panel.setFrame(targetFrame, display: true)
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(targetFrame, display: true)
            }
        }
    }

    public func show() {
        guard !panel.isVisible else { return content.focusField() }
        let began = CACurrentMediaTime()
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        // The system's appearance and accessibility settings are read on every show.
        panel.appearance = HUDTheme.appearance
        content.applyTheme()
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let visible = screen?.visibleFrame { panel.setFrame(Self.frame(in: visible), display: false) }
        appliedFullScreen = false
        model.activate()
        // Activating the accessory app while the HUD is visible lets macOS WindowServer route
        // native trackpad pinch (.magnify) and smart-zoom (.smartMagnify) gestures to the HUD
        // instead of leaking them to the app behind it. `hide(restoreFocus:)` yields focus back.
        NSApplication.shared.activate()
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        installGestureMonitors()
        content.focusField()
        lastShowMS = (CACurrentMediaTime() - began) * 1000
    }

    public func hide(restoreFocus: Bool) {
        guard panel.isVisible, !hiding else { return }
        hiding = true
        defer { hiding = false }
        if !committingScreenRemoval { screenRemovalTask?.cancel() }
        clipExporter.cancel(in: panel)
        if confirmingScreenRemoval, let sheet = panel.attachedSheet { panel.endSheet(sheet, returnCode: .cancel) }
        removeGestureMonitors()
        appliedFullScreen = false
        // A window that leaves the screen does not report the pointer leaving the strip.
        content.timeline.skim(toX: nil)
        model.deactivate()
        panel.orderOut(nil)
        if restoreFocus, let app = previousApp, !app.isTerminated {
            NSApplication.shared.yieldActivation(to: app)
            app.activate(from: .current, options: [])
        }
        previousApp = nil
    }

    /// A click in another app dismisses the HUD and leaves focus where the user put it.
    public func windowDidResignKey(_ notification: Notification) {
        guard !confirmingScreenRemoval, !clipExporter.presenting, panel.attachedSheet == nil else { return }
        hide(restoreFocus: false)
    }
}
