import AppKit
import QuartzCore
import RecalldCore
import SwiftUI

/// Pure projection between `RCL1` coordinates and a view. Both OCR engines store upright,
/// normalized, top-left boxes, so the only inputs are the displayed image rectangle and
/// whether the view's own origin is at the top.
public enum FrameGeometry {
    /// The largest rectangle of the image's aspect ratio centered in `bounds`, snapped to
    /// device pixels so a Retina frame never lands on a half pixel.
    public static func aspectFit(imageSize: CGSize, in bounds: CGRect, scale: CGFloat = 1) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let ratio = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let pixel = max(scale, 1)
        let width = (imageSize.width * ratio * pixel).rounded(.down) / pixel
        let height = (imageSize.height * ratio * pixel).rounded(.down) / pixel
        let x = ((bounds.midX - width / 2) * pixel).rounded() / pixel
        let y = ((bounds.midY - height / 2) * pixel).rounded() / pixel
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Applies an interactive zoom scale (`1.0...6.0`) and clamped pan offset to a base
    /// `aspectFit` rectangle, keeping the zoomed image pinned cleanly inside `viewport` when
    /// zoomed out or clamped to edges when zoomed in.
    public static func zoomedRect(
        base: CGRect, zoom: CGFloat, pan: CGPoint, viewport: CGRect
    ) -> (rect: CGRect, clampedPan: CGPoint) {
        guard base.width > 0, base.height > 0 else { return (.zero, .zero) }
        let z = min(6.0, max(1.0, zoom))
        guard z > 1.001 else { return (base, .zero) }
        let w = base.width * z
        let h = base.height * z
        let maxPanX = max(0, (w - viewport.width) / 2)
        let maxPanY = max(0, (h - viewport.height) / 2)
        let cx = min(maxPanX, max(-maxPanX, pan.x))
        let cy = min(maxPanY, max(-maxPanY, pan.y))
        let originX = base.midX - w / 2 + cx
        let originY = base.midY - h / 2 + cy
        return (CGRect(x: originX, y: originY, width: w, height: h), CGPoint(x: cx, y: cy))
    }

    public static func rect(for box: LineBox, in fitted: CGRect, flipped: Bool = false) -> CGRect {
        rect(
            normalized: CGRect(
                x: Double(box.minX) / 65535, y: Double(box.minY) / 65535,
                width: max(0, Double(box.maxX) - Double(box.minX)) / 65535,
                height: max(0, Double(box.maxY) - Double(box.minY)) / 65535),
            in: fitted, flipped: flipped)
    }

    public static func rect(normalized box: CGRect, in fitted: CGRect, flipped: Bool = false) -> CGRect {
        let height = box.height * fitted.height
        let top = box.minY * fitted.height
        return CGRect(
            x: fitted.minX + box.minX * fitted.width,
            y: flipped ? fitted.minY + top : fitted.maxY - top - height,
            width: box.width * fitted.width, height: height)
    }

    /// The topmost, smallest box under a point. `slop` forgives a near miss on a thin line.
    public static func hitTest(
        _ point: CGPoint, lines: [LineBox], in fitted: CGRect, flipped: Bool = false, slop: CGFloat = 2
    ) -> Int? {
        var best: (index: Int, area: CGFloat)?
        for (index, line) in lines.enumerated() {
            let frame = rect(for: line, in: fitted, flipped: flipped)
            guard frame.insetBy(dx: -slop, dy: -slop).contains(point) else { continue }
            let area = frame.width * frame.height
            if best.map({ area < $0.area }) ?? true { best = (index, area) }
        }
        return best?.index
    }

    /// Where a byte range sits inside its line box, as a normalized rectangle. A left-to-right
    /// line grows from the left edge and a Hebrew line from the right. Lines mixing both
    /// directions return nil, because their visual order is not their logical order.
    public static func span(of match: Range<Int>, in line: LineBox, text: String) -> CGRect? {
        let lower = max(match.lowerBound, Int(line.start)) - Int(line.start)
        let upper = min(match.upperBound, Int(line.start) + Int(line.length)) - Int(line.start)
        let bytes = Array(text.utf8)
        guard lower < upper, upper <= bytes.count else { return nil }
        let direction = TextDirection.line(text)
        guard direction != .mixed else { return nil }
        func advance(_ slice: ArraySlice<UInt8>) -> Double {
            String(decoding: slice, as: UTF8.self).reduce(0) { total, character in
                total + (character.unicodeScalars.contains { $0.properties.isEmojiPresentation } ? 2 : 1)
            }
        }
        let total = advance(bytes[...])
        guard total > 0 else { return nil }
        let from = advance(bytes[..<lower]) / total
        let to = advance(bytes[..<upper]) / total
        let minX = Double(line.minX) / 65535
        let width = max(0, Double(line.maxX) - Double(line.minX)) / 65535
        let x = direction == .rightToLeft ? minX + width * (1 - to) : minX + width * from
        return CGRect(
            x: x, y: Double(line.minY) / 65535, width: width * (to - from),
            height: max(0, Double(line.maxY) - Double(line.minY)) / 65535)
    }

