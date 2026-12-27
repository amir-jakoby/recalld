import Foundation

/// How much an MCP call leaves behind in `audit.db`.
public struct AuditPolicy: Sendable, Equatable {
    public static let days = 1...36500
    public var logQueries: Bool
    public var retentionDays: Int
    public init(logQueries: Bool = false, retentionDays: Int = 30) {
        self.logQueries = logQueries
        self.retentionDays = Self.days.contains(retentionDays) ? retentionDays : 30
    }
}

/// The keys of `settings.json` that the read-only helper obeys. The app owns and writes the
/// file. A missing or damaged file means the defaults, so a query is never logged by accident.
public struct HelperSettings: Decodable, Sendable, Equatable {
    public var audit = AuditPolicy()
    public var lastBackupAtMS: Int64?
    /// nil when the backup volume did not say.
    public var lastBackupEncrypted: Bool?
    /// Opt-in local multilingual neural embeddings (default false; falls back to recalld-bilingual-v1).
    public var neuralEmbeddingsEnabled = false

    private enum Key: String, CodingKey {
        case auditLogRawQueries, auditRetentionDays, lastBackupAtMS, lastBackupEncrypted, neuralEmbeddingsEnabled
    }

    public init() {}
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        audit = AuditPolicy(
            logQueries: (try? values.decodeIfPresent(Bool.self, forKey: .auditLogRawQueries)) ?? false,
            retentionDays: (try? values.decodeIfPresent(Int.self, forKey: .auditRetentionDays)) ?? 30)
        lastBackupAtMS = try? values.decodeIfPresent(Int64.self, forKey: .lastBackupAtMS)
        lastBackupEncrypted = try? values.decodeIfPresent(Bool.self, forKey: .lastBackupEncrypted)
        neuralEmbeddingsEnabled = (try? values.decodeIfPresent(Bool.self, forKey: .neuralEmbeddingsEnabled)) ?? false
    }

    public static func load(_ paths: RecalldPaths) -> Self {
        (try? JSONDecoder().decode(Self.self, from: Data(contentsOf: paths.settings))) ?? Self()
    }
}
