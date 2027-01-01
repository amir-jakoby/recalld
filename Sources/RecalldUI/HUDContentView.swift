import AppKit
import RecalldCore
import RecalldMedia

/// One entry in the left rail table: either a date section header ("Today · Thu 24 Dec") or an
/// index into `model.results`.
private enum RailRow {
    case section(title: String, detail: String)
    case item(resultIndex: Int)
}

private final class ResultRowView: NSTableRowView {
    var isSectionHeader = false
    override var isSelected: Bool { didSet { if isSelected != oldValue { needsDisplay = true } } }
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func drawBackground(in dirtyRect: NSRect) {
        guard !isSectionHeader, isSelected || hovering, let context = NSGraphicsContext.current?.cgContext else {
            return
        }
        let card = bounds.insetBy(dx: 8, dy: 1)
        if !isSelected {
            context.addPath(HUDTheme.squircle(card, 7))
            context.setFillColor(HUDTheme.rowHover.cgColor)
            context.fillPath()
            return
        }
        context.addPath(HUDTheme.squircle(card, 7))
        context.setFillColor(HUDTheme.rowSelected.cgColor)
        context.fillPath()
        let bar = CGRect(x: card.minX + 1, y: card.minY + 9, width: 2.5, height: max(8, card.height - 18))
        context.addPath(HUDTheme.squircle(bar, 1.25))
        context.setFillColor(HUDTheme.accent.cgColor)
        context.fillPath()
    }
}

/// Clean date section header ("Today" on left, "Thu 24 Dec" on right).
private final class RailSectionCellView: NSView {
    private let title = hudLabel(11, .semibold, color: HUDTheme.secondaryText)
    private let detail = hudLabel(10.5, .regular, color: HUDTheme.tertiaryText, digits: true)

    override init(frame: NSRect) {
        super.init(frame: frame)
        detail.alignment = .right
        addSubview(title)
        addSubview(detail)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    func configure(title text: String, detail dateText: String) {
        title.stringValue = text
        detail.stringValue = dateText
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let rightW = detail.textWidth
        title.frame = CGRect(x: 16, y: 11, width: max(0, bounds.width - rightW - 36), height: 14)
        detail.frame = CGRect(x: bounds.width - rightW - 16, y: 11, width: rightW, height: 14)
    }
}

/// Restrained monochrome rail cell: SF Symbol app icon, real title, right-aligned
/// tabular duration/time, and quiet metadata or search match snippet. Zero red dots, zero pill clutter.
private final class ResultCellView: NSView {
    private let icon = NSImageView()
    private let title = hudLabel(12.5, .medium, color: HUDTheme.primaryText)
    private let rightMeta = hudLabel(11, .regular, color: HUDTheme.secondaryText, digits: true)
    private let subtitle = hudLabel(11.5, .regular, color: HUDTheme.tertiaryText)

    override init(frame: NSRect) {
        super.init(frame: frame)
        rightMeta.alignment = .right
        icon.contentTintColor = HUDTheme.secondaryText
        for view in [icon, title, rightMeta, subtitle] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    func configure(_ result: HUDResult, isSearch: Bool) {
        var isMeeting = false
        if case .meeting = result.kind { isMeeting = true }
        let symbolName = HUDTheme.appSymbol(forBundle: result.bundleID, isMeeting: isMeeting)
        icon.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12.5, weight: .regular))

        let displayTitle: String
        if isMeeting {
            let t = result.title.trimmingCharacters(in: .whitespacesAndNewlines)
            displayTitle = t.isEmpty ? "\(result.appName) Call" : HUDTheme.isolate(t)
        } else {
            let t = result.title.trimmingCharacters(in: .whitespacesAndNewlines)
            displayTitle = t.isEmpty ? HUDTheme.isolate(result.appName) : HUDTheme.isolate(t)
        }
        title.stringValue = displayTitle

        if let dur = result.durationMS, dur > 0, !isSearch {
            rightMeta.stringValue = HUDTheme.duration(dur)
        } else {
            rightMeta.stringValue = HUDTheme.shortTime(result.timeMS)
        }

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.baseWritingDirection = .natural
        style.alignment = .natural

        if isSearch && !result.snippet.isEmpty {
            let text = NSMutableAttributedString(
                string: result.snippet,
                attributes: [
                    .font: HUDTheme.font(11.5),
                    .foregroundColor: HUDTheme.secondaryText,
                    .paragraphStyle: style,
                ])
            for range in result.emphasis where range.upperBound <= text.length {
                text.addAttributes(
                    [.font: HUDTheme.font(11.5, .semibold), .foregroundColor: HUDTheme.match],
                    range: NSRange(location: range.lowerBound, length: range.count))
            }
            subtitle.attributedStringValue = text
        } else {
            var parts = [HUDTheme.shortTime(result.timeMS)]
            if isMeeting {
                if result.participantCount > 0 {
                    parts.append("\(result.participantCount + 1) people")
                } else if !result.appName.isEmpty && result.appName != "Meeting" {
                    parts.append(result.appName)
                }
            } else if !result.appName.isEmpty {
                parts.append(result.appName)
            }
            subtitle.attributedStringValue = NSAttributedString(
                string: parts.joined(separator: " · "),
                attributes: [
                    .font: HUDTheme.digits(11),
                    .foregroundColor: HUDTheme.tertiaryText,
                    .paragraphStyle: style,
                ])
        }

        setAccessibilityLabel("\(displayTitle), \(subtitle.stringValue)")
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let metaW = min(76, rightMeta.textWidth + 2)
        icon.frame = CGRect(x: 16, y: 10, width: 16, height: 16)
        let left: CGFloat = 39
        title.frame = CGRect(x: left, y: 8, width: max(0, w - left - metaW - 22), height: 17)
        rightMeta.frame = CGRect(x: w - metaW - 16, y: 9, width: metaW, height: 15)
        subtitle.frame = CGRect(x: left, y: 27, width: max(0, w - left - 18), height: 15)
    }
}

