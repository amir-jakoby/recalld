import Foundation
import GRDB

@testable import RecalldCore

extension PerfArchive {
    /// Freeze the same high-water marks and wall clock across both queries, including continuation pages.
    static func request(
        _ db: Database, _ tool: ToolName, args: Object = [:], scope: Scope = Scope(),
        ceiling: Int64 = .max, published: Int64 = .max, position: Int = 0,
        now: Int64 = epoch + 60_000_000
    ) throws -> Request {
        let args = try tool.validate(args)
        let current = try Snapshot.open(db, tool, args, scope)
        var snapshot = Snapshot(
            query_fingerprint: current.query_fingerprint, max_capture_id: min(current.max_capture_id, ceiling),
            max_published_seq: min(current.max_published_seq, published), max_audio_id: current.max_audio_id,
            max_meeting_id: current.max_meeting_id, now: now)
        snapshot.position = position
        var frozen = args
        frozen["cursor"] = .string(try encoded(snapshot).base64EncodedString())
        return try Request(db, tool: tool, args: frozen, scope: scope)
    }
}
