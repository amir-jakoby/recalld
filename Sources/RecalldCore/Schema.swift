enum Schema {
    static let v1 = #"""
        -- recalld Reference SQLite Schema (v1 — Unanimous Spec C6, C7, Δ2, Δ3, Δ4)
        -- Executable source of truth: GRDB DatabaseMigrator in RecalldCore.
        -- Target: macOS 27 system SQLite (3.54+, FTS5 + trigram enabled) via GRDB DatabasePool.
        --
        -- Connection PRAGMAs (writer in Recalld.app):
        --   PRAGMA journal_mode = WAL;
        --   PRAGMA synchronous = NORMAL;
        --   PRAGMA foreign_keys = ON;
        --   PRAGMA busy_timeout = 5000;
        --   PRAGMA temp_store = MEMORY;
        --   PRAGMA cache_size = -16000; -- 16 MiB writer cache (keep helper reader cache smaller: -4000)

        PRAGMA foreign_keys = ON;

        -- ============================================================================
        -- 1. Runtime Health, Policies & Optional User Exclusions
        -- ============================================================================

        CREATE TABLE IF NOT EXISTS runtime_status (
            singleton_id                INTEGER PRIMARY KEY CHECK (singleton_id = 1),
            app_pid                     INTEGER NOT NULL,
            app_version                 TEXT NOT NULL,
            bundle_id                   TEXT NOT NULL,
            started_at_ms               INTEGER NOT NULL,
            heartbeat_at_ms             INTEGER NOT NULL,
            power_profile               TEXT NOT NULL CHECK (power_profile IN ('performance', 'balanced', 'saver', 'paused')),
            capture_paused              INTEGER NOT NULL DEFAULT 0 CHECK (capture_paused IN (0, 1)),
            perm_screen_recording       TEXT NOT NULL CHECK (perm_screen_recording IN ('granted', 'denied', 'unknown')),
            perm_accessibility          TEXT NOT NULL CHECK (perm_accessibility IN ('granted', 'denied', 'unknown')),
            perm_system_audio           TEXT NOT NULL CHECK (perm_system_audio IN ('granted', 'denied', 'not_configured')),
            perm_microphone             TEXT NOT NULL CHECK (perm_microphone IN ('granted', 'denied', 'not_configured')),
            hw_hevc_available           INTEGER NOT NULL CHECK (hw_hevc_available IN (0, 1)),
            ocr_queue_depth             INTEGER NOT NULL DEFAULT 0 CHECK (ocr_queue_depth >= 0),
            audio_tap_silent_warning    INTEGER NOT NULL DEFAULT 0 CHECK (audio_tap_silent_warning IN (0, 1)),
            last_error                  TEXT
        );

        CREATE TABLE IF NOT EXISTS retention_policies (
            tier            TEXT PRIMARY KEY CHECK (tier IN ('media', 'text', 'transcripts')),
            max_age_days    INTEGER CHECK (max_age_days IS NULL OR max_age_days > 0), -- NULL = indefinite
            max_bytes       INTEGER CHECK (max_bytes IS NULL OR max_bytes > 0),       -- NULL = unlimited
            thin_after_days INTEGER CHECK (thin_after_days IS NULL OR thin_after_days > 0),
            enabled         INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
            updated_at_ms   INTEGER NOT NULL
        );

        INSERT OR IGNORE INTO retention_policies (tier, max_age_days, max_bytes, thin_after_days, enabled, updated_at_ms) VALUES
            ('media',       NULL, 42949672960, 30,   1, 0), -- 40 GiB combined budget; thin after 30d (Phase 2)
            ('text',        NULL, NULL,        NULL, 1, 0), -- indefinite verbatim text & RCL1 layout
            ('transcripts', NULL, NULL,        NULL, 1, 0); -- indefinite finalized transcripts (Phase 2)

        -- Empty by default: only Recalld.app itself is excluded automatically.
        CREATE TABLE IF NOT EXISTS capture_exclusions (
            id              INTEGER PRIMARY KEY AUTOINCREMENT,
            rule_type       TEXT NOT NULL CHECK (rule_type IN ('bundle_id', 'window_title_regex')),
            pattern         TEXT NOT NULL,
            enabled         INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
            note            TEXT,
            UNIQUE(rule_type, pattern)
        );

        CREATE TABLE IF NOT EXISTS capture_gaps (
            id              INTEGER PRIMARY KEY AUTOINCREMENT,
            started_at_ms   INTEGER NOT NULL,
            ended_at_ms     INTEGER CHECK (ended_at_ms IS NULL OR ended_at_ms >= started_at_ms),
            pipeline        TEXT NOT NULL CHECK (pipeline IN ('all', 'visual', 'ax', 'audio')),
            reason          TEXT NOT NULL -- e.g. 'user_paused', 'sleep', 'locked', 'permission_revoked', 'crash_recovered', 'low_disk', 'thermal_critical', 'low_battery'
        );

        CREATE INDEX IF NOT EXISTS idx_capture_gaps_time
            ON capture_gaps (started_at_ms DESC, ended_at_ms DESC);

        -- ============================================================================
        -- 2. Normalized Apps, Displays & Activity Segments
        -- ============================================================================

        CREATE TABLE IF NOT EXISTS apps (
            id              INTEGER PRIMARY KEY AUTOINCREMENT,
            bundle_id       TEXT NOT NULL UNIQUE,
            name            TEXT NOT NULL,
            last_seen_ms    INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS displays (
            id              INTEGER PRIMARY KEY AUTOINCREMENT,
            display_uuid    TEXT NOT NULL UNIQUE,
            cg_display_id   INTEGER NOT NULL,
            pixel_width     INTEGER NOT NULL CHECK (pixel_width > 0),
            pixel_height    INTEGER NOT NULL CHECK (pixel_height > 0),
            scale_factor    REAL NOT NULL CHECK (scale_factor > 0),
            last_seen_ms    INTEGER NOT NULL
        );

        -- Contiguous foreground app/window/URL visits (drives activity_summary & search grouping)
        CREATE TABLE IF NOT EXISTS segments (
            id              INTEGER PRIMARY KEY AUTOINCREMENT,
            app_id          INTEGER NOT NULL REFERENCES apps(id) ON DELETE RESTRICT,
            window_id       INTEGER,
            window_title    TEXT NOT NULL DEFAULT '',
            url             TEXT NOT NULL DEFAULT '',
            file_path       TEXT NOT NULL DEFAULT '',
            started_at_ms   INTEGER NOT NULL,
            ended_at_ms     INTEGER NOT NULL CHECK (ended_at_ms >= started_at_ms),
            frame_count     INTEGER NOT NULL DEFAULT 0 CHECK (frame_count >= 0)
        );

        CREATE INDEX IF NOT EXISTS idx_segments_time
            ON segments (started_at_ms DESC, id DESC);
        CREATE INDEX IF NOT EXISTS idx_segments_app_time
            ON segments (app_id, started_at_ms DESC, id DESC);

        -- ============================================================================
        -- 3. Visual Media Chunks & Captured Frames
        -- ============================================================================

        CREATE TABLE IF NOT EXISTS media_chunks (
            id                  INTEGER PRIMARY KEY AUTOINCREMENT,
            kind                TEXT NOT NULL CHECK (kind IN ('hevc_mov', 'heic_still')),
            display_id          INTEGER NOT NULL REFERENCES displays(id) ON DELETE RESTRICT,
            file_rel_path       TEXT NOT NULL UNIQUE, -- relative to media/ dir
            status              TEXT NOT NULL CHECK (status IN ('open', 'finalized', 'recovered', 'evicting', 'pruned')),
            codec               TEXT NOT NULL,        -- 'hevc' or 'heic'
            timescale           INTEGER NOT NULL CHECK (timescale > 0),
            quality             REAL NOT NULL CHECK (quality > 0 AND quality <= 1.0),
            gop_length          INTEGER NOT NULL CHECK (gop_length > 0),
            pixel_width         INTEGER NOT NULL CHECK (pixel_width > 0),
            pixel_height        INTEGER NOT NULL CHECK (pixel_height > 0),
            started_at_ms       INTEGER NOT NULL,
            ended_at_ms         INTEGER CHECK (ended_at_ms IS NULL OR ended_at_ms >= started_at_ms),
            frame_count         INTEGER NOT NULL DEFAULT 0 CHECK (frame_count >= 0),
            byte_size           INTEGER NOT NULL DEFAULT 0 CHECK (byte_size >= 0),
            thumb_byte_size     INTEGER NOT NULL DEFAULT 0 CHECK (thumb_byte_size >= 0),
            pruned_at_ms        INTEGER
        );

        CREATE INDEX IF NOT EXISTS idx_media_chunks_time
            ON media_chunks (started_at_ms DESC);
        CREATE INDEX IF NOT EXISTS idx_media_chunks_eviction
            ON media_chunks (started_at_ms ASC) WHERE status IN ('finalized', 'recovered');

        -- Media availability is derived from media_chunk_id + media_chunks.status (no stale boolean!)
        CREATE TABLE IF NOT EXISTS frames (
            id                  INTEGER PRIMARY KEY AUTOINCREMENT,
            captured_at_ms      INTEGER NOT NULL,
            monotonic_ns        INTEGER NOT NULL,
            segment_id          INTEGER NOT NULL REFERENCES segments(id) ON DELETE RESTRICT,
            display_id          INTEGER NOT NULL REFERENCES displays(id) ON DELETE RESTRICT,
            media_chunk_id      INTEGER REFERENCES media_chunks(id) ON DELETE SET NULL,
            frame_index         INTEGER CHECK (frame_index IS NULL OR frame_index >= 0),
            pts_ns              INTEGER CHECK (pts_ns IS NULL OR pts_ns >= 0),
            is_keyframe         INTEGER NOT NULL DEFAULT 0 CHECK (is_keyframe IN (0, 1)),
            preceding_sync_idx  INTEGER CHECK (preceding_sync_idx IS NULL OR preceding_sync_idx >= 0),
            pixel_width         INTEGER NOT NULL CHECK (pixel_width > 0),
            pixel_height        INTEGER NOT NULL CHECK (pixel_height > 0),
            scale_factor        REAL NOT NULL CHECK (scale_factor > 0),
            ocr_status          TEXT NOT NULL DEFAULT 'pending' CHECK (ocr_status IN ('pending', 'done', 'skipped', 'failed'))
        );

        CREATE INDEX IF NOT EXISTS idx_frames_time_id
            ON frames (captured_at_ms DESC, id DESC);
        CREATE INDEX IF NOT EXISTS idx_frames_segment_time
            ON frames (segment_id, captured_at_ms DESC, id DESC);
        CREATE INDEX IF NOT EXISTS idx_frames_chunk_idx
            ON frames (media_chunk_id, frame_index);
        CREATE INDEX IF NOT EXISTS idx_frames_ocr_pending
            ON frames (id DESC) WHERE ocr_status = 'pending';

        -- ============================================================================
        -- 4. Deduplicated Verbatim Text Contents, RCL1 Geometry & Immutable Observations
        -- ============================================================================

        -- Immutable text + RCL1 layout blob deduplicated within a segment & source
        CREATE TABLE IF NOT EXISTS text_contents (
            id                  INTEGER PRIMARY KEY AUTOINCREMENT,
            segment_id          INTEGER NOT NULL REFERENCES segments(id) ON DELETE CASCADE,
            source_code         INTEGER NOT NULL CHECK (source_code IN (0, 1, 2)), -- 0 = vision_ocr, 1 = ax_lite, 2 = paddleocr_he
            content_layout_hash INTEGER NOT NULL, -- 64-bit hash of (body || layout_blob)
            body                TEXT NOT NULL,    -- verbatim captured text (lines joined by \n, logical Unicode order)
            layout_blob         BLOB NOT NULL,    -- RCL1: 'RCL1' + u32 count + [u32 utf8_start, u32 utf8_len, u16 minX,u16 minY,u16 maxX,u16 maxY]
            byte_count          INTEGER NOT NULL CHECK (byte_count >= 0),
            UNIQUE(segment_id, source_code, content_layout_hash)
        );

        -- Monotonic publication counter for stateless async-OCR/ASR-safe pagination cursors
        CREATE TABLE IF NOT EXISTS publication_counter (
            singleton_id        INTEGER PRIMARY KEY CHECK (singleton_id = 1),
            last_seq            INTEGER NOT NULL DEFAULT 0
        );
        INSERT OR IGNORE INTO publication_counter (singleton_id, last_seq) VALUES (1, 0);

        -- Immutable capture-order observation ID: id = 4 * frame_id + source_code
        -- Keeps FTS rowids strictly capture-ordered even when async OCR completes out of order.
        CREATE TABLE IF NOT EXISTS text_observations (
            id                  INTEGER PRIMARY KEY CHECK (id >= 0),
            frame_id            INTEGER NOT NULL REFERENCES frames(id) ON DELETE CASCADE,
            segment_id          INTEGER NOT NULL REFERENCES segments(id) ON DELETE CASCADE,
            app_id              INTEGER NOT NULL REFERENCES apps(id) ON DELETE RESTRICT,
            source_code         INTEGER NOT NULL CHECK (source_code IN (0, 1, 2)), -- 0 = vision_ocr, 1 = ax_lite, 2 = paddleocr_he
            captured_at_ms      INTEGER NOT NULL,
            published_seq       INTEGER NOT NULL CHECK (published_seq > 0),
            text_content_id     INTEGER NOT NULL REFERENCES text_contents(id) ON DELETE CASCADE,
            -- Denormalized indexed snapshot for external-content FTS5 joins
            body                TEXT NOT NULL,
            window_title        TEXT NOT NULL DEFAULT '',
            url                 TEXT NOT NULL DEFAULT '',
            app_name            TEXT NOT NULL,
            UNIQUE(frame_id, source_code)
        );

        CREATE INDEX IF NOT EXISTS idx_text_obs_time_id
            ON text_observations (captured_at_ms DESC, id DESC);
        CREATE INDEX IF NOT EXISTS idx_text_obs_app_source_id
            ON text_observations (app_id, source_code, id DESC);
        CREATE INDEX IF NOT EXISTS idx_text_obs_segment_id
            ON text_observations (segment_id, id DESC);
        CREATE INDEX IF NOT EXISTS idx_text_obs_pubseq
            ON text_observations (published_seq);

        -- Words index (BM25 / natural-language explicit `words` mode)
        CREATE VIRTUAL TABLE IF NOT EXISTS text_words_fts USING fts5(
            body,
            window_title,
            url,
            app_name,
            content='text_observations',
            content_rowid='id',
            tokenize='unicode61 remove_diacritics 2'
        );

        -- Compact case-insensitive trigram index (default Substring AND + smart-case `instr` verify)
        CREATE VIRTUAL TABLE IF NOT EXISTS text_literal_fts USING fts5(
            body,
            window_title,
            url,
            content='text_observations',
            content_rowid='id',
            tokenize='trigram case_sensitive 0',
            detail=none,
            columnsize=0
        );

        CREATE TRIGGER IF NOT EXISTS trg_text_obs_ai AFTER INSERT ON text_observations BEGIN
            INSERT INTO text_words_fts(rowid, body, window_title, url, app_name)
            VALUES (new.id, new.body, new.window_title, new.url, new.app_name);
            INSERT INTO text_literal_fts(rowid, body, window_title, url)
            VALUES (new.id, new.body, new.window_title, new.url);
        END;

        CREATE TRIGGER IF NOT EXISTS trg_text_obs_ad AFTER DELETE ON text_observations BEGIN
            INSERT INTO text_words_fts(text_words_fts, rowid, body, window_title, url, app_name)
            VALUES ('delete', old.id, old.body, old.window_title, old.url, old.app_name);
            INSERT INTO text_literal_fts(text_literal_fts, rowid, body, window_title, url)
            VALUES ('delete', old.id, old.body, old.window_title, old.url);
        END;

        CREATE TRIGGER IF NOT EXISTS trg_text_obs_au
        AFTER UPDATE OF body, window_title, url, app_name ON text_observations BEGIN
            INSERT INTO text_words_fts(text_words_fts, rowid, body, window_title, url, app_name)
            VALUES ('delete', old.id, old.body, old.window_title, old.url, old.app_name);
            INSERT INTO text_words_fts(rowid, body, window_title, url, app_name)
            VALUES (new.id, new.body, new.window_title, new.url, new.app_name);
            INSERT INTO text_literal_fts(text_literal_fts, rowid, body, window_title, url)
            VALUES ('delete', old.id, old.body, old.window_title, old.url);
            INSERT INTO text_literal_fts(rowid, body, window_title, url)
            VALUES (new.id, new.body, new.window_title, new.url);
        END;

        -- ============================================================================
        -- 5. Day-1 Bilingual Meeting Audio & Transcripts (Core Audio Taps + Dual WhisperKit EN/HE)
        -- ============================================================================

        CREATE TABLE IF NOT EXISTS meetings (
            id                  INTEGER PRIMARY KEY AUTOINCREMENT,
            started_at_ms       INTEGER NOT NULL,
            ended_at_ms         INTEGER CHECK (ended_at_ms IS NULL OR ended_at_ms >= started_at_ms),
            title               TEXT NOT NULL DEFAULT '',
            source_bundle_id    TEXT,                 -- detected active call app if known
            language_mode       TEXT NOT NULL DEFAULT 'auto' CHECK (language_mode IN ('auto', 'he', 'en')),
            calendar_uid        TEXT
        );

        CREATE INDEX IF NOT EXISTS idx_meetings_time
            ON meetings (started_at_ms DESC, id DESC);

        CREATE TABLE IF NOT EXISTS audio_segments (
            id                  INTEGER PRIMARY KEY AUTOINCREMENT,
            meeting_id          INTEGER REFERENCES meetings(id) ON DELETE SET NULL,
            channel             TEXT NOT NULL CHECK (channel IN ('mic', 'system')),
            file_rel_path       TEXT NOT NULL UNIQUE, -- relative to media/audio/
            status              TEXT NOT NULL CHECK (status IN ('open', 'finalized', 'recovered', 'evicting', 'pruned')),
            codec               TEXT NOT NULL DEFAULT 'aac',
            sample_rate_hz      INTEGER NOT NULL CHECK (sample_rate_hz > 0),
            started_at_ms       INTEGER NOT NULL,
            ended_at_ms         INTEGER CHECK (ended_at_ms IS NULL OR ended_at_ms >= started_at_ms),
            monotonic_start_ns  INTEGER NOT NULL,
            byte_size           INTEGER NOT NULL DEFAULT 0 CHECK (byte_size >= 0),
            pruned_at_ms        INTEGER
        );

        CREATE INDEX IF NOT EXISTS idx_audio_segments_time
            ON audio_segments (started_at_ms DESC);
        CREATE INDEX IF NOT EXISTS idx_audio_segments_meeting
            ON audio_segments (meeting_id, started_at_ms ASC);

        CREATE TABLE IF NOT EXISTS transcript_chunks (
            id                  INTEGER PRIMARY KEY AUTOINCREMENT,
            meeting_id          INTEGER REFERENCES meetings(id) ON DELETE SET NULL,
            audio_segment_id    INTEGER REFERENCES audio_segments(id) ON DELETE SET NULL,
            audio_offset_ms     INTEGER NOT NULL DEFAULT 0 CHECK (audio_offset_ms >= 0),
            started_at_ms       INTEGER NOT NULL,
            ended_at_ms         INTEGER NOT NULL CHECK (ended_at_ms >= started_at_ms),
            published_seq       INTEGER NOT NULL CHECK (published_seq > 0),
            channel             TEXT NOT NULL CHECK (channel IN ('mic', 'system')),
            speaker_label       TEXT NOT NULL DEFAULT '', -- 'me' | 'remote' | Phase 2 diarization cluster
            language            TEXT NOT NULL,            -- 'he', 'en', 'he-en'
            engine              TEXT NOT NULL,            -- 'whisperkit_ivrit_turbo', 'whisperkit_en_turbo', 'speech_analyzer'
            confidence          REAL,
            is_final            INTEGER NOT NULL DEFAULT 1 CHECK (is_final IN (0, 1)),
            text                TEXT NOT NULL,            -- verbatim transcript text (logical Unicode order)
            word_timings_blob   BLOB                      -- packed [u32 utf8_start, u32 utf8_len, u32 start_ms, u32 end_ms]
        );

        CREATE INDEX IF NOT EXISTS idx_transcript_time_id
            ON transcript_chunks (started_at_ms DESC, id DESC);
        CREATE INDEX IF NOT EXISTS idx_transcript_meeting_time
            ON transcript_chunks (meeting_id, started_at_ms ASC, id ASC);
        CREATE INDEX IF NOT EXISTS idx_transcript_pubseq
            ON transcript_chunks (published_seq);

        CREATE VIRTUAL TABLE IF NOT EXISTS transcript_words_fts USING fts5(
            text,
            speaker_label,
            content='transcript_chunks',
            content_rowid='id',
            tokenize='unicode61 remove_diacritics 2'
        );

        CREATE VIRTUAL TABLE IF NOT EXISTS transcript_literal_fts USING fts5(
            text,
            content='transcript_chunks',
            content_rowid='id',
            tokenize='trigram case_sensitive 0',
            detail=none,
            columnsize=0
        );

        CREATE TRIGGER IF NOT EXISTS trg_transcript_ai AFTER INSERT ON transcript_chunks BEGIN
            INSERT INTO transcript_words_fts(rowid, text, speaker_label)
            VALUES (new.id, new.text, new.speaker_label);
            INSERT INTO transcript_literal_fts(rowid, text)
            VALUES (new.id, new.text);
        END;

        CREATE TRIGGER IF NOT EXISTS trg_transcript_ad AFTER DELETE ON transcript_chunks BEGIN
            INSERT INTO transcript_words_fts(transcript_words_fts, rowid, text, speaker_label)
            VALUES ('delete', old.id, old.text, old.speaker_label);
            INSERT INTO transcript_literal_fts(transcript_literal_fts, rowid, text)
            VALUES ('delete', old.id, old.text);
        END;

        CREATE TRIGGER IF NOT EXISTS trg_transcript_au
        AFTER UPDATE OF text, speaker_label ON transcript_chunks BEGIN
            INSERT INTO transcript_words_fts(transcript_words_fts, rowid, text, speaker_label)
            VALUES ('delete', old.id, old.text, old.speaker_label);
            INSERT INTO transcript_words_fts(rowid, text, speaker_label)
            VALUES (new.id, new.text, new.speaker_label);
            INSERT INTO transcript_literal_fts(transcript_literal_fts, rowid, text)
            VALUES ('delete', old.id, old.text);
            INSERT INTO transcript_literal_fts(rowid, text)
            VALUES (new.id, new.text);
        END;

        -- ============================================================================
        -- 6. Pipeline Telemetry (Observability & Budget Tracking)
        -- ============================================================================

        CREATE TABLE IF NOT EXISTS metrics (
            id              INTEGER PRIMARY KEY AUTOINCREMENT,
            bucket_start_ms INTEGER NOT NULL,
            frames_seen     INTEGER NOT NULL DEFAULT 0,
            frames_kept     INTEGER NOT NULL DEFAULT 0,
            media_bytes     INTEGER NOT NULL DEFAULT 0,
            ocr_count       INTEGER NOT NULL DEFAULT 0,
            ocr_ms_sum      INTEGER NOT NULL DEFAULT 0,
            ax_count        INTEGER NOT NULL DEFAULT 0,
            ax_ms_sum       INTEGER NOT NULL DEFAULT 0,
            UNIQUE(bucket_start_ms)
        );

        -- ============================================================================
        -- Separate Helper-Written Databases (Created Outside recalld.db)
        -- ============================================================================
        -- 1) media/thumbs.db:
        --    CREATE TABLE thumbnails (
        --        frame_id      INTEGER PRIMARY KEY,
        --        chunk_id      INTEGER NOT NULL,
        --        width         INTEGER NOT NULL,
        --        height        INTEGER NOT NULL,
        --        jpeg_blob     BLOB NOT NULL
        --    );
        --    CREATE INDEX idx_thumbnails_chunk ON thumbnails (chunk_id);
        --
        -- 2) audit.db (written by Helpers/recalld so recalld.db stays strictly READONLY):
        --    CREATE TABLE mcp_audit (
        --        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        --        called_at_ms  INTEGER NOT NULL,
        --        client_label  TEXT NOT NULL,
        --        tool_name     TEXT NOT NULL,
        --        scope_json    TEXT NOT NULL,
        --        query_text    TEXT,              -- NULL unless opt-in query logging enabled
        --        returned_ids  TEXT NOT NULL,     -- JSON array of observation/frame IDs
        --        result_count  INTEGER NOT NULL,
        --        payload_bytes INTEGER NOT NULL,
        --        outcome       TEXT NOT NULL      -- 'ok' | error code
        --    );
        --    CREATE INDEX idx_mcp_audit_time ON mcp_audit (called_at_ms DESC);
        """#

    static let v2 = #"""

        -- recalld Reference SQLite Schema (v2, deferred work for Wave 2)
        -- Keep capture-time language hints even when indexing is deferred past restart.
        ALTER TABLE frames ADD COLUMN hebrew_hint INTEGER NOT NULL DEFAULT 0 CHECK (hebrew_hint IN (0,1));
        ALTER TABLE audio_segments ADD COLUMN asr_status TEXT NOT NULL DEFAULT 'pending'
            CHECK (asr_status IN ('pending','done','failed','skipped'));
        CREATE INDEX idx_transcript_audio_segment ON transcript_chunks(audio_segment_id);
        UPDATE audio_segments SET asr_status='done' WHERE EXISTS (
            SELECT 1 FROM transcript_chunks WHERE audio_segment_id=audio_segments.id
        );
        CREATE INDEX idx_audio_pending ON audio_segments(id DESC)
            WHERE asr_status='pending' AND status IN ('finalized','recovered');
        """#

    static let v3 = #"""

        -- recalld Reference SQLite Schema (v3, speaker diarization, voiceprints & meeting hints)
        ALTER TABLE meetings ADD COLUMN diarization_status TEXT NOT NULL DEFAULT 'pending'
            CHECK (diarization_status IN ('pending','done','skipped','failed'));

        CREATE TABLE IF NOT EXISTS speakers (
            id              INTEGER PRIMARY KEY AUTOINCREMENT,
            display_name    TEXT NOT NULL UNIQUE,
            embedding_blob  BLOB NOT NULL,
            sample_count    INTEGER NOT NULL DEFAULT 1 CHECK (sample_count > 0),
            updated_at_ms   INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS meeting_speaker_hints (
            id              INTEGER PRIMARY KEY AUTOINCREMENT,
            meeting_id      INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
            observed_at_ms  INTEGER NOT NULL,
            speaker_name    TEXT NOT NULL,
            source          TEXT NOT NULL CHECK (source IN ('zoom_ax','calendar','manual'))
        );

        CREATE INDEX IF NOT EXISTS idx_meeting_hints_time
            ON meeting_speaker_hints (meeting_id, observed_at_ms ASC);
        CREATE INDEX IF NOT EXISTS idx_meetings_diarization_pending
            ON meetings (id DESC) WHERE ended_at_ms IS NOT NULL AND diarization_status = 'pending';
        """#

    static let v4 = #"""

        -- recalld Reference SQLite Schema (v4, per-meeting speaker centroids for post-call rename learning)
        CREATE TABLE IF NOT EXISTS meeting_speakers (
            meeting_id      INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
            speaker_label   TEXT NOT NULL,
            embedding_blob  BLOB NOT NULL,
            PRIMARY KEY (meeting_id, speaker_label)
        );
        """#

    static let v5 = #"""

        -- recalld Reference SQLite Schema (v5, observed call participant roster for 1-click attribution)
        CREATE TABLE IF NOT EXISTS meeting_participants (
            meeting_id      INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
            display_name    TEXT NOT NULL,
            PRIMARY KEY (meeting_id, display_name)
        );
        """#

    static let v6 = #"""

        -- recalld Reference SQLite Schema (v6, dual-track capture for occluded/background call windows)
        ALTER TABLE frames ADD COLUMN capture_kind TEXT NOT NULL DEFAULT 'display'
            CHECK (capture_kind IN ('display','call_window'));
        CREATE INDEX idx_frames_call_window_time
            ON frames (captured_at_ms DESC, id DESC) WHERE capture_kind = 'call_window';
        """#

    static let v7 = #"""

        -- recalld Reference SQLite Schema (v7, watched windows, slide keyframes, local meeting briefs, semantic vectors)
        CREATE TABLE IF NOT EXISTS watched_windows (
            id              INTEGER PRIMARY KEY,
            bundle_id       TEXT NOT NULL,
            app_name        TEXT NOT NULL,
            window_title    TEXT NOT NULL DEFAULT '',
            window_id       INTEGER,
            enabled         INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
            created_at_ms   INTEGER NOT NULL,
            UNIQUE (bundle_id, window_title)
        );

        CREATE TABLE IF NOT EXISTS background_captures (
            frame_id            INTEGER PRIMARY KEY REFERENCES frames(id) ON DELETE CASCADE,
            kind                TEXT NOT NULL CHECK (kind IN ('call_window', 'watched_window')),
            watched_window_id   INTEGER REFERENCES watched_windows(id) ON DELETE SET NULL,
            slide_change_score  REAL NOT NULL DEFAULT 0,
            is_slide_keyframe   INTEGER NOT NULL DEFAULT 0 CHECK (is_slide_keyframe IN (0, 1))
        );
        CREATE INDEX idx_background_captures_kind
            ON background_captures (kind, is_slide_keyframe, frame_id DESC);
        CREATE INDEX idx_background_captures_watched
            ON background_captures (watched_window_id, frame_id DESC) WHERE watched_window_id IS NOT NULL;

        ALTER TABLE meetings ADD COLUMN brief_status TEXT NOT NULL DEFAULT 'pending'
            CHECK (brief_status IN ('pending', 'done', 'skipped', 'failed'));

        CREATE TABLE IF NOT EXISTS meeting_briefs (
            meeting_id          INTEGER PRIMARY KEY REFERENCES meetings(id) ON DELETE CASCADE,
            summary             TEXT NOT NULL DEFAULT '',
            decisions_json      TEXT NOT NULL DEFAULT '[]',
            action_items_json   TEXT NOT NULL DEFAULT '[]',
            open_questions_json TEXT NOT NULL DEFAULT '[]',
            links_and_refs_json TEXT NOT NULL DEFAULT '[]',
            engine              TEXT NOT NULL,
            generated_at_ms     INTEGER NOT NULL,
            source_chunk_count  INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS semantic_vectors (
            id              INTEGER PRIMARY KEY,
            item_kind       TEXT NOT NULL CHECK (item_kind IN ('frame', 'transcript', 'brief')),
            item_id         INTEGER NOT NULL,
            captured_at_ms  INTEGER NOT NULL,
            model           TEXT NOT NULL,
            dim             INTEGER NOT NULL CHECK (dim > 0),
            vector_blob     BLOB NOT NULL,
            snippet         TEXT NOT NULL DEFAULT '',
            UNIQUE (item_kind, item_id, model)
        );
        CREATE INDEX idx_semantic_vectors_time
            ON semantic_vectors (captured_at_ms DESC, id DESC);
        CREATE INDEX idx_semantic_vectors_kind
            ON semantic_vectors (item_kind, item_id);
        """#

    static let v8 = #"""

        -- recalld Reference SQLite Schema (v8, archive access paths and queue totals)
        -- Both queues start at the newest chunk and decode forwards within each GOP.
        CREATE INDEX idx_frames_pending_forward
            ON frames(media_chunk_id DESC, coalesce(preceding_sync_idx, 0) ASC, frame_index ASC)
            WHERE ocr_status='pending';
        CREATE INDEX idx_frames_pending_reverse
            ON frames(media_chunk_id DESC, coalesce(preceding_sync_idx, 0) DESC, frame_index ASC)
            WHERE ocr_status='pending';

        -- Count every OCR state, but only count ASR work on sealed or recovered audio.
        -- A status change and its counts commit or roll back in the same transaction.
        CREATE TABLE backlog_counts (
            state TEXT PRIMARY KEY CHECK (state IN ('pending','done','skipped','failed')),
            pictures INTEGER NOT NULL CHECK (pictures >= 0),
            audio INTEGER NOT NULL CHECK (audio >= 0)
        ) WITHOUT ROWID;
        WITH states(state) AS (VALUES('pending'),('done'),('skipped'),('failed')),
             pictures AS (SELECT ocr_status AS state,count(*) AS n FROM frames GROUP BY ocr_status),
             audio AS (SELECT asr_status AS state,count(*) AS n FROM audio_segments
                       WHERE status IN ('finalized','recovered') GROUP BY asr_status)
        INSERT INTO backlog_counts
        SELECT state,coalesce(pictures.n,0),coalesce(audio.n,0)
        FROM states LEFT JOIN pictures USING(state) LEFT JOIN audio USING(state);

        CREATE TRIGGER backlog_frames_insert AFTER INSERT ON frames BEGIN
            UPDATE backlog_counts SET pictures=pictures+1 WHERE state=new.ocr_status;
        END;
        CREATE TRIGGER backlog_frames_delete AFTER DELETE ON frames BEGIN
            UPDATE backlog_counts SET pictures=pictures-1 WHERE state=old.ocr_status;
        END;
        CREATE TRIGGER backlog_frames_update AFTER UPDATE OF ocr_status ON frames
        WHEN old.ocr_status<>new.ocr_status BEGIN
            UPDATE backlog_counts SET pictures=pictures-1 WHERE state=old.ocr_status;
            UPDATE backlog_counts SET pictures=pictures+1 WHERE state=new.ocr_status;
        END;
        CREATE TRIGGER backlog_audio_insert AFTER INSERT ON audio_segments
        WHEN new.status IN ('finalized','recovered') BEGIN
            UPDATE backlog_counts SET audio=audio+1 WHERE state=new.asr_status;
        END;
        CREATE TRIGGER backlog_audio_delete AFTER DELETE ON audio_segments
        WHEN old.status IN ('finalized','recovered') BEGIN
            UPDATE backlog_counts SET audio=audio-1 WHERE state=old.asr_status;
        END;
        CREATE TRIGGER backlog_audio_update AFTER UPDATE OF status,asr_status ON audio_segments
        WHEN old.status<>new.status OR old.asr_status<>new.asr_status BEGIN
            UPDATE backlog_counts SET audio=audio-1
                WHERE state=old.asr_status AND old.status IN ('finalized','recovered');
            UPDATE backlog_counts SET audio=audio+1
                WHERE state=new.asr_status AND new.status IN ('finalized','recovered');
        END;

        CREATE INDEX idx_capture_gaps_open ON capture_gaps(pipeline, reason) WHERE ended_at_ms IS NULL;

        -- Avoid rescanning every observation to enforce the FK for each deleted orphan.
        CREATE INDEX idx_text_obs_content ON text_observations(text_content_id);

        -- Cover the picker summary and discovery of visits in a narrow display interval.
        CREATE INDEX idx_display_time_segment ON frames(captured_at_ms DESC, id DESC, segment_id)
            WHERE capture_kind='display';
        """#

    static let v8SemanticRetention = #"""

        -- recalld Reference SQLite Schema (v8_semantic_retention, semantic_vectors lifecycle triggers)
        CREATE TRIGGER sv_obs_ad AFTER DELETE ON text_observations BEGIN
            DELETE FROM semantic_vectors WHERE item_kind='frame' AND item_id=OLD.frame_id;
        END;
        CREATE TRIGGER sv_frame_ad AFTER DELETE ON frames BEGIN
            DELETE FROM semantic_vectors WHERE item_kind='frame' AND item_id=OLD.id;
        END;
        CREATE TRIGGER sv_chunk_ad AFTER DELETE ON transcript_chunks BEGIN
            DELETE FROM semantic_vectors WHERE item_kind='transcript' AND item_id=OLD.id;
        END;
        CREATE TRIGGER sv_brief_ad AFTER DELETE ON meeting_briefs BEGIN
            DELETE FROM semantic_vectors WHERE item_kind='brief' AND item_id=OLD.meeting_id;
        END;
        CREATE TRIGGER sv_meeting_ad AFTER DELETE ON meetings BEGIN
            DELETE FROM semantic_vectors WHERE item_kind='brief' AND item_id=OLD.id;
        END;
        CREATE TRIGGER sv_obs_au AFTER UPDATE OF body, frame_id, published_seq ON text_observations BEGIN
            DELETE FROM semantic_vectors WHERE item_kind='frame' AND item_id=OLD.frame_id;
        END;
        CREATE TRIGGER sv_chunk_au AFTER UPDATE OF text, is_final, meeting_id, published_seq ON transcript_chunks BEGIN
            DELETE FROM semantic_vectors WHERE item_kind='transcript' AND item_id=OLD.id;
        END;
        CREATE TRIGGER sv_brief_au AFTER UPDATE OF summary, decisions_json, action_items_json, open_questions_json, links_and_refs_json ON meeting_briefs BEGIN
            DELETE FROM semantic_vectors WHERE item_kind='brief' AND item_id=OLD.meeting_id;
        END;
        """#

    static let v9 = #"""

        -- recalld Reference SQLite Schema (v9, standalone neural_windows table and lifecycle triggers)
        -- Clustered by (generation, item_kind, item_id, ordinal) so generations never interleave
        -- on disk and generation-scoped scans or deletes touch contiguous B-tree leaves.
        CREATE TABLE IF NOT EXISTS neural_windows (
            generation          TEXT NOT NULL,
            item_kind           TEXT NOT NULL CHECK (item_kind IN ('frame', 'transcript', 'brief')),
            item_id             INTEGER NOT NULL,
            ordinal             INTEGER NOT NULL CHECK (ordinal >= 0),
            captured_at_ms      INTEGER NOT NULL,
            indexed_seq         INTEGER NOT NULL CHECK (indexed_seq > 0),
            source_revision     BLOB NOT NULL,
            dim                 INTEGER NOT NULL CHECK (dim > 0),
            vec_q8              BLOB NOT NULL,
            PRIMARY KEY (generation, item_kind, item_id, ordinal)
        ) STRICT, WITHOUT ROWID;

        CREATE INDEX IF NOT EXISTS idx_nw_source
            ON neural_windows (item_kind, item_id);
        CREATE INDEX IF NOT EXISTS idx_nw_gen_time
            ON neural_windows (generation, captured_at_ms DESC, item_kind, item_id);

        CREATE TRIGGER nw_obs_ad AFTER DELETE ON text_observations BEGIN
            DELETE FROM neural_windows WHERE item_kind='frame' AND item_id=OLD.frame_id;
        END;
        CREATE TRIGGER nw_frame_ad AFTER DELETE ON frames BEGIN
            DELETE FROM neural_windows WHERE item_kind='frame' AND item_id=OLD.id;
        END;
        CREATE TRIGGER nw_chunk_ad AFTER DELETE ON transcript_chunks BEGIN
            DELETE FROM neural_windows WHERE item_kind='transcript' AND item_id=OLD.id;
        END;
        CREATE TRIGGER nw_brief_ad AFTER DELETE ON meeting_briefs BEGIN
            DELETE FROM neural_windows WHERE item_kind='brief' AND item_id=OLD.meeting_id;
        END;
        CREATE TRIGGER nw_meeting_ad AFTER DELETE ON meetings BEGIN
            DELETE FROM neural_windows WHERE item_kind='brief' AND item_id=OLD.id;
        END;
        CREATE TRIGGER nw_obs_au AFTER UPDATE OF body, frame_id, published_seq ON text_observations BEGIN
            DELETE FROM neural_windows WHERE item_kind='frame' AND item_id=OLD.frame_id;
        END;
        CREATE TRIGGER nw_chunk_au AFTER UPDATE OF text, is_final, meeting_id, published_seq ON transcript_chunks BEGIN
            DELETE FROM neural_windows WHERE item_kind='transcript' AND item_id=OLD.id;
        END;
        CREATE TRIGGER nw_brief_au AFTER UPDATE OF summary, decisions_json, action_items_json, open_questions_json, links_and_refs_json ON meeting_briefs BEGIN
            DELETE FROM neural_windows WHERE item_kind='brief' AND item_id=OLD.meeting_id;
        END;
        """#

    static let v10 = #"""

        -- recalld Reference SQLite Schema (v10, meeting lifecycle events & participant provenance)
        ALTER TABLE meetings ADD COLUMN transcript_state TEXT NOT NULL DEFAULT 'processing'
            CHECK (transcript_state IN ('legacy', 'processing', 'ready', 'partial', 'empty', 'failed', 'expired'));
        ALTER TABLE meetings ADD COLUMN transcript_revision INTEGER NOT NULL DEFAULT 0
            CHECK (transcript_revision >= 0);
        ALTER TABLE meetings ADD COLUMN transcript_digest BLOB;
        ALTER TABLE meetings ADD COLUMN input_version INTEGER NOT NULL DEFAULT 0
            CHECK (input_version >= 0);
        ALTER TABLE meetings ADD COLUMN end_reason TEXT
            CHECK (end_reason IS NULL OR end_reason IN ('closed', 'interrupted'));
        ALTER TABLE meetings ADD COLUMN speech_ms INTEGER NOT NULL DEFAULT 0
            CHECK (speech_ms >= 0);

        UPDATE meetings
        SET transcript_state = 'legacy', end_reason = 'closed'
        WHERE ended_at_ms IS NOT NULL;

        CREATE INDEX IF NOT EXISTS idx_meeting_finalize
            ON meetings(id)
            WHERE ended_at_ms IS NOT NULL AND transcript_state = 'processing';

        CREATE TABLE IF NOT EXISTS meeting_feed (
            id          INTEGER PRIMARY KEY CHECK (id = 1),
            epoch       BLOB NOT NULL,
            floor_seq   INTEGER NOT NULL DEFAULT 0 CHECK (floor_seq >= 0)
        );
        INSERT OR IGNORE INTO meeting_feed(id, epoch) VALUES (1, randomblob(16));

        CREATE TABLE IF NOT EXISTS meeting_events (
            seq         INTEGER PRIMARY KEY AUTOINCREMENT,
            meeting_id  INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
            event       TEXT NOT NULL,
            revision    INTEGER NOT NULL,
            at_ms       INTEGER NOT NULL,
            speech_ms   INTEGER,
            quality     TEXT,
            UNIQUE(meeting_id, event, revision),
            CHECK (
                (
                    event IN ('meeting_started', 'meeting_ended')
                    AND revision = 0
                    AND speech_ms IS NULL
                    AND quality IS NULL
                )
                OR
                (
                    event = 'transcript_ready'
                    AND revision >= 1
                    AND speech_ms IS NOT NULL
                    AND speech_ms >= 0
                    AND quality IN ('complete', 'partial')
                )
            )
        );

        ALTER TABLE meeting_participants ADD COLUMN email TEXT;
        ALTER TABLE meeting_participants ADD COLUMN invited INTEGER NOT NULL DEFAULT 0 CHECK (invited IN (0, 1));
        ALTER TABLE meeting_participants ADD COLUMN in_call INTEGER NOT NULL DEFAULT 0 CHECK (in_call IN (0, 1));
        """#

    static let v11 = #"""

        -- recalld Reference SQLite Schema (v11, single-writer screen removal)
        -- The transition to published shares a transaction with the frame changes.
        -- The manifest contains only media paths and IDs and is cleared after cleanup.
        CREATE TABLE maintenance_jobs (
            slot          INTEGER PRIMARY KEY CHECK (slot=1),
            token         TEXT,
            phase         TEXT NOT NULL CHECK (phase IN ('planned','staging','verified','published','cleaning','complete')),
            mutation_gen  INTEGER NOT NULL DEFAULT 0,
            manifest      BLOB,
            CHECK ((phase='complete') = (manifest IS NULL AND token IS NULL))
        );
        INSERT INTO maintenance_jobs(slot,phase) VALUES (1,'complete');
        """#
}