    /// All line indices whose bounding box overlaps `selection` (view coordinates, bottom-left
    /// origin), ordered in natural reading order (top-to-bottom, left-to-right).
    public static func linesIntersecting(
        _ selection: CGRect, lines: [LineBox], in fitted: CGRect, flipped: Bool = false
    ) -> [Int] {
        let box = selection.standardized.intersection(fitted)
        guard !box.isNull, !box.isEmpty else { return [] }
        return lines.enumerated().compactMap { idx, line -> (Int, CGRect)? in
            let r = rect(for: line, in: fitted, flipped: flipped)
            let inter = r.intersection(box)
            guard !inter.isNull, !inter.isEmpty else { return nil }
            let minH = min(r.height, box.height)
            guard minH <= 0 || inter.height >= minH * 0.30 else { return nil }
            return (idx, r)
        }.sorted { a, b in
            if abs(a.1.maxY - b.1.maxY) > 6 {
                return flipped ? a.1.minY < b.1.minY : a.1.maxY > b.1.maxY
            }
            return a.1.minX < b.1.minX
        }.map(\.0)
    }

    /// Converts a drag rectangle in `HistoricalFrameView` coordinates (bottom-left origin)
    /// into both normalized top-left `[0, 1]` coordinates and integer pixel coordinates of `imageSize`.
    public static func cropRegion(
        selection: CGRect, in fitted: CGRect, imageSize: CGSize
    ) -> (normalized: CGRect, pixels: CGRect)? {
        guard fitted.width > 0, fitted.height > 0, imageSize.width > 0, imageSize.height > 0 else { return nil }
        let clipped = selection.standardized.intersection(fitted)
        guard clipped.width >= 4, clipped.height >= 4 else { return nil }
        let nx = (clipped.minX - fitted.minX) / fitted.width
        let nw = clipped.width / fitted.width
        let ny = (fitted.maxY - clipped.maxY) / fitted.height
        let nh = clipped.height / fitted.height
        let normalized = CGRect(
            x: max(0, min(1, nx)), y: max(0, min(1, ny)),
            width: max(0, min(1 - max(0, nx), nw)), height: max(0, min(1 - max(0, ny), nh)))
        let pixels = CGRect(
            x: (normalized.minX * imageSize.width).rounded(.down),
            y: (normalized.minY * imageSize.height).rounded(.down),
            width: max(1, (normalized.width * imageSize.width).rounded()),
            height: max(1, (normalized.height * imageSize.height).rounded())
        ).intersection(CGRect(origin: .zero, size: imageSize))
        guard pixels.width >= 2, pixels.height >= 2 else { return nil }
        return (normalized, pixels)
    }
}

/// The frame surface. A layer-hosting view with:
/// 1. Preview-style Live Text character-by-character selection (English LTR + Hebrew RTL + mixed BiDi)
/// 2. Smooth cursor-anchored image zoom (`1×...6×`) & two-finger pan
/// 3. Option-drag cropped PNG copy & instant on-demand bilingual OCR on unindexed regions
public final class HistoricalFrameView: NSView {
    public struct Overlay: Equatable, Sendable {
        /// Every line that can be hit-tested, in `RCL1` order.
        public var lines: [LineBox] = []
        /// Indexes into `lines` holding a query hit. The first one is what ⌘C copies.
        public var matched: [Int] = []
        /// Normalized rectangles pinpointing hits inside single-direction lines.
        public var spans: [CGRect] = []
        public var selected: Int?
        public var selectedLines: [Int] = []
        public init(
            lines: [LineBox] = [], matched: [Int] = [], spans: [CGRect] = [],
            selected: Int? = nil, selectedLines: [Int] = []
        ) {
            self.lines = lines
            self.matched = matched
            self.spans = spans
            self.selected = selected
            self.selectedLines = selectedLines
        }
    }

    public static let minZoom: CGFloat = 1.0
    public static let maxZoom: CGFloat = 6.0

    /// Room between the stage and the picture, where its shadow falls.
    public var stageInset: CGFloat = 6 { didSet { if stageInset != oldValue { needsLayout = true } } }
    /// Square corners along the top, for a stage that sits below a header in the same card.
    public var squareTop = false { didSet { if squareTop != oldValue { needsLayout = true } } }
    public var onLineClick: ((Int) -> Void)?
    public var onLinesSelected: (([Int]) -> Void)?
    public var onClearSelection: (() -> Void)?
    public var onDoubleClick: (() -> Void)?
    /// Fires on a clean un-dragged single click (no text selection created/cleared, no crop),
    /// used by dual-window HUD mode to focus a clicked screen pane naturally.
    public var onSingleClick: (() -> Void)?
    public var onCopyLiveText: ((String) -> Void)?
    public var onFindEverywhere: ((String) -> Void)?
    public var onLiveTextSelectionChange: ((String?) -> Void)?
    public var onZoomChange: ((CGFloat) -> Void)?
    public var onCropImage: ((CGImage) -> Void)?
    public var onCropText: ((CGImage, CGRect) -> Void)?
    public private(set) var overlay = Overlay()
    public private(set) var fidelity = FrameFidelity.exact
    public private(set) var baseFittedRect = CGRect.zero
    public private(set) var fittedRect = CGRect.zero
    public private(set) var note: String?
    public private(set) var zoomScale: CGFloat = 1.0
    public private(set) var panOffset = CGPoint.zero
    public private(set) var liveSelection: LiveTextSelection?

