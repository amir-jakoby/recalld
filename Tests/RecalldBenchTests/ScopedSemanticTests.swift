import Foundation
import GRDB
import Testing

@testable import RecalldCore

private func oldVectors(_ db: Database, _ request: Request) throws -> [Row] {
    var vf = Filter()
    if request.start != .min { vf.clauses.append("sv.captured_at_ms >= \(vf.bind(request.start))") }
    if request.end != .max { vf.clauses.append("sv.captured_at_ms < \(vf.bind(request.end))") }
    vf.clauses.append("sv.model = \(vf.bind(CrossLingualEmbedder.modelID))")
    if let apps = request.scope.apps {
        if apps.isEmpty {
            vf.clauses.append("0")
        } else {
            let frameList = apps.map { vf.bind($0) }.joined(separator: ",")
            let transcriptList = apps.map { vf.bind($0) }.joined(separator: ",")
            let briefList = apps.map { vf.bind($0) }.joined(separator: ",")
            vf.clauses.append(
                """
                (
                    (sv.item_kind = 'frame' AND EXISTS (
                        SELECT 1 FROM frames f JOIN segments s ON s.id = f.segment_id
                        JOIN apps a ON a.id = s.app_id
                        WHERE f.id = sv.item_id AND a.bundle_id IN (\(frameList))
                    ))
                    OR (sv.item_kind = 'transcript' AND EXISTS (
                        SELECT 1 FROM transcript_chunks t LEFT JOIN meetings m ON m.id = t.meeting_id
                        WHERE t.id = sv.item_id AND m.source_bundle_id IN (\(transcriptList))
                    ))
                    OR (sv.item_kind = 'brief' AND EXISTS (
                        SELECT 1 FROM meetings m
                        WHERE m.id = sv.item_id AND m.source_bundle_id IN (\(briefList))
                    ))
                )
                """)
        }
    }
    return try Row.fetchAll(
        db,
        sql: """
            SELECT sv.item_kind, sv.item_id, sv.captured_at_ms, sv.dim, sv.vector_blob, sv.snippet
            FROM semantic_vectors sv WHERE \(vf.sql)
            ORDER BY sv.captured_at_ms DESC LIMIT 2500
            """, arguments: vf.arguments)
}

private func seedVectors(_ db: Database, count: Int) throws {
    try PerfArchive.frames(db, count: count, pending: 0)
    let vector = SemanticVectorCodec.encode(CrossLingualEmbedder.embed("מיגרציה migration"))
    try db.execute(
        sql: """
            INSERT INTO semantic_vectors(item_kind,item_id,captured_at_ms,model,dim,vector_blob,snippet)
            SELECT 'frame',id,captured_at_ms,?,?,?,'Screen '||id FROM frames ORDER BY id
            """, arguments: [CrossLingualEmbedder.modelID, CrossLingualEmbedder.dimension, vector])
}

extension PerformanceTests {
    @Test func scopedSemantic() throws {
        let archive = try PerfArchive.database { try seedVectors($0, count: 135_000) }
        for stats in [false, true] {
            if stats { try archive.write { try $0.execute(sql: "ANALYZE") } }
            try archive.read { db in
                for apps in [["missing"], ["app.2"], (1...20).map { "app.\($0)" }] {
                    let request = try PerfArchive.request(
                        db, .semanticSearch, args: ["query": .string("migration")],
                        scope: Scope(apps: apps))
                    let size = apps.first == "missing" ? 0 : apps.count
                    try Bench.compare(
                        "vectors-apps-\(size)-stats-\(stats)", before: { try oldVectors(db, request) },
                        after: { try SearchService.vectorRows(db, request) })
                }
            }
        }
    }
}

struct ScopedSemanticParityTests {
    @Test func ownershipTimeTiesAndGlobalCutoff() throws {
        let archive = try PerfArchive.database { db in
            try seedVectors(db, count: 2_700)
            try db.execute(
                sql: """
                    INSERT INTO meetings(id,started_at_ms,source_bundle_id) VALUES(1,10,'app.1'),(2,11,'app.2'),(3,12,NULL);
                    INSERT INTO transcript_chunks(id,meeting_id,started_at_ms,ended_at_ms,published_seq,channel,
                        speaker_label,language,engine,text) VALUES(1,1,100,101,1,'system','a','he','fixture','טקסט'),
                        (2,2,102,103,2,'system','b','en','fixture','unrelated'),
                        (3,NULL,104,105,3,'system','c','en','fixture','detached');
                    INSERT INTO semantic_vectors(item_kind,item_id,captured_at_ms,model,dim,vector_blob,snippet)
                    SELECT k,id,captured_at_ms+1,model,dim,vector_blob,k||id
                    FROM semantic_vectors CROSS JOIN (SELECT 'transcript' k UNION ALL SELECT 'brief') WHERE id<=4;
                    UPDATE semantic_vectors SET model='other' WHERE id=90;
                    UPDATE semantic_vectors SET captured_at_ms=\(PerfArchive.epoch+5000000) WHERE id IN (5,6,7,8);
                    DELETE FROM frames WHERE id=9;
                    """)
        }
        for stats in [false, true] {
            if stats { try archive.write { try $0.execute(sql: "ANALYZE") } }
            try archive.read { db in
                for apps: [String]? in [
                    nil, [], ["missing"], ["app.1"], ["app.1", "app.2", "app.1"], (1...20).map { "app.\($0)" },
                ] {
                    for start in [PerfArchive.epoch, PerfArchive.epoch + 500_000] {
                        let request = try PerfArchive.request(
                            db, .semanticSearch,
                            args: [
                                "query": .string("migration"), "start_iso": .string(Timestamp.iso(start)),
                                "end_iso": .string(Timestamp.iso(PerfArchive.epoch + 5_100_000)),
                            ], scope: Scope(apps: apps))
                        let before = try oldVectors(db, request)
                        let after = try SearchService.vectorRows(db, request)
                        #expect(before == after)
                    }
                }
            }
        }
    }
}
