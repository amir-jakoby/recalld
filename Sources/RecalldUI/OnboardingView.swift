import AppKit
import RecalldCore
import SwiftUI

/// Setup: one page at a time, and one main button on each.
public struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject var installer: ModelInstaller
    @ObservedObject var hotKeys: HotKeyController
    let done: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public static let size = CGSize(width: 640, height: 640)

    public init(model: OnboardingModel, hotKeys: HotKeyController, done: @escaping () -> Void) {
        self.model = model
        installer = model.installer
        self.hotKeys = hotKeys
        self.done = done
    }

    public var body: some View {
        VStack(spacing: 0) {
            StepBar(step: model.step) { model.move(to: $0) }
                .padding(.horizontal, 28).padding(.top, 8)
            ZStack {
                page.id(model.step).transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .opacity(model.started ? 1 : 0)
        .background { Ink.shell.ignoresSafeArea() }
        .animation(.smooth(duration: reduceMotion ? 0.15 : 0.4), value: model.step)
        .task { await model.checkFileVault() }
        .task {
            // Status follows System Settings while the window is open. Checking never prompts.
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    @ViewBuilder private var page: some View {
        switch model.step {
        case .welcome: WelcomePage(model: model)
        case .screenRecording, .accessibility, .systemAudio, .microphone, .calendar:
            if let permission = model.step.permission { PermissionPage(model: model, permission: permission) }
        case .models: ModelsPage(installer: installer)
        case .ready: ReadyPage(model: model, installer: installer, hotKeys: hotKeys)
        }
    }

    private var footer: some View {
        HStack(spacing: 18) {
            if model.step != .welcome {
                Button {
                    model.back()
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                .buttonStyle(QuietLinkStyle()).accessibilityIdentifier("recalld.setup.back")
            }
            Spacer()
            if model.canSkip {
                Button("Skip for now") { model.skip() }
                    .buttonStyle(QuietLinkStyle()).accessibilityIdentifier("recalld.setup.skip")
            }
            // The main button of a permission sits on its card.
            if let title = footerTitle {
                Button {
                    let last = model.step == .ready
                    model.performPrimary()
                    if last { done() }
                } label: {
                    Text(title).frame(minWidth: 96)
                }
                .buttonStyle(FaceButtonStyle(primary: true, height: 36)).keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("recalld.setup.primary")
            }
        }
        .frame(height: 36).padding(.horizontal, 28).padding(.bottom, 24).padding(.top, 14)
    }

    private var footerTitle: String? {
        switch model.step {
        case .welcome: "Get Started"
        case .screenRecording, .accessibility, .systemAudio, .microphone, .calendar: nil
        case .models: model.canSkip ? nil : "Continue"
        case .ready: "Done"
        }
    }
}

// MARK: Progress

/// Welcome, Permissions, Models, Ready. Permissions fill one part per step.
private struct StepBar: View {
    let step: OnboardingStep
    let open: (OnboardingStep) -> Void

    var body: some View {
        HStack(spacing: 10) {
            ForEach(OnboardingStep.Stage.allCases, id: \.self) { stage in
                let current = stage == step.stage
                Button {
                    if !current, let first = stage.steps.first { open(first) }
                } label: {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 4) {
                            ForEach(stage.steps, id: \.self) { part in
                                ShareCapsule(share: part.index <= step.index ? 1 : 0, height: 4)
                            }
                        }
                        Text(stage.title).font(.system(size: 11, weight: current ? .semibold : .regular))
                            .foregroundStyle(current ? Ink.primary : Ink.secondary)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(stage.title)
                .accessibilityValue(current ? "Step \(step.index + 1) of \(OnboardingStep.allCases.count)" : "")
                .accessibilityAddTraits(current ? .isSelected : [])
                .accessibilityIdentifier("recalld.setup.stage.\(stage.title.lowercased())")
            }
        }
    }
}

/// Text that only turns into a button when it is needed.
private struct QuietLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration) }
    private struct Face: View {
        let configuration: Configuration
        @State private var hovering = false
        var body: some View {
            configuration.label.font(.system(size: 13)).foregroundStyle(hovering ? Ink.primary : Ink.secondary)
                .padding(.vertical, 6).contentShape(.rect)
                .opacity(configuration.isPressed ? 0.6 : 1).onHover { hovering = $0 }
        }
    }
}

// MARK: Welcome

private struct WelcomePage: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 18) {
                Emblem()
                VStack(alignment: .leading, spacing: 5) {
                    Text("Welcome to Recalld").font(.system(size: 26, weight: .semibold)).foregroundStyle(Ink.primary)
                        .accessibilityAddTraits(.isHeader)
                    Text("Search everything you have seen and heard on this Mac, in English and Hebrew.")
                        .font(.system(size: 13.5)).foregroundStyle(Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(22).heroGlass()
            Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    Fact(
                        "text.viewfinder", "Verbatim",
                        "Stored as it was, passwords included. Exclude apps in Settings.",
                        tint: Ink.indigo)
                    Fact(
                        "wifi.slash", "Only on this Mac",
                        "Recalld opens no connections. MCP clients you add can read the archive.", tint: Ink.accent)
                }
                GridRow {
                    Fact(
                        "eye.slash", "Hidden from Spotlight", "A folder only your account can read, never indexed.",
                        tint: Ink.teal)
                    fileVault
                }
            }
            // Rows take the height of their text, not of the window.
            .fixedSize(horizontal: false, vertical: true)
            demo
            if model.isBareBinary { BareBinaryNote() }
        }
        .padding(.horizontal, 28)
    }

    private var fileVault: Fact {
        switch model.fileVault {
        case true?: Fact("lock.fill", "FileVault is on", "Encrypted whenever this Mac is off.", tint: Ink.success)
        case false?:
            Fact(
                "lock.open.fill", "FileVault is off", "Anyone with this disk can read the archive. Turn FileVault on.",
                tint: Ink.warning)
        case nil:
            Fact("lock", "FileVault status unknown", "Check it in System Settings.", tint: Ink.secondary)
        }
    }

    private var demo: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("See it before you allow anything").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Ink.primary)
                if model.demo == .failed {
                    Text("The demo could not be prepared.").font(.system(size: 12)).foregroundStyle(Ink.danger)
                } else {
                    // The Hebrew word is isolated, so the text around it stays in English order.
                    Text(verbatim: "An invented morning. Search error[E0382] or \u{2067}שלום\u{2069}.")
                        .font(.system(size: 12)).foregroundStyle(Ink.secondary)
                }
            }
            Spacer(minLength: 0)
            Button {
                Task { await model.tryDemo() }
            } label: {
                // The label keeps its size while the demo is built, so nothing jumps.
                Text("Try Demo HUD").opacity(model.demo == .preparing ? 0 : 1)
                    .overlay { if model.demo == .preparing { ProgressView().controlSize(.small) } }
            }
            .buttonStyle(FaceButtonStyle()).fixedSize().disabled(model.demo == .preparing)
            .accessibilityIdentifier("recalld.setup.demo")
        }
        .padding(.horizontal, 14).padding(.vertical, 11).card()
    }
}

