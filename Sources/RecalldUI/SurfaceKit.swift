import AppKit
import SwiftUI

/// The HUD palette in SwiftUI. The colors stay dynamic, so light, dark and Increase Contrast
/// follow the window they are drawn in.
@MainActor
enum Ink {
    static let shell = Color(nsColor: HUDTheme.shellSolid)
    static let shellWash = Color(nsColor: HUDTheme.shellWash)
    static let elevated = Color(nsColor: HUDTheme.elevated)
    static let inset = Color(nsColor: HUDTheme.inset)
    static let pane = Color(nsColor: HUDTheme.pane)
    static let sidebar = Color(nsColor: HUDTheme.sidebar)
    static let button = Color(nsColor: HUDTheme.button)
    static let hairline = Color(nsColor: HUDTheme.hairline)
    static let primary = Color(nsColor: HUDTheme.primaryText)
    static let secondary = Color(nsColor: HUDTheme.secondaryText)
    static let tertiary = Color(nsColor: HUDTheme.tertiaryText)
    static let accent = Color(nsColor: HUDTheme.accent)
    static let accentFill = Color(nsColor: HUDTheme.accentFill)
    static let accentWash = Color(nsColor: HUDTheme.accentWash)
    static let indigo = Color(nsColor: HUDTheme.color(.developer))
    static let teal = Color(nsColor: HUDTheme.color(.browser))
    static let success = Color(nsColor: HUDTheme.success)
    static let warning = Color(nsColor: HUDTheme.warning)
    static let danger = Color(nsColor: HUDTheme.danger)
}

// MARK: Surfaces

/// A one-point rim along the inside of a rounded shape. It goes through a plain `CGPath`, because
/// SwiftUI turns a rounded rectangle it recognizes into a layer border, and that one leaves
/// steps at the corners when it is drawn offscreen.
struct Rim: Shape {
    var radius: CGFloat = .infinity
    func path(in rect: CGRect) -> Path {
        let edge = rect.insetBy(dx: 0.5, dy: 0.5)
        let limit = min(edge.width, edge.height) / 2
        let outline = Path(
            roundedRect: edge, cornerRadius: min(radius - 0.5, limit), style: radius > limit ? .circular : .continuous)
        return Path(outline.cgPath)
    }
}

/// Whether glass has to give way to solid fills.
@MainActor
private func wantsSolid(_ reduceTransparency: Bool, _ contrast: ColorSchemeContrast) -> Bool {
    HUDTheme.overrides.map { $0.reduceTransparency || $0.highContrast }
        ?? (reduceTransparency || contrast == .increased)
}

/// The two levels content sits on: a card that lifts off the window and a well cut into it.
private struct Surface: ViewModifier {
    enum Level { case card, well }
    let level: Level
    let radius: CGFloat
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background {
            shape.fill(level == .card ? Ink.elevated : Ink.inset)
                .shadow(color: .black.opacity(level == .card ? (scheme == .dark ? 0.22 : 0.05) : 0), radius: 4, y: 1)
            Rim(radius: radius).stroke(Ink.hairline)
            // Dark cards catch light along the top. A light card has nothing brighter to catch.
            if level == .card, scheme == .dark {
                Rim(radius: radius).stroke(
                    LinearGradient(colors: [.white.opacity(0.10), .clear], startPoint: .top, endPoint: .center))
            }
        }
    }
}

/// Liquid Glass behind a tinted face. Reduce Transparency and Increase Contrast get the face
/// alone, opaque and with a stronger edge.
private struct GlassFace: ViewModifier {
    let radius: CGFloat
    let face: Color
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if wantsSolid(reduceTransparency, contrast) {
            content.background(face, in: shape).overlay { Rim(radius: radius).stroke(Ink.hairline) }
        } else {
            content.background(face.opacity(0.95), in: shape).glassEffect(.regular.interactive(), in: shape)
                .overlay {
                    Rim(radius: radius).stroke(
                        LinearGradient(
                            colors: [.white.opacity(0.28), .white.opacity(0.04)], startPoint: .top, endPoint: .bottom))
                }
        }
    }
}

/// The popover's own glass takes on whatever is behind it. The wash keeps quiet text legible on
/// top of it, as on the chassis of the HUD.
private struct ShellWash: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        content.background {
            (wantsSolid(reduceTransparency, contrast) ? Ink.shell : Ink.shellWash).ignoresSafeArea()
        }
    }
}

/// The one Liquid Glass surface of a window, for the thing it is about. The tint is a hint of
/// color from the top corner.
private struct HeroGlass: ViewModifier {
    let radius: CGFloat
    let tint: Color
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let wash = LinearGradient(
            colors: [tint.opacity(0.16), tint.opacity(0.03)], startPoint: .topLeading, endPoint: .bottomTrailing)
        if wantsSolid(reduceTransparency, contrast) {
            content.background(Ink.elevated, in: shape).overlay { Rim(radius: radius).stroke(Ink.hairline) }
        } else {
            content.background(wash, in: shape).background(Ink.elevated.opacity(0.6), in: shape)
                .glassEffect(.regular, in: shape)
                .overlay {
                    Rim(radius: radius).stroke(
                        LinearGradient(
                            colors: [tint.opacity(0.45), tint.opacity(0.08)], startPoint: .topLeading,
                            endPoint: .bottomTrailing))
                }
        }
    }
}

