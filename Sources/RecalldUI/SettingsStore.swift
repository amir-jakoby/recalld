import AppKit
import Darwin
import RecalldCore
import RecalldMedia
import Security
import ServiceManagement

/// Everything the user can choose, as stored in `settings.json`.
public struct AppSettings: Codable, Equatable, Sendable {
    public static let budgets = [10, 20, 40, 80]
    public static let hebrewApps = ["net.whatsapp.WhatsApp", "ru.keepcoder.Telegram", "com.tinyspeck.slackmacgap"]

    public var hotKey = GlobalHotKey.Combo.standard
    /// GiB, matching the 40 GiB default of `retention_policies`.
    public var mediaBudgetGB = 40
    public var meetingLanguage = MeetingLanguageMode.auto
    public var alwaysBilingualOCR = false
    public var captureEnabled = false
    public var indexWhilePaused = true
    public var autoTranscribeDuringCalls = true
    /// Skip private / incognito windows in Chrome, Safari, Dia, Arc, Brave, Edge, Firefox, etc.
    public var excludePrivateBrowsing = true
    public var hebrewAppBundles = AppSettings.hebrewApps
    /// Opt-in. The helper stores only metadata about MCP calls unless this is on.
    public var auditLogRawQueries = false
    public var auditRetentionDays = 30
    /// Opt-in idle-on-AC multilingual neural embeddings (default off; v1 remains fallback).
    public var neuralEmbeddingsEnabled = false
    public var launchAtLogin = false
    /// A folder. nil until the user opts in to backups.
    public var backupDestinationPath: String?
    public var lastBackupAtMS: Int64?
    public var lastBackupEncrypted: Bool?
    public var onboardingDismissed = false
    /// Where Setup stands. nil before it starts and after it is finished.
    public var onboardingStep: OnboardingStep?

    public init() {}

    /// One unreadable field falls back to its default and leaves the others alone.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? values.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        hotKey = read(.hotKey, hotKey)
        mediaBudgetGB = read(.mediaBudgetGB, mediaBudgetGB)
        meetingLanguage = read(.meetingLanguage, meetingLanguage)
        alwaysBilingualOCR = read(.alwaysBilingualOCR, alwaysBilingualOCR)
        captureEnabled = read(.captureEnabled, captureEnabled)
        indexWhilePaused = read(.indexWhilePaused, indexWhilePaused)
        autoTranscribeDuringCalls = read(.autoTranscribeDuringCalls, autoTranscribeDuringCalls)
        excludePrivateBrowsing = read(.excludePrivateBrowsing, excludePrivateBrowsing)
        hebrewAppBundles = read(.hebrewAppBundles, hebrewAppBundles)
        auditLogRawQueries = read(.auditLogRawQueries, auditLogRawQueries)
        auditRetentionDays = read(.auditRetentionDays, auditRetentionDays)
        neuralEmbeddingsEnabled = read(.neuralEmbeddingsEnabled, neuralEmbeddingsEnabled)
        launchAtLogin = read(.launchAtLogin, launchAtLogin)
        backupDestinationPath = read(.backupDestinationPath, backupDestinationPath)
        lastBackupAtMS = read(.lastBackupAtMS, lastBackupAtMS)
        lastBackupEncrypted = read(.lastBackupEncrypted, lastBackupEncrypted)
        onboardingDismissed = read(.onboardingDismissed, onboardingDismissed)
        onboardingStep = read(.onboardingStep, onboardingStep)
        normalize()
    }

    mutating func normalize() {
        if !hotKey.isUsable { hotKey = .standard }
        if !Self.budgets.contains(mediaBudgetGB) { mediaBudgetGB = 40 }
        if !AuditPolicy.days.contains(auditRetentionDays) { auditRetentionDays = 30 }
        var seen = Set<String>()
        hebrewAppBundles = hebrewAppBundles.filter { seen.insert($0).inserted }
    }

    public var mediaBudgetBytes: Int64 { Int64(mediaBudgetGB) * RetentionWorker.gib }
}

/// Launching at login. Tests and bare binaries have no login item, so the switch is read-only there.
@MainActor
public protocol LoginItemControlling {
    /// nil when the switch can be used, else the reason it cannot.
    var unavailable: String? { get }
    var isEnabled: Bool { get }
    var needsApproval: Bool { get }
    func set(_ enabled: Bool) throws
}

public struct NoLoginItem: LoginItemControlling {
    public let unavailable: String? = "Available in the signed Recalld app."
    public let isEnabled = false
    public let needsApproval = false
    public init() {}
    public func set(_ enabled: Bool) throws {}
}

public struct SystemLoginItem: LoginItemControlling {
    public let unavailable: String?

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        if environment["RECALLD_HOME"] != nil {
            // Login starts the app without this variable, on a different archive.
            unavailable = "Not available while RECALLD_HOME selects the archive."
        } else {
            unavailable = Bundle.main.bundleURL.pathExtension == "app" && Self.signed ? nil : NoLoginItem().unavailable
        }
    }

    /// True for a real signing identity. The linker's ad-hoc signature carries no certificate.
    private static var signed: Bool {
        var code: SecCode?
        var file: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
            SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
            SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return false }
        return ((info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [Any])?.isEmpty == false
    }

    public var isEnabled: Bool {
        unavailable == nil && [.enabled, .requiresApproval].contains(SMAppService.mainApp.status)
    }
    public var needsApproval: Bool { unavailable == nil && SMAppService.mainApp.status == .requiresApproval }
    public func set(_ enabled: Bool) throws {
        guard unavailable == nil else { return }
        if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
}