private struct Emblem: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        Image(systemName: "sparkle.magnifyingglass").font(.system(size: 28, weight: .medium)).foregroundStyle(.white)
            .frame(width: 62, height: 62)
            .background {
                shape.fill(
                    LinearGradient(
                        colors: [Ink.indigo, Ink.accentFill], startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .shadow(color: Ink.accent.opacity(0.45), radius: 14, y: 4)
            }
            .overlay {
                Rim(radius: 16).stroke(
                    LinearGradient(colors: [.white.opacity(0.45), .clear], startPoint: .top, endPoint: .center))
            }
            .accessibilityHidden(true)
    }
}

private struct Fact: View {
    let symbol, title, detail: String
    let tint: Color
    init(_ symbol: String, _ title: String, _ detail: String, tint: Color) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.tint = tint
    }
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            SymbolTile(symbol: symbol, tone: tint, size: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.primary)
                Text(detail).font(.system(size: 11.5)).foregroundStyle(Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).card()
        .accessibilityElement(children: .combine)
    }
}

/// Permissions belong to a signed app. A bare binary borrows the name of its terminal.
private struct BareBinaryNote: View {
    static let command = "./scripts/dev-sign-setup.sh && ./scripts/bundle.sh"
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill").font(.system(size: 13)).foregroundStyle(Ink.accent)
            VStack(alignment: .leading, spacing: 5) {
                Text(
                    "This is a bare binary, so macOS lists your terminal instead of Recalld. Build the signed Recalld.app to see it in System Settings alongside your other macOS apps."
                )
                .font(.system(size: 11.5)).foregroundStyle(Ink.primary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(verbatim: Self.command).font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Ink.secondary).textSelection(.enabled)
                    Spacer(minLength: 0)
                    Button(copied ? "Copied" : "Copy") {
                        copyLocally(Self.command, to: .general)
                        copied = true
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(Ink.accent.opacity(0.08), in: .rect(cornerRadius: 12, style: .continuous))
        .overlay { Rim(radius: 12).stroke(Ink.accent.opacity(0.25)) }
        .accessibilityIdentifier("recalld.setup.bare-binary")
    }
}

// MARK: Permissions

private struct PermissionPage: View {
    @ObservedObject var model: OnboardingModel
    let permission: Permission
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draggingApp = false
    @State private var pulse = false