    public var selectedLiveText: String? {
        guard let liveSelection, !liveSelection.isEmpty else { return nil }
        let text = liveEngine.text(for: liveSelection)
        return text.isEmpty ? nil : text
    }

    public var hasLiveTextSelection: Bool { selectedLiveText != nil }
    public var isZoomed: Bool { zoomScale > 1.001 }

    var visibleImagePixels: CGRect? {
        guard isZoomed, let displayedImage else { return nil }
        let size = CGSize(width: displayedImage.width, height: displayedImage.height)
        return FrameGeometry.cropRegion(selection: bounds, in: fittedRect, imageSize: size)?.pixels
    }

    private static let pictureRadius: CGFloat = 6
    private static let lineRadius: CGFloat = 5

    private let shadowLayer = CALayer()
    private let rimLayer = CALayer()
    private let imageLayer = CALayer()
    private let dimLayer = CALayer()
    private let vignette = CAShapeLayer()
    private let halo = CAShapeLayer()
    private let boxes = CALayer()
    private let liveSelectionLayer = CALayer()
    private let cropLayer = CALayer()
    private let pill = CALayer()
    private let pillText = CATextLayer()
    private let zoomBadge = CALayer()
    private let zoomBadgeText = CATextLayer()
    private let placeholder = CATextLayer()
    private let placeholderIcon = CALayer()
    private let outline = CAShapeLayer()
    private var pixelSize = CGSize.zero
    private var displayedImage: CGImage?
    private var displayedFrameID: Int64?
    private var currentGeometry: FrameText?
    private var liveEngine = LiveTextEngine(geometry: nil)
    private var liveSelectionPool: [CALayer] = []
    private var pool: [CALayer] = []

    private enum DragMode {
        case none
        case liveText(anchor: LiveTextPosition)
        case crop(origin: CGPoint)
        case pan(origin: CGPoint, startPan: CGPoint)
    }
    private var dragMode: DragMode = .none
    private var mouseDownPoint: CGPoint?
    private var hadSelectionAtMouseDown = false
    private typealias Crop = (image: CGImage, normalized: CGRect)

    public override init(frame: NSRect) {
        super.init(frame: frame)
        let root = CALayer()
        root.mask = outline
        layer = root
        wantsLayer = true
        for layer in [shadowLayer, rimLayer, imageLayer, dimLayer] {
            layer.cornerRadius = Self.pictureRadius
            layer.cornerCurve = .continuous
        }
        shadowLayer.shadowOffset = CGSize(width: 0, height: -6)
        shadowLayer.shadowRadius = 16
        rimLayer.borderWidth = 1
        imageLayer.masksToBounds = true
        imageLayer.contentsGravity = .resize
        imageLayer.minificationFilter = .trilinear
        imageLayer.magnificationFilter = .linear
        dimLayer.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        dimLayer.isHidden = true
        vignette.fillColor = CGColor(gray: 0, alpha: 0.10)
        vignette.isHidden = true
        halo.fillColor = nil
        halo.strokeColor = CGColor(gray: 0, alpha: 0.40)
        halo.lineWidth = 3
        halo.shadowOffset = .zero
        halo.shadowRadius = 3
        halo.shadowOpacity = 0.40
        halo.isHidden = true
        cropLayer.cornerRadius = 4
        cropLayer.cornerCurve = .continuous
        cropLayer.borderWidth = 1.5
        cropLayer.isHidden = true
        pill.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        pill.cornerRadius = 11
        pill.isHidden = true
        zoomBadge.backgroundColor = NSColor.black.withAlphaComponent(0.74).cgColor
        zoomBadge.cornerRadius = 10
        zoomBadge.isHidden = true
        for text in [pillText, placeholder, zoomBadgeText] {
            text.fontSize = 11.5
            text.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            text.alignmentMode = .center
        }
        zoomBadgeText.fontSize = 11
        zoomBadgeText.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        zoomBadgeText.foregroundColor = NSColor.white.cgColor
        pillText.foregroundColor = NSColor.white.cgColor
        placeholder.isWrapped = true
        placeholder.isHidden = true
        pill.addSublayer(pillText)
        zoomBadge.addSublayer(zoomBadgeText)
        for sublayer in [
            shadowLayer, imageLayer, dimLayer, vignette, rimLayer, halo, boxes, liveSelectionLayer, cropLayer,
        ] {
            root.addSublayer(sublayer)
        }
        for sublayer in [placeholderIcon, placeholder, pill, zoomBadge] { root.addSublayer(sublayer) }
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Captured screen")
        applyTheme()
    }

