import SwiftUI

/// The three model packs with their downloads. Setup and Settings show this same list.
public struct ModelPackListView: View {
    @ObservedObject var installer: ModelInstaller
    @State private var showsCommand = false

    public init(installer: ModelInstaller) { self.installer = installer }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(ModelPack.allCases) { pack in
                PackRow(
                    pack: pack, state: installer[pack], install: { installer.install([pack]) },
                    cancel: { installer.cancel(pack) }, folders: installer.folders(of: pack))
                Rectangle().fill(Ink.hairline).frame(height: 1)
            }
            footer.padding(.top, 12)
        }
        .animation(.smooth(duration: 0.3), value: installer.states)
        // Without a group of its own, SwiftUI gives this name to every control inside and
        // theirs are lost.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recalld.models")
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let problem = installer.problem {
                Label(problem, systemImage: "externaldrive.badge.exclamationmark")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.warning)
                    .accessibilityIdentifier("recalld.models.problem")
            }
            HStack(alignment: .center, spacing: 14) {
                Text(
                    "English screen text works without these. Meeting transcripts need both speech packs."
                )
                .font(.system(size: 11.5)).foregroundStyle(Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if installer.isBusy {
                    Button("Cancel All") { installer.cancelAll() }
                        .buttonStyle(FaceButtonStyle(height: 32)).fixedSize()
                        .accessibilityIdentifier("recalld.models.cancel-all")
                } else if !installer.allInstalled {
                    Button("Install All (~\(transferSize(installer.remainingBytes)))") { installer.installAll() }
                        .buttonStyle(FaceButtonStyle(primary: true, height: 32)).fixedSize()
                        .accessibilityIdentifier("recalld.models.install-all")
                }
            }
            DisclosureGroup(isExpanded: $showsCommand) {
                command.padding(.top, 8)
            } label: {
                Text("Show manual CLI command").font(.system(size: 11.5)).foregroundStyle(Ink.secondary)
                    .contentShape(.rect).onTapGesture { showsCommand.toggle() }
            }
            .accessibilityIdentifier("recalld.models.manual")
        }
    }

    private var command: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Text(verbatim: installer.command).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Ink.primary).textSelection(.enabled).lineLimit(3).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(installer.copied ? "Copied" : "Copy") { installer.copyCommand() }.controlSize(.small)
            }
            .padding(10).well()
            Text(
                "Install runs this script as a separate process. It downloads fixed versions from huggingface.co with curl and checks every file."
            )
            .font(.system(size: 11)).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct PackRow: View {
    let pack: ModelPack
    let state: ModelInstaller.PackState
    let install: () -> Void
    let cancel: () -> Void
    let folders: String

    private var progress: ModelInstaller.Progress? {
        switch state {
        case .downloading(let progress), .verifying(let progress): progress
        case .missing, .queued, .cancelling, .failed, .installed: nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                SymbolTile(symbol: pack.symbol, tone: state == .installed ? Ink.success : pack.tint, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(pack.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.primary)
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(failed ? Ink.warning : Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                control
            }
            if let progress { bar(progress) }
        }
        .padding(.vertical, 11)
        .help(folders)
    }

    private var failed: Bool { if case .failed = state { true } else { false } }

    private var detail: String {
        switch state {
        case .failed(let message): message
        case .missing(let partial) where partial > 0: "\(transferSize(partial)) is already here."
        default: pack.purpose
        }
    }

    @ViewBuilder private var control: some View {
        switch state {
        case .missing(let partial):
            HStack(spacing: 10) {
                Text(verbatim: "~" + transferSize(max(0, pack.downloadBytes - partial)))
                    .font(.system(size: 11.5).monospacedDigit()).foregroundStyle(Ink.secondary)
                button(partial > 0 ? "Resume" : "Install", "install", install)
            }
        case .failed: button("Retry", "retry", install)
        case .queued:
            HStack(spacing: 10) {
                Text("Waiting").font(.system(size: 11.5)).foregroundStyle(Ink.secondary)
                button("Cancel", "cancel", cancel)
            }
        case .downloading, .verifying: button("Cancel", "cancel", cancel)
        case .cancelling: button("Cancelling…", "cancel", {}).disabled(true)
        case .installed: StatusPill(text: "Installed", symbol: "checkmark", tone: Ink.success)
        }
    }

    private func button(_ title: String, _ name: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(FaceButtonStyle(height: 28)).fixedSize()
            .accessibilityLabel("\(title) \(pack.title)")
            .accessibilityIdentifier("recalld.models.\(pack.rawValue).\(name)")
    }

    private func bar(_ progress: ModelInstaller.Progress) -> some View {
        VStack(spacing: 5) {
            // Reports arrive twice a second. Moving at an even pace in between hides the steps.
            ShareCapsule(share: progress.fraction).animation(.linear(duration: 0.55), value: progress.fraction)
            HStack {
                Text(verbatim: "\(transferSize(progress.downloaded)) of \(transferSize(progress.total))")
                Spacer()
                if case .verifying = state {
                    Text("Verifying…")
                } else if progress.bytesPerSecond > 0 {
                    Text(verbatim: speed(progress.bytesPerSecond))
                } else {
                    Text("Connecting…")
                }
            }
            .font(.system(size: 11).monospacedDigit()).foregroundStyle(Ink.secondary)
        }
        .padding(.leading, 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(pack.title) download")
        .accessibilityValue(progress.fraction.formatted(.percent.precision(.fractionLength(0))))
        .accessibilityIdentifier("recalld.models.\(pack.rawValue).progress")
    }

    private func speed(_ bytes: Int64) -> String {
        (Double(bytes) / 1e6).formatted(.number.precision(.fractionLength(1))) + " MB/s"
    }
}