    private var state: PermissionState { model.permissions[permission] }
    private var granted: Bool { state == .granted }
    private var asked: Bool { model.asked.contains(permission) }
    private var isStale: Bool { !granted && model.staleEntries.contains(permission) }
    private var showDragDrop: Bool { permission.supportsDragDrop && !model.isBareBinary && !granted }
    private var quietMotion: Bool { HUDTheme.overrides?.reduceMotion ?? reduceMotion }

    var body: some View {
        VStack(spacing: 0) {
            symbol.padding(.bottom, showDragDrop ? 16 : 22)
            Text(permission.title).font(.system(size: 24, weight: .semibold)).foregroundStyle(Ink.primary)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 7) {
                StatusPill(
                    text: permission.isRequired ? "Required" : "Optional",
                    tone: permission.isRequired ? Ink.accent : Ink.secondary)
                StatusPill(text: status.text, symbol: status.symbol, tone: status.tone)
                    .accessibilityIdentifier("recalld.setup.status")
            }
            .padding(.top, 9)
            Text(sentence).font(.system(size: 13.5)).foregroundStyle(Ink.secondary).lineSpacing(2)
                .multilineTextAlignment(.center).frame(
                    maxWidth: 420, minHeight: showDragDrop ? 38 : 56, alignment: .top
                )
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)
            if isStale {
                staleEntryBanner
                    .padding(.top, 12)
                    .transition(quietMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
            if showDragDrop {
                DragDropPermissionStage(
                    bundleURL: model.bundleURL, paneName: permission.settingsPaneName, tint: permission.tint,
                    emphasized: asked, dragging: $draggingApp
                )
                .padding(.top, 14)
                .transition(quietMotion ? .opacity : .scale(scale: 0.96).combined(with: .opacity))
            }
            Button {
                model.performPrimary()
            } label: {
                Text(title).frame(minWidth: 220)
            }
            .buttonStyle(FaceButtonStyle(primary: true, height: 42)).keyboardShortcut(.defaultAction)
            .disabled(model.justGranted)
            .accessibilityIdentifier("recalld.setup.primary")
            .padding(.top, showDragDrop ? 16 : 18)
            // Keeps its place, so the card does not grow when the link appears.
            Button("Open System Settings again") { model.openSettingsAgain() }
                .buttonStyle(QuietLinkStyle()).padding(.top, 6)
                .opacity(asked && !granted ? 1 : 0).disabled(!asked || granted).accessibilityHidden(!asked || granted)
        }
        .padding(.horizontal, 28).padding(.top, showDragDrop ? 26 : 40).padding(.bottom, 18)
        .frame(width: 552)
        .heroGlass(radius: 26, tint: granted ? Ink.success : permission.tint)
        .animation(.smooth(duration: 0.35), value: granted)
        .animation(.smooth(duration: 0.25), value: asked)
        .animation(.smooth(duration: 0.25), value: draggingApp)
        .animation(.smooth(duration: 0.25), value: isStale)
        .onAppear { startPulseIfNeeded() }
        .onChange(of: asked) { _, _ in startPulseIfNeeded() }
        .onChange(of: granted) { _, nowGranted in if nowGranted { pulse = false } }
    }

