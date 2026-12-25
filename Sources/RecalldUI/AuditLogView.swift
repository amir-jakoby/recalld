import RecalldCore
import SwiftUI

/// What MCP clients read from this archive. Loads `audit.db` read-only and never creates it.
@MainActor
public final class AuditLogModel: ObservableObject {
    public enum Phase: Equatable { case loading, ready, unavailable }
    @Published public private(set) var entries: [AuditEntry] = []
    @Published public private(set) var phase = Phase.loading
    private let paths: RecalldPaths

    public init(paths: RecalldPaths) { self.paths = paths }

    public func reload() async {
        let result = await Task.detached { [paths] in Result { try AuditStore.recent(paths) } }.value
        switch result {
        case .success(let rows):
            entries = rows
            phase = .ready
        case .failure: phase = .unavailable
        }
    }

    public var refused: Int { entries.count { $0.outcome != "ok" } }
    /// The column appears only when the user opted in to raw query logging at some point.
    public var hasQueries: Bool { entries.contains { $0.query != nil } }
}

public struct AuditLogView: View {
    @ObservedObject var model: AuditLogModel
    @ObservedObject var settings: SettingsStore

    public init(model: AuditLogModel, settings: SettingsStore) {
        self.model = model
        self.settings = settings
    }

    public var body: some View {
        VStack(spacing: 0) {
            Group {
                switch model.phase {
                case .loading: ProgressView()
                case .unavailable:
                    ContentUnavailableView(
                        "The audit log could not be read", systemImage: "exclamationmark.triangle",
                        description: Text("The helper may be writing to it. Refresh to try again."))
                case .ready where model.entries.isEmpty:
                    ContentUnavailableView(
                        "No MCP calls yet", systemImage: "list.bullet.rectangle",
                        description: Text("Calls appear here after an MCP client reads the archive."))
                case .ready: table
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Rectangle().fill(Ink.hairline).frame(height: 1)
            HStack(spacing: 8) {
                if model.refused > 0 {
                    StatusPill(
                        text: "\(model.refused) refused or failed", symbol: "exclamationmark", tone: Ink.warning)
                }
                Text(footer).font(.system(size: 12)).foregroundStyle(Ink.secondary)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.reload() } }
            }
            .quietWhenInactive()
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(minWidth: 720, idealWidth: 920, minHeight: 360, idealHeight: 480)
        .background { Ink.shell.ignoresSafeArea() }
        .task { await model.reload() }
    }

    // Client labels and queries come from outside the app, so they are drawn verbatim.
    private var table: some View {
        Table(model.entries) {
            TableColumn("Time") { entry in
                Text(verbatim: HUDTheme.stamp(entry.calledAtMS)).monospacedDigit().foregroundStyle(Ink.secondary)
            }.width(min: 80, ideal: 140)
            TableColumn("Client") { Text(verbatim: $0.client).foregroundStyle(Ink.primary) }.width(min: 60, ideal: 90)
            TableColumn("Tool") { entry in
                Text(verbatim: entry.tool).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.primary)
            }.width(min: 90, ideal: 130)
            TableColumn("Results") { figure($0.resultCount.formatted()) }.width(60).alignment(.trailing)
            TableColumn("Size") { figure(bytes(Int64($0.payloadBytes))) }.width(70).alignment(.trailing)
            TableColumn("Outcome") { entry in
                let fine = entry.outcome == "ok"
                StatusPill(
                    text: entry.outcome, symbol: fine ? "checkmark" : "exclamationmark",
                    tone: fine ? Ink.success : Ink.warning)
            }.width(min: 90, ideal: 124)
            if model.hasQueries {
                TableColumn("Query") { Text(verbatim: $0.query ?? "").foregroundStyle(Ink.primary) }.width(
                    min: 80, ideal: 150)
            }
        }
        .tableStyle(.inset).alternatingRowBackgrounds(.disabled).scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 32)
    }

    private func figure(_ value: String) -> some View {
        Text(verbatim: value).monospacedDigit().foregroundStyle(Ink.secondary)
    }

    private var footer: String {
        let kept = "Kept for \(settings.settings.auditRetentionDays) days."
        let queries = settings.settings.auditLogRawQueries ? " Query text is logged." : " Query text is not logged."
        return kept + queries
    }
}
