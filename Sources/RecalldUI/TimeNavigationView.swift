import AppKit

/// Industrial segmented top-bar time control (Grafana / Datadog style):
/// - Unfiltered: `[ 🕒 All time ]`
/// - Narrowed:   `[ ‹ | 🕒 Last 30m · 14:21–14:51 | › | 2× | × ]`
final class TimeFilterButton: NSView {
    var onOpen: (() -> Void)?
    var onClear: (() -> Void)?
    var onStepBack: (() -> Void)?
    var onStepForward: (() -> Void)?
    var onZoomOut: (() -> Void)?

    private(set) var title = "All time"
    private(set) var isActive = false
    private(set) var isOpen = false
    private(set) var canStepForward = false

    private enum Segment: Equatable { case none, back, main, forward, zoomOut, clear }
    private var hovered: Segment = .none { didSet { if hovered != oldValue { needsDisplay = true } } }

    private static let font = HUDTheme.digits(11.5, .medium)
    private static let stepW: CGFloat = 20
    private static let zoomW: CGFloat = 24
    private static let clearW: CGFloat = 20

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = "Time range & Go to Time (⌘T / ⌘G). Shift-drag the timeline to select screens for deletion."
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Time filter: All time")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(title: String, isActive: Bool, isOpen: Bool, canStepForward: Bool) {
        guard
            title != self.title || isActive != self.isActive || isOpen != self.isOpen
                || canStepForward != self.canStepForward
        else { return }
        self.title = title
        self.isActive = isActive
        self.isOpen = isOpen
        self.canStepForward = canStepForward
        setAccessibilityLabel("Time filter: \(title)")
        needsDisplay = true
    }

    var fittingWidth: CGFloat {
        let textW = (title as NSString).size(withAttributes: [.font: Self.font]).width.rounded(.up)
        if !isActive {
            return max(82, min(148, 24 + textW + 12))
        }
        let chrome = Self.stepW + Self.stepW + Self.zoomW + Self.clearW + 30
        return max(156, min(286, chrome + textW))
    }

    private func segmentRects() -> (back: CGRect, main: CGRect, forward: CGRect, zoomOut: CGRect, clear: CGRect) {
        guard isActive else { return (.zero, bounds, .zero, .zero, .zero) }
        let h = bounds.height
        let back = CGRect(x: 2, y: 2, width: Self.stepW, height: h - 4)
        let clear = CGRect(x: bounds.width - Self.clearW - 2, y: 2, width: Self.clearW, height: h - 4)
        let zoomOut = CGRect(x: clear.minX - Self.zoomW, y: 2, width: Self.zoomW, height: h - 4)
        let forward = CGRect(x: zoomOut.minX - Self.stepW, y: 2, width: Self.stepW, height: h - 4)
        let main = CGRect(x: back.maxX, y: 2, width: max(20, forward.minX - back.maxX), height: h - 4)
        return (back, main, forward, zoomOut, clear)
    }

    private func hitSegment(_ pt: CGPoint) -> Segment {
        guard bounds.contains(pt) else { return .none }
        guard isActive else { return .main }
        let r = segmentRects()
        if r.back.contains(pt) { return .back }
        if r.forward.contains(pt) { return .forward }
        if r.zoomOut.contains(pt) { return .zoomOut }
        if r.clear.contains(pt) { return .clear }
        return .main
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
        hovered = hitSegment(convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        hovered = hitSegment(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        hovered = .none
    }

    override func mouseDown(with event: NSEvent) {
        let seg = hitSegment(convert(event.locationInWindow, from: nil))
        switch seg {
        case .back: onStepBack?()
        case .forward where canStepForward: onStepForward?()
        case .zoomOut: onZoomOut?()
        case .clear: onClear?()
        case .main: onOpen?()
        case .forward, .none: break
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let radius = bounds.height / 2
        let fill: NSColor =
            if isActive {
                HUDTheme.accentWash
            } else if isOpen || hovered != .none {
                HUDTheme.raised
            } else {
                HUDTheme.inset
            }
        let rim: NSColor =
            isActive || isOpen ? HUDTheme.accent.withAlphaComponent(isActive ? 0.55 : 0.45) : HUDTheme.hairline
        HUDTheme.drawSurface(bounds, radius: radius, fill: fill, rim: rim, lit: false, in: context)

        let r = segmentRects()
        if isActive {
            // Subtle hover highlights for individual micro-segments.
            let hoverRect: CGRect? =
                switch hovered {
                case .back: r.back
                case .main: r.main
                case .forward where canStepForward: r.forward
                case .zoomOut: r.zoomOut
                case .clear: r.clear
                default: nil
                }
            if let hr = hoverRect {
                HUDTheme.drawSurface(
                    hr, radius: hr.height / 2, fill: HUDTheme.accent.withAlphaComponent(0.18), rim: .clear,
                    lit: false, in: context)
            }

            // Hairline dividers between stepper groups
            context.setFillColor(HUDTheme.accent.withAlphaComponent(0.24).cgColor)
            for x in [r.back.maxX, r.forward.minX, r.zoomOut.minX, r.clear.minX] {
                context.fill([CGRect(x: x.rounded(), y: 5, width: 1, height: bounds.height - 10)])
            }

            drawSymbol(
                "chevron.left", in: r.back, size: 9, weight: .semibold,
                tint: hovered == .back ? HUDTheme.primaryText : HUDTheme.secondaryText)
            drawSymbol(
                "chevron.right", in: r.forward, size: 9, weight: .semibold,
                tint: canStepForward
                    ? (hovered == .forward ? HUDTheme.primaryText : HUDTheme.secondaryText)
                    : HUDTheme.tertiaryText.withAlphaComponent(0.45))

            let zoomLabel = NSAttributedString(
                string: "2×",
                attributes: [
                    .font: HUDTheme.digits(9.5, .semibold),
                    .foregroundColor: hovered == .zoomOut ? HUDTheme.primaryText : HUDTheme.secondaryText,
                ])
            let zs = zoomLabel.size()
            zoomLabel.draw(
                at: CGPoint(
                    x: (r.zoomOut.midX - zs.width / 2).rounded(),
                    y: (r.zoomOut.midY - zs.height / 2).rounded()))

            drawSymbol(
                "xmark", in: r.clear, size: 8.5, weight: .bold,
                tint: hovered == .clear ? HUDTheme.primaryText : HUDTheme.secondaryText)
        }

        // Center clock icon + active label
        let tint =
            isActive ? HUDTheme.accent : (isOpen || hovered != .none ? HUDTheme.primaryText : HUDTheme.secondaryText)
        let iconX = isActive ? r.main.minX + 6 : 9
        if let icon = NSImage(systemSymbolName: "clock", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .medium).applying(.init(paletteColors: [tint])))
        {
            icon.draw(
                in: CGRect(
                    x: iconX, y: ((bounds.height - icon.size.height) / 2).rounded(),
                    width: icon.size.width, height: icon.size.height),
                from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }

        let textX = iconX + 15
        let maxRight = isActive ? r.main.maxX - 5 : bounds.width - 9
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
            width: max(0, maxRight - textX), height: size.height)
        text.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func drawSymbol(_ name: String, in rect: CGRect, size: CGFloat, weight: NSFont.Weight, tint: NSColor) {
        guard
            let icon = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(
                    .init(pointSize: size, weight: weight).applying(.init(paletteColors: [tint])))
        else { return }
        icon.draw(
            in: CGRect(
                x: (rect.midX - icon.size.width / 2).rounded(),
                y: (rect.midY - icon.size.height / 2).rounded(),
                width: icon.size.width, height: icon.size.height),
            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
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

    override func mouseDown(with event: NSEvent) {
        if !stringValue.isEmpty { onClick?() }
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

/// Active time-filter scope banner pinned at the top of the left rail whenever a duration filter
/// is active — proves immediately what window is active and how many clips/frames matched.
final class RailRangeBannerView: NSView {
    static let preferredHeight: CGFloat = 40
    var onEdit: (() -> Void)?
    var onClear: (() -> Void)?
    let exportButton = HUDButton(symbol: "square.and.arrow.up", tip: "Export selected clip…", pointSize: 12)
    let deleteButton = HUDButton(symbol: "trash", tip: "Delete screens in selection…", pointSize: 12)

    private let titleLabel = hudLabel(11, .semibold, color: HUDTheme.accent)
    private let spanLabel = hudLabel(10.5, .medium, color: HUDTheme.secondaryText, digits: true)
    private let metaLabel = hudLabel(10.5, .regular, color: HUDTheme.tertiaryText, digits: true)
    private let clearBtn = HUDButton(title: "Clear", tip: "Reset to all time", look: .bare)
    private let rule = NSView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        rule.wantsLayer = true
        clearBtn.attributedTitle = NSAttributedString(
            string: "Clear",
            attributes: [.font: HUDTheme.font(10.5, .medium), .foregroundColor: HUDTheme.secondaryText])
        clearBtn.onClick = { [weak self] in self?.onClear?() }
        exportButton.isHidden = true
        deleteButton.isHidden = true
        for v: NSView in [titleLabel, spanLabel, metaLabel, clearBtn, exportButton, deleteButton, rule] {
            addSubview(v)
        }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    func configure(
        filter: TimeRangeFilter, bounds: ClosedRange<Int64>, summary: TimeRangeSummary?, resultCount: Int,
        nowMS: Int64
    ) {
        if case .custom = filter {
            exportButton.isHidden = exportButton.onClick == nil
            deleteButton.isHidden = deleteButton.onClick == nil
            titleLabel.stringValue = HUDTheme.selectionSpan(bounds)
            spanLabel.stringValue = TimeRangeFilter.formatDuration(bounds.upperBound - bounds.lowerBound)
        } else {
            exportButton.isHidden = true
            deleteButton.isHidden = true
            titleLabel.stringValue = filter.presetTitle
            spanLabel.stringValue = TimeRangeFilter.compactSpanLabel(
                startMS: bounds.lowerBound, endMS: bounds.upperBound, nowMS: nowMS)
        }
        if let summary {
            var parts = ["\(summary.frameCount) frames"]
            if resultCount > 0 {
                parts.append("\(resultCount) \(resultCount == 1 ? "item" : "items")")
            } else if summary.segmentCount > 0 {
                parts.append("\(summary.segmentCount) segments")
            }
            if summary.meetingCount > 0 {
                parts.append("\(summary.meetingCount) \(summary.meetingCount == 1 ? "call" : "calls")")
            }
            metaLabel.stringValue = parts.joined(separator: " · ")
        } else {
            metaLabel.stringValue = "\(resultCount) \(resultCount == 1 ? "item" : "items") in range"
        }
        needsLayout = true
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if self.bounds.contains(pt), !clearBtn.frame.contains(pt), !deleteButton.frame.contains(pt),
            !exportButton.frame.contains(pt)
        {
            onEdit?()
        }
    }

    func applyTheme() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = HUDTheme.accentWash.cgColor
            rule.layer?.backgroundColor = HUDTheme.accent.withAlphaComponent(0.24).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        clearBtn.frame = CGRect(x: w - 46, y: 8, width: 38, height: 22)
        deleteButton.frame = deleteButton.isHidden ? .zero : CGRect(x: w - 74, y: 7, width: 26, height: 26)
        let nextX = deleteButton.isHidden ? clearBtn.frame.minX : deleteButton.frame.minX
        exportButton.frame = exportButton.isHidden ? .zero : CGRect(x: nextX - 30, y: 7, width: 26, height: 26)
        let controlsX = exportButton.isHidden ? nextX : exportButton.frame.minX
        let titleW = min(titleLabel.textWidth, max(0, controlsX - 18))
        titleLabel.frame = CGRect(x: 14, y: 5, width: titleW, height: 14)
        spanLabel.frame = CGRect(
            x: titleLabel.frame.maxX + 6, y: 5, width: max(0, controlsX - titleLabel.frame.maxX - 10),
            height: 14)
        spanLabel.isHidden = spanLabel.textWidth > spanLabel.frame.width
        metaLabel.frame = CGRect(x: 14, y: 21, width: max(0, controlsX - 18), height: 13)
        rule.frame = CGRect(x: 0, y: bounds.height - 1, width: w, height: 1)
    }
}

/// Crisp preset row in the left column of the industrial picker (Grafana/Datadog style).
final class QuickRangeRow: NSView {
    var onClick: (() -> Void)?
    let filter: TimeRangeFilter
    var selected = false { didSet { if selected != oldValue { needsDisplay = true } } }
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private static let codeFont = HUDTheme.mono(10, .semibold)
    private static let regularFont = HUDTheme.font(11.5, .regular)
    private static let selectedFont = HUDTheme.font(11.5, .semibold)

    init(filter: TimeRangeFilter) {
        self.filter = filter
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(filter.presetTitle)
        setAccessibilityIdentifier("recalld.time.preset.\(filter.codeBadge.lowercased())")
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
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        if selected || hovering {
            let fill = selected ? HUDTheme.accentWash : HUDTheme.rowHover
            HUDTheme.drawSurface(bounds, radius: 6, fill: fill, rim: .clear, lit: false, in: context)
        }
        if selected {
            let bar = CGRect(x: 2, y: 5, width: 2.5, height: max(8, bounds.height - 10))
            context.addPath(HUDTheme.squircle(bar, 1.25))
            context.setFillColor(HUDTheme.accent.cgColor)
            context.fillPath()
        }

        let code = NSAttributedString(
            string: filter.codeBadge,
            attributes: [
                .font: Self.codeFont,
                .foregroundColor: selected ? HUDTheme.accent : HUDTheme.tertiaryText,
            ])
        let cs = code.size()
        code.draw(at: CGPoint(x: 11, y: ((bounds.height - cs.height) / 2).rounded()))

        let label = NSAttributedString(
            string: filter.presetTitle,
            attributes: [
                .font: selected ? Self.selectedFont : Self.regularFont,
                .foregroundColor: selected
                    ? HUDTheme.primaryText : (hovering ? HUDTheme.primaryText : HUDTheme.secondaryText),
            ])
        let ls = label.size()
        label.draw(at: CGPoint(x: 46, y: ((bounds.height - ls.height) / 2).rounded()))
    }
}

/// Compact pill button used for quick spans & jump shortcuts inside `TimeNavigationView`.
final class TimeActionPill: NSView {
    var onClick: (() -> Void)?
    let title: String
    var selected = false { didSet { if selected != oldValue { needsDisplay = true } } }
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private static let font = HUDTheme.digits(11, .medium)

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
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let fill: NSColor =
            if selected { HUDTheme.accentWash } else if hovering { HUDTheme.raised } else { HUDTheme.inset }
        let rim: NSColor = selected ? HUDTheme.accent.withAlphaComponent(0.6) : HUDTheme.hairline
        HUDTheme.drawSurface(bounds, radius: 6, fill: fill, rim: rim, lit: false, in: context)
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

/// Industrial two-column time control center (Grafana / Datadog inspired):
/// - **Top Command Bar:** universal expression parser (`30m`, `14:00 - 14:30`, `now-1h to now`, `14:22`)
/// - **Left Column:** full observability quick-range ladder (`Last 5m`, `15m`, `30m`, `1h`, `3h`, `6h`, `12h`, `24h`, `Today`, `Yesterday`, `7d`, `All`)
/// - **Right Column:**
///   - `Absolute Range`: 24-hour monospace ISO `From` / `To` fields (never lose focus edits!), visual calendar day picker, quick span buttons, live SQLite frame/segment counter, and `Apply Range ↩`
///   - `Go to Time`: visual calendar + 24-hour monospace `HH:mm:ss` exact time + steppers + quick jumps + `Jump to Time ↩`
final class TimeNavigationView: NSView, NSTextFieldDelegate {
    static let panelWidth: CGFloat = 532
    static let panelHeight: CGFloat = 424
    private static let leftColWidth: CGFloat = 158

    var onModeChange: ((HUDTimePanelMode) -> Void)?
    var onSelectRange: ((TimeRangeFilter) -> Void)?
    var onJumpToTime: ((Int64) -> Void)?
    var onCommand: ((TimeCommand) -> Void)?
    var onFetchSummary: ((ClosedRange<Int64>) async -> TimeRangeSummary)?
    var onClose: (() -> Void)?

    private(set) var mode: HUDTimePanelMode = .range
    private var nowMS: Int64 = Int64(Date.now.timeIntervalSince1970 * 1000)
    private var archiveBounds: ClosedRange<Int64>?
    private var draftStartMS: Int64 = 0
    private var draftEndMS: Int64 = 0
    private var draftJumpMS: Int64 = 0
    private var calendarTargetIsStart = true
    private var summaryTask: Task<Void, Never>?

    // Universal top command bar
    private let commandWell = SurfaceView(HUDTheme.inset, radius: 8)
    private let commandIcon = NSImageView()
    let commandInput = NSTextField()
    private let closeBtn = HUDButton(symbol: "xmark", tip: "Close (Esc)", look: .bare, pointSize: 11)
    private let commandHint = hudLabel(11, .medium, color: HUDTheme.tertiaryText, digits: true)
    private let topRule = NSView()
    private let colRule = NSView()

    // Left column: Quick ranges
    private let quickHeader = hudLabel(10.5, .semibold, color: HUDTheme.tertiaryText)
    var quickRows: [QuickRangeRow] = []

    // Right column header tabs
    private let modeChips = ChipGroup(
        titles: ["Absolute Range", "Go to Time"], label: "Time navigation mode", height: 24, padding: 10)

    // Right column: Absolute Range
    private let rangeContainer = FlippedView()
    private let fromLabel = hudLabel(10.5, .semibold, color: HUDTheme.secondaryText)
    private let fromWell = SurfaceView(HUDTheme.inset, radius: 6)
    private let fromField = NSTextField()
    private let fromCalBtn = TimeActionPill(title: "Cal")
    private let toLabel = hudLabel(10.5, .semibold, color: HUDTheme.secondaryText)
    private let toWell = SurfaceView(HUDTheme.inset, radius: 6)
    private let toField = NSTextField()
    private let toNowBtn = TimeActionPill(title: "Now")
    private let rangeCalendar = NSDatePicker()
    private let rangeCalTargetLabel = hudLabel(10, .medium, color: HUDTheme.tertiaryText)
    var spanPills: [(label: String, seconds: Int64?, view: TimeActionPill)] = []
    private let rangeStatsLabel = hudLabel(11, .medium, color: HUDTheme.accent, digits: true)
    private let resetRangeBtn = HUDButton(title: "All time", tip: "Reset time filter", look: .quiet)
    let applyRangeBtn = HUDButton(
        title: "Apply Range ↩", tip: "Filter HUD to selected range (↩)", look: .primary)

    // Right column: Go to Time
    private let jumpContainer = FlippedView()
    private let jumpCalendar = NSDatePicker()
    private let exactTimeLabel = hudLabel(10.5, .semibold, color: HUDTheme.secondaryText)
    private let exactTimeWell = SurfaceView(HUDTheme.inset, radius: 6)
    private let exactTimeField = NSTextField()
    private var nudgePills: [(label: String, deltaSec: Int64, view: TimeActionPill)] = []
    private var quickJumpPills: [(title: String, action: () -> Void, view: TimeActionPill)] = []
    private let boundsHint = hudLabel(10.5, .regular, color: HUDTheme.tertiaryText, digits: true)
    private let jumpSubmitBtn = HUDButton(
        title: "Jump to Time ↩", tip: "Jump viewer and timeline to chosen instant (↩)", look: .primary)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        topRule.wantsLayer = true
        colRule.wantsLayer = true

        setupHeader()
        setupQuickRanges()
        setupRangeColumn()
        setupJumpColumn()
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // Consume stray clicks inside the floating card so they never bubble out to DismissBackdropView.
    override func mouseDown(with event: NSEvent) {}

    var preferredSize: CGSize { CGSize(width: Self.panelWidth, height: Self.panelHeight) }

    // MARK: Setup

    private func setupHeader() {
        commandIcon.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
        commandIcon.contentTintColor = HUDTheme.secondaryText

        commandInput.isBordered = false
        commandInput.drawsBackground = false
        commandInput.focusRingType = .none
        commandInput.font = HUDTheme.mono(12, .regular)
        commandInput.textColor = HUDTheme.primaryText
        commandInput.placeholderAttributedString = NSAttributedString(
            string: "30m, 14:00 - 14:30, now-1h to now, or jump to 14:22…",
            attributes: [.font: HUDTheme.mono(11.5, .regular), .foregroundColor: HUDTheme.tertiaryText])
        commandInput.cell?.usesSingleLineMode = true
        commandInput.cell?.isScrollable = true
        commandInput.delegate = self
        commandInput.setAccessibilityLabel("Time range or jump expression")

        closeBtn.onClick = { [weak self] in self?.onClose?() }

        modeChips.onSelect = { [weak self] index in
            let next: HUDTimePanelMode = index == 0 ? .range : .jump
            self?.setMode(next)
            self?.onModeChange?(next)
        }

        for v: NSView in [
            commandWell, commandIcon, commandInput, closeBtn, commandHint, topRule, colRule, quickHeader,
            modeChips, rangeContainer, jumpContainer,
        ] {
            addSubview(v)
        }
    }

    private func setupQuickRanges() {
        quickHeader.stringValue = "QUICK RANGES"
        for preset in TimeRangeFilter.presets {
            let row = QuickRangeRow(filter: preset)
            row.onClick = { [weak self] in self?.onSelectRange?(preset) }
            quickRows.append(row)
            addSubview(row)
        }
    }

    private func configureMonoField(_ field: NSTextField, placeholder: String, label: String) {
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = HUDTheme.mono(11.5, .medium)
        field.textColor = HUDTheme.primaryText
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [.font: HUDTheme.mono(11, .regular), .foregroundColor: HUDTheme.tertiaryText])
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        field.setAccessibilityLabel(label)
    }

    private func setupRangeColumn() {
        fromLabel.stringValue = "FROM (24H)"
        toLabel.stringValue = "TO (24H)"
        configureMonoField(fromField, placeholder: "YYYY-MM-DD HH:mm:ss", label: "Range start time")
        configureMonoField(toField, placeholder: "YYYY-MM-DD HH:mm:ss", label: "Range end time")

        fromCalBtn.selected = true
        fromCalBtn.onClick = { [weak self] in
            guard let self else { return }
            self.calendarTargetIsStart.toggle()
            self.syncCalendarTargetUI()
        }
        toNowBtn.onClick = { [weak self] in
            guard let self else { return }
            self.draftEndMS = self.nowMS
            if self.draftStartMS > self.draftEndMS { self.draftStartMS = self.draftEndMS - 30 * 60_000 }
            self.syncRangeFields()
            self.refreshRangeStats()
        }

        rangeCalendar.datePickerStyle = .clockAndCalendar
        rangeCalendar.datePickerElements = .yearMonthDay
        rangeCalendar.isBordered = false
        rangeCalendar.drawsBackground = false
        rangeCalendar.target = self
        rangeCalendar.action = #selector(rangeCalendarChanged)

        let spans: [(String, Int64?)] = [
            ("15m", 15 * 60), ("30m", 30 * 60), ("1h", 3600), ("3h", 3 * 3600), ("Day", nil),
        ]
        for (title, seconds) in spans {
            let pill = TimeActionPill(title: title)
            pill.onClick = { [weak self] in self?.applyDraftSpan(seconds: seconds) }
            spanPills.append((title, seconds, pill))
            rangeContainer.addSubview(pill)
        }

        resetRangeBtn.onClick = { [weak self] in self?.onSelectRange?(.any) }
        applyRangeBtn.onClick = { [weak self] in self?.commitAbsoluteRange() }

        for v: NSView in [
            fromLabel, fromWell, fromField, fromCalBtn,
            toLabel, toWell, toField, toNowBtn,
            rangeCalendar, rangeCalTargetLabel, rangeStatsLabel, resetRangeBtn, applyRangeBtn,
        ] {
            rangeContainer.addSubview(v)
        }
    }

    private func setupJumpColumn() {
        jumpCalendar.datePickerStyle = .clockAndCalendar
        jumpCalendar.datePickerElements = .yearMonthDay
        jumpCalendar.isBordered = false
        jumpCalendar.drawsBackground = false
        jumpCalendar.target = self
        jumpCalendar.action = #selector(jumpCalendarChanged)

        exactTimeLabel.stringValue = "EXACT TIME (HH:MM:SS)"
        configureMonoField(exactTimeField, placeholder: "HH:mm:ss", label: "Jump clock time")

        let nudges: [(String, Int64)] = [("-5m", -300), ("-1m", -60), ("+1m", 60), ("+5m", 300)]
        for (label, delta) in nudges {
            let pill = TimeActionPill(title: label)
            pill.onClick = { [weak self] in
                guard let self else { return }
                self.draftJumpMS += delta * 1000
                self.syncJumpFields()
            }
            nudgePills.append((label, delta, pill))
            jumpContainer.addSubview(pill)
        }

        let quickDefs: [(String, (TimeNavigationView) -> Void)] = [
            ("-10m", { $0.onJumpToTime?($0.nowMS - 10 * 60_000) }),
            ("-30m", { $0.onJumpToTime?($0.nowMS - 30 * 60_000) }),
            ("-1h", { $0.onJumpToTime?($0.nowMS - 3_600_000) }),
            ("-3h", { $0.onJumpToTime?($0.nowMS - 3 * 3_600_000) }),
            ("Start of day", { $0.jumpStartOfDay() }),
            ("Live now", { $0.onJumpToTime?($0.nowMS) }),
        ]
        for (title, handler) in quickDefs {
            let pill = TimeActionPill(title: title)
            let action: () -> Void = { [weak self] in
                guard let self else { return }
                handler(self)
            }
            pill.onClick = action
            quickJumpPills.append((title, action, pill))
            jumpContainer.addSubview(pill)
        }

        boundsHint.lineBreakMode = .byTruncatingMiddle
        jumpSubmitBtn.onClick = { [weak self] in self?.commitJump() }

        for v: NSView in [
            jumpCalendar, exactTimeLabel, exactTimeWell, exactTimeField, boundsHint, jumpSubmitBtn,
        ] {
            jumpContainer.addSubview(v)
        }
    }

    // MARK: Public API

    func configure(
        mode: HUDTimePanelMode, activeRange: TimeRangeFilter, activeBounds: ClosedRange<Int64>?,
        playheadMS: Int64, nowMS: Int64, archiveBounds: ClosedRange<Int64>?
    ) {
        self.nowMS = nowMS
        self.archiveBounds = archiveBounds
        setMode(mode)

        for row in quickRows {
            row.selected = row.filter == activeRange
        }

        let resolved = activeBounds ?? activeRange.resolvedBounds(nowMS: nowMS)
        draftEndMS = resolved?.upperBound ?? nowMS
        draftStartMS = resolved?.lowerBound ?? max(0, draftEndMS - 30 * 60_000)
        calendarTargetIsStart = true
        syncRangeFields()
        syncCalendarTargetUI()
        refreshRangeStats()

        draftJumpMS = playheadMS > 0 ? playheadMS : nowMS
        syncJumpFields()

        commandInput.stringValue = ""
        updateCommandHint()

        if let bounds = archiveBounds {
            let nowDate = Date(timeIntervalSince1970: Double(nowMS) / 1000)
            let lo = HUDTheme.stamp(bounds.lowerBound, now: nowDate)
            let hi = HUDTheme.stamp(bounds.upperBound, now: nowDate)
            boundsHint.stringValue = "Archive: \(lo) → \(hi)"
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
        updateCommandHint()
        needsLayout = true
    }

    func focusPrimaryControl() {
        window?.makeFirstResponder(commandInput)
    }

    func commitActiveMode() {
        // Commit any active field editor before reading values.
        let typedCmd = commandInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typedCmd.isEmpty, let cmd = TimeInputParser.parseCommand(typedCmd, nowMS: nowMS) {
            onCommand?(cmd)
            return
        }
        if mode == .range {
            commitAbsoluteRange()
        } else {
            commitJump()
        }
    }

    func applyTheme() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            topRule.layer?.backgroundColor = HUDTheme.hairline.cgColor
            colRule.layer?.backgroundColor = HUDTheme.hairline.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    // MARK: Draft sync & live stats

    private func syncRangeFields() {
        fromField.stringValue = TimeRangeFilter.formatISO(draftStartMS)
        toField.stringValue = TimeRangeFilter.formatISO(draftEndMS)
        rangeCalendar.dateValue = Date(
            timeIntervalSince1970: Double(calendarTargetIsStart ? draftStartMS : draftEndMS) / 1000)
    }

    private func syncCalendarTargetUI() {
        fromCalBtn.selected = calendarTargetIsStart
        rangeCalTargetLabel.stringValue = calendarTargetIsStart ? "Calendar sets: From" : "Calendar sets: To"
        rangeCalendar.dateValue = Date(
            timeIntervalSince1970: Double(calendarTargetIsStart ? draftStartMS : draftEndMS) / 1000)
    }

    private func syncJumpFields() {
        let date = Date(timeIntervalSince1970: Double(draftJumpMS) / 1000)
        jumpCalendar.dateValue = date
        exactTimeField.stringValue = HUDTheme.time(draftJumpMS)
    }

    private func refreshRangeStats() {
        let lo = min(draftStartMS, draftEndMS)
        let hi = max(draftStartMS, draftEndMS)
        let dur = TimeRangeFilter.formatDuration(hi - lo)
        rangeStatsLabel.textColor = HUDTheme.accent
        rangeStatsLabel.stringValue = "Duration: \(dur)"
        summaryTask?.cancel()
        guard let onFetchSummary else { return }
        summaryTask = Task { [weak self] in
            let summary = await onFetchSummary(lo...hi)
            guard let self, !Task.isCancelled,
                min(self.draftStartMS, self.draftEndMS) == lo,
                max(self.draftStartMS, self.draftEndMS) == hi
            else { return }
            var parts = [dur, "\(summary.frameCount) frames", "\(summary.segmentCount) clips"]
            if summary.meetingCount > 0 { parts.append("\(summary.meetingCount) calls") }
            self.rangeStatsLabel.textColor = summary.frameCount > 0 ? HUDTheme.accent : HUDTheme.warning
            self.rangeStatsLabel.stringValue = parts.joined(separator: " · ")
        }
    }

    private func applyDraftSpan(seconds: Int64?) {
        let anchorEnd = draftEndMS > 0 ? draftEndMS : nowMS
        if let seconds {
            draftEndMS = anchorEnd
            draftStartMS = anchorEnd - seconds * 1000
        } else {
            let cal = Calendar.autoupdatingCurrent
            let dayStart = cal.startOfDay(for: Date(timeIntervalSince1970: Double(anchorEnd) / 1000))
            draftStartMS = Int64((dayStart.timeIntervalSince1970 * 1000).rounded())
            if let nextDay = cal.date(byAdding: .day, value: 1, to: dayStart) {
                draftEndMS = min(nowMS, Int64((nextDay.timeIntervalSince1970 * 1000).rounded()) - 1)
            }
        }
        for item in spanPills {
            item.view.selected = item.seconds == seconds
        }
        syncRangeFields()
        refreshRangeStats()
    }

    @objc private func rangeCalendarChanged() {
        let pickedDay = Calendar.autoupdatingCurrent.dateComponents(
            [.year, .month, .day], from: rangeCalendar.dateValue)
        let baseMS = calendarTargetIsStart ? draftStartMS : draftEndMS
        let baseClock = Calendar.autoupdatingCurrent.dateComponents(
            [.hour, .minute, .second], from: Date(timeIntervalSince1970: Double(baseMS) / 1000))
        var merged = DateComponents()
        merged.year = pickedDay.year
        merged.month = pickedDay.month
        merged.day = pickedDay.day
        merged.hour = baseClock.hour
        merged.minute = baseClock.minute
        merged.second = baseClock.second
        guard let date = Calendar.autoupdatingCurrent.date(from: merged) else { return }
        let ms = min(nowMS, Int64((date.timeIntervalSince1970 * 1000).rounded()))
        if calendarTargetIsStart {
            draftStartMS = ms
            if draftStartMS > draftEndMS { draftEndMS = min(nowMS, draftStartMS + 30 * 60_000) }
        } else {
            draftEndMS = ms
            if draftEndMS < draftStartMS { draftStartMS = draftEndMS - 30 * 60_000 }
        }
        syncRangeFields()
        refreshRangeStats()
    }

    @objc private func jumpCalendarChanged() {
        let pickedDay = Calendar.autoupdatingCurrent.dateComponents(
            [.year, .month, .day], from: jumpCalendar.dateValue)
        let baseClock = Calendar.autoupdatingCurrent.dateComponents(
            [.hour, .minute, .second], from: Date(timeIntervalSince1970: Double(draftJumpMS) / 1000))
        var merged = DateComponents()
        merged.year = pickedDay.year
        merged.month = pickedDay.month
        merged.day = pickedDay.day
        merged.hour = baseClock.hour
        merged.minute = baseClock.minute
        merged.second = baseClock.second
        guard let date = Calendar.autoupdatingCurrent.date(from: merged) else { return }
        draftJumpMS = min(nowMS, Int64((date.timeIntervalSince1970 * 1000).rounded()))
        exactTimeField.stringValue = HUDTheme.time(draftJumpMS)
    }

    private func jumpStartOfDay() {
        let nowDate = Date(timeIntervalSince1970: Double(nowMS) / 1000)
        let start = Calendar.autoupdatingCurrent.startOfDay(for: nowDate)
        onJumpToTime?(Int64((start.timeIntervalSince1970 * 1000).rounded()))
    }

    private func commitAbsoluteRange() {
        func endpoint(_ text: String, draft: Int64) -> Int64? {
            // Preserve the original instant even during a repeated local hour.
            if text == TimeRangeFilter.formatISO(draft) { return draft }
            return TimeInputParser.parse(text, nowMS: nowMS)
        }
        guard let start = endpoint(fromField.stringValue, draft: draftStartMS),
            let end = endpoint(toField.stringValue, draft: draftEndMS)
        else {
            summaryTask?.cancel()
            rangeStatsLabel.textColor = HUDTheme.warning
            rangeStatsLabel.stringValue = "Check both timestamps before applying."
            return
        }
        let lo = min(nowMS, min(start, end))
        let hi = min(nowMS, max(start, end))
        onSelectRange?(.custom(startMS: lo, endMS: hi))
    }

    private func commitJump() {
        let typed = exactTimeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty, let clockParsed = parseExactClockOnJumpDay(typed) {
            draftJumpMS = clockParsed
        }
        onJumpToTime?(draftJumpMS)
    }

    private func parseExactClockOnJumpDay(_ text: String) -> Int64? {
        let cal = Calendar.autoupdatingCurrent
        let dayComps = cal.dateComponents([.year, .month, .day], from: jumpCalendar.dateValue)
        let formatter = DateFormatter()
        formatter.calendar = cal
        formatter.timeZone = cal.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["HH:mm:ss", "HH:mm", "H:mm:ss", "H:mm", "h:mm:ssa", "h:mma", "h:mm a"] {
            formatter.dateFormat = fmt
            if let t = formatter.date(from: text) {
                let tc = cal.dateComponents([.hour, .minute, .second], from: t)
                var merged = dayComps
                merged.hour = tc.hour
                merged.minute = tc.minute
                merged.second = tc.second ?? 0
                if let d = cal.date(from: merged) {
                    return Int64((d.timeIntervalSince1970 * 1000).rounded())
                }
            }
        }
        return TimeInputParser.parse(text, nowMS: nowMS)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let sender = notification.object as? NSTextField else { return }
        if sender === commandInput {
            updateCommandHint()
            return
        }
        if sender === fromField {
            if let ms = TimeInputParser.parse(fromField.stringValue, nowMS: nowMS) {
                draftStartMS = ms
                if calendarTargetIsStart {
                    rangeCalendar.dateValue = Date(timeIntervalSince1970: Double(ms) / 1000)
                }
                refreshRangeStats()
            } else {
                rangeStatsLabel.textColor = HUDTheme.warning
                rangeStatsLabel.stringValue = "Invalid From timestamp (use YYYY-MM-DD HH:mm:ss)"
            }
            return
        }
        if sender === toField {
            if let ms = TimeInputParser.parse(toField.stringValue, nowMS: nowMS) {
                draftEndMS = ms
                if !calendarTargetIsStart {
                    rangeCalendar.dateValue = Date(timeIntervalSince1970: Double(ms) / 1000)
                }
                refreshRangeStats()
            } else {
                rangeStatsLabel.textColor = HUDTheme.warning
                rangeStatsLabel.stringValue = "Invalid To timestamp (use YYYY-MM-DD HH:mm:ss)"
            }
            return
        }
        if sender === exactTimeField {
            if let ms = parseExactClockOnJumpDay(exactTimeField.stringValue) {
                draftJumpMS = ms
            }
        }
    }

    private func updateCommandHint() {
        let typed = commandInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let nowDate = Date(timeIntervalSince1970: Double(nowMS) / 1000)
        guard !typed.isEmpty else {
            commandHint.textColor = HUDTheme.tertiaryText
            commandHint.stringValue =
                "Type a duration (30m), range (14:00 - 14:30), or instant (14:22) · Shift+drag timeline"
            return
        }
        guard let cmd = TimeInputParser.parseCommand(typed, nowMS: nowMS) else {
            commandHint.textColor = HUDTheme.warning
            commandHint.stringValue = "Unrecognized — try 30m, 14:00 - 14:30, now-1h to now, or 14:22"
            return
        }
        switch cmd {
        case .range(.any):
            commandHint.textColor = HUDTheme.accent
            commandHint.stringValue = "↩ Reset filter to All time"
        case .range(let filter):
            if let b = filter.resolvedBounds(nowMS: nowMS) {
                let lo = HUDTheme.stamp(b.lowerBound, now: nowDate)
                let hi = HUDTheme.stamp(b.upperBound, now: nowDate)
                let dur = TimeRangeFilter.formatDuration(b.upperBound - b.lowerBound)
                commandHint.textColor = HUDTheme.accent
                commandHint.stringValue = "↩ Filter range: \(lo) → \(hi) (\(dur))"
            }
        case .instant(let ms):
            commandHint.textColor = HUDTheme.success
            commandHint.stringValue = "↩ Jump to instant: \(HUDTheme.stamp(ms, now: nowDate))"
        }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let pad: CGFloat = 12

        // Universal top command bar
        closeBtn.frame = CGRect(x: w - pad - 24, y: 12, width: 24, height: 24)
        let wellW = closeBtn.frame.minX - pad - 8
        commandWell.frame = CGRect(x: pad, y: 10, width: wellW, height: 28)
        commandIcon.frame = CGRect(x: pad + 9, y: 17, width: 14, height: 14)
        commandInput.frame = CGRect(x: pad + 29, y: 16, width: wellW - 36, height: 17)
        commandHint.frame = CGRect(x: pad + 2, y: 42, width: w - 2 * pad - 4, height: 14)
        topRule.frame = CGRect(x: 0, y: 61, width: w, height: 1)

        // Two-column split below top bar
        let bodyY: CGFloat = 62
        let bodyH = max(0, h - bodyY)
        let leftW = Self.leftColWidth
        colRule.frame = CGRect(x: leftW, y: bodyY, width: 1, height: bodyH)

        // Left column: Quick ranges
        quickHeader.frame = CGRect(x: pad, y: bodyY + 10, width: leftW - 2 * pad, height: 13)
        let rowH: CGFloat = 24
        let rowGap: CGFloat = 2
        for (i, row) in quickRows.enumerated() {
            row.frame = CGRect(
                x: 8, y: bodyY + 28 + CGFloat(i) * (rowH + rowGap), width: leftW - 16, height: rowH)
        }

        // Right column
        let rightX = leftW + 1
        let rightW = max(0, w - rightX)
        let chipsW = modeChips.fittingWidth
        modeChips.frame = CGRect(x: rightX + pad, y: bodyY + 9, width: chipsW, height: 24)

        let paneY = bodyY + 40
        let paneRect = CGRect(x: rightX, y: paneY, width: rightW, height: max(0, h - paneY))
        rangeContainer.frame = paneRect
        jumpContainer.frame = paneRect

        layoutRangeColumn(width: rightW, pad: pad)
        layoutJumpColumn(width: rightW, pad: pad)
    }

    private func layoutRangeColumn(width w: CGFloat, pad: CGFloat) {
        let innerW = w - 2 * pad

        fromLabel.frame = CGRect(x: pad, y: 2, width: 120, height: 13)
        fromCalBtn.frame = CGRect(x: w - pad - 38, y: 17, width: 38, height: 26)
        fromWell.frame = CGRect(x: pad, y: 17, width: fromCalBtn.frame.minX - pad - 6, height: 26)
        fromField.frame = CGRect(x: pad + 8, y: 22, width: fromWell.frame.width - 16, height: 16)

        toLabel.frame = CGRect(x: pad, y: 49, width: 120, height: 13)
        toNowBtn.frame = CGRect(x: w - pad - 38, y: 64, width: 38, height: 26)
        toWell.frame = CGRect(x: pad, y: 64, width: toNowBtn.frame.minX - pad - 6, height: 26)
        toField.frame = CGRect(x: pad + 8, y: 69, width: toWell.frame.width - 16, height: 16)

        // Visual calendar + quick duration spans beside it
        let midTop: CGFloat = 98
        rangeCalendar.sizeToFit()
        let calW = min(142, rangeCalendar.frame.width > 0 ? rangeCalendar.frame.width : 139)
        let calH = min(146, rangeCalendar.frame.height > 0 ? rangeCalendar.frame.height : 144)
        rangeCalendar.frame = CGRect(x: pad, y: midTop, width: calW, height: calH)

        let sideX = pad + calW + 12
        let sideW = max(110, w - pad - sideX)
        rangeCalTargetLabel.frame = CGRect(x: sideX, y: midTop + 2, width: sideW, height: 14)

        let gap: CGFloat = 6
        let colW = ((sideW - gap) / 2).rounded(.down)
        for (i, item) in spanPills.enumerated() {
            let col = i % 2
            let row = i / 2
            let isLastFull = (i == spanPills.count - 1) && (spanPills.count % 2 == 1)
            let pillW = isLastFull ? sideW : colW
            item.view.frame = CGRect(
                x: sideX + (isLastFull ? 0 : CGFloat(col) * (colW + gap)),
                y: midTop + 22 + CGFloat(row) * (26 + gap),
                width: pillW, height: 26)
        }

        let statsY = midTop + calH + 10
        rangeStatsLabel.frame = CGRect(x: pad, y: statsY, width: innerW, height: 15)

        let btnY = statsY + 24
        resetRangeBtn.frame = CGRect(x: pad, y: btnY, width: 82, height: 28)
        applyRangeBtn.frame = CGRect(x: pad + 90, y: btnY, width: innerW - 90, height: 28)
    }

    private func layoutJumpColumn(width w: CGFloat, pad: CGFloat) {
        let innerW = w - 2 * pad
        jumpCalendar.sizeToFit()
        let calW = min(142, jumpCalendar.frame.width > 0 ? jumpCalendar.frame.width : 139)
        let calH = min(148, jumpCalendar.frame.height > 0 ? jumpCalendar.frame.height : 146)
        jumpCalendar.frame = CGRect(x: pad, y: 6, width: calW, height: calH)

        let rightX = pad + calW + 12
        let rightW = max(120, w - pad - rightX)
        exactTimeLabel.frame = CGRect(x: rightX, y: 6, width: rightW, height: 13)
        exactTimeWell.frame = CGRect(x: rightX, y: 22, width: rightW, height: 28)
        exactTimeField.frame = CGRect(x: rightX + 9, y: 28, width: rightW - 18, height: 16)

        let gap: CGFloat = 5
        let nW = ((rightW - CGFloat(nudgePills.count - 1) * gap) / CGFloat(nudgePills.count)).rounded(.down)
        for (i, item) in nudgePills.enumerated() {
            item.view.frame = CGRect(x: rightX + CGFloat(i) * (nW + gap), y: 56, width: nW, height: 22)
        }

        let qW = ((rightW - gap) / 2).rounded(.down)
        for (i, item) in quickJumpPills.enumerated() {
            let col = i % 2
            let row = i / 2
            item.view.frame = CGRect(
                x: rightX + CGFloat(col) * (qW + gap),
                y: 86 + CGFloat(row) * (24 + gap),
                width: qW, height: 24)
        }

        let boundsY = max(calH + 18, 178)
        boundsHint.frame = CGRect(x: pad, y: boundsY, width: innerW, height: 14)

        let submitY = boundsY + 26
        jumpSubmitBtn.frame = CGRect(x: pad, y: submitY, width: innerW, height: 28)
    }
}