    private func startPulseIfNeeded() {
        guard asked, !granted, !quietMotion else {
            pulse = false
            return
        }
        pulse = false
        withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) { pulse = true }
    }

    /// The symbol of the permission turns into the checkmark.
    private var symbol: some View {
        let tone = granted ? Ink.success : permission.tint
        let ringSize: CGFloat = showDragDrop ? 72 : 88
        return ZStack {
            if asked, !granted, !quietMotion {
                Circle()
                    .stroke(tone.opacity(pulse ? 0.0 : 0.35), lineWidth: 1.5)
                    .frame(width: ringSize + (pulse ? 26 : 4), height: ringSize + (pulse ? 26 : 4))
            }
            Circle().fill(tone.opacity(0.14)).frame(width: ringSize, height: ringSize)
            Circle().inset(by: 0.5).stroke(tone.opacity(0.35)).frame(width: ringSize, height: ringSize)
            Image(systemName: granted ? "checkmark" : permission.symbol)
                .font(.system(size: showDragDrop ? 31 : 38, weight: .medium)).foregroundStyle(tone)
                .contentTransition(quietMotion ? .opacity : .symbolEffect(.replace.downUp))
                .symbolEffect(.bounce, options: quietMotion ? .speed(0) : .default, value: model.justGranted)
        }
        .frame(width: ringSize, height: ringSize)
        .shadow(color: tone.opacity(granted ? 0.45 : 0.18), radius: granted ? 18 : 10)
        .accessibilityHidden(true)
    }

    private var title: String {
        switch model.primary {
        case .advance: "Continue"
        case .grant: "Grant \(permission.shortTitle)"
        case .relaunch: "Relaunch & Continue"
        }
    }

    /// What it is for, and after the click what to do next.
    private var sentence: String {
        if draggingApp {
            return "Drop Recalld.app directly into the System Settings list."
        }
        guard asked, !granted else { return permission.purpose }
        return switch permission {
        case .screenRecording:
            "Drag Recalld.app into the list and toggle it on, then relaunch. Already listed from an older build? Remove it with − first."
        case .accessibility:
            "Drag Recalld.app into the list and toggle it on. Already listed from an older build? Remove it with − first."
        case .systemAudio:
            "Drag Recalld.app into Screen & System Audio Recording (or System Audio Recording Only below it)."
        case .microphone: "Choose Allow, or turn on Recalld in the list. This page notices by itself."
        case .calendar:
            "Choose Allow Full Access in the prompt, or turn on Recalld under Calendars. This page notices by itself."
        }
    }

    private var status: (text: String, symbol: String, tone: Color) {
        switch state {
        case .granted: ("Allowed", "checkmark", Ink.success)
        case .denied: ("Denied", "xmark", Ink.danger)
        case .missing, .unknown:
            if isStale {
                ("Needs refresh", "arrow.trianglehead.2.clockwise", Ink.warning)
            } else if asked {
                permission == .systemAudio ? ("Asked", "ellipsis", Ink.accent) : ("Waiting", "ellipsis", Ink.accent)
            } else {
                // Only a missing required permission asks for attention.
                (
                    state == .missing ? "Not allowed" : "Not asked yet", "circle.dotted",
                    permission.isRequired ? Ink.warning : Ink.secondary
                )
            }
        }
    }

