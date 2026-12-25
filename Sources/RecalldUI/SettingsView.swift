import AppKit
import Carbon.HIToolbox
import EventKit
import RecalldCore
import RecalldMedia
import SwiftUI

/// Edits `capture_exclusions`. Capture picks a change up at its next heartbeat.
@MainActor
public final class ExclusionsModel: ObservableObject {
    @Published public private(set) var rules: [ExclusionRule] = []
    @Published public private(set) var problem: String?
    private let store: DatabaseStore?

    public init(store: DatabaseStore?) {
        self.store = store
        reload()
    }

    public func reload() { rules = (try? store?.exclusionRules()) ?? [] }

    @discardableResult
    public func add(_ kind: ExclusionRule.Kind, _ pattern: String) -> Bool {
        edit { try $0.addExclusion(kind, pattern) }
    }
    public func set(_ rule: ExclusionRule, enabled: Bool) { edit { try $0.setExclusion(rule.id, enabled: enabled) } }
    public func remove(_ rule: ExclusionRule) { edit { try $0.removeExclusion(rule.id) } }

    @discardableResult
    private func edit(_ change: (DatabaseStore) throws -> Void) -> Bool {
        guard let store else { return false }
        defer { reload() }
        do {
            try change(store)
            problem = nil
            return true
        } catch {
            problem =
                switch error as? ExclusionRule.Problem {
                case .empty: "Enter a bundle ID or a pattern."
                case .bundleID: "A bundle ID has letters, digits, dots and hyphens, like com.example.app."
                case .regex: "This is not a valid regular expression."
                case .duplicate: "This rule is already on the list."
                case nil: "The rule could not be saved."
                }
            return false
        }
    }
}

public struct SettingsView: View {
    public enum Pane: String, CaseIterable, Sendable {
        case general = "General"
        case capture = "Capture"
        case exclusions = "Exclusions"
        case storage = "Storage"
        case audit = "MCP Audit"

        var symbol: String {
            switch self {
            case .general: "gearshape.fill"
            case .capture: "waveform.badge.magnifyingglass"
            case .exclusions: "hand.raised.fill"
            case .storage: "internaldrive.fill"
            case .audit: "list.bullet.rectangle.fill"
            }
        }

        @MainActor var tint: Color {
            switch self {
            case .general: Ink.secondary
            case .capture: Ink.accent
            case .exclusions: Color(nsColor: HUDTheme.color(.conversation))
            case .storage: Ink.teal
            case .audit: Ink.indigo
            }
        }
    }

    @ObservedObject var store: SettingsStore
    @ObservedObject var hotKeys: HotKeyController
    let installer: ModelInstaller
    @StateObject private var exclusions: ExclusionsModel
    @State private var pane: Pane

    public init(
        store: SettingsStore, hotKeys: HotKeyController, installer: ModelInstaller, pane: Pane = .general
    ) {
        self.store = store
        self.hotKeys = hotKeys
        self.installer = installer
        _pane = State(initialValue: pane)
        _exclusions = StateObject(wrappedValue: ExclusionsModel(store: store.database))
    }

    public var body: some View {
        HStack(spacing: 0) {
            sidebar
            VStack(alignment: .leading, spacing: 0) {
                Text(pane.rawValue).font(.system(size: 20, weight: .semibold)).foregroundStyle(Ink.primary)
                    .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 2)
                    .accessibilityAddTraits(.isHeader)
                if let problem = store.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12)).foregroundStyle(Ink.warning)
                        .padding(.horizontal, 22).padding(.top, 8)
                }
                Group {
                    switch pane {
                    case .general: GeneralSettings(store: store, hotKeys: hotKeys)
                    case .capture: CaptureSettings(store: store, installer: installer)
                    case .exclusions: ExclusionSettings(store: store, model: exclusions)
                    case .storage: StorageSettings(store: store)
                    case .audit: AuditSettings(store: store)
                    }
                }
                .formStyle(.grouped).scrollContentBackground(.hidden)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: 760, height: 540)
        .background { Ink.pane.ignoresSafeArea() }
    }

    private var sidebar: some View {
        List(selection: Binding(get: { pane }, set: { if let next = $0 { pane = next } })) {
            ForEach(Pane.allCases, id: \.self) { item in
                HStack(spacing: 9) {
                    SymbolTile(symbol: item.symbol, tone: item.tint, size: 24).quietWhenInactive()
                    Text(item.rawValue).font(.system(size: 13))
                }
                .padding(.vertical, 3).tag(item)
                .listRowBackground(
                    // Opaque, so the selection the list draws below does not shine through.
                    Ink.sidebar.overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(item == pane ? Ink.accentWash : .clear).padding(.horizontal, 10)
                    })
            }
        }
        .listStyle(.sidebar).scrollDisabled(true).scrollContentBackground(.hidden)
        .frame(width: 190)
        .background { Ink.sidebar.ignoresSafeArea() }
        .overlay(alignment: .trailing) { Rectangle().fill(Ink.hairline).frame(width: 1).ignoresSafeArea() }
    }
}