/// The ⌘K list. Drawn inside the panel, so the panel stays key and Esc closes only the list.
private final class ActionListView: NSView {
    static let rowHeight: CGFloat = 34
    private static let margin: CGFloat = 6
    var onPick: ((HUDAction) -> Void)?
    var items: [HUDActionItem] = [] { didSet { needsDisplay = true } }
    var selected = 0 { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var preferredSize: CGSize {
        CGSize(width: 320, height: CGFloat(items.count) * Self.rowHeight + 2 * Self.margin)
    }

    private static func symbol(_ action: HUDAction) -> String {
        switch action {
        case .copyAX: "text.cursor"
        case .copyOCR: "text.viewfinder"
        case .copyImage: "photo"
        case .open: "arrow.up.forward.square"
        case .timeline: "arrow.left.and.right"
        case .exportClip: "square.and.arrow.up"
        case .selectMeetingRange: "waveform"
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        for (index, item) in items.enumerated() {
            let row = CGRect(
                x: Self.margin, y: Self.margin + CGFloat(index) * Self.rowHeight,
                width: bounds.width - 2 * Self.margin, height: Self.rowHeight)
            let active = index == selected && item.enabled
            if active { HUDTheme.drawSurface(row, radius: 7, fill: HUDTheme.accentWash, lit: false, in: context) }
            let color = item.enabled ? HUDTheme.primaryText : HUDTheme.tertiaryText
            let tint = active ? HUDTheme.accent : (item.enabled ? HUDTheme.secondaryText : HUDTheme.tertiaryText)
            if let icon = NSImage(systemSymbolName: Self.symbol(item.action), accessibilityDescription: nil)?
                .withSymbolConfiguration(
                    .init(pointSize: 13, weight: .medium).applying(.init(paletteColors: [tint])))
            {
                icon.draw(
                    in: CGRect(
                        x: (row.minX + 20 - icon.size.width / 2).rounded(),
                        y: (row.midY - icon.size.height / 2).rounded(), width: icon.size.width,
                        height: icon.size.height), from: .zero, operation: .sourceOver, fraction: 1,
                    respectFlipped: true, hints: nil)
            }
            let title = NSAttributedString(
                string: item.title, attributes: [.font: HUDTheme.font(13), .foregroundColor: color])
            title.draw(at: CGPoint(x: row.minX + 38, y: (row.midY - title.size().height / 2).rounded()))
            if active {
                let width = max(KeycapBar.capHeight, KeycapBar.capWidth("↩"))
                KeycapBar.drawCap(
                    "↩",
                    in: CGRect(
                        x: row.maxX - width - 8, y: row.midY - KeycapBar.capHeight / 2, width: width,
                        height: KeycapBar.capHeight), context: context)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let y = convert(event.locationInWindow, from: nil).y - Self.margin
        guard y >= 0 else { return }
        let index = Int(y / Self.rowHeight)
        guard items.indices.contains(index), items[index].enabled else { return }
        onPick?(items[index].action)
    }
}

/// What the skimmer hovers over: a small picture when one is stored, the time, the app and the
/// window title.
private final class SkimCardView: NSView {
    private static let picture = CGSize(width: 192, height: 120)
    private let image = CALayer()
    private let screen = FlippedView()
    private let time = hudLabel(11.5, .semibold, color: HUDTheme.primaryText, digits: true)
    private let place = hudLabel(11, color: HUDTheme.secondaryText)

    init() {
        super.init(frame: .zero)
        screen.wantsLayer = true
        image.contentsGravity = .resizeAspectFill
        image.masksToBounds = true
        image.cornerRadius = 6
        image.cornerCurve = .continuous
        image.borderWidth = 1
        image.borderColor = CGColor(gray: 0.5, alpha: 0.25)
        screen.layer?.addSublayer(image)
        for view in [screen, time, place] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ preview: SkimPreview) -> CGSize {
        time.stringValue = HUDTheme.stamp(preview.timeMS)
        let names = [preview.appName, preview.title].filter { !$0.isEmpty }.map(HUDTheme.isolate)
        place.stringValue = names.joined(separator: " — ")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        image.contents = preview.image
        image.opacity = preview.approximate ? 0.75 : 1
        image.frame = CGRect(origin: .zero, size: Self.picture)
        CATransaction.commit()
        screen.isHidden = preview.image == nil
        let labels = max(time.textWidth, names.isEmpty ? 0 : place.textWidth)
        let width = preview.image == nil ? min(260, max(84, labels + 24)) : Self.picture.width + 12
        var y: CGFloat = 8
        if preview.image != nil {
            screen.frame = CGRect(x: 6, y: 6, width: Self.picture.width, height: Self.picture.height)
            y = Self.picture.height + 13
        }
        time.frame = CGRect(x: 11, y: y, width: width - 22, height: 15)
        guard !names.isEmpty else { return CGSize(width: width, height: y + 23) }
        place.frame = CGRect(x: 11, y: y + 17, width: width - 22, height: 15)
        return CGSize(width: width, height: y + 40)
    }
}

/// Clickable pane caption bar above each screen in dual-window (`Both`) mode — clicking focuses
/// that window full-size cleanly.
final class PaneHeaderButton: NSView {
    var onClick: (() -> Void)?
    private let label = hudLabel(11, .medium, color: HUDTheme.secondaryText)
    private let icon = NSImageView()
    private var hovered = false { didSet { if hovered != oldValue { updateStyle() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        label.lineBreakMode = .byTruncatingMiddle
        icon.image = NSImage(
            systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: "Focus window"
        )?.withSymbolConfiguration(.init(pointSize: 9.5, weight: .medium))
        icon.contentTintColor = HUDTheme.tertiaryText
        addSubview(label)
        addSubview(icon)
        toolTip = "Click to focus this window"
        updateStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    var title: String {
        get { label.stringValue }
        set { label.stringValue = newValue }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(
            NSTrackingArea(
                rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        NSCursor.pointingHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        NSCursor.arrow.set()
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) { onClick?() }
    }

    override func layout() {
        super.layout()
        icon.frame = CGRect(x: bounds.width - 24, y: (bounds.height - 12) / 2, width: 12, height: 12)
        label.frame = CGRect(x: 12, y: (bounds.height - 15) / 2, width: max(0, icon.frame.minX - 18), height: 15)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStyle()
    }

    private func updateStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = hovered ? HUDTheme.rowHover.cgColor : NSColor.clear.cgColor
            label.textColor = hovered ? HUDTheme.primaryText : HUDTheme.secondaryText
            icon.contentTintColor = hovered ? HUDTheme.accent : HUDTheme.tertiaryText
        }
    }
}

/// Floating macOS-style Picture-in-Picture switcher shown when focusing one window (`My Screen`
/// or `Call Window`) while the other window is also available — click the preview to swap screens
/// or click `Both` to return to side-by-side view.
final class DualWindowPiPView: NSView {
    static let preferredSize = CGSize(width: 206, height: 132)
    var onSwap: (() -> Void)?
    var onShowBoth: (() -> Void)?

    private let headerLabel = hudLabel(10.5, .semibold, color: HUDTheme.primaryText)
    private let bothBtn = HUDButton(title: "Both", tip: "Show both windows side-by-side", look: .bare)
    private let thumbHost = FlippedView()
    private let thumbLayer = CALayer()
    private var hovered = false { didSet { if hovered != oldValue { updateStyle() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.42
        layer?.shadowRadius = 12
        layer?.shadowOffset = CGSize(width: 0, height: -4)

        headerLabel.lineBreakMode = .byTruncatingMiddle
        bothBtn.attributedTitle = NSAttributedString(
            string: "Both", attributes: [.font: HUDTheme.font(10.5, .semibold), .foregroundColor: HUDTheme.accent])
        bothBtn.onClick = { [weak self] in self?.onShowBoth?() }

        thumbHost.wantsLayer = true
        thumbHost.layer?.cornerRadius = 6
        thumbHost.layer?.cornerCurve = .continuous
        thumbHost.layer?.masksToBounds = true
        thumbLayer.contentsGravity = .resizeAspectFill
        thumbHost.layer?.addSublayer(thumbLayer)

        addSubview(headerLabel)
        addSubview(bothBtn)
        addSubview(thumbHost)
        toolTip = "Click to switch to this window"
        setAccessibilityIdentifier("recalld.hud.pip-switcher")
        updateStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    func update(image: CGImage?, label: String) {
        headerLabel.stringValue = label
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumbLayer.contents = image
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(
            NSTrackingArea(
                rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        NSCursor.pointingHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        NSCursor.arrow.set()
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt), !bothBtn.frame.contains(pt) {
            onSwap?()
        }
    }

    override func layout() {
        super.layout()
        bothBtn.frame = CGRect(x: bounds.width - 42, y: 4, width: 36, height: 18)
        headerLabel.frame = CGRect(x: 9, y: 6, width: max(0, bothBtn.frame.minX - 13), height: 14)
        thumbHost.frame = CGRect(x: 6, y: 24, width: bounds.width - 12, height: bounds.height - 30)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumbLayer.frame = thumbHost.bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStyle()
    }

    private func updateStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = HUDTheme.elevated.cgColor
            layer?.borderColor = (hovered ? HUDTheme.accent : HUDTheme.hairline).cgColor
            thumbHost.layer?.backgroundColor = HUDTheme.canvas.cgColor
        }
    }
}

/// Everything inside the HUD panel — calibrated industrial graphite shell with
/// `Visual Moments` and `On-Screen Indexed OCR`. Partitioned cleanly by 1px optical hairlines with
/// zero nested double boxes and zero bottom shortcut legend clutter.
final class HUDContentView: NSView, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    static let listWidth: CGFloat = 276
    private static let topBarHeight: CGFloat = 46
    private static let railFooterHeight: CGFloat = 38
    private static let screenHeaderHeight: CGFloat = 38
    private static let fullScreenBarHeight: CGFloat = 38

    var onFullScreenChange: ((Bool) -> Void)?
    let model: HUDViewModel
    let field = NSTextField()
    let frameView = HistoricalFrameView(frame: .zero)
    let companionFrameView = HistoricalFrameView(frame: .zero)
    let timeline = TimelineScrubView(frame: .zero)
    let player = MeetingPlayerView(frame: .zero)
    let meetingBar = MeetingBarView(frame: .zero)
    let inspector = StageInspectorView(frame: .zero)
    let shell = GlassCard(radius: 16, wash: HUDTheme.shellWash, solid: HUDTheme.shellSolid)

    // Hairline structural dividers (zero nested boxes)
    private let topBarBg = FlippedView()
    private let railBg = FlippedView()
    private let workspaceBg = FlippedView()
    private let topBarRule = NSView()
    private let railRule = NSView()
    private let railFooterRule = NSView()
    private let splitRule = NSView()
    private let stageRule = NSView()
    private let companionRule = NSView()
    private let screenHeaderRule = NSView()
    private let timelineRule = NSView()

    // Top command bar controls
    private let sidebarToggle = HUDButton(
        symbol: "sidebar.left", tip: "Toggle sidebar (⌘\\)", look: .bare, pointSize: 13)
    private let lens = NSImageView()
    private let clear = HUDButton(symbol: "xmark.circle.fill", tip: "Clear search", look: .bare, pointSize: 13)
    private let actionsBtn = HUDButton(title: "⌘K", tip: "Actions (⌘K)", look: .bare)
    private let fullScreenBtn = HUDButton(
        symbol: "arrow.up.left.and.arrow.down.right", tip: "Full screen (⌘⇧F)", look: .bare, pointSize: 12)
    private let modeChips = ChipGroup(
        titles: SearchMode.allCases.map(\.title), label: "Search mode", height: 26, padding: 9)
    let timeFilterBtn = TimeFilterButton()
    private let sourceChips = ChipGroup(
        titles: SourceFilter.allCases.map(\.title), label: "Source", height: 26, padding: 10)
    private let languageChips = ChipGroup(
        titles: LanguageFilter.allCases.map(\.title), label: "Language", height: 26, padding: 8)

    // Left rail
    let railRangeBanner = RailRangeBannerView()
    private let table = NSTableView()
    private let listScroll = NSScrollView()
    private let empty = hudLabel(12, color: HUDTheme.secondaryText)
    private let emptyIcon = NSImageView()
    private let shortClipsLabel = hudLabel(11, .regular, color: HUDTheme.secondaryText)
    private let shortClipsCount = hudLabel(11, .medium, color: HUDTheme.tertiaryText, digits: true)
    private let shortClipsToggle = NSSwitch()
    private var railRows: [RailRow] = []

    // Screen-mode header (also used as minimal top bar in Full-Screen Inspect Mode)
    private let screenHeaderIcon = NSImageView()
    private let screenHeaderTitle = hudLabel(13, .medium, color: HUDTheme.primaryText)
    private let screenHeaderTime = TimeStampButton()
    private let screenPlayBtn = HUDButton(
        symbol: "play.fill", tip: "Play/pause captured timeline", look: .quiet, pointSize: 11)
    private let screenRateBtn = HUDButton(title: "1×", tip: "Playback speed (1× / 2× / 4×)", look: .bare)
    private let zoomOutBtn = HUDButton(
        symbol: "minus.magnifyingglass", tip: "Zoom out image (⌘-)", look: .bare, pointSize: 11.5)
    private let zoomResetBtn = HUDButton(title: "100%", tip: "Reset image zoom (⌘0)", look: .bare)
    private let zoomInBtn = HUDButton(
        symbol: "plus.magnifyingglass", tip: "Zoom in image (⌘+)", look: .bare, pointSize: 11.5)
    private let screenTextBtn = HUDButton(
        title: "Select text", tip: "Toggle selectable English & Hebrew text drawer", look: .bare)
    private let screenCopyBtn = HUDButton(title: "Copy text", tip: "Copy indexed text from this frame", look: .bare)
    private let screenVisualSourceChips = ChipGroup(
        titles: HUDMeetingVisualSource.allCases.map(\.title), label: "Window view", height: 22, padding: 8)
    private let exitFullScreenBtn = HUDButton(
        symbol: "arrow.down.right.and.arrow.up.left", tip: "Exit full screen (Esc)", look: .quiet, pointSize: 11.5)
    private let primaryPaneHeader = PaneHeaderButton()
    private let companionPaneHeader = PaneHeaderButton()
    let pipSwitcher = DualWindowPiPView()

    // Floating status toast + ⌘K actions + Time range / Go to Time card + timeline hover skimmer
    private let toastPill = PillView(size: 10.5, lamp: true)
    private let actionList = ActionListView()
    private let palette = GlassCard(radius: 12, wash: HUDTheme.floating, solid: HUDTheme.elevated, interactive: true)
    private let timePanelBackdrop = DismissBackdropView()
    let timePanelView = TimeNavigationView()
    private let timePanelCard = GlassCard(
        radius: 12, wash: HUDTheme.floating, solid: HUDTheme.elevated, interactive: false)
    private let skimCard = SkimCardView()
    private let skimmer = GlassCard(radius: 10, wash: HUDTheme.floating, solid: HUDTheme.elevated)

    init(model: HUDViewModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true

        for bg in [topBarBg, railBg, workspaceBg] { bg.wantsLayer = true }
        for rule in [
            topBarRule, railRule, railFooterRule, splitRule, stageRule, companionRule, screenHeaderRule, timelineRule,
        ] {
            rule.wantsLayer = true
        }

        lens.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13.5, weight: .regular))
        lens.contentTintColor = HUDTheme.tertiaryText
        emptyIcon.contentTintColor = HUDTheme.tertiaryText
        screenHeaderIcon.contentTintColor = HUDTheme.secondaryText

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = HUDTheme.font(14.5, .regular)
        field.textColor = HUDTheme.primaryText
        field.placeholderAttributedString = NSAttributedString(
            string: "Search everything you have seen and heard",
            attributes: [.font: HUDTheme.font(14.5, .regular), .foregroundColor: HUDTheme.tertiaryText])
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        field.setAccessibilityLabel("Search")

        actionsBtn.attributedTitle = NSAttributedString(
            string: "⌘K", attributes: [.font: HUDTheme.mono(10.5, .medium), .foregroundColor: HUDTheme.tertiaryText])

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("result"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.style = .plain
        table.selectionHighlightStyle = .none
        table.refusesFirstResponder = true
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        table.setAccessibilityLabel("Results")

        listScroll.documentView = table
        listScroll.drawsBackground = false
        listScroll.hasVerticalScroller = true
        listScroll.scrollerStyle = .overlay
        listScroll.automaticallyAdjustsContentInsets = false

        empty.alignment = .center
        shortClipsLabel.stringValue = "Hide clips under 30s"
        shortClipsToggle.controlSize = .mini
        shortClipsToggle.refusesFirstResponder = true
        shortClipsToggle.target = self
        shortClipsToggle.action = #selector(shortClipsToggled)
        shortClipsToggle.setAccessibilityLabel("Hide clips under 30 seconds")

        screenHeaderTitle.lineBreakMode = .byTruncatingMiddle
        screenHeaderTime.setAccessibilityIdentifier("recalld.hud.jump-time")
        timeFilterBtn.setAccessibilityIdentifier("recalld.hud.time-filter")
        screenPlayBtn.contentTintColor = HUDTheme.primaryText
        screenPlayBtn.setAccessibilityIdentifier("recalld.hud.screen-play")
        screenRateBtn.attributedTitle = NSAttributedString(
            string: "1×", attributes: [.font: HUDTheme.digits(11, .medium), .foregroundColor: HUDTheme.secondaryText])
        zoomOutBtn.contentTintColor = HUDTheme.secondaryText
        zoomInBtn.contentTintColor = HUDTheme.secondaryText
        zoomResetBtn.isHidden = true
        screenTextBtn.image = NSImage(systemSymbolName: "text.cursor", accessibilityDescription: "Select text")?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .medium))
        screenTextBtn.imagePosition = .imageLeading
        screenTextBtn.contentTintColor = HUDTheme.secondaryText
        screenCopyBtn.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy text")?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .medium))
        screenCopyBtn.imagePosition = .imageLeading
        screenCopyBtn.contentTintColor = HUDTheme.secondaryText
        exitFullScreenBtn.isHidden = true
        exitFullScreenBtn.setAccessibilityIdentifier("recalld.hud.exit-fullscreen")
        fullScreenBtn.setAccessibilityIdentifier("recalld.hud.enter-fullscreen")

        frameView.stageInset = 12
        frameView.squareTop = true
        companionFrameView.stageInset = 10
        companionFrameView.squareTop = true
        companionFrameView.isHidden = true
        companionFrameView.setAccessibilityIdentifier("recalld.hud.companion-frame")
        companionRule.isHidden = true
        primaryPaneHeader.isHidden = true
        companionPaneHeader.isHidden = true
        pipSwitcher.isHidden = true
        screenVisualSourceChips.isHidden = true
        player.isHidden = true
        meetingBar.isHidden = true
        splitRule.isHidden = true
        toastPill.isHidden = true

        palette.stage.addSubview(actionList)
        palette.isHidden = true
        timePanelCard.stage.addSubview(timePanelView)
        timePanelBackdrop.isHidden = true
        timePanelCard.isHidden = true
        skimmer.stage.addSubview(skimCard)
        skimmer.isHidden = true

        addSubview(shell)
        let views: [NSView] = [
            topBarBg, railBg, workspaceBg,
            sidebarToggle, lens, field, clear, actionsBtn, fullScreenBtn,
            modeChips, timeFilterBtn, sourceChips, languageChips,
            railRangeBanner, listScroll, emptyIcon, empty, shortClipsLabel, shortClipsCount, shortClipsToggle,
            meetingBar, screenHeaderIcon, screenHeaderTitle, screenHeaderTime, screenVisualSourceChips,
            screenPlayBtn, screenRateBtn,
            zoomOutBtn, zoomResetBtn, zoomInBtn, screenTextBtn, screenCopyBtn, exitFullScreenBtn,
            frameView, companionFrameView, primaryPaneHeader, companionPaneHeader, inspector, player, timeline,
            topBarRule, railRule, railFooterRule, splitRule, stageRule, companionRule, screenHeaderRule, timelineRule,
            pipSwitcher, toastPill, skimmer, timePanelBackdrop, timePanelCard, palette,
        ]
        for view in views { shell.stage.addSubview(view) }

        wire()
        applyTheme()
        apply(.all)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    private func wire() {
        model.onChange = { [weak self] in self?.apply($0) }
        sidebarToggle.onClick = { [weak self] in self?.model.toggleSidebar() }
        actionsBtn.onClick = { [weak self] in self?.model.toggleActions() }
        fullScreenBtn.onClick = { [weak self] in self?.model.toggleFullScreen() }
        exitFullScreenBtn.onClick = { [weak self] in self?.model.setFullScreen(false) }
        screenPlayBtn.onClick = { [weak self] in self?.model.togglePlayback() }
        screenRateBtn.onClick = { [weak self] in
            guard let self else { return }
            if let playback = self.model.playback {
                let rates = MeetingPlaybackController.rates
                let next = rates[((rates.firstIndex(of: playback.rate) ?? 0) + 1) % rates.count]
                self.model.setRate(next)
            } else {
                self.model.cycleScreenPlaybackRate()
            }
        }
        zoomOutBtn.onClick = { [weak self] in self?.frameView.zoomBy(factor: 1.0 / 1.35) }
        zoomResetBtn.onClick = { [weak self] in self?.frameView.resetZoom() }
        zoomInBtn.onClick = { [weak self] in self?.frameView.zoomBy(factor: 1.35) }
        screenTextBtn.onClick = { [weak self] in self?.model.toggleTextInspector() }
        screenCopyBtn.onClick = { [weak self] in
            guard let self, !self.copyScreenSelection() else { return }
            self.model.copyFrameText()
        }
        screenVisualSourceChips.onSelect = { [weak self] idx in
            if HUDMeetingVisualSource.allCases.indices.contains(idx) {
                self?.model.setMeetingVisualSource(HUDMeetingVisualSource.allCases[idx])
            }
        }
        companionFrameView.onCopyLiveText = { [weak self] in self?.model.copyCustomText($0, label: "Copied selection") }
        companionFrameView.onLiveTextSelectionChange = { [weak self] selected in
            guard let self else { return }
            self.selectionChanged(in: self.companionFrameView, active: selected != nil)
        }
        companionFrameView.onCropImage = { [weak self] in self?.model.copyCroppedImage($0) }
        companionFrameView.onCropText = { [weak self] img, rect in
            self?.model.copyCroppedText(image: img, normalizedRect: rect)
        }
        modeChips.onSelect = { [weak self] in self?.model.setMode(SearchMode.allCases[$0]) }
        timeFilterBtn.onOpen = { [weak self] in self?.model.toggleTimePanel(.range) }
        timeFilterBtn.onClear = { [weak self] in self?.model.setTimeRange(.any) }
        timeFilterBtn.onStepBack = { [weak self] in self?.model.stepTimeRange(-1) }
        timeFilterBtn.onStepForward = { [weak self] in self?.model.stepTimeRange(1) }
        timeFilterBtn.onZoomOut = { [weak self] in self?.model.zoomOutTimeRange() }
        railRangeBanner.onEdit = { [weak self] in self?.model.openTimePanel(.range) }
        timeline.onEditTimeRange = railRangeBanner.onEdit
        railRangeBanner.onClear = { [weak self] in self?.model.setTimeRange(.any) }
        screenHeaderTime.onClick = { [weak self] in self?.model.toggleTimePanel(.jump) }
        timePanelBackdrop.onDismiss = { [weak self] in self?.model.closeTimePanel() }
        timePanelView.onModeChange = { [weak self] in self?.model.openTimePanel($0) }
        timePanelView.onSelectRange = { [weak self] in self?.model.setTimeRange($0) }
        timePanelView.onJumpToTime = { [weak self] in self?.model.jumpToSpecificTime($0) }
        timePanelView.onCommand = { [weak self] in self?.model.applyTimeCommand($0) }
        timePanelView.onFetchSummary = { [weak self] range in
            guard let self else { return TimeRangeSummary() }
            return await self.model.fetchRangeSummary(range)
        }
        timePanelView.onClose = { [weak self] in self?.model.closeTimePanel() }
        sourceChips.onSelect = { [weak self] in self?.model.setSource(SourceFilter.allCases[$0]) }
        languageChips.onSelect = { [weak self] in self?.model.setLanguage(LanguageFilter.allCases[$0]) }
        frameView.onLineClick = { [weak self] in self?.model.selectLine($0) }
        frameView.onLinesSelected = { [weak self] in self?.model.selectLines($0) }
        frameView.onClearSelection = { [weak self] in self?.model.clearLineSelection() }
        frameView.onDoubleClick = { [weak self] in self?.model.copyFrameText() }
        frameView.onSingleClick = { [weak self] in
            guard let self, self.model.showsDualWindows else { return }
            self.model.setMeetingVisualSource(.myScreen)
        }
        primaryPaneHeader.onClick = { [weak self] in
            self?.model.setMeetingVisualSource(.myScreen)
        }
        companionPaneHeader.onClick = { [weak self] in
            self?.model.setMeetingVisualSource(.callWindow)
        }
        companionFrameView.onSingleClick = { [weak self] in
            guard let self, self.model.showsDualWindows else { return }
            self.model.setMeetingVisualSource(.callWindow)
        }
        pipSwitcher.onSwap = { [weak self] in
            guard let self, let preview = self.model.otherPanePreview else { return }
            self.model.setMeetingVisualSource(preview.target)
        }
        pipSwitcher.onShowBoth = { [weak self] in
            self?.model.setMeetingVisualSource(.both)
        }
        frameView.onCopyLiveText = { [weak self] in self?.model.copyCustomText($0, label: "Copied selection") }
        let find: (String) -> Void = { [weak self] text in
            guard let self, self.model.findEverywhere(text) else { return }
            self.focusField()
        }
        frameView.onFindEverywhere = find
        companionFrameView.onFindEverywhere = find
        inspector.selectableTextView.onFindEverywhere = find
        frameView.onLiveTextSelectionChange = { [weak self] selected in
            guard let self else { return }
            self.selectionChanged(in: self.frameView, active: selected != nil)
        }
        inspector.onTextSelectionChange = { [weak self] active in
            guard let self else { return }
            self.selectionChanged(in: self.inspector, active: active)
        }
        frameView.onZoomChange = { [weak self] scale in
            guard let self else { return }
            self.updateZoomControls(scale: scale)
            self.model.inspectViewport(self.frameView.visibleImagePixels)
        }
        model.isSelectingScreenText = { [weak self] in
            self?.frameView.liveSelection != nil || self?.companionFrameView.liveSelection != nil
                || self?.inspector.hasTextSelection == true
                || self?.inspector.selectableTextView.isTrackingSelection == true
        }
        frameView.onCropImage = { [weak self] in self?.model.copyCroppedImage($0) }
        frameView.onCropText = { [weak self] img, rect in self?.model.copyCroppedText(image: img, normalizedRect: rect)
        }
        timeline.onScrub = { [weak self] time, direction in self?.model.scrub(to: time, direction: direction) }
        timeline.onJump = { [weak self] in self?.model.jump(toTime: $0) }
        timeline.onVisibleRange = { [weak self] in self?.model.timelineVisible($0) }
        timeline.onSkim = { [weak self] in self?.model.skim(to: $0?.timeMS) }
        timeline.onPlayheadBadgeClick = { [weak self] in self?.model.toggleTimePanel(.jump) }
        timeline.onBrushRange = { [weak self] range in self?.model.selectTimelineRange(range) }
        meetingBar.lanes.onBrushRange = timeline.onBrushRange
        clear.onClick = { [weak self] in
            self?.model.setQuery("")
            self?.focusField()
        }

        meetingBar.onToggle = { [weak self] in self?.model.togglePlayback() }
        meetingBar.onSkip = { [weak self] in self?.model.skip($0) }
        meetingBar.onRate = { [weak self] in self?.model.setRate($0) }
        meetingBar.onSeek = { [weak self] in self?.model.jump(toTime: $0) }
        meetingBar.onLanguage = { [weak self] in self?.model.setMeetingLanguage($0) }
        meetingBar.onCopyTranscript = { [weak self] in self?.model.copyTranscript() }
        meetingBar.onLayoutMode = { [weak self] in self?.model.setLayoutMode($0) }
        meetingBar.onVisualSource = { [weak self] in self?.model.setMeetingVisualSource($0) }

        inspector.onSelectMoment = { [weak self] in self?.model.jumpToVisualMoment($0) }
        inspector.onSelectPerson = { [weak self] name in
            guard let self else { return }
            self.field.stringValue = "@\(name)"
            self.model.setQuery("@\(name)")
        }
        inspector.onCopySelection = { [weak self] in self?.model.copyCustomText($0) }
        inspector.onCopyAllText = { [weak self] in self?.model.copyFrameText() }

        player.onWord = { [weak self] chunk, word in self?.model.seekWord(chunk: chunk, word: word) }
        player.onChunk = { [weak self] in self?.model.seekChunk($0) }
        player.onRenameSpeaker = { [weak self] oldLabel, newName in
            self?.model.renameSpeaker(from: oldLabel, to: newName)
        }
        player.onRenameSpeakerWithOptions = { [weak self] oldLabel, newName, learnVoice in
            self?.model.renameSpeaker(from: oldLabel, to: newName, learnVoice: learnVoice)
        }
        player.onRenameSpeakerSegment = { [weak self] chunkID, oldLabel, newName in
            self?.model.renameSpeakerChunk(chunkID: chunkID, from: oldLabel, to: newName)
        }
        player.onPlaySample = { [weak self] chunkIndex in
            self?.model.playSpeakerSample(chunkIndex: chunkIndex)
        }
        player.onTranscribeNow = { [weak self] in self?.model.transcribeCurrentMeeting() }
        player.loadKnownSpeakers = { [weak self] in
            guard let self else { return [] }
            return await self.model.knownSpeakers()
        }
        player.loadSpeakerSuggestions = { [weak self] label, chunkID in
            guard let self else { return SpeakerSuggestionSheet(selectedLabel: label) }
            return await self.model.speakerSuggestions(for: label, chunkID: chunkID)
        }
        actionList.onPick = { [weak self] in self?.model.perform($0) }
    }

    @objc private func shortClipsToggled() {
        model.setHideShortClips(shortClipsToggle.state == .on)
    }

    // MARK: Theme

    func applyTheme() {
        let typing = field.currentEditor() != nil
        var moved = false
        for card in [shell, palette, timePanelCard, skimmer] { moved = card.applyTheme() || moved }
        if moved, typing { focusField() }
        timePanelView.applyTheme()
        railRangeBanner.applyTheme()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            topBarBg.layer?.backgroundColor = HUDTheme.shellSolid.cgColor
            railBg.layer?.backgroundColor = HUDTheme.sidebar.cgColor
            workspaceBg.layer?.backgroundColor = HUDTheme.canvas.cgColor
            let line = HUDTheme.hairline.cgColor
            for rule in [
                topBarRule, railRule, railFooterRule, splitRule, stageRule, companionRule, screenHeaderRule,
                timelineRule,
            ] {
                rule.layer?.backgroundColor = line
            }
        }
    }

    @objc func displayOptionsChanged() {
        window?.appearance = HUDTheme.appearance
        applyTheme()
        for view in [
            frameView, companionFrameView, primaryPaneHeader, companionPaneHeader, pipSwitcher, timeline, player,
            meetingBar, inspector,
        ] {
            view.viewDidChangeEffectiveAppearance()
        }
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        shell.frame = bounds
        let w = bounds.width
        let h = bounds.height

        // Full-Screen Inspect Mode: edge-to-edge Retina screen capture + minimal top bar + bottom timeline.
        if model.isFullScreen {
            for view: NSView in [
                topBarBg, topBarRule, sidebarToggle, lens, field, clear, actionsBtn, fullScreenBtn,
                modeChips, timeFilterBtn, sourceChips, languageChips, railBg, railRule, railRangeBanner,
                listScroll, emptyIcon, empty,
                railFooterRule, shortClipsLabel, shortClipsCount, shortClipsToggle,
                meetingBar, player, inspector, splitRule, stageRule,
            ] {
                view.isHidden = true
            }
            workspaceBg.isHidden = false
            workspaceBg.frame = bounds

            let hdrH = Self.fullScreenBarHeight
            screenHeaderIcon.isHidden = screenHeaderIcon.image == nil
            screenHeaderTitle.isHidden = false
            screenHeaderTime.isHidden = false
            screenVisualSourceChips.isHidden = !model.hasCompanionWindow
            screenPlayBtn.isHidden = false
            screenRateBtn.isHidden = false
            zoomOutBtn.isHidden = false
            zoomInBtn.isHidden = false
            zoomResetBtn.isHidden = !frameView.isZoomed
            screenTextBtn.isHidden = true
            screenCopyBtn.isHidden = false
            exitFullScreenBtn.isHidden = false
            screenHeaderRule.isHidden = false
            screenHeaderRule.frame = CGRect(x: 0, y: hdrH - 1, width: w, height: 1)
            layoutScreenHeader(in: CGRect(x: 0, y: 0, width: w, height: hdrH))

            let stripH = TimelineScrubView.preferredHeight
            timelineRule.isHidden = false
            timelineRule.frame = CGRect(x: 0, y: h - stripH - 1, width: w, height: 1)
            timeline.frame = CGRect(x: 0, y: h - stripH, width: w, height: stripH)

            frameView.stageInset = 6
            companionFrameView.stageInset = 6
            layoutFrames(in: CGRect(x: 0, y: hdrH, width: w, height: max(0, timelineRule.frame.minY - hdrH)))

            if !toastPill.isHidden {
                let tw = min(toastPill.fittingWidth, w * 0.4)
                toastPill.frame = CGRect(x: w - tw - 14, y: timelineRule.frame.minY - 30, width: tw, height: 22)
            }
            let size = actionList.preferredSize
            palette.frame = CGRect(
                x: ((w - size.width) / 2).rounded(), y: hdrH + 32, width: size.width, height: size.height)
            actionList.frame = palette.bounds
            layoutTimePanel(in: CGRect(x: 0, y: hdrH, width: w, height: max(0, timelineRule.frame.minY - hdrH)))
            layoutSkimmer()
            return
        }

        // Restore normal studio chrome when not in full screen.
        for view: NSView in [
            topBarBg, topBarRule, sidebarToggle, lens, field, actionsBtn, fullScreenBtn,
            timeFilterBtn, sourceChips, languageChips,
        ] {
            view.isHidden = false
        }
        clear.isHidden = model.query.isEmpty
        exitFullScreenBtn.isHidden = true
        frameView.stageInset = 12
        companionFrameView.stageInset = 10

        // 1. Unified Top Command Bar
        let topH = Self.topBarHeight
        topBarBg.frame = CGRect(x: 0, y: 0, width: w, height: topH)
        topBarRule.frame = CGRect(x: 0, y: topH - 1, width: w, height: 1)

        var right = w - 14
        fullScreenBtn.frame = CGRect(x: right - 26, y: (topH - 26) / 2, width: 26, height: 26)
        right = fullScreenBtn.frame.minX - 6
        for chips in [languageChips, sourceChips] {
            let cw = chips.fittingWidth
            chips.frame = CGRect(x: right - cw, y: (topH - 26) / 2, width: cw, height: 26)
            right -= cw + 8
        }
        let timeW = timeFilterBtn.fittingWidth
        timeFilterBtn.frame = CGRect(x: right - timeW, y: (topH - 26) / 2, width: timeW, height: 26)
        right -= timeW + 8
        let showMode = !model.query.isEmpty
        modeChips.isHidden = !showMode
        if showMode {
            let cw = modeChips.fittingWidth
            modeChips.frame = CGRect(x: right - cw, y: (topH - 26) / 2, width: cw, height: 26)
            right -= cw + 8
        }
        actionsBtn.frame = CGRect(x: right - 32, y: (topH - 24) / 2, width: 32, height: 24)
        right = actionsBtn.frame.minX - 8

        sidebarToggle.frame = CGRect(x: 12, y: (topH - 26) / 2, width: 26, height: 26)
        lens.frame = CGRect(x: sidebarToggle.frame.maxX + 10, y: (topH - 16) / 2, width: 16, height: 16)
        clear.frame = CGRect(x: right - 24, y: (topH - 22) / 2, width: 22, height: 22)
        let fieldX = lens.frame.maxX + 8
        field.frame = CGRect(
            x: fieldX, y: (topH - 21) / 2,
            width: max(0, (clear.isHidden ? right : clear.frame.minX - 4) - fieldX), height: 21)

        // 2. Body below top bar
        let bodyY = topH
        let bodyH = max(0, h - bodyY)
        let railW: CGFloat = model.sidebarCollapsed ? 0 : Self.listWidth

        railBg.isHidden = model.sidebarCollapsed
        railRule.isHidden = model.sidebarCollapsed
        listScroll.isHidden = model.sidebarCollapsed
        railFooterRule.isHidden = model.sidebarCollapsed
        shortClipsLabel.isHidden = model.sidebarCollapsed
        shortClipsCount.isHidden = model.sidebarCollapsed || model.hiddenShortClipCount == 0
        shortClipsToggle.isHidden = model.sidebarCollapsed

        if !model.sidebarCollapsed {
            railBg.frame = CGRect(x: 0, y: bodyY, width: railW, height: bodyH)
            railRule.frame = CGRect(x: railW - 1, y: bodyY, width: 1, height: bodyH)
            let footerH = Self.railFooterHeight
            let showRangeBanner = model.timeRange.isActive && model.resolvedTimeRange != nil
            railRangeBanner.isHidden = !showRangeBanner
            let bannerH: CGFloat = showRangeBanner ? RailRangeBannerView.preferredHeight : 0
            if showRangeBanner {
                railRangeBanner.frame = CGRect(x: 0, y: bodyY, width: railW - 1, height: bannerH)
            }
            let listY = bodyY + bannerH
            let listH = max(0, bodyH - footerH - bannerH)
            listScroll.frame = CGRect(x: 0, y: listY, width: railW - 1, height: listH)
            emptyIcon.frame = CGRect(x: (railW - 28) / 2, y: listY + listH / 2 - 36, width: 28, height: 28)
            empty.frame = CGRect(x: 16, y: emptyIcon.frame.maxY + 8, width: railW - 32, height: 32)

            let footerY = h - footerH
            railFooterRule.frame = CGRect(x: 0, y: footerY, width: railW - 1, height: 1)
            shortClipsToggle.sizeToFit()
            let sw = shortClipsToggle.frame.size
            shortClipsToggle.frame = CGRect(
                x: railW - 16 - sw.width, y: footerY + (footerH - sw.height) / 2, width: sw.width, height: sw.height)
            let labelW = shortClipsLabel.textWidth
            shortClipsLabel.frame = CGRect(x: 14, y: footerY + (footerH - 15) / 2, width: labelW, height: 15)
            shortClipsCount.frame = CGRect(
                x: shortClipsLabel.frame.maxX + 6, y: footerY + (footerH - 15) / 2, width: 34, height: 15)
        } else {
            railRangeBanner.isHidden = true
            emptyIcon.isHidden = true
            empty.isHidden = true
        }

        // 3. Right Workspace (Meeting bar / Screen header + Split/Transcript/Screen + Bottom Timeline)
        let workX = railW
        let workW = max(0, w - workX)
        workspaceBg.frame = CGRect(x: workX, y: bodyY, width: workW, height: bodyH)

        let stripH = TimelineScrubView.preferredHeight
        timelineRule.frame = CGRect(x: workX, y: h - stripH - 1, width: workW, height: 1)
        timeline.frame = CGRect(x: workX, y: h - stripH, width: workW, height: stripH)

        let contentTop: CGFloat
        let hasMeeting = model.meeting != nil
        meetingBar.isHidden = !hasMeeting
        screenHeaderIcon.isHidden = hasMeeting
        screenHeaderTitle.isHidden = hasMeeting
        screenHeaderTime.isHidden = hasMeeting
        screenVisualSourceChips.isHidden = hasMeeting || !model.hasCompanionWindow
        screenPlayBtn.isHidden = hasMeeting
        screenRateBtn.isHidden = hasMeeting
        zoomOutBtn.isHidden = hasMeeting
        zoomInBtn.isHidden = hasMeeting
        zoomResetBtn.isHidden = hasMeeting || !frameView.isZoomed
        screenTextBtn.isHidden = hasMeeting
        screenCopyBtn.isHidden = hasMeeting
        screenHeaderRule.isHidden = hasMeeting

        if hasMeeting {
            meetingBar.frame = CGRect(x: workX, y: bodyY, width: workW, height: MeetingBarView.preferredHeight)
            contentTop = bodyY + MeetingBarView.preferredHeight
        } else {
            let hdrH = Self.screenHeaderHeight
            screenHeaderRule.frame = CGRect(x: workX, y: bodyY + hdrH - 1, width: workW, height: 1)
            layoutScreenHeader(in: CGRect(x: workX, y: bodyY, width: workW, height: hdrH))
            contentTop = bodyY + hdrH
        }

        let contentRect = CGRect(
            x: workX, y: contentTop, width: workW, height: max(0, timelineRule.frame.minY - contentTop))

        if hasMeeting {
            switch model.layoutMode {
            case .split:
                let leftW = (contentRect.width * 0.52).rounded()
                let rightW = max(0, contentRect.width - leftW - 1)
                let stageRect = CGRect(
                    x: contentRect.minX, y: contentRect.minY, width: leftW, height: contentRect.height)
                layoutStage(in: stageRect, frameShare: 0.47)
                splitRule.isHidden = false
                splitRule.frame = CGRect(x: stageRect.maxX, y: contentRect.minY, width: 1, height: contentRect.height)
                player.isHidden = false
                player.frame = CGRect(
                    x: stageRect.maxX + 1, y: contentRect.minY, width: rightW, height: contentRect.height)
            case .transcript:
                frameView.isHidden = true
                companionFrameView.isHidden = true
                companionRule.isHidden = true
                primaryPaneHeader.isHidden = true
                companionPaneHeader.isHidden = true
                pipSwitcher.isHidden = true
                inspector.isHidden = true
                stageRule.isHidden = true
                splitRule.isHidden = true
                player.isHidden = false
                let maxReadingW = min(contentRect.width, 760)
                let padX = ((contentRect.width - maxReadingW) / 2).rounded()
                player.frame = CGRect(
                    x: contentRect.minX + padX, y: contentRect.minY, width: maxReadingW, height: contentRect.height)
            case .screen:
                splitRule.isHidden = true
                player.isHidden = true
                layoutStage(in: contentRect, frameShare: 0.64)
            }
        } else {
            splitRule.isHidden = true
            player.isHidden = true
            layoutStage(in: contentRect, frameShare: 0.68)
        }

        // Floating toast (quiet, bottom-right above timeline, only visible when active)
        if !toastPill.isHidden {
            let tw = min(toastPill.fittingWidth, workW * 0.5)
            toastPill.frame = CGRect(x: w - tw - 14, y: timelineRule.frame.minY - 30, width: tw, height: 22)
        }

        // ⌘K Palette
        let size = actionList.preferredSize
        palette.frame = CGRect(
            x: (contentRect.midX - size.width / 2).rounded(), y: (contentRect.minY + 32).rounded(),
            width: size.width, height: size.height)
        actionList.frame = palette.bounds
        layoutTimePanel(in: contentRect)
        layoutSkimmer()
    }

    private func layoutTimePanel(in contentRect: CGRect) {
        guard !timePanelCard.isHidden else { return }
        timePanelBackdrop.frame = bounds
        let size = timePanelView.preferredSize
        let y: CGFloat
        let x: CGFloat
        if model.isFullScreen {
            y = Self.fullScreenBarHeight + 8
            x = min(bounds.width - size.width - 12, max(12, ((bounds.width - size.width) / 2).rounded()))
        } else if model.timePanelMode == .jump {
            y = Self.topBarHeight + 10
            x = min(bounds.width - size.width - 12, max(12, (contentRect.midX - size.width / 2).rounded()))
        } else {
            y = Self.topBarHeight + 6
            let preferredX = timeFilterBtn.frame.maxX - size.width
            x = min(bounds.width - size.width - 12, max(12, preferredX.rounded()))
        }
        timePanelCard.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        timePanelView.frame = timePanelCard.bounds
    }

    /// Gives the screenshot 100% of the stage height by default (zero dead space or noisy OCR
    /// dump). Opens the lower inspector when a meeting has visual moments/slides/brief, when an
    /// active search query matched lines on this frame (compact search-hit strip), OR when the
    /// user explicitly toggles `Select text`.
    private func layoutStage(in rect: CGRect, frameShare: CGFloat) {
        let showMeeting = inspector.hasMeetingContent
        let showText = model.showTextInspector
        let showMatches = inspector.hasSearchMatches
        guard showText || showMeeting || showMatches else {
            inspector.isHidden = true
            stageRule.isHidden = true
            layoutFrames(in: rect)
            return
        }
        inspector.isHidden = false
        stageRule.isHidden = false
        let frameH: CGFloat
        if showMatches && !showText && !showMeeting {
            let stripH = min(rect.height * 0.30, max(64, inspector.searchStripHeight))
            frameH = max(160, (rect.height - stripH - 1).rounded())
        } else {
            let share = showText ? min(frameShare, 0.64) : frameShare
            frameH = max(160, (rect.height * share).rounded())
        }
        layoutFrames(in: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: frameH))
        stageRule.frame = CGRect(x: rect.minX, y: rect.minY + frameH, width: rect.width, height: 1)
        inspector.frame = CGRect(
            x: rect.minX, y: rect.minY + frameH + 1, width: rect.width, height: max(0, rect.height - frameH - 1))
    }

    /// Lays out either the single foreground screenshot or BOTH the foreground screen and the
    /// background meeting window simultaneously (side-by-side when wide, stacked when narrow).
    private func layoutFrames(in rect: CGRect) {
        frameView.isHidden = false
        guard model.showsDualWindows else {
            companionFrameView.isHidden = true
            companionRule.isHidden = true
            primaryPaneHeader.isHidden = true
            companionPaneHeader.isHidden = true
            frameView.frame = rect
            if let preview = model.otherPanePreview, rect.width >= 320, rect.height >= 200 {
                pipSwitcher.update(image: preview.image, label: preview.label)
                pipSwitcher.isHidden = false
                let sz = DualWindowPiPView.preferredSize
                let bottomPad: CGFloat = toastPill.isHidden ? 14 : 42
                pipSwitcher.frame = CGRect(
                    x: rect.maxX - sz.width - 14, y: rect.maxY - sz.height - bottomPad,
                    width: sz.width, height: sz.height)
            } else {
                pipSwitcher.isHidden = true
            }
            return
        }
        pipSwitcher.isHidden = true
        companionFrameView.isHidden = false
        companionRule.isHidden = false
        primaryPaneHeader.isHidden = false
        companionPaneHeader.isHidden = false
        let captionH: CGFloat = 24
        if rect.width >= 660 {
            let leftW = (rect.width * 0.54).rounded()
            let rightW = max(0, rect.width - leftW - 1)
            primaryPaneHeader.frame = CGRect(x: rect.minX, y: rect.minY, width: leftW, height: captionH)
            frameView.frame = CGRect(
                x: rect.minX, y: rect.minY + captionH, width: leftW, height: max(0, rect.height - captionH))
            companionRule.frame = CGRect(x: rect.minX + leftW, y: rect.minY, width: 1, height: rect.height)
            companionPaneHeader.frame = CGRect(x: rect.minX + leftW + 1, y: rect.minY, width: rightW, height: captionH)
            companionFrameView.frame = CGRect(
                x: rect.minX + leftW + 1, y: rect.minY + captionH, width: rightW,
                height: max(0, rect.height - captionH))
        } else {
            let topH = (rect.height * 0.52).rounded()
            let botH = max(0, rect.height - topH - 1)
            primaryPaneHeader.frame = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: captionH)
            frameView.frame = CGRect(
                x: rect.minX, y: rect.minY + captionH, width: rect.width, height: max(0, topH - captionH))
            companionRule.frame = CGRect(x: rect.minX, y: rect.minY + topH, width: rect.width, height: 1)
            companionPaneHeader.frame = CGRect(
                x: rect.minX, y: rect.minY + topH + 1, width: rect.width, height: captionH)
            companionFrameView.frame = CGRect(
                x: rect.minX, y: rect.minY + topH + 1 + captionH, width: rect.width,
                height: max(0, botH - captionH))
        }
    }

    private func layoutScreenHeader(in bar: CGRect) {
        var right = bar.maxX - 14
        if !exitFullScreenBtn.isHidden {
            exitFullScreenBtn.frame = CGRect(x: right - 26, y: bar.minY + 6, width: 26, height: 26)
            right = exitFullScreenBtn.frame.minX - 8
        }
        if !screenCopyBtn.isHidden {
            let copyW: CGFloat = hasScreenSelection ? 102 : 80
            screenCopyBtn.frame = CGRect(x: right - copyW, y: bar.minY + 7, width: copyW, height: 24)
            right = screenCopyBtn.frame.minX - 6
        }
        if !screenTextBtn.isHidden {
            let textW: CGFloat = 88
            screenTextBtn.frame = CGRect(x: right - textW, y: bar.minY + 7, width: textW, height: 24)
            right = screenTextBtn.frame.minX - 6
        }
        if !zoomInBtn.isHidden {
            zoomInBtn.frame = CGRect(x: right - 24, y: bar.minY + 7, width: 24, height: 24)
            right = zoomInBtn.frame.minX - 2
        }
        if !zoomResetBtn.isHidden {
            let zw: CGFloat = 44
            zoomResetBtn.frame = CGRect(x: right - zw, y: bar.minY + 7, width: zw, height: 24)
            right = zoomResetBtn.frame.minX - 2
        }
        if !zoomOutBtn.isHidden {
            zoomOutBtn.frame = CGRect(x: right - 24, y: bar.minY + 7, width: 24, height: 24)
            right = zoomOutBtn.frame.minX - 8
        }
        if !screenRateBtn.isHidden {
            let rw: CGFloat = 30
            screenRateBtn.frame = CGRect(x: right - rw, y: bar.minY + 7, width: rw, height: 24)
            right = screenRateBtn.frame.minX - 4
        }
        if !screenPlayBtn.isHidden {
            screenPlayBtn.frame = CGRect(x: right - 26, y: bar.minY + 6, width: 26, height: 26)
            right = screenPlayBtn.frame.minX - 10
        }
        if !screenVisualSourceChips.isHidden {
            let cw = screenVisualSourceChips.fittingWidth
            screenVisualSourceChips.frame = CGRect(x: right - cw, y: bar.minY + 8, width: cw, height: 22)
            right = screenVisualSourceChips.frame.minX - 10
        }
        let stampW = screenHeaderTime.fittingWidth
        screenHeaderTime.frame = CGRect(x: right - stampW, y: bar.minY + 7, width: stampW, height: 24)
        screenHeaderIcon.frame = CGRect(x: bar.minX + 16, y: bar.minY + 11, width: 16, height: 16)
        let left = screenHeaderIcon.isHidden ? bar.minX + 16 : screenHeaderIcon.frame.maxX + 8
        screenHeaderTitle.frame = CGRect(
            x: left, y: bar.minY + 10, width: max(0, screenHeaderTime.frame.minX - 10 - left), height: 18)
    }

    private var hasScreenSelection: Bool {
        inspector.hasTextSelection || (!frameView.isHidden && frameView.hasLiveTextSelection)
            || (!companionFrameView.isHidden && companionFrameView.hasLiveTextSelection)
    }

    func copyScreenSelection() -> Bool {
        if inspector.hasTextSelection {
            inspector.copyCurrentSelection()
            return true
        }
        for view in [frameView, companionFrameView] where !view.isHidden {
            if let text = view.selectedLiveText {
                model.copyCustomText(text)
                return true
            }
        }
        return false
    }

    private func selectionChanged(in source: NSView, active: Bool) {
        if active {
            if let editor = field.currentEditor(), editor.selectedRange.length > 0 {
                editor.selectedRange = NSRange(location: NSMaxRange(editor.selectedRange), length: 0)
            }
            if source !== frameView { frameView.clearLiveSelection(notify: false) }
            if source !== companionFrameView { companionFrameView.clearLiveSelection(notify: false) }
            if source !== inspector { inspector.clearTextSelection() }
        }
        let hasLiveSelection = hasScreenSelection
        if !hasLiveSelection { model.applyPendingScreenText() }
        screenCopyBtn.title = hasLiveSelection ? "Copy selection" : "Copy text"
        screenCopyBtn.contentTintColor = hasLiveSelection ? HUDTheme.accent : HUDTheme.secondaryText
        needsLayout = true
    }

    private func updateZoomControls(scale: CGFloat) {
        let zoomed = scale > 1.001
        zoomResetBtn.isHidden = !zoomed || (!model.isFullScreen && model.meeting != nil)
        if zoomed {
            zoomResetBtn.attributedTitle = NSAttributedString(
                string: String(format: "%.0f%%", scale * 100),
                attributes: [.font: HUDTheme.digits(11, .semibold), .foregroundColor: HUDTheme.accent])
        }
        needsLayout = true
    }

    private func renderScreenPlayback() {
        let playing = model.playback?.isPlaying ?? model.isScreenPlaying
        screenPlayBtn.image = NSImage(
            systemSymbolName: playing ? "pause.fill" : "play.fill",
            accessibilityDescription: playing ? "Pause timeline" : "Play timeline"
        )?.withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        screenPlayBtn.contentTintColor = playing ? HUDTheme.accent : HUDTheme.primaryText
        let activeRate = model.playback?.rate ?? model.screenPlaybackRate
        let rateLabel =
            activeRate.rounded() == activeRate
            ? "\(Int(activeRate))×"
            : String(format: "%.2g×", activeRate)
        screenRateBtn.attributedTitle = NSAttributedString(
            string: rateLabel,
            attributes: [
                .font: HUDTheme.digits(11, playing ? .semibold : .medium),
                .foregroundColor: playing ? HUDTheme.accent : HUDTheme.secondaryText,
            ])
    }

    private func layoutSkimmer() {
        guard let preview = model.skimPreview, let skim = timeline.skim else {
            skimmer.isHidden = true
            return
        }
        let size = skimCard.show(preview)
        let strip = timeline.frame
        let x = min(strip.maxX - size.width, max(strip.minX, strip.minX + skim.x - size.width / 2))
        skimmer.frame = CGRect(
            x: x.rounded(), y: strip.minY - size.height - 8, width: size.width, height: size.height)
        skimCard.frame = skimmer.bounds
        skimmer.isHidden = false
    }

    override func scrollWheel(with event: NSEvent) {
        let ptInCompanion = companionFrameView.convert(event.locationInWindow, from: nil)
        if !companionFrameView.isHidden, companionFrameView.bounds.contains(ptInCompanion),
            companionFrameView.handleImageScroll(event)
        {
            return
        }
        let ptInFrame = frameView.convert(event.locationInWindow, from: nil)
        if !frameView.isHidden, frameView.bounds.contains(ptInFrame), frameView.handleImageScroll(event) {
            return
        }
        timeline.scrollWheel(with: event)
    }

    override func magnify(with event: NSEvent) {
        let ptInCompanion = companionFrameView.convert(event.locationInWindow, from: nil)
        if !companionFrameView.isHidden, companionFrameView.bounds.contains(ptInCompanion) {
            companionFrameView.handleImageMagnify(event)
            return
        }
        let ptInFrame = frameView.convert(event.locationInWindow, from: nil)
        if !frameView.isHidden, frameView.bounds.contains(ptInFrame) {
            frameView.handleImageMagnify(event)
            return
        }
        timeline.magnify(with: event)
    }

    // MARK: Search field & Time panel

    var isTimePanelOpen: Bool { model.timePanelMode != nil }

    func commitTimePanel() {
        timePanelView.commitActiveMode()
    }

    var fieldHasSelection: Bool {
        (field.currentEditor()?.selectedRange.length ?? 0) > 0 || hasScreenSelection
    }
    var isComposing: Bool {
        (field.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
            || (timePanelView.commandInput.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
    }

    func focusField() {
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectedRange = NSRange(location: field.stringValue.utf16.count, length: 0)
    }

    func controlTextDidChange(_ notification: Notification) {
        model.setQuery(field.stringValue)
    }

    // MARK: Left rail data source (date-grouped in recent mode)

    private func rebuildRailRows() {
        var rows: [RailRow] = []
        let indices = model.visibleResultIndices
        let groupByDate = model.query.isEmpty
        var lastGroupTitle = ""
        let now = Date(timeIntervalSince1970: Double(model.now()) / 1000)
        for idx in indices {
            if groupByDate {
                let group = HUDTheme.dateGroupHeader(model.results[idx].timeMS, now: now)
                if group.title != lastGroupTitle {
                    lastGroupTitle = group.title
                    rows.append(.section(title: group.title, detail: group.detail))
                }
            }
            rows.append(.item(resultIndex: idx))
        }
        railRows = rows
    }

    private func tableRow(forResultIndex resultIndex: Int) -> Int? {
        railRows.firstIndex {
            if case .item(let idx) = $0 { return idx == resultIndex }
            return false
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { railRows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard railRows.indices.contains(row) else { return 50 }
        switch railRows[row] {
        case .section: return 30
        case .item: return 50
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        guard railRows.indices.contains(row) else { return false }
        if case .section = railRows[row] { return false }
        return true
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard railRows.indices.contains(row) else { return nil }
        switch railRows[row] {
        case .section(let title, let detail):
            let id = NSUserInterfaceItemIdentifier("section")
            let cell =
                tableView.makeView(withIdentifier: id, owner: nil) as? RailSectionCellView ?? RailSectionCellView()
            cell.identifier = id
            cell.configure(title: title, detail: detail)
            return cell
        case .item(let resultIndex):
            let id = NSUserInterfaceItemIdentifier("cell")
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? ResultCellView ?? ResultCellView()
            cell.identifier = id
            if model.results.indices.contains(resultIndex) {
                cell.configure(model.results[resultIndex], isSearch: !model.query.isEmpty)
            }
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = ResultRowView()
        if railRows.indices.contains(row), case .section = railRows[row] {
            view.isSectionHeader = true
        }
        return view
    }

    @objc private func rowClicked() {
        let clicked = table.clickedRow
        guard railRows.indices.contains(clicked), case .item(let resultIndex) = railRows[clicked] else { return }
        model.selectResult(resultIndex)
    }

    // MARK: Rendering

    func apply(_ change: HUDChange) {
        if change.contains(.query), field.stringValue != model.query {
            field.stringValue = model.query
        }
        if change.contains(.query) {
            clear.isHidden = model.query.isEmpty
            needsLayout = true
        }
        if change.contains(.filters) {
            modeChips.selected = SearchMode.allCases.firstIndex(of: model.mode) ?? 0
            sourceChips.selected = SourceFilter.allCases.firstIndex(of: model.source) ?? 0
            languageChips.selected = LanguageFilter.allCases.firstIndex(of: model.language) ?? 0
            renderTimeFilterChrome()
            timeline.highlightedRange = model.resolvedTimeRange
            if case .custom = model.timeRange {
                meetingBar.lanes.highlightedRange = model.timeRangeBounds
                timeline.onExportRange = railRangeBanner.exportButton.onClick
                meetingBar.lanes.onExportRange = timeline.onExportRange
                timeline.onDeleteRange = railRangeBanner.deleteButton.onClick
            } else {
                meetingBar.lanes.highlightedRange = nil
                timeline.onExportRange = nil
                meetingBar.lanes.onExportRange = nil
                timeline.onDeleteRange = nil
            }
            needsLayout = true
        }
        if change.contains(.results) {
            rebuildRailRows()
            table.reloadData()
            renderTimeFilterChrome()
            shortClipsToggle.state = model.hideShortClips ? .on : .off
            let hidden = model.hiddenShortClipCount
            shortClipsCount.stringValue = hidden > 0 ? "\(hidden)" : ""
            needsLayout = true
        }
        if !change.isDisjoint(with: [.results, .selection]) {
            if let sel = model.selectedResult, let row = tableRow(forResultIndex: sel), row < table.numberOfRows {
                table.selectRowIndexes([row], byExtendingSelection: false)
                table.scrollRowToVisible(row)
            } else {
                table.deselectAll(nil)
            }
        }
        if !change.isDisjoint(with: [.results, .query, .toast]) { renderStatus() }
        if !change.isDisjoint(with: [.frame, .context]) {
            frameView.show(
                image: model.display?.image, pixelSize: model.framePixelSize,
                fidelity: model.display?.fidelity ?? .exact, note: model.frameNote, frameID: model.display?.frameID)
            if change.contains(.frame), frameView.isZoomed, model.display?.fidelity == .exact {
                model.inspectViewport(frameView.visibleImagePixels)
            }
            frameView.setOverlay(model.overlay)
            let exactGeometry: FrameText? =
                if let ctx = model.context, ctx.frameID == model.currentMoment?.id,
                    model.display?.frameID == ctx.frameID, model.display?.fidelity != .approximate
                {
                    ctx.geometry
                } else {
                    nil
                }
            frameView.setGeometry(exactGeometry)
            companionFrameView.show(
                image: model.companionDisplay?.image, pixelSize: model.companionPixelSize,
                fidelity: model.companionDisplay?.fidelity ?? .exact, note: nil,
                frameID: model.companionDisplay?.frameID)
            let companionGeometry: FrameText? =
                if let ctx = model.companionContext, ctx.frameID == model.companionMoment?.id,
                    model.companionDisplay?.frameID == ctx.frameID, model.companionDisplay?.fidelity != .approximate
                {
                    ctx.geometry
                } else {
                    nil
                }
            companionFrameView.setGeometry(companionGeometry)
            renderDualPaneCaptions()
        }
        if !change.isDisjoint(with: [.frame, .context, .selection, .playhead, .meeting, .layout, .query, .filters]) {
            renderScreenHeader()
            meetingBar.setHasCompanionWindow(model.hasCompanionWindow)
            screenVisualSourceChips.selected =
                HUDMeetingVisualSource.allCases.firstIndex(of: model.meetingVisualSource) ?? 0
            inspector.update(
                meeting: model.meeting, context: model.context,
                activeFrameID: model.currentMoment?.id, playheadMS: model.playheadMS,
                captureOff: model.captureOff, visualSource: model.meetingVisualSource,
                showTextDrawer: model.showTextInspector, query: model.query, mode: model.mode)
            needsLayout = true
        }
        if change.contains(.timeline) {
            timeline.data = model.timeline
            if let span = model.timelineSpan { timeline.setVisibleSeconds(span) }
        }
        if change.contains(.playhead) {
            timeline.setCenter(model.playheadMS, animated: model.playheadAnimated)
        }
        if change.contains(.meeting) {
            let isTranscribing = model.meeting != nil && model.transcribingMeetingID == model.meeting?.id
            meetingBar.show(model.meeting)
            meetingBar.setLanguage(model.meetingLanguage)
            meetingBar.setLayoutMode(model.layoutMode)
            meetingBar.setVisualSource(model.meetingVisualSource)
            player.show(model.meeting, transcribing: isTranscribing)
            needsLayout = true
        }
        if !change.isDisjoint(with: [.meeting, .speakerPreviews]) {
            player.setSpeakerPreviews(model.speakerPreviews, activeWord: model.activeWord)
        }
        if change.contains(.layout) {
            meetingBar.setLayoutMode(model.layoutMode)
            meetingBar.setVisualSource(model.meetingVisualSource)
            meetingBar.setHasCompanionWindow(model.hasCompanionWindow)
            screenVisualSourceChips.selected =
                HUDMeetingVisualSource.allCases.firstIndex(of: model.meetingVisualSource) ?? 0
            sidebarToggle.contentTintColor = model.sidebarCollapsed ? HUDTheme.accent : HUDTheme.secondaryText
            screenTextBtn.contentTintColor = model.showTextInspector ? HUDTheme.accent : HUDTheme.secondaryText
            onFullScreenChange?(model.isFullScreen)
            needsLayout = true
        }
        if !change.isDisjoint(with: [.meeting, .playback]) {
            renderScreenPlayback()
            if let playback = model.playback {
                meetingBar.update(
                    positionMS: playback.positionMS, playing: playback.isPlaying,
                    rate: playback.rate, hasAudio: playback.hasAudio)
                player.update(
                    positionMS: playback.positionMS, playing: playback.isPlaying, rate: playback.rate,
                    hasAudio: playback.hasAudio, activeWord: model.activeWord, selectedChunk: model.selectedChunk)
            }
        }
        if change.contains(.skim) { layoutSkimmer() }
        if change.contains(.actions) {
            actionList.items = model.actions ?? []
            actionList.selected = model.selectedAction
            palette.isHidden = model.actions == nil
            needsLayout = true
        }
        if change.contains(.timePanel) {
            renderTimeFilterChrome()
            if let mode = model.timePanelMode {
                timePanelView.configure(
                    mode: mode, activeRange: model.timeRange, activeBounds: model.resolvedTimeRange,
                    playheadMS: model.playheadMS, nowMS: model.now(),
                    archiveBounds: model.timeline?.bounds)
                timePanelBackdrop.isHidden = false
                timePanelCard.isHidden = false
                needsLayout = true
                layoutSubtreeIfNeeded()
                timePanelView.focusPrimaryControl()
            } else {
                timePanelBackdrop.isHidden = true
                timePanelCard.isHidden = true
                focusField()
                needsLayout = true
            }
        }
    }

    private func renderTimeFilterChrome() {
        let nowMS = model.now()
        let title: String
        if let bounds = model.resolvedTimeRange, model.timeRange.isActive {
            let span = TimeRangeFilter.compactSpanLabel(
                startMS: bounds.lowerBound, endMS: bounds.upperBound, nowMS: nowMS)
            if case .custom = model.timeRange {
                title = span
            } else {
                title = "\(model.timeRange.presetTitle) · \(span)"
            }
            railRangeBanner.configure(
                filter: model.timeRange, bounds: bounds, summary: model.timeRangeSummary,
                resultCount: model.visibleResultIndices.count, nowMS: nowMS)
        } else {
            title = model.timeRange.shortLabel(nowMS: nowMS)
        }
        timeFilterBtn.configure(
            title: title, isActive: model.timeRange.isActive, isOpen: model.timePanelMode != nil,
            canStepForward: model.canStepTimeRangeForward)
    }

    private func renderDualPaneCaptions() {
        let fgApp = model.context?.appName ?? ""
        primaryPaneHeader.title = fgApp.isEmpty ? "My Screen" : "My Screen · \(HUDTheme.isolate(fgApp))"
        if let ctx = model.companionContext {
            let parts = [ctx.appName, ctx.title].filter { !$0.isEmpty }.map(HUDTheme.isolate)
            let stamp = model.companionMoment.map { " · \(HUDTheme.stamp($0.timeMS))" } ?? ""
            companionPaneHeader.title =
                parts.isEmpty
                ? "Background Call Window\(stamp)" : "Background · \(parts.joined(separator: " — "))\(stamp)"
        } else {
            companionPaneHeader.title = "Background Call Window"
        }
    }

    private func renderScreenHeader() {
        let time = model.currentMoment?.timeMS ?? model.playheadMS
        var app = ""
        var place = ""
        var bundle: String?
        if let context = model.context, context.frameID == model.currentMoment?.id {
            app = context.appName
            place = context.title.isEmpty ? context.url : context.title
            bundle = context.bundleID
        } else if model.captureOff != nil {
            app = model.insideScreenRemoval ? TimelineGap.removedLabel : "Capture off"
        }
        let title = NSMutableAttributedString(
            string: HUDTheme.isolate(app),
            attributes: [.font: HUDTheme.font(13, .semibold), .foregroundColor: HUDTheme.primaryText])
        if !place.isEmpty {
            title.append(
                NSAttributedString(
                    string: "  " + HUDTheme.isolate(place),
                    attributes: [.font: HUDTheme.font(12.5), .foregroundColor: HUDTheme.secondaryText]))
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        title.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: title.length))
        screenHeaderTitle.attributedStringValue = title
        if let bundle {
            screenHeaderIcon.isHidden = false
            screenHeaderIcon.image = NSImage(
                systemSymbolName: HUDTheme.appSymbol(forBundle: bundle), accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12.5, weight: .regular))
        } else {
            screenHeaderIcon.isHidden = true
        }
        let known = model.currentMoment != nil || model.captureOff != nil
        screenHeaderTime.stringValue = known ? HUDTheme.stamp(time) : ""
        if model.isFullScreen {
            layoutScreenHeader(in: CGRect(x: 0, y: 0, width: bounds.width, height: Self.fullScreenBarHeight))
        } else if model.meeting == nil {
            layoutScreenHeader(
                in: CGRect(
                    x: model.sidebarCollapsed ? 0 : Self.listWidth, y: Self.topBarHeight,
                    width: bounds.width - (model.sidebarCollapsed ? 0 : Self.listWidth),
                    height: Self.screenHeaderHeight))
        }
    }

    private func renderStatus() {
        let searching = !model.query.isEmpty
        let none = railRows.isEmpty && !model.isSearching
        empty.isHidden = !none || model.sidebarCollapsed
        emptyIcon.isHidden = !none || model.sidebarCollapsed
        if none {
            let rangeHint =
                model.timeRange.isActive
                ? "No results in \(model.timeRange.shortLabel(nowMS: model.now()))" : nil
            empty.stringValue =
                model.isLinkQuery
                ? "Press Return to open this Recalld link."
                : model.searchFailed
                    ? "Search is unavailable"
                    : (rangeHint
                        ?? (searching ? "No matches. Press ⇥ to switch mode." : "Nothing recorded yet"))
            let symbol =
                model.searchFailed ? "exclamationmark.triangle" : (searching ? "text.magnifyingglass" : "clock")
            emptyIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 20, weight: .light))
        }
        if let toast = model.toast {
            toastPill.set(toast, color: model.toastSucceeded ? HUDTheme.accent : HUDTheme.warning)
            toastPill.isHidden = false
        } else if model.isLinkQuery {
            toastPill.set("Return to open link", color: HUDTheme.accent)
            toastPill.isHidden = false
        } else if model.isSearching {
            toastPill.set("Searching…", color: HUDTheme.accent)
            toastPill.isHidden = false
        } else if searching && model.deadlineReached {
            toastPill.set("\(model.results.count) results · partial", color: HUDTheme.warning)
            toastPill.isHidden = false
        } else {
            toastPill.set("")
            toastPill.isHidden = true
        }
        needsLayout = true
    }
}