    private var staleEntryBanner: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text("Stale entry from an older build")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.primary)
                Text("System Settings shows Recalld enabled, but macOS is rejecting this build's signature.")
                    .font(.system(size: 11)).foregroundStyle(Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button {
                Task { await model.clearStaleEntry(for: permission) }
            } label: {
                Text(model.resettingStale ? "Clearing…" : "Clear & Re-add")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .buttonStyle(FaceButtonStyle(height: 28)).fixedSize()
            .disabled(model.resettingStale)
            .accessibilityIdentifier("recalld.setup.clear-stale")
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Ink.warning.opacity(0.12), in: .rect(cornerRadius: 12, style: .continuous))
        .overlay { Rim(radius: 12).stroke(Ink.warning.opacity(0.35)) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recalld.setup.stale-warning")
    }
}

/// Interactive drag-and-drop stage: grab the real `Recalld.app` bundle tile on the left and drop
/// it straight onto the System Settings list, guided by a calm looping drop-and-toggle animation.
private struct DragDropPermissionStage: View {
    let bundleURL: URL
    let paneName: String
    let tint: Color
    let emphasized: Bool
    @Binding var dragging: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveringTile = false

    private var quietMotion: Bool { HUDTheme.overrides?.reduceMotion ?? reduceMotion }

    var body: some View {
        VStack(spacing: 8) {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: quietMotion || dragging)) { timeline in
                let phase = quietMotion ? 0.80 : cyclePhase(timeline.date)
                stageRow(phase: phase)
            }
            Text(
                dragging
                    ? "Release over the System Settings list to add Recalld."
                    : "Drag Recalld.app directly into System Settings — no + button needed."
            )
            .font(.system(size: 11)).foregroundStyle(dragging ? Ink.accent : Ink.secondary)
            .multilineTextAlignment(.center)
        }
    }

    /// Smooth 3.4-second loop: grab -> glide across -> drop & toggle ON -> rest.
    private func cyclePhase(_ date: Date) -> Double {
        let cycle = 3.4
        return date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: cycle) / cycle
    }

    private func stageRow(phase: Double) -> some View {
        // 0.00..0.16: lift tile; 0.16..0.56: glide across; 0.56..0.70: toggle ON; 0.70..1.00: hold & fade
        let glide = smoothstep((phase - 0.16) / 0.40)
        let dropped = phase >= 0.56
        let toggleOn = dragging ? true : (phase >= 0.60 && phase < 0.94)
        let ghostOpacity: Double =
            if quietMotion || dragging {
                0
            } else if phase < 0.14 {
                phase / 0.14
            } else if phase < 0.60 {
                1
            } else if phase < 0.70 {
                1 - (phase - 0.60) / 0.10
            } else {
                0
            }
        let tileLift: CGFloat = dragging ? 1.04 : (hoveringTile ? 1.02 : 1.0)

        return ZStack {
            HStack(spacing: 12) {
                draggableTile
                    .scaleEffect(tileLift)
                flowChevrons(phase: phase)
                settingsPreview(toggleOn: toggleOn, highlight: dropped || dragging)
            }
            .padding(.horizontal, 12).padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(dragging ? tint.opacity(0.10) : Ink.inset)
                Rim(radius: 16).stroke(
                    dragging ? tint.opacity(0.55) : (emphasized ? tint.opacity(0.32) : Ink.hairline),
                    lineWidth: dragging ? 1.2 : 1)
            }

            // Gliding miniature Recalld icon cue lifting off the left app icon onto the Settings row.
            if ghostOpacity > 0.01 {
                let startX: CGFloat = -194
                let endX: CGFloat = 112
                let x = startX + (endX - startX) * CGFloat(glide)
                let arcY = -20 * sin(CGFloat(glide) * .pi) + CGFloat(glide) * 18
                ZStack(alignment: .bottomTrailing) {
                    MiniAppBadge(bundleURL: bundleURL, size: 28)
                        .shadow(color: tint.opacity(0.45), radius: 8, y: 3)
                    Image(systemName: "hand.point.up.left.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                        .offset(x: 7, y: 7)
                }
                .scaleEffect(0.92 + 0.12 * sin(CGFloat(glide) * .pi))
                .opacity(ghostOpacity)
                .offset(x: x, y: arcY)
                .allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var draggableTile: some View {
        ZStack {
            HStack(spacing: 8) {
                MiniAppBadge(bundleURL: bundleURL, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bundleURL.lastPathComponent)
                        .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Ink.primary)
                        .lineLimit(1).minimumScaleFactor(0.85)
                    HStack(spacing: 4) {
                        Image(systemName: "hand.draw").font(.system(size: 10))
                        Text(dragging ? "Dragging…" : "Drag me").font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(dragging ? tint : Ink.secondary)
                }
                Spacer(minLength: 2)
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Ink.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 9)
            .frame(width: 194)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Ink.elevated)
                    .shadow(
                        color: tint.opacity(dragging || hoveringTile ? 0.30 : 0.12), radius: dragging ? 10 : 5, y: 2)
                Rim(radius: 12).stroke(
                    dragging || hoveringTile ? tint.opacity(0.65) : Ink.hairline, lineWidth: dragging ? 1.4 : 1)
            }
            // Transparent AppKit NSDraggingSource overlay so macOS System Settings receives a real
            // file-URL NSDraggingSession identical to dragging from Finder.
            AppDragSourceView(bundleURL: bundleURL) { active in
                dragging = active
            }
            .frame(width: 194, height: 56)
        }
        .onHover { hoveringTile = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Drag \(bundleURL.lastPathComponent) into System Settings")
        .accessibilityHint("Grab and drop onto the System Settings list to allow \(paneName).")
        .accessibilityIdentifier("recalld.setup.drag-app")
    }

    private func flowChevrons(phase: Double) -> some View {
        HStack(spacing: 2) {
            ForEach(0..<3, id: \.self) { index in
                let offset = Double(index) * 0.10
                let wave =
                    quietMotion
                    ? 0.85 : max(0.22, sin(((phase - offset) * 2.5).truncatingRemainder(dividingBy: 1) * .pi))
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(tint.opacity(dragging ? 0.95 : wave))
            }
        }
        .frame(width: 28)
        .accessibilityHidden(true)
    }

    private func settingsPreview(toggleOn: Bool, highlight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Circle().fill(Color.red.opacity(0.65)).frame(width: 5, height: 5)
                Circle().fill(Color.yellow.opacity(0.65)).frame(width: 5, height: 5)
                Circle().fill(Color.green.opacity(0.65)).frame(width: 5, height: 5)
                Text(paneName)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Ink.secondary)
                    .lineLimit(1).truncationMode(.tail)
                    .padding(.leading, 3)
            }
            // Quiet placeholder row above
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 3, style: .continuous).fill(Ink.tertiary.opacity(0.35)).frame(
                    width: 12, height: 12)
                Capsule().fill(Ink.tertiary.opacity(0.28)).frame(width: 68, height: 5)
                Spacer()
                Capsule().fill(Ink.tertiary.opacity(0.24)).frame(width: 18, height: 10)
            }
            .padding(.horizontal, 6).padding(.vertical, 3)

            // Highlighted Recalld drop row with live mini toggle
            HStack(spacing: 6) {
                MiniAppBadge(bundleURL: bundleURL, size: 14)
                Text("Recalld.app").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Ink.primary)
                Spacer()
                ZStack(alignment: toggleOn ? .trailing : .leading) {
                    Capsule()
                        .fill(toggleOn ? Ink.accentFill : Ink.tertiary.opacity(0.35))
                        .frame(width: 22, height: 12)
                    Circle()
                        .fill(.white)
                        .frame(width: 9, height: 9)
                        .padding(1.5)
                }
                .animation(quietMotion ? nil : .spring(response: 0.28, dampingFraction: 0.72), value: toggleOn)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(highlight || toggleOn ? tint.opacity(0.16) : Ink.elevated.opacity(0.7))
            )
            .overlay {
                Rim(radius: 6).stroke(highlight || toggleOn ? tint.opacity(0.55) : Ink.hairline)
            }
        }
        .padding(8)
        .frame(width: 204)
        .background(Ink.elevated.opacity(0.85), in: .rect(cornerRadius: 11, style: .continuous))
        .overlay { Rim(radius: 11).stroke(Ink.hairline) }
        .accessibilityHidden(true)
    }

    private func smoothstep(_ value: Double) -> Double {
        let t = min(1, max(0, value))
        return t * t * (3 - 2 * t)
    }
}