extension SettingsStore {
    fileprivate func binding<Value: Sendable>(_ field: WritableKeyPath<AppSettings, Value> & Sendable) -> Binding<Value>
    {
        Binding(get: { self.settings[keyPath: field] }, set: { value in self.update { $0[keyPath: field] = value } })
    }
}

private struct Note: View {
    let text: String
    var tint: Color?
    init(_ text: String, tint: Color? = nil) {
        self.text = text
        self.tint = tint
    }
    var body: some View {
        Text(text).font(.system(size: 12)).foregroundStyle(tint ?? Ink.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: General

private struct GeneralSettings: View {
    @ObservedObject var store: SettingsStore
    @ObservedObject var hotKeys: HotKeyController

    var body: some View {
        Form {
            Section("Recall HUD") {
                LabeledContent("Shortcut") {
                    HStack {
                        HotKeyField(combo: store.settings.hotKey, hotKeys: hotKeys) { combo in
                            if hotKeys.apply(combo) { store.update { $0.hotKey = combo } }
                        }
                        .frame(width: 150, height: 24)
                        Button("Reset") {
                            if hotKeys.apply(.standard) { store.update { $0.hotKey = .standard } }
                        }
                        .disabled(store.settings.hotKey == .standard)
                    }
                }
                if let conflict = hotKeys.conflict {
                    Note(conflict, tint: Ink.warning)
                } else if let notice = hotKeys.notice {
                    Note(notice)
                }
            }
            Section("Startup") {
                Toggle(
                    "Launch Recalld at Login",
                    isOn: Binding(get: { store.settings.launchAtLogin }, set: store.setLaunchAtLogin)
                )
                .disabled(store.loginItem.unavailable != nil)
                if let reason = store.loginItem.unavailable {
                    Note(reason)
                } else if store.loginItem.needsApproval {
                    Note("Allow Recalld in System Settings, General, Login Items.", tint: Ink.warning)
                }
            }
            Section {
                LabeledContent("Archive") {
                    HStack {
                        Text(verbatim: (store.paths.home.path as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        ChannelBadge(production: Bundle.main.bundleIdentifier == RecalldPaths.production)
                    }
                }
            } footer: {
                Text("Settings are saved in this folder. Other builds and archives keep their own.")
            }
        }
    }
}

/// Click, then press the new combination. Esc cancels.
struct HotKeyField: NSViewRepresentable {
    let combo: GlobalHotKey.Combo
    let hotKeys: HotKeyController
    let record: (GlobalHotKey.Combo) -> Void

    func makeNSView(context: Context) -> HotKeyRecorder { HotKeyRecorder() }
    func updateNSView(_ view: HotKeyRecorder, context: Context) {
        view.combo = combo
        view.began = { hotKeys.suspend() }
        view.ended = { hotKeys.resume() }
        view.recorded = record
    }
}

final class HotKeyRecorder: NSButton {
    var combo = GlobalHotKey.Combo.standard { didSet { refresh() } }
    var began: () -> Void = {}
    var ended: () -> Void = {}
    var recorded: (GlobalHotKey.Combo) -> Void = { _ in }
    private(set) var isRecording = false { didSet { refresh() } }

    init() {
        super.init(frame: .zero)
        bezelStyle = .rounded
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(toggle)
        refresh()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("Built in code only") }

    override var acceptsFirstResponder: Bool { true }
    private func refresh() { title = isRecording ? "Press shortcut…" : combo.title }

    @objc func toggle() { isRecording ? stop() : start() }

    private func start() {
        guard window?.makeFirstResponder(self) != false else { return }
        isRecording = true
        began()
    }

    /// Safe to call twice. The old shortcut works again before a new one is tried.
    private func stop() {
        guard isRecording else { return }
        isRecording = false
        ended()
    }

    override func resignFirstResponder() -> Bool {
        stop()
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { stop() }
        super.viewWillMove(toWindow: newWindow)
    }

    private func take(_ event: NSEvent) -> Bool {
        guard isRecording, event.type == .keyDown else { return false }
        let held = event.modifierFlags.intersection([.command, .shift, .option, .control])
        stop()
        if Int(event.keyCode) != kVK_Escape || !held.isEmpty {
            recorded(.init(keyCode: event.keyCode, flags: held))
        }
        return true
    }

    // ⌘ combinations arrive as key equivalents, the rest as key presses.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        take(event) || super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) { if !take(event) { super.keyDown(with: event) } }
}

// MARK: Capture

private struct CaptureSettings: View {
    @ObservedObject var store: SettingsStore
    let installer: ModelInstaller

    var body: some View {
        Form {
            Section("Bilingual models") { ModelPackListView(installer: installer).padding(.vertical, 2) }
                .task {
                    // A pack can also arrive from a terminal.
                    while !Task.isCancelled {
                        installer.refresh()
                        try? await Task.sleep(for: .seconds(2))
                    }
                }
            Section("Indexing") {
                Toggle("Index While Paused", isOn: store.binding(\.indexWhilePaused))
                Note(
                    "Keep extracting screen text and transcribing recorded meetings even when capture is paused. Still pauses on sleep, screen lock, low battery, or high heat."
                )
            }
            Section("Meetings") {
                Toggle("Auto-Transcribe During Calls", isOn: store.binding(\.autoTranscribeDuringCalls))
                Note(
                    "Transcribe each finished 60-second audio segment on Apple Neural Engine while the call is still live. Screen OCR still waits until the call ends. Turn off to defer all transcription until after the call."
                )
                LabeledContent("Language") { LanguagePicker(mode: store.binding(\.meetingLanguage)).frame(width: 260) }
                Note("Applies to new speech. Finished transcripts keep their text.")
                CalendarAccessRow()
            }
            Section("Hebrew screen text") {
                Toggle("Always Read Hebrew", isOn: store.binding(\.alwaysBilingualOCR))
                Note(
                    "When this is off, Recalld reads Hebrew after it sees Hebrew text, a Hebrew keyboard or one of these apps."
                )
                ForEach(store.settings.hebrewAppBundles, id: \.self) { bundle in
                    HStack {
                        AppName(bundle: bundle)
                        Spacer()
                        RemoveButton { store.update { $0.hebrewAppBundles.removeAll { $0 == bundle } } }
                    }
                }
                HStack {
                    RunningAppMenu("Add App…") { bundle in store.update { $0.hebrewAppBundles.append(bundle) } }
                    Spacer()
                    Button("Restore Defaults") { store.update { $0.hebrewAppBundles = AppSettings.hebrewApps } }
                        .disabled(store.settings.hebrewAppBundles == AppSettings.hebrewApps)
                }
            }
        }
    }
}

private struct CalendarAccessRow: View {
    @State private var status = EKEventStore.authorizationStatus(for: .event)
    @State private var requesting = false

    private var granted: Bool { status == .fullAccess }
    private var denied: Bool { status == .denied || status == .restricted }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Local Calendar Titles & Attendees")
                    Text("Optional · Read-only. Labels meetings and 1-on-1 calls automatically.")
                        .font(.system(size: 11.5)).foregroundStyle(Ink.secondary)
                }
                Spacer(minLength: 8)
                if granted {
                    StatusPill(text: "Allowed", symbol: "checkmark", tone: Ink.success)
                } else if denied {
                    Button("Open Settings") { PermissionActions.system.openSettings(.calendar) }
                        .controlSize(.small)
                } else {
                    Button(requesting ? "Asking…" : "Allow Calendar") {
                        requesting = true
                        Task {
                            _ = try? await EKEventStore().requestFullAccessToEvents()
                            status = EKEventStore.authorizationStatus(for: .event)
                            requesting = false
                        }
                    }
                    .controlSize(.small)
                    .disabled(requesting)
                    .accessibilityIdentifier("recalld.settings.calendar.allow")
                }
            }
        }
        .task {
            while !Task.isCancelled {
                status = EKEventStore.authorizationStatus(for: .event)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

private struct AppName: View {
    let bundle: String
    var body: some View {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
        VStack(alignment: .leading, spacing: 1) {
            if let url { Text(verbatim: url.deletingPathExtension().lastPathComponent) }
            Text(verbatim: bundle).font(url == nil ? .body : .caption).foregroundStyle(
                url == nil ? .primary : .secondary)
        }
    }
}

private struct RemoveButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "minus.circle") }
            .buttonStyle(.borderless).help("Remove").accessibilityLabel("Remove")
    }
}

/// Few people know a bundle ID by heart, so offer the apps that are open.
private struct RunningAppMenu: View {
    let title: String
    let choose: (String) -> Void
    init(_ title: String, choose: @escaping (String) -> Void) {
        self.title = title
        self.choose = choose
    }
    var body: some View {
        Menu(title) {
            let apps = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
                .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
            ForEach(apps, id: \.processIdentifier) { app in
                Button {
                    choose(app.bundleIdentifier ?? "")
                } label: {
                    Text(verbatim: app.localizedName ?? app.bundleIdentifier ?? "")
                }
            }
        }
        .fixedSize()
    }
}

// MARK: Exclusions

private struct ExclusionSettings: View {
    @ObservedObject var store: SettingsStore
    @ObservedObject var model: ExclusionsModel
    @State private var kind = ExclusionRule.Kind.bundleID
    @State private var pattern = ""