public enum BackupState: Equatable, Sendable {
    case idle
    case running
    case done(DatabaseBackupService.Snapshot)
    case failed(String)
}

/// Loads, saves and applies `settings.json`. It lives inside the archive folder instead of
/// `UserDefaults`, so production, development and scratch homes never share a choice.
@MainActor
public final class SettingsStore: ObservableObject {
    @Published public private(set) var settings: AppSettings
    @Published public private(set) var problem: String?
    @Published public private(set) var backup = BackupState.idle
    public let paths: RecalldPaths
    public let database: DatabaseStore?
    public let loginItem: any LoginItemControlling
    /// Runs after every change with the previous and the new values. The app applies them to capture.
    public var onChange: ((AppSettings, AppSettings) -> Void)?
    private var unreadable = false

    public init(
        paths: RecalldPaths, database: DatabaseStore? = nil, loginItem: any LoginItemControlling = NoLoginItem()
    ) {
        self.paths = paths
        self.database = database
        self.loginItem = loginItem
        let data = try? Data(contentsOf: paths.settings)
        let saved = data.flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        var loaded = saved ?? AppSettings()
        unreadable = data != nil && saved == nil
        // Lowering the budget deletes recordings. Without a saved choice the archive's own
        // budget stands, so a lost or damaged file can never shrink it.
        struct Budget: Decodable { let mediaBudgetGB: Int }
        let budget = data.flatMap { try? JSONDecoder().decode(Budget.self, from: $0) }?.mediaBudgetGB
        let chosen = budget.map(AppSettings.budgets.contains) == true
        if !chosen, let bytes = try? database?.mediaBudget(),
            let match = AppSettings.budgets.first(where: { Int64($0) * RetentionWorker.gib == bytes })
        {
            loaded.mediaBudgetGB = match
        }
        if loginItem.unavailable == nil { loaded.launchAtLogin = loginItem.isEnabled }
        settings = loaded
        if unreadable { problem = "settings.json could not be read, so defaults are in use." }
        if chosen { applyBudget() }
    }

    public func update(_ change: (inout AppSettings) -> Void) {
        var next = settings
        change(&next)
        next.normalize()
        guard next != settings else { return }
        let previous = settings
        settings = next
        problem = nil
        do { try save() } catch { problem = "Settings could not be saved. This change lasts until Recalld quits." }
        if next.mediaBudgetGB != previous.mediaBudgetGB { applyBudget() }
        onChange?(previous, next)
    }

    /// The system's answer is what gets stored, not the click.
    public func setLaunchAtLogin(_ enabled: Bool) {
        guard loginItem.unavailable == nil else { return }
        var failed = false
        do { try loginItem.set(enabled) } catch { failed = true }
        update { $0.launchAtLogin = loginItem.isEnabled }
        if failed { problem = "macOS refused the login item. Check System Settings, General, Login Items." }
    }

    private func applyBudget() {
        guard let database else { return }
        do { try database.setMediaBudget(settings.mediaBudgetBytes) } catch {
            problem = "The media budget could not be changed."
        }
    }

    /// Mode 0600 from the first byte, and visible under its real name only once complete.
    private func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(settings) + Data([10])
        try FileManager.default.createDirectory(
            at: paths.home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if unreadable {
            // Keep what the user may have edited by hand.
            rename(paths.settings.path, paths.settings.path + ".unreadable")
            unreadable = false
        }
        let partial = paths.home.appending(path: ".settings.\(UUID().uuidString).partial")
        let descriptor = open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw ArchiveError.unavailable }
        defer { unlink(partial.path) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        guard rename(partial.path, paths.settings.path) == 0 else { throw ArchiveError.unavailable }
    }

    // MARK: Backup

    /// Copies the text archive to the chosen folder. Never touches `media/`.
    public func backUpNow() async {
        guard backup != .running else { return }
        guard let database, let path = settings.backupDestinationPath else {
            backup = .failed("Choose a backup folder first.")
            return
        }
        backup = .running
        let result = await Task.detached(priority: .utility) {
            Result {
                try DatabaseBackupService(store: database).run(to: URL(filePath: path, directoryHint: .isDirectory))
            }
        }.value
        switch result {
        case .success(let snapshot):
            backup = .done(snapshot)
            update {
                $0.lastBackupAtMS = snapshot.completedAtMS
                $0.lastBackupEncrypted = snapshot.encryptedVolume
            }
        case .failure(let error):
            backup = .failed(Self.message(error as? DatabaseBackupService.Failure))
        }
    }

    static func message(_ failure: DatabaseBackupService.Failure?) -> String {
        switch failure {
        case .folderMissing: "The backup folder is not available. Reconnect the drive or choose another folder."
        case .insideArchive: "Choose a folder outside the archive."
        case .diskFull: "The backup drive is full. The previous backup is unchanged."
        case .damaged: "The copy failed its integrity check. The previous backup is unchanged."
        case .notWritable, nil: "The backup could not be written. The previous backup is unchanged."
        }
    }
}