    private func applyTheme() {
        let dark = HUDTheme.isDark(effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = HUDTheme.canvas.cgColor
            placeholder.foregroundColor = HUDTheme.secondaryText.cgColor
            let icon = NSImage(systemSymbolName: "rectangle.slash", accessibilityDescription: nil)?
                .withSymbolConfiguration(
                    .init(pointSize: 24, weight: .light).applying(.init(paletteColors: [HUDTheme.tertiaryText])))
            placeholderIcon.contents = icon?.layerContents(forContentsScale: 2)
            placeholderIcon.bounds.size = icon?.size ?? .zero
            rimLayer.borderColor = (dark ? NSColor(white: 1, alpha: 0.09) : NSColor(white: 0, alpha: 0.12)).cgColor
            shadowLayer.shadowOpacity = dark ? 0.35 : 0.14
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        transaction {
            applyTheme()
            layoutBoxes()
            layoutLiveSelection()
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public func show(image: CGImage?, pixelSize: CGSize, fidelity: FrameFidelity, note: String?, frameID: Int64? = nil)
    {
        let size =
            pixelSize.width > 0 && pixelSize.height > 0
            ? pixelSize : image.map { CGSize(width: $0.width, height: $0.height) }
        transaction {
            // The same frame can be redrawn or upgraded from preview to full resolution mid-drag.
            let sameFrame = frameID.map { $0 == displayedFrameID } ?? (displayedImage === image)
            if !sameFrame || image == nil || fidelity == .approximate {
                dragMode = .none
                cropLayer.isHidden = true
                clearLiveSelection()
            }
            displayedFrameID = frameID
            displayedImage = image
            imageLayer.contents = image
            self.pixelSize = size ?? .zero
            self.fidelity = fidelity
            self.note = note
            relayout()
        }
    }

    public func setOverlay(_ overlay: Overlay) {
        guard overlay != self.overlay else { return }
        self.overlay = overlay
        transaction { layoutBoxes() }
    }

    /// Provides the frame's merged bilingual `FrameText` (`Vision` + `Rivok Hebrew`) so Live Text
    /// character-by-character selection works smoothly in English, Hebrew, and mixed Hebrish.
    public func setGeometry(_ geometry: FrameText?) {
        guard geometry != currentGeometry else { return }
        currentGeometry = geometry
        liveEngine = LiveTextEngine(geometry: geometry)
        clearLiveSelection(notify: true)
    }

    public func clearLiveSelection(notify: Bool = true) {
        if case .liveText = dragMode { dragMode = .none }
        guard liveSelection != nil else { return }
        liveSelection = nil
        transaction { layoutLiveSelection() }
        if notify { onLiveTextSelectionChange?(nil) }
    }

    /// Selects every indexed character on screen (Preview `⌘A`).
    @discardableResult
    public func selectAllLiveText() -> Bool {
        guard boxesVisible, let all = liveEngine.selectAll() else { return false }
        liveSelection = all
        transaction { layoutLiveSelection() }
        onLiveTextSelectionChange?(selectedLiveText)
        return true
    }

    // MARK: Image Zoom & Pan

    /// Sets zoom scale (`1.0...6.0`) anchored cleanly around `anchor` (in view coordinates).
    public func setZoom(_ target: CGFloat, anchor: CGPoint? = nil) {
        let clamped = min(Self.maxZoom, max(Self.minZoom, target))
        let previous = zoomScale
        guard abs(clamped - previous) > 0.0005 || (clamped <= 1.001 && panOffset != .zero) else { return }
        if clamped <= 1.001 {
            zoomScale = 1.0
            panOffset = .zero
        } else {
            let pt = anchor ?? CGPoint(x: bounds.midX, y: bounds.midY)
            // Keep the exact image pixel under `pt` stationary as scale changes.
            if fittedRect.width > 0, fittedRect.height > 0 {
                let normX = (pt.x - fittedRect.midX) / fittedRect.width
                let normY = (pt.y - fittedRect.midY) / fittedRect.height
                let nextW = baseFittedRect.width * clamped
                let nextH = baseFittedRect.height * clamped
                let desiredMidX = pt.x - normX * nextW
                let desiredMidY = pt.y - normY * nextH
                panOffset = CGPoint(x: desiredMidX - baseFittedRect.midX, y: desiredMidY - baseFittedRect.midY)
            }
            zoomScale = clamped
        }
        transaction { relayout() }
        onZoomChange?(zoomScale)
    }

    public func zoomBy(factor: CGFloat, anchor: CGPoint? = nil) {
        setZoom(zoomScale * factor, anchor: anchor)
    }

    public func resetZoom() {
        setZoom(1.0)
    }

    /// Handles trackpad pinch magnification directly over the screenshot.
    public func handleImageMagnify(_ event: NSEvent) {
        guard displayedImage != nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        let factor = max(0.5, 1 + event.magnification)
        zoomBy(factor: factor, anchor: point)
    }

    /// Two-finger smart zoom (double-tap trackpad) over the screenshot toggles `1×` <-> `2.4×`
    /// centered at the pointer.
    public func handleImageSmartMagnify(_ event: NSEvent) {
        guard displayedImage != nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        if isZoomed {
            resetZoom()
        } else {
            setZoom(2.4, anchor: point)
        }
    }

    /// Option+scroll zooms the screenshot around the pointer; plain two-finger scroll pans while zoomed.
    public func handleImageScroll(_ event: NSEvent) -> Bool {
        guard displayedImage != nil else { return false }
        let point = convert(event.locationInWindow, from: nil)
        if event.modifierFlags.contains(.option) {
            let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.008 : event.scrollingDeltaY * 0.08
            guard abs(delta) > 0.0005 else { return true }
            zoomBy(factor: max(0.6, min(1.5, exp(delta))), anchor: point)
            return true
        }
        if isZoomed {
            let dx = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.scrollingDeltaX * 14
            let dy = event.hasPreciseScrollingDeltas ? -event.scrollingDeltaY : -event.scrollingDeltaY * 14
            panOffset = CGPoint(x: panOffset.x + dx, y: panOffset.y + dy)
            transaction { relayout() }
            onZoomChange?(zoomScale)
            return true
        }
        return false
    }

    public override func layout() {
        super.layout()
        transaction { relayout() }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        for text in [pillText, placeholder, zoomBadgeText] { text.contentsScale = scale }
        for shape in [vignette, halo] { shape.contentsScale = scale }
        transaction { relayout() }
    }

    private func transaction(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    private func relayout() {
        outline.path = CGPath(rect: bounds, transform: nil)
        let inset = bounds.insetBy(dx: stageInset, dy: stageInset)
        let hasImage = imageLayer.contents != nil
        baseFittedRect = FrameGeometry.aspectFit(
            imageSize: pixelSize, in: inset, scale: window?.backingScaleFactor ?? 2)
        let zoomed = FrameGeometry.zoomedRect(
            base: baseFittedRect, zoom: zoomScale, pan: panOffset, viewport: bounds)
        fittedRect = zoomed.rect
        panOffset = zoomed.clampedPan

        imageLayer.frame = fittedRect
        imageLayer.isHidden = !hasImage
        dimLayer.frame = fittedRect
        dimLayer.isHidden = !hasImage || fidelity != .approximate
        for layer in [shadowLayer, rimLayer] {
            layer.frame = fittedRect
            layer.isHidden = !hasImage || fittedRect.width == 0 || isZoomed
        }
        shadowLayer.shadowPath = HUDTheme.squircle(CGRect(origin: .zero, size: fittedRect.size), Self.pictureRadius)
        for layer in [boxes, halo, vignette, liveSelectionLayer] { layer.frame = bounds }
        placeholder.isHidden = hasImage
        placeholderIcon.isHidden = hasImage
        placeholderIcon.position = CGPoint(x: bounds.midX, y: bounds.midY + 36)
        placeholder.string = note ?? "No screenshot stored for this moment"
        placeholder.frame = CGRect(x: 24, y: bounds.midY - 18, width: max(0, bounds.width - 48), height: 36)
        let label = hasImage ? note : nil
        pill.isHidden = label == nil
        if let label {
            pillText.string = label
            let width =
                (label as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium)])
                .width.rounded(.up) + 22
            pill.frame = CGRect(
                x: (bounds.midX - width / 2).rounded(), y: max(12, fittedRect.minY + 12), width: width, height: 22)
            pillText.frame = CGRect(x: 0, y: 3, width: width, height: 16)
        }
        zoomBadge.isHidden = !hasImage || !isZoomed
        if isZoomed {
            let zLabel = String(format: "%.0f%%", zoomScale * 100)
            zoomBadgeText.string = zLabel
            let w: CGFloat = 50
            zoomBadge.frame = CGRect(x: bounds.maxX - w - 12, y: 12, width: w, height: 20)
            zoomBadgeText.frame = CGRect(x: 0, y: 2.5, width: w, height: 15)
        }
        layoutBoxes()
        layoutLiveSelection()
    }

    private var boxesVisible: Bool { fidelity != .approximate && imageLayer.contents != nil && fittedRect.width > 0 }

    private func layoutBoxes() {
        var used = 0
        func next() -> CALayer {
            if used == pool.count {
                let layer = CALayer()
                layer.cornerCurve = .continuous
                pool.append(layer)
                boxes.addSublayer(layer)
            }
            used += 1
            let layer = pool[used - 1]
            layer.isHidden = false
            return layer
        }
        let strong = HUDTheme.highContrast
        let outlines = CGMutablePath()
        let matched = boxesVisible ? overlay.matched.filter(overlay.lines.indices.contains) : []
        for (order, index) in matched.enumerated() {
            let layer = next()
            let primary = order == 0
            layer.frame = frame(ofLine: index)
            Self.paint(
                layer, HUDTheme.highlight, edge: HUDTheme.highlightEdge, fill: strong ? 0.30 : (primary ? 0.22 : 0.14),
                stroke: strong ? 1 : (primary ? 0.82 : 0.55), width: strong ? 1.5 : 1.25)
            outlines.addPath(HUDTheme.squircle(layer.frame, Self.lineRadius))
        }
        if boxesVisible {
            for span in overlay.spans {
                let layer = next()
                let frame = FrameGeometry.rect(normalized: span, in: fittedRect)
                layer.frame = CGRect(x: frame.minX, y: frame.minY - 2, width: max(frame.width, 2), height: 2)
                layer.cornerRadius = 1
                layer.backgroundColor = HUDTheme.highlightEdge.cgColor
                layer.borderWidth = 0
            }
            if let selected = overlay.selected, overlay.lines.indices.contains(selected) {
                let layer = next()
                layer.frame = frame(ofLine: selected)
                Self.paint(layer, HUDTheme.activeLine, fill: strong ? 0.34 : 0.26, stroke: 1, width: strong ? 2 : 1.5)
                outlines.addPath(HUDTheme.squircle(layer.frame, Self.lineRadius))
            }
            for index in overlay.selectedLines where overlay.lines.indices.contains(index) && index != overlay.selected
            {
                let layer = next()
                layer.frame = frame(ofLine: index)
                Self.paint(layer, HUDTheme.activeLine, fill: strong ? 0.34 : 0.24, stroke: 0.95, width: 1.5)
                outlines.addPath(HUDTheme.squircle(layer.frame, Self.lineRadius))
            }
        }
        for layer in pool[used...] { layer.isHidden = true }
        halo.path = outlines
        halo.isHidden = outlines.isEmpty
        vignette.path =
            matched.isEmpty
            ? nil : HUDTheme.squircle(fittedRect, Self.pictureRadius).subtracting(outlines, using: .winding)
        vignette.isHidden = matched.isEmpty
    }

    /// Renders Preview-style native macOS blue text highlight rectangles over selected characters.
    private func layoutLiveSelection() {
        var used = 0
        func next() -> CALayer {
            if used == liveSelectionPool.count {
                let layer = CALayer()
                layer.cornerRadius = 2.5
                layer.cornerCurve = .continuous
                liveSelectionPool.append(layer)
                liveSelectionLayer.addSublayer(layer)
            }
            used += 1
            let layer = liveSelectionPool[used - 1]
            layer.isHidden = false
            return layer
        }
        if boxesVisible, let sel = liveSelection, !sel.isEmpty {
            let rects = liveEngine.highlightRects(for: sel, in: fittedRect)
            let fill = NSColor.selectedTextBackgroundColor.withAlphaComponent(0.42).cgColor
            for r in rects {
                let layer = next()
                layer.frame = r
                layer.backgroundColor = fill
                layer.borderWidth = 0
            }
        }
        for layer in liveSelectionPool[used...] { layer.isHidden = true }
    }

    private static func paint(
        _ layer: CALayer, _ color: NSColor, edge: NSColor? = nil, fill: CGFloat, stroke: CGFloat, width: CGFloat
    ) {
        layer.cornerRadius = lineRadius
        layer.backgroundColor = color.withAlphaComponent(fill).cgColor
        layer.borderColor = (edge ?? color).withAlphaComponent(stroke).cgColor
        layer.borderWidth = width
    }

    private func frame(ofLine index: Int) -> CGRect {
        FrameGeometry.rect(for: overlay.lines[index], in: fittedRect).insetBy(dx: -4, dy: -2)
    }

    /// Highlights currently drawn over the picture, for tests.
    var visibleHighlights: Int { pool.count { !$0.isHidden } }
    var dimsUnmatched: Bool { !vignette.isHidden }

    /// The clickable line under a point in view coordinates.
    public func lineIndex(at point: CGPoint) -> Int? {
        guard boxesVisible else { return nil }
        return FrameGeometry.hitTest(point, lines: overlay.lines, in: fittedRect)
    }

    // MARK: Mouse Interaction (Preview Live Text + Pan + Option-Crop)

    public override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        mouseDownPoint = point
        hadSelectionAtMouseDown = liveSelection != nil && !(liveSelection?.isEmpty ?? true)
        guard displayedImage != nil, fittedRect.contains(point) else {
            clearLiveSelection(notify: true)
            onClearSelection?()
            dragMode = .none
            return
        }

        // Option-drag starts an explicit region crop (PNG or on-demand bilingual OCR).
        if event.modifierFlags.contains(.option) {
            clearLiveSelection(notify: true)
            dragMode = .crop(origin: point)
            return
        }

        // Check Live Text hit first (when CoreText geometry is loaded).
        if boxesVisible, !liveEngine.isEmpty,
            let pos = liveEngine.position(at: point, in: fittedRect, allowNearest: false)
        {
            if event.clickCount >= 3 {
                liveSelection = liveEngine.lineSelection(at: pos)
                dragMode = .none
                transaction { layoutLiveSelection() }
                onLiveTextSelectionChange?(selectedLiveText)
                return
            }
            if event.clickCount == 2 {
                liveSelection = liveEngine.wordSelection(at: pos)
                dragMode = .none
                transaction { layoutLiveSelection() }
                onLiveTextSelectionChange?(selectedLiveText)
                return
            }
            // Shift-click extends the current Live Text selection, just like Preview!
            if event.modifierFlags.contains(.shift), let existing = liveSelection {
                liveSelection = LiveTextSelection(anchor: existing.anchor, extent: pos)
                dragMode = .liveText(anchor: existing.anchor)
                transaction { layoutLiveSelection() }
                onLiveTextSelectionChange?(selectedLiveText)
                return
            }
            // Single click on text begins a fresh character-level drag selection.
            liveSelection = LiveTextSelection(anchor: pos, extent: pos)
            dragMode = .liveText(anchor: pos)
            transaction { layoutLiveSelection() }
            onLiveTextSelectionChange?(nil)
            return
        }

        // Legacy fallback when no LiveTextEngine geometry is set (e.g. unit tests passing raw Overlay).
        if liveEngine.isEmpty {
            if event.clickCount >= 2 {
                dragMode = .none
                onDoubleClick?()
                return
            }
            if let index = lineIndex(at: point) {
                onLineClick?(index)
                dragMode = .none
                return
            }
        }

        // Click on empty background area: clear selection; double-click toggles zoom.
        clearLiveSelection(notify: true)
        onClearSelection?()
        if event.clickCount >= 2 {
            dragMode = .none
            if isZoomed {
                resetZoom()
            } else {
                setZoom(2.4, anchor: point)
            }
            return
        }
        // When zoomed and clicking empty margin, dragging pans (two-finger scroll also pans everywhere).
        // When unzoomed with Live Text present, clicking just outside a line margin still starts a
        // nearest-line text drag just like Preview, so dragging from slightly left/right of a bullet works!
        if isZoomed {
            dragMode = .pan(origin: point, startPan: panOffset)
            NSCursor.closedHand.set()
        } else if boxesVisible, !liveEngine.isEmpty,
            let nearest = liveEngine.position(at: point, in: fittedRect, allowNearest: true)
        {
            liveSelection = LiveTextSelection(anchor: nearest, extent: nearest)
            dragMode = .liveText(anchor: nearest)
            transaction { layoutLiveSelection() }
        } else if liveEngine.isEmpty {
            dragMode = .crop(origin: point)
        } else {
            dragMode = .none
        }
    }

    public override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        switch dragMode {
        case .none:
            return
        case .liveText(let anchor):
            guard boxesVisible,
                let extent = liveEngine.position(at: point, in: fittedRect, allowNearest: true)
            else { return }
            let next = LiveTextSelection(anchor: anchor, extent: extent)
            guard next != liveSelection else { return }
            liveSelection = next
            transaction { layoutLiveSelection() }
            onLiveTextSelectionChange?(selectedLiveText)
        case .pan(let origin, let startPan):
            panOffset = CGPoint(x: startPan.x + (point.x - origin.x), y: startPan.y + (point.y - origin.y))
            transaction { relayout() }
        case .crop(let origin):
            let raw = CGRect(
                x: min(origin.x, point.x), y: min(origin.y, point.y),
                width: abs(point.x - origin.x), height: abs(point.y - origin.y)
            ).intersection(fittedRect)
            guard raw.width >= 8 || raw.height >= 8 else { return }
            transaction {
                cropLayer.frame = raw
                cropLayer.backgroundColor = HUDTheme.accent.withAlphaComponent(0.14).cgColor
                cropLayer.borderColor = HUDTheme.accent.withAlphaComponent(0.88).cgColor
                cropLayer.isHidden = false
            }
        }
    }