    var body: some View {
        Form {
            Section("Private browsing") {
                Toggle(
                    "Skip incognito & private browser windows",
                    isOn: Binding(
                        get: { store.settings.excludePrivateBrowsing },
                        set: { value in store.update { $0.excludePrivateBrowsing = value } }
                    )
                )
                Note(
                    "Automatically skips private and incognito windows in Dia, Chrome, Safari, Arc, Brave, Edge, Firefox, Comet, and other browsers using window titles and Accessibility chrome."
                )
            }
            Section {
                if model.rules.isEmpty {
                    Note("No custom rules. Add specific apps or window-title patterns below.")
                }
                ForEach(model.rules) { rule in
                    HStack {
                        Toggle(isOn: Binding(get: { rule.enabled }, set: { model.set(rule, enabled: $0) })) {
                            if rule.kind == .bundleID {
                                AppName(bundle: rule.pattern)
                            } else {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: rule.pattern).font(.body.monospaced())
                                    Text("Window title").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .toggleStyle(.checkbox)
                        Spacer()
                        RemoveButton { model.remove(rule) }
                    }
                }
            } header: {
                Text("Custom rules")
            } footer: {
                Text("A change takes effect within seconds while capture runs. What is already stored stays.")
            }
            Section("Add a rule") {
                Picker("Exclude by", selection: $kind) {
                    Text("App").tag(ExclusionRule.Kind.bundleID)
                    Text("Window title").tag(ExclusionRule.Kind.titleRegex)
                }
                .pickerStyle(.segmented)
                HStack {
                    TextField(
                        kind == .bundleID ? "Bundle ID" : "Regular expression", text: $pattern,
                        prompt: Text(verbatim: kind == .bundleID ? "com.example.app" : "(?i)private browsing")
                            .foregroundStyle(.tertiary)
                    )
                    .onSubmit(add)
                    Button("Add", action: add).disabled(pattern.isEmpty)
                }
                if kind == .bundleID { RunningAppMenu("Add Open App…") { model.add(.bundleID, $0) } }
                if let problem = model.problem { Note(problem, tint: Ink.warning) }
            }
        }
    }

    private func add() { if model.add(kind, pattern) { pattern = "" } }
}

// MARK: Storage

private struct StorageSettings: View {
    @ObservedObject var store: SettingsStore
    @State private var used: Int64 = 0
    /// A smaller budget that would delete recordings, waiting for the user to confirm.
    @State private var smaller: Int?

