import AppKit

/// Small controls shared by the HUD and the meeting player. None of them takes keyboard
/// focus: the search field stays first responder for the life of the panel.
@MainActor
func hudLabel(_ size: CGFloat, _ weight: NSFont.Weight = .regular, color: NSColor, digits: Bool = false) -> NSTextField
{
    let label = NSTextField(labelWithString: "")
    label.font = digits ? HUDTheme.digits(size, weight) : HUDTheme.font(size, weight)
    label.textColor = color
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    label.refusesFirstResponder = true
    return label
}

extension NSTextField {
    /// The width that shows the current string without truncation.
    var textWidth: CGFloat { (cell?.cellSize.width ?? 0).rounded(.up) + 1 }
}

/// A round or pill-shaped button that answers the pointer.
final class HUDButton: NSButton {
    enum Look {
        /// Only the symbol, for use inside another control.
        case bare
        /// A quiet disc on a card.
        case quiet
        /// The one cobalt button of a surface.
        case primary
    }

    var onClick: (() -> Void)?
    private let look: Look
    private let pointSize: CGFloat
    private var symbol = ""
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    /// Drawn faint but still clickable: the model explains why nothing plays.
    var dimmed = false {
        didSet {
            guard dimmed != oldValue else { return }
            tint()
            needsDisplay = true
        }
    }

    init(symbol: String? = nil, title: String = "", tip: String, look: Look = .bare, pointSize: CGFloat = 13) {
        self.look = look
        self.pointSize = pointSize
        super.init(frame: .zero)
        isBordered = false
        refusesFirstResponder = true
        focusRingType = .none
        target = self
        action = #selector(clicked)
        toolTip = tip
        setAccessibilityLabel(tip)
        if let symbol {
            imagePosition = .imageOnly
            setSymbol(symbol)
        } else {
            setTitle(title)
        }
        tint()
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    private func tint() {
        contentTintColor =
            switch look {
            case _ where dimmed: HUDTheme.tertiaryText
            case .bare: HUDTheme.secondaryText
            case .quiet: HUDTheme.primaryText
            case .primary: HUDTheme.onAccent
            }
    }

    func setTitle(_ text: String) {
        let color: NSColor =
            switch look {
            case _ where dimmed: HUDTheme.tertiaryText
            case .bare: HUDTheme.secondaryText
            case .quiet: HUDTheme.primaryText
            case .primary: HUDTheme.onAccent
            }
        attributedTitle = NSAttributedString(
            string: text,
            attributes: [.font: HUDTheme.digits(11.5, .semibold), .foregroundColor: color])
    }

    func setSymbol(_ name: String) {
        guard name != symbol else { return }
        symbol = name
        image = NSImage(systemSymbolName: name, accessibilityDescription: toolTip)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: .semibold))
    }

    override func draw(_ dirtyRect: NSRect) {
        if let context = NSGraphicsContext.current?.cgContext {
            let radius = bounds.height / 2
            switch look {
            case .bare:
                if hovering { HUDTheme.drawSurface(bounds, radius: radius, fill: HUDTheme.hairline, in: context) }
            case .quiet:
                let fill = hovering ? HUDTheme.raised : HUDTheme.inset
                HUDTheme.drawSurface(bounds, radius: radius, fill: fill, lit: hovering, in: context)
            case .primary:
                let fill = dimmed ? HUDTheme.inset : HUDTheme.accent
                HUDTheme.drawSurface(
                    bounds, radius: radius, fill: fill, lit: true, light: NSColor(white: 1, alpha: 0.3), in: context)
                if hovering, !dimmed {
                    context.addPath(HUDTheme.squircle(bounds, radius))
                    context.setFillColor(CGColor(gray: 1, alpha: 0.12))
                    context.fillPath()
                }
            }
        }
        super.draw(dirtyRect)
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    @objc private func clicked() { onClick?() }
}

