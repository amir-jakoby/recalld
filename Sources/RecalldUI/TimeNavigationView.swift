import AppKit

/// Compact recessed top-bar pill showing the active duration filter (`Any time`, `Last 1h`,
/// `Today`, `14:00–15:30`) with a 1-click inline clear button when narrowed.
final class TimeFilterButton: NSView {
    var onOpen: (() -> Void)?
    var onClear: (() -> Void)?

    private(set) var title = "Any time"
    private(set) var isActive = false
    private(set) var isOpen = false
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private var hoveringClear = false { didSet { if hoveringClear != oldValue { needsDisplay = true } } }

    private static let font = HUDTheme.font(11.5, .medium)
    private static let heightValue: CGFloat = 26

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = "Narrow time range or jump to a time (⌘T / ⌘G)"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Time filter: Any time")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(title: String, isActive: Bool, isOpen: Bool) {
        guard title != self.title || isActive != self.isActive || isOpen != self.isOpen else { return }
        self.title = title
        self.isActive = isActive
        self.isOpen = isOpen
        setAccessibilityLabel("Time filter: \(title)")
        needsDisplay = true
    }

    var fittingWidth: CGFloat {
        let textW = (title as NSString).size(withAttributes: [.font: Self.font]).width.rounded(.up)
        let clearW: CGFloat = isActive ? 18 : 0
        return max(78, min(186, 26 + textW + clearW + 10))
    }

    private var clearRect: CGRect {
        guard isActive else { return .zero }
        return CGRect(x: bounds.width - 22, y: 3, width: 18, height: bounds.height - 6)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(
            NSTrackingArea(
                rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        updateClearHover(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateClearHover(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        hoveringClear = false
    }

    private func updateClearHover(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        hoveringClear = isActive && clearRect.contains(pt)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if isActive && clearRect.contains(pt) {
            onClear?()
        } else {
            onOpen?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let radius = bounds.height / 2
        let fill: NSColor =
            if isActive {
                hovering
                    ? HUDTheme.accentWash.blended(withFraction: 0.14, of: HUDTheme.accent) ?? HUDTheme.accentWash
                    : HUDTheme.accentWash
            } else if isOpen || hovering {
                HUDTheme.raised
            } else {
                HUDTheme.inset
            }
        let rim: NSColor =
            isActive || isOpen ? HUDTheme.accent.withAlphaComponent(isActive ? 0.55 : 0.45) : HUDTheme.hairline
        HUDTheme.drawSurface(bounds, radius: radius, fill: fill, rim: rim, lit: false, in: context)

        let tint = isActive ? HUDTheme.accent : (isOpen || hovering ? HUDTheme.primaryText : HUDTheme.secondaryText)
        if let icon = NSImage(systemSymbolName: "clock", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium).applying(.init(paletteColors: [tint])))
        {
            icon.draw(
                in: CGRect(
                    x: 9, y: ((bounds.height - icon.size.height) / 2).rounded(),
                    width: icon.size.width, height: icon.size.height),
                from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }

        let rightInset: CGFloat = isActive ? 24 : 10
        let textX: CGFloat = 24
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let text = NSAttributedString(
            string: title,
            attributes: [
                .font: Self.font,
                .foregroundColor: isActive ? HUDTheme.primaryText : tint,
                .paragraphStyle: style,
            ])
        let size = text.size()
        let textRect = CGRect(
            x: textX, y: ((bounds.height - size.height) / 2).rounded(),
            width: max(0, bounds.width - textX - rightInset), height: size.height)
        text.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])

        if isActive {
            let clearTint = hoveringClear ? HUDTheme.primaryText : HUDTheme.secondaryText
            if let xIcon = NSImage(
                systemSymbolName: "xmark", accessibilityDescription: "Clear time filter")?
                .withSymbolConfiguration(
                    .init(pointSize: 9, weight: .semibold).applying(.init(paletteColors: [clearTint])))
            {
                let cr = clearRect
                xIcon.draw(
                    in: CGRect(
                        x: (cr.midX - xIcon.size.width / 2).rounded(),
                        y: (cr.midY - xIcon.size.height / 2).rounded(),
                        width: xIcon.size.width, height: xIcon.size.height),
                    from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
    }
}

/// Subtle clickable timestamp in the screen header bar (`14:22:08` / `Thu 24 Dec · 14:22:08`).
/// Stays completely calm at rest and illuminates gently on hover to invite "Go to Time…".
final class TimeStampButton: NSView {
    var onClick: (() -> Void)?
    var stringValue: String = "" {
        didSet {
            guard stringValue != oldValue else { return }
            needsDisplay = true
            setAccessibilityLabel(stringValue.isEmpty ? "Jump to time" : "Current time \(stringValue). Click to jump.")
        }
    }
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private static let font = HUDTheme.digits(11.5, .medium)

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = "Click to jump to a specific date & time (⌘G)"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var fittingWidth: CGFloat {
        guard !stringValue.isEmpty else { return 0 }
        let textW = (stringValue as NSString).size(withAttributes: [.font: Self.font]).width.rounded(.up)
        return textW + 26
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(
            NSTrackingArea(
                rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        NSCursor.pointingHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        NSCursor.arrow.set()
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt), !stringValue.isEmpty { onClick?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !stringValue.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        if hovering {
            HUDTheme.drawSurface(bounds, radius: 6, fill: HUDTheme.rowHover, rim: HUDTheme.hairline, in: context)
        }
        let tint = hovering ? HUDTheme.accent : HUDTheme.secondaryText
        if let icon = NSImage(systemSymbolName: "calendar.badge.clock", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .medium).applying(.init(paletteColors: [tint])))
        {
            icon.draw(
                in: CGRect(
                    x: 6, y: ((bounds.height - icon.size.height) / 2).rounded(),
                    width: icon.size.width, height: icon.size.height),
                from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let text = NSAttributedString(
            string: stringValue,
            attributes: [
                .font: Self.font,
                .foregroundColor: hovering ? HUDTheme.primaryText : HUDTheme.secondaryText,
            ])
        let size = text.size()
        text.draw(at: CGPoint(x: 22, y: ((bounds.height - size.height) / 2).rounded()))
    }
}

/// Crisp selectable preset pill inside `TimeNavigationView`.
private final class TimePresetPill: NSView {
    var onClick: (() -> Void)?
    let title: String
    var selected = false { didSet { if selected != oldValue { needsDisplay = true } } }
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private static let font = HUDTheme.font(11.5, .medium)

    init(title: String) {
        self.title = title
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(
            NSTrackingArea(
                rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let fill: NSColor =
            if selected { HUDTheme.accentWash } else if hovering { HUDTheme.raised } else { HUDTheme.inset }
        let rim: NSColor = selected ? HUDTheme.accent.withAlphaComponent(0.6) : HUDTheme.hairline
        HUDTheme.drawSurface(bounds, radius: 7, fill: fill, rim: rim, lit: false, in: context)
        let text = NSAttributedString(
            string: title,
            attributes: [
                .font: Self.font,
                .foregroundColor: selected
                    ? HUDTheme.accent : (hovering ? HUDTheme.primaryText : HUDTheme.secondaryText),
            ])
        let size = text.size()
        text.draw(
            at: CGPoint(
                x: ((bounds.width - size.width) / 2).rounded(),
                y: ((bounds.height - size.height) / 2).rounded()))
    }
}

/// Transparent click-away backdrop covering the HUD shell behind the floating Time panel.
final class DismissBackdropView: NSView {
    var onDismiss: (() -> Void)?
    override var isFlipped: Bool { true }
    override func mouseDown(with event: NSEvent) { onDismiss?() }
}

/// Floating in-panel Liquid Glass control center for BOTH:
/// 1. **Narrow Range** — preset durations + custom From/To `NSDatePicker` range with quick span nudges.
/// 2. **Go to Time** — natural quick time input (`14:30`, `-45m`, `yesterday 16:00`) + graphical
///    calendar + second-precision clock picker + quick jump buttons.
///
/// Drawn inside `HUDPanel` so opening date/time pickers never resigns key status or dismisses the HUD.
final class TimeNavigationView: NSView, NSTextFieldDelegate {
    static let panelWidth: CGFloat = 348
    static let rangeHeight: CGFloat = 308
    static let jumpHeight: CGFloat = 350

    var onModeChange: ((HUDTimePanelMode) -> Void)?
    var onSelectRange: ((TimeRangeFilter) -> Void)?
    var onJumpToTime: ((Int64) -> Void)?
    var onClose: (() -> Void)?

    private(set) var mode: HUDTimePanelMode = .range
    private var nowMS: Int64 = Int64(Date.now.timeIntervalSince1970 * 1000)
    private var archiveBounds: ClosedRange<Int64>?

    // Header
    private let modeChips = ChipGroup(
        titles: ["Narrow Range", "Go to Time"], label: "Time navigation mode", height: 26, padding: 12)
    private let closeBtn = HUDButton(symbol: "xmark", tip: "Close (Esc)", look: .bare, pointSize: 11)
    private let headerRule = NSView()

    // MARK: Narrow Range views
    private let rangeContainer = FlippedView()
    private var presetPills: [(filter: TimeRangeFilter, view: TimePresetPill)] = []
    private let customRule = NSView()
    private let customHeader = hudLabel(11, .semibold, color: HUDTheme.secondaryText)
    private let durationCaption = hudLabel(11, .medium, color: HUDTheme.accent, digits: true)
    private let fromLabel = hudLabel(11.5, .medium, color: HUDTheme.secondaryText)
    private let toLabel = hudLabel(11.5, .medium, color: HUDTheme.secondaryText)
    private let fromPicker = NSDatePicker()
    private let toPicker = NSDatePicker()
    private var spanButtons: [(label: String, seconds: Int64?, view: TimePresetPill)] = []
    private let resetRangeBtn = HUDButton(title: "Any time", tip: "Clear narrowed range", look: .quiet)
    private let applyRangeBtn = HUDButton(
        title: "Apply Range", tip: "Filter HUD to selected duration (↩)", look: .primary)

    // MARK: Go to Time views
    private let jumpContainer = FlippedView()
    private let inputWell = SurfaceView(HUDTheme.inset, radius: 8)
    private let inputIcon = NSImageView()
    let jumpInput = NSTextField()
    private let parseHint = hudLabel(11, .medium, color: HUDTheme.tertiaryText, digits: true)
    private let calendarPicker = NSDatePicker()
    private let timeLabel = hudLabel(11, .semibold, color: HUDTheme.secondaryText)
    private let clockPicker = NSDatePicker()
    private let boundsHint = hudLabel(10.5, .regular, color: HUDTheme.tertiaryText)
    private var quickJumpButtons: [(title: String, action: () -> Void, view: TimePresetPill)] = []
    private let jumpSubmitBtn = HUDButton(
        title: "Jump to Time ↩", tip: "Jump viewer and timeline to chosen instant (↩)", look: .primary)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        headerRule.wantsLayer = true
        customRule.wantsLayer = true

        modeChips.onSelect = { [weak self] index in
            let next: HUDTimePanelMode = index == 0 ? .range : .jump
            self?.setMode(next)
            self?.onModeChange?(next)
        }
        closeBtn.onClick = { [weak self] in self?.onClose?() }

        addSubview(modeChips)
        addSubview(closeBtn)
        addSubview(headerRule)
        addSubview(rangeContainer)
        addSubview(jumpContainer)

        setupRangeSection()
        setupJumpSection()
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    var preferredSize: CGSize {
        CGSize(width: Self.panelWidth, height: mode == .range ? Self.rangeHeight : Self.jumpHeight)
    }

    // MARK: Setup

    private func setupRangeSection() {
        for preset in TimeRangeFilter.presets {
            let pill = TimePresetPill(title: preset.presetTitle)
            pill.onClick = { [weak self] in self?.onSelectRange?(preset) }
            presetPills.append((preset, pill))
            rangeContainer.addSubview(pill)
        }

        customHeader.stringValue = "Custom duration"
        durationCaption.alignment = .right
        fromLabel.stringValue = "From"
        toLabel.stringValue = "To"

        for picker in [fromPicker, toPicker] {
            picker.datePickerStyle = .textFieldAndStepper
            picker.datePickerElements = [.yearMonthDay, .hourMinute]
            picker.isBordered = true
            picker.isBezeled = true
            picker.font = HUDTheme.digits(12, .medium)
            picker.target = self
            picker.action = #selector(rangePickerChanged)
        }

        let spans: [(String, Int64?)] = [("15m", 15 * 60), ("1h", 3600), ("3h", 3 * 3600), ("Full day", nil)]
        for (title, seconds) in spans {
            let pill = TimePresetPill(title: title)
            pill.onClick = { [weak self] in self?.applyQuickSpan(seconds: seconds) }
            spanButtons.append((title, seconds, pill))
            rangeContainer.addSubview(pill)
        }

        resetRangeBtn.onClick = { [weak self] in self?.onSelectRange?(.any) }
        applyRangeBtn.onClick = { [weak self] in self?.commitCustomRange() }

        for view: NSView in [
            customRule, customHeader, durationCaption, fromLabel, toLabel, fromPicker, toPicker,
            resetRangeBtn, applyRangeBtn,
        ] {
            rangeContainer.addSubview(view)
        }
    }

    private func setupJumpSection() {
        inputIcon.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        inputIcon.contentTintColor = HUDTheme.secondaryText

        jumpInput.isBordered = false
        jumpInput.drawsBackground = false
        jumpInput.focusRingType = .none
        jumpInput.font = HUDTheme.font(12.5, .regular)
        jumpInput.textColor = HUDTheme.primaryText
        jumpInput.placeholderAttributedString = NSAttributedString(
            string: "14:30, 2:15pm, -45m, yesterday 16:00…",
            attributes: [.font: HUDTheme.font(12, .regular), .foregroundColor: HUDTheme.tertiaryText])
        jumpInput.cell?.usesSingleLineMode = true
        jumpInput.cell?.isScrollable = true
        jumpInput.delegate = self
        jumpInput.setAccessibilityLabel("Go to time input")

        calendarPicker.datePickerStyle = .clockAndCalendar
        calendarPicker.datePickerElements = .yearMonthDay
        calendarPicker.isBordered = false
        calendarPicker.drawsBackground = false
        calendarPicker.target = self
        calendarPicker.action = #selector(jumpDatePickerChanged)

        timeLabel.stringValue = "Exact time"
        clockPicker.datePickerStyle = .textFieldAndStepper
        clockPicker.datePickerElements = .hourMinuteSecond
        clockPicker.isBordered = true
        clockPicker.isBezeled = true
        clockPicker.font = HUDTheme.digits(12.5, .semibold)
        clockPicker.target = self
        clockPicker.action = #selector(jumpClockPickerChanged)

        boundsHint.lineBreakMode = .byTruncatingMiddle

        let quickDefs: [(String, (TimeNavigationView) -> Void)] = [
            ("-15m", { $0.jumpRelative(seconds: -15 * 60) }),
            ("-1h", { $0.jumpRelative(seconds: -3600) }),
            ("Start of day", { $0.jumpStartOfDay() }),
            ("Live now", { $0.onJumpToTime?($0.nowMS) }),
        ]
        for (title, handler) in quickDefs {
            let pill = TimePresetPill(title: title)
            let action: () -> Void = { [weak self] in
                guard let self else { return }
                handler(self)
            }
            pill.onClick = action
            quickJumpButtons.append((title, action, pill))
            jumpContainer.addSubview(pill)
        }

        jumpSubmitBtn.onClick = { [weak self] in self?.commitJump() }

        for view: NSView in [
            inputWell, inputIcon, jumpInput, parseHint, calendarPicker, timeLabel, clockPicker, boundsHint,
            jumpSubmitBtn,
        ] {
            jumpContainer.addSubview(view)
        }
    }

    // MARK: Public API

    func configure(
        mode: HUDTimePanelMode, activeRange: TimeRangeFilter, playheadMS: Int64, nowMS: Int64,
        archiveBounds: ClosedRange<Int64>?
    ) {
        self.nowMS = nowMS
        self.archiveBounds = archiveBounds
        setMode(mode)

        for entry in presetPills {
            entry.view.selected = entry.filter == activeRange
        }

        let resolved = activeRange.resolvedBounds(nowMS: nowMS)
        let defaultEnd = resolved?.upperBound ?? nowMS
        let defaultStart = resolved?.lowerBound ?? max(0, defaultEnd - 3_600_000)
        fromPicker.dateValue = Date(timeIntervalSince1970: Double(defaultStart) / 1000)
        toPicker.dateValue = Date(timeIntervalSince1970: Double(defaultEnd) / 1000)
        updateDurationCaption()

        let anchorMS = playheadMS > 0 ? playheadMS : nowMS
        let anchorDate = Date(timeIntervalSince1970: Double(anchorMS) / 1000)
        calendarPicker.dateValue = anchorDate
        clockPicker.dateValue = anchorDate
        jumpInput.stringValue = ""
        updateParseHint(for: anchorMS, sourceText: "")

        if let bounds = archiveBounds {
            let nowDate = Date(timeIntervalSince1970: Double(nowMS) / 1000)
            let startStr = HUDTheme.stamp(bounds.lowerBound, now: nowDate)
            let endStr = HUDTheme.stamp(bounds.upperBound, now: nowDate)
            boundsHint.stringValue = "Recorded: \(startStr) → \(endStr)"
            boundsHint.isHidden = false
        } else {
            boundsHint.stringValue = ""
            boundsHint.isHidden = true
        }
        needsLayout = true
    }

    func setMode(_ next: HUDTimePanelMode) {
        mode = next
        modeChips.selected = next == .range ? 0 : 1
        rangeContainer.isHidden = next != .range
        jumpContainer.isHidden = next != .jump
        needsLayout = true
    }

    func focusPrimaryControl() {
        if mode == .jump {
            window?.makeFirstResponder(jumpInput)
        } else {
            window?.makeFirstResponder(fromPicker)
        }
    }

    func commitActiveMode() {
        if mode == .range {
            commitCustomRange()
        } else {
            commitJump()
        }
    }

    func applyTheme() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            headerRule.layer?.backgroundColor = HUDTheme.hairline.cgColor
            customRule.layer?.backgroundColor = HUDTheme.hairline.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    // MARK: Actions

    @objc private func rangePickerChanged() {
        if fromPicker.dateValue > toPicker.dateValue {
            toPicker.dateValue = fromPicker.dateValue
        }
        updateDurationCaption()
    }

    private func applyQuickSpan(seconds: Int64?) {
        let end = toPicker.dateValue
        if let seconds {
            fromPicker.dateValue = end.addingTimeInterval(-Double(seconds))
        } else {
            let cal = Calendar.current
            let start = cal.startOfDay(for: end)
            fromPicker.dateValue = start
            if let nextDay = cal.date(byAdding: .day, value: 1, to: start) {
                toPicker.dateValue = nextDay.addingTimeInterval(-1)
            }
        }
        updateDurationCaption()
    }

    private func updateDurationCaption() {
        let startMS = Int64((fromPicker.dateValue.timeIntervalSince1970 * 1000).rounded())
        let endMS = Int64((toPicker.dateValue.timeIntervalSince1970 * 1000).rounded())
        let deltaSec = max(0, (endMS - startMS) / 1000)
        if deltaSec < 60 {
            durationCaption.stringValue = "\(deltaSec)s"
        } else if deltaSec < 3600 {
            durationCaption.stringValue = "\(deltaSec / 60)m"
        } else if deltaSec < 86_400 {
            let h = deltaSec / 3600
            let m = (deltaSec % 3600) / 60
            durationCaption.stringValue = m == 0 ? "\(h)h" : "\(h)h \(m)m"
        } else {
            let d = deltaSec / 86_400
            let h = (deltaSec % 86_400) / 3600
            durationCaption.stringValue = h == 0 ? "\(d)d" : "\(d)d \(h)h"
        }
    }

    private func commitCustomRange() {
        let startMS = Int64((fromPicker.dateValue.timeIntervalSince1970 * 1000).rounded())
        let endMS = Int64((toPicker.dateValue.timeIntervalSince1970 * 1000).rounded())
        onSelectRange?(.custom(startMS: min(startMS, endMS), endMS: max(startMS, endMS)))
    }

    @objc private func jumpDatePickerChanged() {
        let combined = combinedJumpDate()
        clockPicker.dateValue = combined
        let ms = Int64((combined.timeIntervalSince1970 * 1000).rounded())
        updateParseHint(for: ms, sourceText: "")
    }

    @objc private func jumpClockPickerChanged() {
        let combined = combinedJumpDate()
        calendarPicker.dateValue = combined
        let ms = Int64((combined.timeIntervalSince1970 * 1000).rounded())
        updateParseHint(for: ms, sourceText: "")
    }

    private func combinedJumpDate() -> Date {
        let cal = Calendar.current
        let day = cal.dateComponents([.year, .month, .day], from: calendarPicker.dateValue)
        let clk = cal.dateComponents([.hour, .minute, .second], from: clockPicker.dateValue)
        var merged = DateComponents()
        merged.year = day.year
        merged.month = day.month
        merged.day = day.day
        merged.hour = clk.hour
        merged.minute = clk.minute
        merged.second = clk.second
        return cal.date(from: merged) ?? calendarPicker.dateValue
    }

    private func jumpRelative(seconds: Int64) {
        onJumpToTime?(nowMS + seconds * 1000)
    }

    private func jumpStartOfDay() {
        let nowDate = Date(timeIntervalSince1970: Double(nowMS) / 1000)
        let start = Calendar.current.startOfDay(for: nowDate)
        onJumpToTime?(Int64((start.timeIntervalSince1970 * 1000).rounded()))
    }

    private func commitJump() {
        let typed = jumpInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty, let parsed = TimeInputParser.parse(typed, nowMS: nowMS) {
            onJumpToTime?(parsed)
            return
        }
        let target = Int64((combinedJumpDate().timeIntervalSince1970 * 1000).rounded())
        onJumpToTime?(target)
    }

    func controlTextDidChange(_ notification: Notification) {
        let typed = jumpInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.isEmpty {
            let ms = Int64((combinedJumpDate().timeIntervalSince1970 * 1000).rounded())
            updateParseHint(for: ms, sourceText: "")
            return
        }
        if let parsed = TimeInputParser.parse(typed, nowMS: nowMS) {
            let date = Date(timeIntervalSince1970: Double(parsed) / 1000)
            calendarPicker.dateValue = date
            clockPicker.dateValue = date
            updateParseHint(for: parsed, sourceText: typed)
        } else {
            parseHint.textColor = HUDTheme.warning
            parseHint.stringValue = "Try 14:30, 2:15pm, -45m, or yesterday 16:00"
        }
    }

    private func updateParseHint(for timeMS: Int64, sourceText: String) {
        let nowDate = Date(timeIntervalSince1970: Double(nowMS) / 1000)
        let stamp = HUDTheme.stamp(timeMS, now: nowDate)
        if sourceText.isEmpty {
            parseHint.textColor = HUDTheme.secondaryText
            parseHint.stringValue = "Selected: \(stamp)"
        } else {
            parseHint.textColor = HUDTheme.accent
            parseHint.stringValue = "Will jump to \(stamp)"
        }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let w = bounds.width
        let pad: CGFloat = 14

        let chipsW = modeChips.fittingWidth
        modeChips.frame = CGRect(x: pad, y: 12, width: chipsW, height: 26)
        closeBtn.frame = CGRect(x: w - pad - 24, y: 13, width: 24, height: 24)
        headerRule.frame = CGRect(x: 0, y: 48, width: w, height: 1)

        let bodyFrame = CGRect(x: 0, y: 49, width: w, height: max(0, bounds.height - 49))
        rangeContainer.frame = bodyFrame
        jumpContainer.frame = bodyFrame

        layoutRange(width: w, pad: pad)
        layoutJump(width: w, pad: pad)
    }

    private func layoutRange(width w: CGFloat, pad: CGFloat) {
        let innerW = w - 2 * pad
        let gap: CGFloat = 6
        let row1Count = 4
        let pillH: CGFloat = 28

        let row1W = ((innerW - CGFloat(row1Count - 1) * gap) / CGFloat(row1Count)).rounded(.down)
        for i in 0..<min(row1Count, presetPills.count) {
            presetPills[i].view.frame = CGRect(
                x: pad + CGFloat(i) * (row1W + gap), y: 12, width: row1W, height: pillH)
        }
        let row2Items = Array(presetPills.dropFirst(row1Count))
        if !row2Items.isEmpty {
            let row2W = ((innerW - CGFloat(row2Items.count - 1) * gap) / CGFloat(row2Items.count)).rounded(.down)
            for (i, item) in row2Items.enumerated() {
                item.view.frame = CGRect(
                    x: pad + CGFloat(i) * (row2W + gap), y: 12 + pillH + gap, width: row2W, height: pillH)
            }
        }

        let customTop: CGFloat = 86
        customRule.frame = CGRect(x: pad, y: customTop, width: innerW, height: 1)
        customHeader.frame = CGRect(x: pad, y: customTop + 10, width: 150, height: 15)
        durationCaption.frame = CGRect(x: w - pad - 120, y: customTop + 10, width: 120, height: 15)

        let labelW: CGFloat = 40
        let pickerX = pad + labelW + 6
        let pickerW = innerW - labelW - 6

        fromLabel.frame = CGRect(x: pad, y: customTop + 36, width: labelW, height: 16)
        fromPicker.frame = CGRect(x: pickerX, y: customTop + 32, width: pickerW, height: 24)

        toLabel.frame = CGRect(x: pad, y: customTop + 68, width: labelW, height: 16)
        toPicker.frame = CGRect(x: pickerX, y: customTop + 64, width: pickerW, height: 24)

        let spanY = customTop + 98
        let spanW = ((innerW - CGFloat(spanButtons.count - 1) * gap) / CGFloat(spanButtons.count)).rounded(.down)
        for (i, item) in spanButtons.enumerated() {
            item.view.frame = CGRect(x: pad + CGFloat(i) * (spanW + gap), y: spanY, width: spanW, height: 24)
        }

        let btnY = spanY + 36
        resetRangeBtn.frame = CGRect(x: pad, y: btnY, width: 92, height: 28)
        applyRangeBtn.frame = CGRect(x: pad + 100, y: btnY, width: innerW - 100, height: 28)
    }

    private func layoutJump(width w: CGFloat, pad: CGFloat) {
        let innerW = w - 2 * pad
        inputWell.frame = CGRect(x: pad, y: 12, width: innerW, height: 30)
        inputIcon.frame = CGRect(x: pad + 9, y: 19, width: 15, height: 15)
        jumpInput.frame = CGRect(x: pad + 30, y: 18, width: innerW - 38, height: 18)
        parseHint.frame = CGRect(x: pad + 2, y: 46, width: innerW - 4, height: 15)

        let pickerTop: CGFloat = 68
        calendarPicker.sizeToFit()
        let calSize = calendarPicker.frame.size
        let calW = min(144, calSize.width > 0 ? calSize.width : 139)
        let calH = min(152, calSize.height > 0 ? calSize.height : 148)
        calendarPicker.frame = CGRect(x: pad, y: pickerTop, width: calW, height: calH)

        let rightX = pad + calW + 14
        let rightW = max(120, w - pad - rightX)
        timeLabel.frame = CGRect(x: rightX, y: pickerTop + 2, width: rightW, height: 15)
        clockPicker.frame = CGRect(x: rightX, y: pickerTop + 22, width: rightW, height: 24)

        let gap: CGFloat = 6
        let qW = ((rightW - gap) / 2).rounded(.down)
        let qTop = pickerTop + 58
        for (idx, item) in quickJumpButtons.enumerated() {
            let col = idx % 2
            let row = idx / 2
            item.view.frame = CGRect(
                x: rightX + CGFloat(col) * (qW + gap),
                y: qTop + CGFloat(row) * (28 + gap),
                width: qW, height: 28)
        }

        let boundsY = pickerTop + calH + 6
        boundsHint.frame = CGRect(x: pad, y: boundsY, width: innerW, height: 14)

        let submitY = boundsHint.isHidden ? boundsY + 4 : boundsY + 22
        jumpSubmitBtn.frame = CGRect(x: pad, y: submitY, width: innerW, height: 30)
    }
}