    var body: some View {
        Form {
            Section("Pictures and audio") {
                Picker("Keep up to", selection: Binding(get: { store.settings.mediaBudgetGB }, set: choose)) {
                    ForEach(AppSettings.budgets, id: \.self) { Text(verbatim: "\($0) GB").tag($0) }
                }
                Note(
                    "Using \(bytes(used)). When the budget is full, the oldest recordings are deleted. Text and transcripts are kept."
                )
            }
            Section("Text archive backup") {
                LabeledContent("Folder") {
                    HStack {
                        Text(
                            verbatim: store.settings.backupDestinationPath.map {
                                ($0 as NSString).abbreviatingWithTildeInPath
                            } ?? "Not set"
                        )
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Button("Choose…", action: chooseFolder)
                        if store.settings.backupDestinationPath != nil {
                            Button("Turn Off") { store.update { $0.backupDestinationPath = nil } }
                        }
                    }
                }
                LabeledContent("Last backup") {
                    Text(verbatim: store.settings.lastBackupAtMS.map { HUDTheme.stamp($0) } ?? "Never")
                        .monospacedDigit()
                }
                HStack {
                    Button("Back Up Text Archive Now") { Task { await store.backUpNow() } }
                        .disabled(store.backup == .running || store.settings.backupDestinationPath == nil)
                    if store.backup == .running { ProgressView().controlSize(.small) }
                }
                status
                Note(
                    "Copies recalld.db: all text, transcripts and times. Pictures and audio are never copied. The backup is not encrypted by Recalld, so choose an encrypted drive."
                )
            }
        }
        .task { used = (try? await store.database?.statistics().mediaBytes) ?? 0 }
        .confirmationDialog(
            "Delete the oldest recordings?",
            isPresented: Binding(get: { smaller != nil }, set: { if !$0 { smaller = nil } }),
            presenting: smaller
        ) { budget in
            Button("Keep \(budget) GB and Delete the Rest", role: .destructive) {
                store.update { $0.mediaBudgetGB = budget }
            }
        } message: { budget in
            Text(
                "Recalld uses \(bytes(used)). About \(bytes(max(0, used - Int64(budget) * RetentionWorker.gib))) of pictures and audio will be deleted and cannot be restored."
            )
        }
    }