extension View {
    func heroGlass(radius: CGFloat = 20, tint: Color = Ink.accent) -> some View {
        modifier(HeroGlass(radius: radius, tint: tint))
    }
    func card(radius: CGFloat = HUDTheme.cardRadius) -> some View { modifier(Surface(level: .card, radius: radius)) }
    func well(radius: CGFloat = 10) -> some View { modifier(Surface(level: .well, radius: radius)) }
    func shellWash() -> some View { modifier(ShellWash()) }
    /// Secondary chrome steps back while another window is in front.
    func quietWhenInactive() -> some View { modifier(QuietWhenInactive()) }
}

private struct QuietWhenInactive: ViewModifier {
    @Environment(\.appearsActive) private var active
    func body(content: Content) -> some View { content.opacity(active ? 1 : 0.55) }
}

// MARK: Small parts

/// A state in words, in a tinted capsule. The symbol carries the state without color.
struct StatusPill: View {
    let text: String
    var symbol: String?
    var tone = Ink.secondary
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .bold)) }
            Text(verbatim: text).font(.system(size: 10.5, weight: .semibold).monospacedDigit())
        }
        .foregroundStyle(tone).lineLimit(1).fixedSize()
        .padding(.horizontal, 8).frame(height: 20)
        .background(tone.opacity(0.13), in: .capsule)
        .overlay { Rim().stroke(tone.opacity(contrast == .increased ? 0.8 : 0.30)) }
        .accessibilityElement(children: .combine)
    }
}

/// How much of something is used or done.
struct ShareCapsule: View {
    let share: Double
    var height: CGFloat = 6
    var body: some View {
        Capsule().fill(Ink.inset).overlay { Rim().stroke(Ink.hairline) }
            .overlay(alignment: .leading) {
                GeometryReader { track in
                    Capsule().fill(
                        LinearGradient(colors: [Ink.accentFill, Ink.accent], startPoint: .leading, endPoint: .trailing)
                    )
                    .frame(width: share > 0 ? max(track.size.height, track.size.width * share) : 0)
                    .shadow(color: Ink.accent.opacity(0.45), radius: 3)
                }
            }
            .frame(height: height).accessibilityHidden(true)
    }
}

/// A shortcut as one key: a lower lip and a cap a point above it, like the HUD's shortcut bar.
struct Keycap: View {
    let key: String
    /// On the cobalt button the cap is frosted white instead of recessed.
    var onAccent = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        Text(Self.legend(key)).foregroundStyle(onAccent ? .white : Ink.primary)
            .padding(.horizontal, 7).frame(height: KeycapBar.capHeight)
            .background {
                if onAccent {
                    shape.fill(.white.opacity(0.18))
                    Rim(radius: 5).stroke(.white.opacity(0.30))
                } else {
                    shape.fill(Color(nsColor: HUDTheme.keycapEdge))
                    shape.fill(Ink.shell).padding(.bottom, 1)
                    shape.fill(Ink.inset).padding(.bottom, 1)
                    Rim(radius: 5).stroke(Ink.hairline).padding(.bottom, 1)
                }
            }
            .fixedSize()
    }

    /// Words in SF Mono, key symbols in the text face, where they have their full size.
    private static func legend(_ key: String) -> AttributedString {
        key.reduce(into: AttributedString()) { text, character in
            var piece = AttributedString(String(character))
            piece.font =
                character.isASCII
                ? .system(size: 10.5, weight: .medium, design: .monospaced) : .system(size: 11.5, weight: .medium)
            if !character.isASCII { piece.kern = 1.5 }
            text += piece
        }
    }
}

/// A symbol in a softly tinted tile, for the head of a card or a row.
struct SymbolTile: View {
    let symbol: String
    var tone = Ink.accent
    var size: CGFloat = 28

    var body: some View {
        Image(systemName: symbol).font(.system(size: size * 0.48, weight: .medium)).foregroundStyle(tone)
            .frame(width: size, height: size)
            .background(tone.opacity(0.14), in: .rect(cornerRadius: size * 0.28, style: .continuous))
            .accessibilityHidden(true)
    }
}

// MARK: Buttons

/// `primary` is the one cobalt action of a surface. The others are quiet.
struct FaceButtonStyle: ButtonStyle {
    var primary = false
    var height: CGFloat = 32

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, primary: primary, height: height)
    }

    private struct Face: View {
        let configuration: Configuration
        let primary: Bool
        let height: CGFloat
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            configuration.label
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(primary ? .white : Ink.primary)
                .padding(.horizontal, 12).frame(minHeight: height)
                .background(.white.opacity(hovering && enabled ? (primary ? 0.12 : 0.06) : 0), in: shape)
                .modifier(GlassFace(radius: 10, face: primary ? Ink.accentFill : Ink.button))
                .opacity(enabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
                .contentShape(shape)
                .onHover { hovering = $0 }
        }
    }
}