/// Renders the real `.app` bundle icon when on disk, or Recalld's emblem gradient as fallback.
private struct MiniAppBadge: View {
    let bundleURL: URL
    let size: CGFloat

    var body: some View {
        let hasBundleIcon =
            FileManager.default.fileExists(atPath: bundleURL.appending(path: "Contents/Resources/AppIcon.icns").path)
        if hasBundleIcon {
            Image(nsImage: NSWorkspace.shared.icon(forFile: bundleURL.path))
                .resizable().interpolation(.high)
                .frame(width: size, height: size)
        } else {
            let corner = size * 0.24
            Image(systemName: "sparkle.magnifyingglass")
                .font(.system(size: size * 0.48, weight: .medium)).foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Ink.indigo, Ink.accentFill], startPoint: .topLeading, endPoint: .bottomTrailing
                            ))
                )
        }
    }
}

/// Native AppKit `NSDraggingSource` wrapper carrying `bundleURL as NSURL` so macOS System Settings
/// Privacy & Security lists accept direct drag-and-drop without clicking `+`.
struct AppDragSourceView: NSViewRepresentable {
    let bundleURL: URL
    let onDraggingChanged: (Bool) -> Void

    func makeNSView(context: Context) -> AppDragNSView {
        let view = AppDragNSView()
        view.bundleURL = bundleURL
        view.onDraggingChanged = onDraggingChanged
        return view
    }