    @ViewBuilder private var status: some View {
        switch store.backup {
        case .idle, .running: EmptyView()
        case .done(let snapshot):
            Note("Backed up \(bytes(snapshot.bytes)) to \(snapshot.file.lastPathComponent).", tint: Ink.success)
            if snapshot.encryptedVolume == false {
                Note("This drive is not encrypted. Anyone who has it can read the backup.", tint: Ink.warning)
            }
        case .failed(let message): Note(message, tint: Ink.danger)
        }
    }

    private func choose(_ budget: Int) {
        if budget < store.settings.mediaBudgetGB, used > Int64(budget) * RetentionWorker.gib {
            smaller = budget
        } else {
            store.update { $0.mediaBudgetGB = budget }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        if panel.runModal() == .OK, let url = panel.url { store.update { $0.backupDestinationPath = url.path } }
    }
}

// MARK: MCP audit

private struct AuditSettings: View {
    @ObservedObject var store: SettingsStore

    var body: some View {
        Form {
            Section("MCP access audit") {
                Note("Every MCP call leaves a row: time, client, tool, size and outcome.")
                Toggle("Also Log Query Text", isOn: store.binding(\.auditLogRawQueries))
                Note(
                    "Off by default. Queries can be as private as the archive. A change applies to the next call. A client started with --log-queries logs its queries either way."
                )
                Picker("Keep rows for", selection: store.binding(\.auditRetentionDays)) {
                    ForEach(Set([7, 30, 90, 365, store.settings.auditRetentionDays]).sorted(), id: \.self) { days in
                        Text(verbatim: "\(days) days").tag(days)
                    }
                }
                Note("Older rows are removed at the next MCP call.")
            }
        }
    }
}
