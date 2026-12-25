import AppKit
import CoreGraphics
import SwiftUI

/// Native vector rendering of Recalld's Apple Pro Studio "Time-Slice Prism" (B3b) mark:
/// three diagonally cascading translucent screen slabs sliced vertically by a precision
/// playhead beam with a chamfered pentagon cap.
enum RecalldBrandMark {
    enum BadgeKind: Equatable, Sendable {
        case live
        case paused
        case backlogged
        case attention
        case demo
    }

    static func badge(for state: MenuHealthState?, demo: Bool) -> BadgeKind {
        if demo { return .demo }
        switch state {
        case .recording: return .live
        case .paused, nil: return .paused
        case .backlogged: return .backlogged
        case .permissionRequired, .storageTight, .degraded: return .attention
        }
    }

    /// Crisp 18x18pt macOS template menu bar icon echoing B3b's 3-slab cascade + playhead.
    @MainActor static func menuBarImage(for badge: BadgeKind) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let s = min(rect.width, rect.height)
            let baseAlpha: CGFloat = badge == .paused ? 0.56 : 1.0

            // Three diagonally cascading screen slabs (bottom-left origin in AppKit).
            let slabs: [(CGRect, CGFloat, CGFloat)] = [
                // (rect, fillAlpha, strokeAlpha) — back (top-left) -> middle -> front (bottom-right)
                (CGRect(x: 1.4, y: 8.6, width: 8.6, height: 5.4), 0.14, 0.58),
                (CGRect(x: 3.8, y: 5.7, width: 9.0, height: 5.6), 0.24, 0.78),
                (CGRect(x: 6.2, y: 2.8, width: 9.2, height: 5.8), 0.36, 0.96),
            ]
            for (slab, fillA, strokeA) in slabs {
                let path = CGPath(roundedRect: slab, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
                ctx.setFillColor(NSColor.black.withAlphaComponent(fillA * baseAlpha).cgColor)
                ctx.addPath(path)
                ctx.fillPath()
                ctx.setStrokeColor(NSColor.black.withAlphaComponent(strokeA * baseAlpha).cgColor)
                ctx.setLineWidth(1.05)
                ctx.addPath(path)
                ctx.strokePath()
            }

            // Signature B3b vertical playhead line + chamfered pentagon cap.
            let xMid: CGFloat = 9.0
            ctx.setFillColor(NSColor.black.withAlphaComponent(baseAlpha).cgColor)
            let beam = CGRect(x: xMid - 0.75, y: 1.2, width: 1.5, height: 12.6)
            ctx.addPath(CGPath(roundedRect: beam, cornerWidth: 0.75, cornerHeight: 0.75, transform: nil))
            ctx.fillPath()

            let cap = CGMutablePath()
            cap.move(to: CGPoint(x: xMid - 2.1, y: 16.8))
            cap.addLine(to: CGPoint(x: xMid + 2.1, y: 16.8))
            cap.addLine(to: CGPoint(x: xMid + 2.1, y: 14.9))
            cap.addLine(to: CGPoint(x: xMid, y: 13.4))
            cap.addLine(to: CGPoint(x: xMid - 2.1, y: 14.9))
            cap.closeSubpath()
            ctx.addPath(cap)
            ctx.fillPath()

            // Crisp corner indicator for non-recording states (punched out cleanly for 18pt legibility).
            switch badge {
            case .live:
                break
            case .paused:
                let box = CGRect(x: 11.4, y: 0.6, width: 6.2, height: 6.2)
                ctx.setBlendMode(.clear)
                ctx.fillEllipse(in: box.insetBy(dx: -0.9, dy: -0.9))
                ctx.setBlendMode(.normal)
                ctx.setFillColor(NSColor.black.cgColor)
                ctx.fill(CGRect(x: 12.7, y: 1.5, width: 1.4, height: 4.4))
                ctx.fill(CGRect(x: 15.0, y: 1.5, width: 1.4, height: 4.4))
            case .backlogged:
                let dot = CGRect(x: 13.0, y: 12.8, width: 4.2, height: 4.2)
                ctx.setBlendMode(.clear)
                ctx.fillEllipse(in: dot.insetBy(dx: -1.0, dy: -1.0))
                ctx.setBlendMode(.normal)
                ctx.setFillColor(NSColor.black.cgColor)
                ctx.fillEllipse(in: dot)
            case .attention:
                let dot = CGRect(x: 11.8, y: 0.8, width: 5.6, height: 5.6)
                ctx.setBlendMode(.clear)
                ctx.fillEllipse(in: dot.insetBy(dx: -0.9, dy: -0.9))
                ctx.setBlendMode(.normal)
                ctx.setFillColor(NSColor.black.cgColor)
                ctx.fillEllipse(in: dot)
                ctx.setBlendMode(.clear)
                ctx.fill(CGRect(x: 14.1, y: 3.3, width: 1.0, height: 2.0))
                ctx.fillEllipse(in: CGRect(x: 14.1, y: 1.8, width: 1.0, height: 1.0))
            case .demo:
                let ring = CGRect(x: 12.6, y: 12.6, width: 4.4, height: 4.4)
                ctx.setBlendMode(.clear)
                ctx.fillEllipse(in: ring.insetBy(dx: -0.9, dy: -0.9))
                ctx.setBlendMode(.normal)
                ctx.setStrokeColor(NSColor.black.cgColor)
                ctx.setLineWidth(1.2)
                ctx.strokeEllipse(in: ring)
            }
            _ = s
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// Space-Black Liquid Glass squircle echoing Recalld's B3b Apple Pro Studio app icon,
/// used in the menu bar popover header and Onboarding welcome view.
struct PrismEmblemView: View {
    var size: CGFloat = 38
    var beamTint: Color = Color(red: 0.34, green: 0.65, blue: 1.0)
    var ambientTint: Color? = nil
    var livePulse: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bright = false

    var body: some View {
        let radius = size * 0.255
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            if let ambientTint {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [ambientTint.opacity(0.42), ambientTint.opacity(0)],
                            center: .center, startRadius: size * 0.22, endRadius: size * 0.66)
                    )
                    .frame(width: size * 1.24, height: size * 1.24)
                    .opacity(bright ? 1 : 0.68)
            }
            ZStack {
                // Space Black anodized aluminum squircle
                shape.fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.145, green: 0.165, blue: 0.215),
                            Color(red: 0.055, green: 0.065, blue: 0.095),
                        ],
                        startPoint: .top, endPoint: .bottom))

                // Three diagonally cascading Liquid Glass screen slabs
                slab(width: size * 0.48, height: size * 0.30, fill: .white.opacity(0.08), rim: .white.opacity(0.24))
                    .offset(x: -size * 0.10, y: -size * 0.08)
                slab(width: size * 0.49, height: size * 0.31, fill: .white.opacity(0.14), rim: .white.opacity(0.36))
                    .offset(x: 0, y: size * 0.03)
                slab(width: size * 0.50, height: size * 0.32, fill: .white.opacity(0.22), rim: .white.opacity(0.55))
                    .offset(x: size * 0.09, y: size * 0.14)

                // Precision vertical optical playhead beam
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [.white.opacity(0.95), beamTint, beamTint.opacity(0.85)],
                            startPoint: .top, endPoint: .bottom)
                    )
                    .frame(width: max(1.8, size * 0.058), height: size * 0.64)
                    .shadow(color: beamTint.opacity(0.85), radius: size * 0.09)
                    .offset(y: size * 0.06)

                // Chamfered brushed-silver pentagon playhead cap
                PlayheadCapShape()
                    .fill(
                        LinearGradient(
                            colors: [Color(white: 0.96), Color(white: 0.72)],
                            startPoint: .top, endPoint: .bottom)
                    )
                    .overlay(PlayheadCapShape().stroke(.white.opacity(0.55), lineWidth: 0.5))
                    .frame(width: size * 0.155, height: size * 0.145)
                    .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                    .offset(y: -size * 0.25)
            }
            .frame(width: size, height: size)
            .clipShape(shape)
            .overlay {
                shape.inset(by: 0.5).stroke(
                    LinearGradient(
                        colors: [.white.opacity(0.32), .white.opacity(0.06)],
                        startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.9)
            }
            .shadow(color: .black.opacity(0.36), radius: size * 0.14, y: size * 0.06)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .onAppear {
            guard livePulse, !(HUDTheme.overrides?.reduceMotion ?? reduceMotion) else { return }
            withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) { bright = true }
        }
    }

    private func slab(width: CGFloat, height: CGFloat, fill: Color, rim: Color) -> some View {
        let r = max(2.2, height * 0.22)
        return RoundedRectangle(cornerRadius: r, style: .continuous)
            .fill(fill)
            .overlay {
                RoundedRectangle(cornerRadius: r, style: .continuous)
                    .stroke(
                        LinearGradient(colors: [rim, rim.opacity(0.28)], startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.75)
            }
            .frame(width: width, height: height)
    }
}

private struct PlayheadCapShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * 0.62))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.62))
        p.closeSubpath()
        return p
    }
}