    func updateNSView(_ view: AppDragNSView, context: Context) {
        view.bundleURL = bundleURL
        view.onDraggingChanged = onDraggingChanged
    }
}

final class AppDragNSView: NSView, NSDraggingSource {
    var bundleURL = Bundle.main.bundleURL
    var onDraggingChanged: (Bool) -> Void = { _ in }
    private var mouseDownPoint: NSPoint?
    private var sessionActive = false

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: sessionActive ? .closedHand : .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard !sessionActive else { return }
        let current = convert(event.locationInWindow, from: nil)
        if let start = mouseDownPoint, hypot(current.x - start.x, current.y - start.y) < 3 { return }
        let item = Self.draggingItem(for: bundleURL, at: current)
        sessionActive = true
        window?.invalidateCursorRects(for: self)
        NSCursor.closedHand.push()
        onDraggingChanged(true)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
    }

    static func draggingItem(for url: URL, at point: NSPoint) -> NSDraggingItem {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let preview = dragPreviewImage(for: url)
        let size = NSSize(width: 56, height: 56)
        item.setDraggingFrame(
            NSRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height),
            contents: preview)
        return item
    }

    private static func dragPreviewImage(for url: URL) -> NSImage {
        if FileManager.default.fileExists(atPath: url.appending(path: "Contents/Resources/AppIcon.icns").path) {
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 56, height: 56)
            return icon
        }
        let image = NSImage(size: NSSize(width: 56, height: 56), flipped: false) { rect in
            let inset = rect.insetBy(dx: 3, dy: 3)
            let path = NSBezierPath(roundedRect: inset, xRadius: 13, yRadius: 13)
            NSGradient(
                starting: NSColor(calibratedRed: 0.36, green: 0.29, blue: 0.96, alpha: 1),
                ending: NSColor(calibratedRed: 0.14, green: 0.40, blue: 0.96, alpha: 1))?.draw(in: path, angle: -45)
            let config = NSImage.SymbolConfiguration(pointSize: 24, weight: .medium).applying(
                .init(paletteColors: [.white]))
            if let sym = NSImage(systemSymbolName: "sparkle.magnifyingglass", accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            {
                let draw = NSRect(
                    x: inset.midX - sym.size.width / 2, y: inset.midY - sym.size.height / 2,
                    width: sym.size.width, height: sym.size.height)
                sym.draw(in: draw)
            }
            return true
        }
        return image
    }

    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        [.copy, .generic]
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if sessionActive {
            sessionActive = false
            NSCursor.pop()
            window?.invalidateCursorRects(for: self)
            onDraggingChanged(false)
        }
        mouseDownPoint = nil
    }
}

