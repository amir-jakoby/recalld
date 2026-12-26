import GRDB

extension PerfArchive {
    /// T30 exercises the live external-content triggers on both screen indexes.
    static func text(_ db: Database, count: Int = 30_000) throws {
        try frames(db, count: count, pending: 0)
        try db.execute(
            sql: """
                INSERT INTO text_contents(id,segment_id,source_code,content_layout_hash,body,layout_blob,byte_count)
                SELECT id,segment_id,0,id,body,X'52434C3100000000',length(CAST(body AS BLOB))
                FROM (
                  SELECT id,segment_id,CASE WHEN id%997=0 THEN 'Panic: '
                      WHEN id%911=0 THEN 'Maya ' ELSE 'Notes ' END
                      || id || ' team שלום לכולם ' || printf('%0180d',id) AS body FROM frames
                );
                INSERT INTO text_observations
                SELECT 4*f.id,f.id,f.segment_id,s.app_id,0,f.captured_at_ms,\(count)+1-f.id,c.id,c.body,
                       s.window_title,s.url,a.name
                FROM frames f JOIN segments s ON s.id=f.segment_id JOIN apps a ON a.id=s.app_id
                JOIN text_contents c ON c.id=f.id;
                UPDATE publication_counter SET last_seq=\(count);
                """)
    }
}
