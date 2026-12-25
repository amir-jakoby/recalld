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
        // A single app can own the whole archive. Permissions alone do not
        // imply that an ownership-driven scan is selective.
        try archive.write { try $0.execute(sql: "UPDATE segments SET app_id=1; ANALYZE") }
        try archive.read { db in
            let request = try PerfArchive.request(
                db, .semanticSearch, args: ["query": .string("migration")], scope: Scope(apps: ["app.1"]))
            try Bench.compare(
                "vectors-dominant", before: { try oldVectors(db, request) },
                after: { try SearchService.vectorRows(db, request) })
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

extension ScopedSemanticParityTests {
    @Test func globalLimitIncludesAuthorizedTranscriptAndBriefWithDistinctTimes() throws {
        let queue = try PerfArchive.database { db in
            try seedVectors(db, count: 2_600)
            try db.execute(
                sql: """
                    UPDATE segments SET app_id=1;
                    INSERT INTO meetings(id,started_at_ms,source_bundle_id) VALUES(1,1,'app.1'),(2,2,'app.2');
                    INSERT INTO transcript_chunks(id,meeting_id,started_at_ms,ended_at_ms,published_seq,channel,
                        language,engine,text) VALUES(1,1,1,1,1,'system','he','fixture','מבחן'),
                        (2,2,2,2,2,'mic','en','fixture','private'),(3,NULL,3,3,3,'mic','en','fixture','orphan');
                    INSERT INTO semantic_vectors(item_kind,item_id,captured_at_ms,model,dim,vector_blob,snippet)
                    SELECT k,id,\(PerfArchive.epoch)+6000000+id+offset,model,dim,vector_blob,k||id
                    FROM semantic_vectors CROSS JOIN (SELECT 'transcript' k,10 AS offset UNION ALL SELECT 'brief',20)
                    WHERE id<=4;
                    """)
        }
        try queue.read { db in
            for scope in [["app.1"], ["app.1", "app.1", "absent", "test", "example"]] {
                let request = try PerfArchive.request(
                    db, .semanticSearch, args: ["query": .string("migration")], scope: Scope(apps: scope))
                let reference = try oldVectors(db, request)
                let rows = try SearchService.vectorRows(db, request)
                #expect(rows == reference)
                #expect(rows.count == 2_500)
                #expect(rows.prefix(2).map { $0["snippet"] as String } == ["brief1", "transcript1"])
            }
        }
    }
}

extension PerformanceTests {
    /// 900k frames plus 99k transcript chunks and 1k briefs. Authorized
    /// populations range from zero to the whole archive, with distinct times.
    @Test(.enabled(if: Bench.stress)) func semanticMillion() throws {
        let queue = try PerfArchive.database { db in
            try seedVectors(db, count: 900_000)
            try db.execute(
                sql: """
                    INSERT INTO apps VALUES(21,'app.21','Rare',0);
                    UPDATE segments SET app_id=21 WHERE app_id=20 AND id<=200;
                    WITH RECURSIVE m(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM m WHERE i<1000)
                    INSERT INTO meetings(id,started_at_ms,source_bundle_id)
                    SELECT i,\(PerfArchive.epoch)+i*2000+2,'app.'||CASE WHEN i=20 THEN 21 ELSE 1+(i-1)%20 END FROM m;
                    WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<99000)
                    INSERT INTO transcript_chunks(id,meeting_id,started_at_ms,ended_at_ms,published_seq,channel,
                        language,engine,text)
                    SELECT i,1+(i-1)/99,\(PerfArchive.epoch)+i*2000+1,\(PerfArchive.epoch)+i*2000+2,
                        i,'system','he','fixture','מבחן' FROM n;
                    INSERT INTO semantic_vectors(item_kind,item_id,captured_at_ms,model,dim,vector_blob,snippet)
                    SELECT 'brief',m.id,m.started_at_ms,sv.model,sv.dim,sv.vector_blob,'Brief '||m.id
                    FROM meetings m JOIN semantic_vectors sv ON sv.id=m.id;
                    INSERT INTO semantic_vectors(item_kind,item_id,captured_at_ms,model,dim,vector_blob,snippet)
                    SELECT 'transcript',t.id,t.started_at_ms,sv.model,sv.dim,sv.vector_blob,'Speech '||t.id
                    FROM transcript_chunks t JOIN semantic_vectors sv ON sv.id=t.id;
                    """)
        }
        for stats in [false, true] {
            if stats { try queue.write { try $0.execute(sql: "ANALYZE") } }
            try queue.read { db in
                let cases = [
                    ("none", ["absent"]), ("0.1pct", ["app.21"]), ("5pct", ["app.2"]),
                    ("50pct", (1...10).map { "app.\($0)" }), ("all", (1...21).map { "app.\($0)" }),
                ]
                for (name, apps) in cases {
                    let request = try PerfArchive.request(
                        db, .semanticSearch, args: ["query": .string("migration")], scope: Scope(apps: apps))
                    try Bench.compare(
                        "million-\(name)-stats-\(stats)", before: { try oldVectors(db, request) },
                        after: { try SearchService.vectorRows(db, request) })
                }
            }
        }
    }
}
