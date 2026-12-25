import AppKit
import RecalldCapture
import RecalldCore
import SwiftUI

/// Non-activating floating top-center frosted pill for on-demand "What did they just say?" (⌥⇧R).
@MainActor
public final class InstantRewindPanelController {
    private var panel: NSPanel?
    private let state = InstantRewindState()
    private var task: Task<Void, Never>?

    public init() {}

    public func trigger(perform: @escaping @Sendable () async throws -> InstantRewindResult) {
        task?.cancel()
        state.loading = true
        state.error = nil
        state.result = nil
        state.copied = false
        showPanel()
        task = Task { [weak self] in
            do {
                let res = try await perform()
                guard let self, !Task.isCancelled else { return }
                self.state.loading = false
                self.state.result = res
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.state.loading = false
                self.state.error = "No recent call audio available yet"
            }
        }
    }

    public func dismiss() {
        task?.cancel()
        task = nil
        panel?.orderOut(nil)
    }

    private func showPanel() {
        if panel == nil {
            let p = NSPanel(
                contentRect: CGRect(x: 0, y: 0, width: 460, height: 150),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered, defer: false)
            p.level = .floating
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            p.hidesOnDeactivate = false
            p.isMovableByWindowBackground = true
            let hosting = NSHostingController(
                rootView: InstantRewindPillView(state: state, onDismiss: { [weak self] in self?.dismiss() }))
            hosting.sizingOptions = .preferredContentSize
            p.contentViewController = hosting
            panel = p
        }
        guard let panel else { return }
        let screen =
            NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            ?? NSScreen.main ?? NSScreen.screens.first
        if let visible = screen?.visibleFrame {
            let width: CGFloat = 460
            let x = (visible.midX - width / 2).rounded()
            let y = (visible.maxY - 190).rounded()
            panel.setFrameOrigin(CGPoint(x: x, y: y))
        }
        panel.orderFrontRegardless()
    }
}

@MainActor
private final class InstantRewindState: ObservableObject {
    @Published var loading = false
    @Published var result: InstantRewindResult?
    @Published var error: String?
    @Published var copied = false
}

private struct InstantRewindPillView: View {
    @ObservedObject var state: InstantRewindState
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "gobackward.45")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(headerTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                if let speaker = state.result?.speaker, !speaker.isEmpty {
                    Text(speaker)
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                Spacer(minLength: 8)
                if let text = state.result?.text, !text.isEmpty {
                    Button {
                        let pb = NSPasteboard.general
                        pb.prepareForNewContents(with: [.currentHostOnly])
                        pb.setString(text, forType: .string)
                        state.copied = true
                    } label: {
                        Label(state.copied ? "Copied" : "Copy", systemImage: state.copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                }
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
            }

            if state.loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Transcribing last 45s locally on Apple Neural Engine…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            } else if let error = state.error {
                Text(error)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            } else if let result = state.result {
                let rtl = TextDirection.paragraph(result.text) == .rightToLeft
                ScrollView {
                    Text(result.text.isEmpty ? "No speech detected in the last 45 seconds." : result.text)
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(rtl ? .trailing : .leading)
                        .frame(maxWidth: .infinity, alignment: rtl ? .trailing : .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 180)
            }
        }
        .padding(14)
        .frame(width: 460)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.14), lineWidth: 1)
        )
    }

    private var headerTitle: String {
        if state.loading { return "Instant Rewind" }
        if let d = state.result?.durationSeconds { return "Last \(Int(d.rounded()))s" }
        return "Instant Rewind"
    }
}