// MARK: Models

private struct ModelsPage: View {
    @ObservedObject var installer: ModelInstaller

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Bilingual models").font(.system(size: 24, weight: .semibold)).foregroundStyle(Ink.primary)
                    .accessibilityAddTraits(.isHeader)
                Text("Hebrew and speech are read on this Mac. Nothing is downloaded until you click Install.")
                    .font(.system(size: 13.5)).foregroundStyle(Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 4)
            ScrollView {
                ModelPackListView(installer: installer).padding(.horizontal, 18).padding(.top, 6).padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize).fixedSize(horizontal: false, vertical: true)
            .card(radius: 18)
        }
        .padding(.horizontal, 28)
    }
}

// MARK: Ready

private struct ReadyPage: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject var installer: ModelInstaller
    @ObservedObject var hotKeys: HotKeyController

    /// Without Screen Recording there is nothing to record.
    private var usable: Bool { model.permissions[.screenRecording] == .granted }

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 12) {
                let tone = usable ? Ink.success : Ink.warning
                Image(systemName: usable ? "checkmark" : "exclamationmark").font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(tone).frame(width: 76, height: 76).background(tone.opacity(0.14), in: .circle)
                    .overlay { Circle().inset(by: 0.5).stroke(tone.opacity(0.35)) }
                    .accessibilityHidden(true)
                Text(usable ? "Recalld is ready" : "One thing is missing").font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Ink.primary).accessibilityAddTraits(.isHeader)
                Text(
                    usable
                        ? "Capture starts only when you choose Start Capture in the menu bar."
                        : "Recalld cannot record until you allow Screen Recording."
                )
                .font(.system(size: 13.5)).foregroundStyle(Ink.secondary).multilineTextAlignment(.center)
                if let combo = hotKeys.active {
                    HStack(spacing: 7) {
                        Keycap(key: combo.title)
                        Text("opens Recall HUD from any app.").font(.system(size: 12)).foregroundStyle(Ink.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(maxWidth: .infinity).padding(.vertical, 24).padding(.horizontal, 20)
            .heroGlass(radius: 22, tint: usable ? Ink.success : Ink.warning)
            VStack(spacing: 0) {
                ForEach(Permission.allCases) { permission in
                    let state = model.permissions[permission]
                    // macOS keeps some answers to itself, so an unknown state is not called off.
                    let unknown = model.asked.contains(permission) ? "Asked" : "Not asked"
                    row(
                        permission.shortTitle, permission.symbol,
                        state == .granted ? "Allowed" : state == .unknown ? unknown : "Off",
                        state == .granted ? Ink.success : permission.isRequired ? Ink.warning : Ink.secondary,
                        OnboardingStep(rawValue: permission.rawValue))
                    Rectangle().fill(Ink.hairline).frame(height: 1).padding(.leading, 14)
                }
                row("Bilingual Models", "shippingbox.fill", models.text, models.tone, .models)
            }
            .card(radius: 14)
        }
        .padding(.horizontal, 28)
    }

    private var models: (text: String, tone: Color) {
        if installer.isBusy { return ("Installing", Ink.accent) }
        let count = ModelPack.allCases.count { installer[$0] == .installed }
        return (
            "\(count) of \(ModelPack.allCases.count) installed", installer.allInstalled ? Ink.success : Ink.secondary
        )
    }

    private func row(_ title: String, _ symbol: String, _ status: String, _ tone: Color, _ step: OnboardingStep?)
        -> some View
    {
        Button {
            if let step { model.move(to: step) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.secondary)
                    .frame(width: 20)
                Text(title).font(.system(size: 13)).foregroundStyle(Ink.primary)
                Spacer(minLength: 0)
                StatusPill(text: status, tone: tone)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(Ink.tertiary)
            }
            .padding(.horizontal, 14).frame(height: 38).contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}