    public override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let downPoint = mouseDownPoint
        let hadSel = hadSelectionAtMouseDown
        mouseDownPoint = nil
        hadSelectionAtMouseDown = false
        let mode = dragMode
        dragMode = .none
        let cleanSingleClick =
            event.clickCount == 1
            && !hadSel
            && event.modifierFlags.intersection([.option, .shift, .command, .control]).isEmpty
            && downPoint.map { hypot(point.x - $0.x, point.y - $0.y) < 4 } == true
            && fittedRect.contains(point)
        switch mode {
        case .none:
            if cleanSingleClick { onSingleClick?() }
        case .liveText:
            if let liveSelection, liveSelection.isEmpty {
                clearLiveSelection(notify: true)
                if cleanSingleClick { onSingleClick?() }
            } else {
                onLiveTextSelectionChange?(selectedLiveText)
            }
        case .pan:
            updateCursor(at: point)
            onZoomChange?(zoomScale)
        case .crop(let origin):
            if let image = displayedImage {
                let rect = CGRect(
                    x: min(origin.x, point.x), y: min(origin.y, point.y),
                    width: abs(point.x - origin.x), height: abs(point.y - origin.y))
                if rect.width >= 12, rect.height >= 12,
                    let region = FrameGeometry.cropRegion(
                        selection: rect, in: fittedRect,
                        imageSize: CGSize(width: image.width, height: image.height)),
                    let cropped = image.cropping(to: region.pixels)
                {
                    if event.modifierFlags.contains(.option) {
                        transaction { cropLayer.isHidden = true }
                        onCropImage?(cropped)
                        return
                    }
                    let menu = NSMenu(title: "Selection")
                    let copyText = NSMenuItem(
                        title: "Copy Text (Bilingual EN/HE OCR)", action: #selector(triggerCropText(_:)),
                        keyEquivalent: "")
                    copyText.target = self
                    copyText.representedObject = (cropped, region.normalized)
                    copyText.image = NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: nil)
                    let copyImg = NSMenuItem(
                        title: "Copy Cropped Image (PNG)", action: #selector(triggerCropImage(_:)), keyEquivalent: "")
                    copyImg.target = self
                    copyImg.representedObject = copyText.representedObject
                    copyImg.image = NSImage(systemSymbolName: "crop", accessibilityDescription: nil)
                    menu.addItem(copyText)
                    menu.addItem(copyImg)
                    NSMenu.popUpContextMenu(menu, with: event, for: self)
                } else if cleanSingleClick {
                    transaction { cropLayer.isHidden = true }
                    onSingleClick?()
                    return
                }
            }
            transaction { cropLayer.isHidden = true }
        }
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let image = displayedImage, fittedRect.contains(point) else { return super.menu(for: event) }
        let menu = NSMenu(title: "Frame")
        if let selected = selectedLiveText {
            let copySel = NSMenuItem(title: "Copy", action: #selector(triggerCopyLiveSelection), keyEquivalent: "")
            copySel.target = self
            copySel.representedObject = selected
            copySel.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            menu.addItem(copySel)
            if onFindEverywhere != nil {
                let find = NSMenuItem(
                    title: "Find Everywhere", action: #selector(findEverywhere(_:)), keyEquivalent: "")
                find.target = self
                find.representedObject = selected
                find.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
                menu.addItem(find)
            }
            menu.addItem(.separator())
        }
        if boxesVisible && !liveEngine.isEmpty {
            let selAll = NSMenuItem(
                title: "Select All Text", action: #selector(triggerSelectAllLiveText), keyEquivalent: "")
            selAll.target = self
            selAll.image = NSImage(systemSymbolName: "text.cursor", accessibilityDescription: nil)
            menu.addItem(selAll)
        }
        if isZoomed {
            let resetItem = NSMenuItem(
                title: "Actual Size (100%)", action: #selector(triggerResetZoom), keyEquivalent: "")
            resetItem.target = self
            resetItem.image = NSImage(
                systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: nil)
            menu.addItem(resetItem)
        } else {
            let zoomItem = NSMenuItem(title: "Zoom In (240%)", action: #selector(triggerZoomIn), keyEquivalent: "")
            zoomItem.target = self
            zoomItem.representedObject = NSValue(point: point)
            zoomItem.image = NSImage(systemSymbolName: "plus.magnifyingglass", accessibilityDescription: nil)
            menu.addItem(zoomItem)
        }
        menu.addItem(.separator())
        let ocrAll = NSMenuItem(
            title: "Re-read Frame (Bilingual EN/HE OCR)", action: #selector(triggerCropText(_:)), keyEquivalent: "")
        ocrAll.target = self
        ocrAll.representedObject = (image, CGRect(x: 0, y: 0, width: 1, height: 1))
        ocrAll.image = NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: nil)
        let copyImg = NSMenuItem(
            title: "Copy Frame Image (PNG)", action: #selector(triggerCropImage(_:)), keyEquivalent: "")
        copyImg.target = self
        copyImg.representedObject = ocrAll.representedObject
        copyImg.image = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
        menu.addItem(ocrAll)
        menu.addItem(copyImg)
        return menu
    }

    @objc private func findEverywhere(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String { onFindEverywhere?(text) }
    }

    @objc private func triggerCopyLiveSelection(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String { onCopyLiveText?(text) }
    }

    @objc private func triggerSelectAllLiveText() {
        _ = selectAllLiveText()
    }

    @objc private func triggerResetZoom() { resetZoom() }

    @objc private func triggerZoomIn(_ sender: NSMenuItem) {
        let pt = (sender.representedObject as? NSValue)?.pointValue
        setZoom(2.4, anchor: pt)
    }

    @objc private func triggerCropText(_ sender: NSMenuItem) {
        guard let crop = sender.representedObject as? Crop else { return }
        onCropText?(crop.image, crop.normalized)
    }

    @objc private func triggerCropImage(_ sender: NSMenuItem) {
        guard let crop = sender.representedObject as? Crop else { return }
        onCropImage?(crop.image)
    }

    private func updateCursor(at point: CGPoint) {
        guard displayedImage != nil, fittedRect.contains(point) else {
            NSCursor.arrow.set()
            return
        }
        if boxesVisible,
            (!liveEngine.isEmpty && liveEngine.hitTestLine(at: point, in: fittedRect) != nil)
                || (liveEngine.isEmpty && lineIndex(at: point) != nil)
        {
            NSCursor.iBeam.set()
        } else if isZoomed {
            NSCursor.openHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    public override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        updateCursor(at: point)
    }

    public override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
    }
}
