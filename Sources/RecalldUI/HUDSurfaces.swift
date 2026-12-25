import AppKit
import QuartzCore

/// A calibrated card: one fill, continuous corners and a rim. Everything that is read sits on
/// one of these, never on bare glass.
///
/// Fill, hairline and sheen are shapes cut from the same path. A layer's own border follows a
/// slightly different corner, which shows as a step where the curve meets the straight edge.
final class SurfaceView: NSView {
    private let fill: NSColor
    private let radius: CGFloat
    private let plate = CAShapeLayer()
    private let hairline = CAShapeLayer()
    /// Lit along the top edge and fading toward the bottom.
    private let sheen = CAGradientLayer()
    private let sheenEdge = CAShapeLayer()
    /// A soft cobalt halo, for the search field.
    var glows = false { didSet { needsDisplay = true } }

    init(_ fill: NSColor, radius: CGFloat) {
        self.fill = fill
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        for edge in [hairline, sheenEdge] {
            edge.fillColor = nil
            edge.lineWidth = 1
        }
        sheenEdge.strokeColor = .black
        sheen.mask = sheenEdge
        for shape in [plate, hairline, sheen] { layer?.addSublayer(shape) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    // AppKit calls this in the view's own appearance and again whenever that changes.
    override func updateLayer() {
        guard let layer, bounds.width > 2, bounds.height > 2 else { return }
        let dark = HUDTheme.isDark(effectiveAppearance)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for shape in [plate, hairline, sheen, sheenEdge] {
            shape.frame = bounds
            shape.contentsScale = window?.backingScaleFactor ?? 2
        }
        plate.path = HUDTheme.squircle(bounds, radius)
        plate.fillColor = fill.cgColor
        hairline.path = HUDTheme.squircle(bounds.insetBy(dx: 0.5, dy: 0.5), radius - 0.5)
        hairline.strokeColor = (glows ? HUDTheme.accent.withAlphaComponent(0.55) : HUDTheme.hairline).cgColor
        // Light surfaces end in a dark hairline, so their sheen sits just inside it. Dark ones
        // are drawn by light alone.
        let depth: CGFloat = dark ? 0.5 : 1.5
        sheenEdge.path = HUDTheme.squircle(bounds.insetBy(dx: depth, dy: depth), radius - depth)
        sheen.colors = [HUDTheme.specularTop.cgColor, HUDTheme.specularBottom.cgColor]
        let flipped = layer.contentsAreFlipped()
        sheen.startPoint = CGPoint(x: 0.5, y: flipped ? 0 : 1)
        sheen.endPoint = CGPoint(x: 0.5, y: flipped ? 1 : 0)
        sheen.isHidden = glows
        layer.shadowColor = HUDTheme.playheadGlow.cgColor
        layer.shadowOffset = .zero
        layer.shadowRadius = 7
        layer.shadowOpacity = glows ? (dark ? 0.38 : 0.26) : 0
        layer.shadowPath = glows ? HUDTheme.squircle(bounds, radius) : nil
    }

    override func setFrameSize(_ size: NSSize) {
        guard size != frame.size else { return }
        super.setFrameSize(size)
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }
}

/// A view whose origin is at the top, for manual layout.
class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Liquid Glass around a near-opaque fill. With Reduce Transparency or Increase Contrast the
/// same content sits on a solid card instead and no glass is drawn at all.
final class GlassCard: NSView {
    /// Holds the content. Lives inside the glass, or directly in this view when solid.
    let stage = FlippedView()
    private(set) var isSolid = false
    private let glass = NSGlassEffectView()
    private let wash, solid: SurfaceView

    init(radius: CGFloat, wash: NSColor, solid: NSColor, tint: NSColor? = nil, interactive: Bool = false) {
        self.wash = SurfaceView(wash, radius: radius)
        self.solid = SurfaceView(solid, radius: radius)
        super.init(frame: .zero)
        glass.style = .regular
        glass.cornerRadius = radius
        glass.tintColor = tint
        glass.effectIsInteractive = interactive
        stage.autoresizesSubviews = false
        stage.addSubview(self.wash)
        stage.addSubview(self.solid)
        addSubview(glass)
        glass.contentView = stage
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    /// Moves the stage between the glass and the solid card. Returns true when it moved, since
    /// a view that changes its superview loses the keyboard.
    @discardableResult
    func applyTheme() -> Bool {
        let next = HUDTheme.solidSurfaces
        wash.isHidden = next
        solid.isHidden = !next
        wash.needsDisplay = true
        solid.needsDisplay = true
        guard next != isSolid else { return false }
        isSolid = next
        if next {
            glass.contentView = nil
            glass.isHidden = true
            stage.removeFromSuperview()
            stage.translatesAutoresizingMaskIntoConstraints = true
            addSubview(stage)
        } else {
            stage.removeFromSuperview()
            glass.isHidden = false
            glass.contentView = stage
        }
        needsLayout = true
        return true
    }

    override func layout() {
        super.layout()
        if isSolid { stage.frame = bounds } else { glass.frame = bounds }
        wash.frame = bounds
        solid.frame = bounds
    }
}