/// A recessed capsule holding mutually exclusive segments: one click selects. The raised thumb
/// slides to the choice unless motion is reduced.
final class ChipGroup: NSView {
    var onSelect: ((Int) -> Void)?
    private(set) var titles: [String]
    var selected = 0 {
        didSet {
            guard selected != oldValue else { return }
            labels.needsDisplay = true
            moveThumb(animated: true)
            setAccessibilityValue(titles.indices.contains(selected) ? titles[selected] : nil)
        }
    }
    private static let font = HUDTheme.font(11.5, .medium)
    private let padding: CGFloat
    private let inset: CGFloat = 3
    private let well: SurfaceView
    private let thumb: SurfaceView
    private let labels = Labels()

    /// The segment titles, above the thumb.
    private final class Labels: NSView {
        weak var group: ChipGroup?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard let group else { return }
            for (index, frame) in group.chipFrames.enumerated() {
                let text = NSAttributedString(
                    string: group.titles[index],
                    attributes: [
                        .font: ChipGroup.font,
                        .foregroundColor: index == group.selected ? HUDTheme.primaryText : HUDTheme.secondaryText,
                    ])
                let size = text.size()
                text.draw(
                    at: CGPoint(
                        x: (frame.midX - size.width / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded()))
            }
        }
    }

    init(titles: [String], label: String, height: CGFloat = 28, padding: CGFloat = 11) {
        self.titles = titles
        self.padding = padding
        well = SurfaceView(HUDTheme.inset, radius: height / 2)
        thumb = SurfaceView(HUDTheme.raised, radius: height / 2 - 3)
        super.init(frame: .zero)
        labels.group = self
        for view in [well, thumb, labels] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel(label)
        setAccessibilityValue(titles.first)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // The thumb and the well are decoration. Every click belongs to the group.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    private var widths: [CGFloat] {
        titles.map { ($0 as NSString).size(withAttributes: [.font: Self.font]).width.rounded(.up) + 2 * padding }
    }

    /// Segment rectangles, left to right, inside the well.
    var chipFrames: [CGRect] {
        var x = inset
        return widths.map { width in
            defer { x += width }
            return CGRect(x: x, y: inset, width: width, height: max(0, bounds.height - 2 * inset))
        }
    }

    var fittingWidth: CGFloat { widths.reduce(0, +) + 2 * inset }

    override func layout() {
        super.layout()
        well.frame = bounds
        labels.frame = bounds
        moveThumb(animated: false)
    }

    private func moveThumb(animated: Bool) {
        let frames = chipFrames
        guard frames.indices.contains(selected) else { return }
        guard animated, !HUDTheme.reduceMotion, window?.isVisible == true else {
            thumb.frame = frames[selected]
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            thumb.animator().frame = frames[selected]
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = chipFrames.firstIndex(where: { $0.insetBy(dx: 0, dy: -inset).contains(point) }) else {
            return
        }
        onSelect?(index)
    }
}

/// A micro-badge: a source, an engine or a state, in a hairline capsule.
final class PillView: NSView {
    private(set) var text = ""
    private var color: NSColor?
    private let font: NSFont
    private let lamp: Bool
    private var padding: CGFloat { lamp ? 9 : 6 }
    private var lead: CGFloat { lamp ? 12 : 0 }

    /// `lamp` puts a small glowing dot before the text, for live status.
    init(size: CGFloat = 9.5, lamp: Bool = false) {
        font = HUDTheme.digits(size, .semibold)
        self.lamp = lamp
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Without a color the pill is neutral.
    func set(_ text: String, color: NSColor? = nil) {
        guard text != self.text || color != self.color else { return }
        self.text = text
        self.color = color
        isHidden = text.isEmpty
        setAccessibilityValue(text)
        needsDisplay = true
    }

    var fittingWidth: CGFloat {
        text.isEmpty
            ? 0 : (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 2 * padding + lead
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !text.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        HUDTheme.drawSurface(
            bounds, radius: bounds.height / 2, fill: color?.withAlphaComponent(0.13) ?? HUDTheme.inset,
            rim: color?.withAlphaComponent(HUDTheme.highContrast ? 0.8 : 0.30) ?? HUDTheme.hairline, in: context)
        if lamp {
            let center = CGPoint(x: padding + 3, y: bounds.midY)
            let light = (color ?? HUDTheme.tertiaryText)
            context.saveGState()
            if color != nil { context.setShadow(offset: .zero, blur: 5, color: light.cgColor) }
            context.setFillColor(light.cgColor)
            context.fillEllipse(in: CGRect(x: center.x - 3, y: center.y - 3, width: 6, height: 6))
            context.restoreGState()
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let label = NSAttributedString(
            string: text,
            attributes: [
                .font: font, .foregroundColor: color ?? HUDTheme.secondaryText, .paragraphStyle: style,
            ])
        let height = label.size().height
        label.draw(
            in: CGRect(
                x: padding + lead, y: ((bounds.height - height) / 2).rounded(),
                width: bounds.width - 2 * padding - lead + 1, height: height))
    }
}

/// Every shortcut of the HUD as a row of keycaps with quiet labels. Hints that do not fit are
/// left out from the end.
final class KeycapBar: NSView {
    struct Hint: Equatable {
        let key, label: String
    }

    static let hints = [
        Hint(key: "↑↓", label: "Results"), Hint(key: "←→", label: "Moments"), Hint(key: "⇥", label: "Mode"),
        Hint(key: "⌘C", label: "Copy"), Hint(key: "⌘↩", label: "Open"), Hint(key: "⌘K", label: "Actions"),
        Hint(key: "Space", label: "Play"), Hint(key: "Esc", label: "Close"),
    ]
    static let capHeight: CGFloat = 20
    private static let keyFont = HUDTheme.mono(10.5)
    /// SF Mono squeezes these into one narrow cell. The text face draws them at full size.
    private static let glyphFont = HUDTheme.font(11.5, .medium)
    private static let labelFont = HUDTheme.font(11)

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue(Self.hints.map { $0.key + " " + $0.label }.joined(separator: ", "))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Cap and label positions of the hints that fit in `width`.
    static func placements(in width: CGFloat) -> [(hint: Hint, cap: CGRect, labelX: CGFloat)] {
        var x: CGFloat = 0
        var result: [(Hint, CGRect, CGFloat)] = []
        for hint in hints {
            let cap = max(capHeight, capWidth(hint.key))
            let label = (hint.label as NSString).size(withAttributes: [.font: labelFont]).width.rounded(.up)
            guard x + cap + 6 + label <= width else { break }
            result.append((hint, CGRect(x: x, y: 0, width: cap, height: capHeight), x + cap + 6))
            x += cap + 6 + label + 14
        }
        return result
    }

    static func capWidth(_ key: String) -> CGFloat { legend(key).size().width.rounded(.up) + 12 }

    /// The print on a cap: words and letters in SF Mono, key symbols a little larger.
    private static func legend(_ key: String) -> NSAttributedString {
        let text = NSMutableAttributedString()
        for (index, character) in key.enumerated() {
            let symbol = !character.isASCII
            var attributes: [NSAttributedString.Key: Any] = [
                .font: symbol ? glyphFont : keyFont, .foregroundColor: HUDTheme.primaryText,
            ]
            if symbol, index < key.count - 1 { attributes[.kern] = 1.5 }
            text.append(NSAttributedString(string: String(character), attributes: attributes))
        }
        return text
    }

    /// One key: a lower lip, then the cap sitting a point above it.
    static func drawCap(_ key: String, in rect: CGRect, context: CGContext) {
        context.addPath(HUDTheme.squircle(rect, 5))
        context.setFillColor(HUDTheme.keycapEdge.cgColor)
        context.fillPath()
        let cap = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height - 1)
        // The cap is slightly translucent. An opaque base keeps the lip from shining through.
        context.addPath(HUDTheme.squircle(cap, 5))
        context.setFillColor(HUDTheme.shellSolid.cgColor)
        context.fillPath()
        HUDTheme.drawSurface(cap, radius: 5, fill: HUDTheme.inset, in: context)
        let text = legend(key)
        let size = text.size()
        text.draw(at: CGPoint(x: cap.midX - size.width / 2, y: ((cap.height - size.height) / 2).rounded() + cap.minY))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        for item in Self.placements(in: bounds.width) {
            Self.drawCap(item.hint.key, in: item.cap, context: context)
            let label = NSAttributedString(
                string: item.hint.label, attributes: [.font: Self.labelFont, .foregroundColor: HUDTheme.secondaryText])
            label.draw(at: CGPoint(x: item.labelX, y: ((Self.capHeight - label.size().height) / 2).rounded()))
        }
    }
}
