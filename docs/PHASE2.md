# recalld — Phase 2 Binding Engineering Specification ("Select & Trust")

**Status:** Binding engineering specification (28/28 binding decisions, 5/5 design forks resolved)

**Implementation note for 0.1.12.** The HUD supports confirmed, screen-only time cuts, documented under [Screen history edits](ARCHITECTURE.md#screen-history-edits). The broader forget scopes, scheduled backups and physical cleanup guarantees below remain design targets. Meetings and existing backups are preserved.

**Baseline:** Phase 1 complete (macOS 27.0, Swift 6.4, SQLite 3.54.0, GRDB 7.12.1, MCP `swift-sdk` 1.0.0)
**Theme:** Direct bilingual text selection (English + Hebrew/Hebrish), passthrough crash-safe 30-day media thinning, offline meeting speaker diarization with timed turns, non-blocking targeted AX tree enrichment, app-owned destructive forgetting with honest storage cleanup guarantees, and scheduled verified backups.

---

## 0. Baseline Audit & Core Invariants

Two items from the original Phase 2 roadmap in [PHASE1_MVP.md](PHASE1_MVP.md) already shipped during Phase 1:
- **Hardware `VTDecompressionSession` decoder:** Shipped in `Sources/RecalldMedia/HEVCDecoder.swift` (with 96 MiB shared by quarter-res previews and one exact frame plus neighbor-GOP prefetch in `ScrubEngine.swift`). Warm settle reuses that exact frame. Compressed GOP caching still requires measured justification (`B26`).
- **SQLite Online Backup API:** Shipped in `Sources/RecalldCore/DatabaseBackupService.swift` (with `PRAGMA quick_check`, DELETE-journal conversion, and atomic rename). Phase 2 adds scheduled unattended snapshots, archive-specific rotation, encryption checks, and `doctor` reporting (`B25`).

All Phase 2 work preserves Phase 1 invariants from [DECISIONS.md](DECISIONS.md):
- **No first-party network code & verified helper isolation:** Recalld's own Swift source and `Contents/Helpers/recalld` contain zero networking symbols (verified by `./scripts/check-no-network.sh`, `./scripts/verify-bundle.sh`, and `sandbox-exec` deny-IP tests); third-party app dependencies run with downloads disabled and ONNX telemetry disabled before initialization.
- **Zero automatic redaction** (verbatim capture; forgetting is explicit, human-approved, and range-bounded).
- **App-only archive writer:** `Recalld.app` is the **sole writer** to `recalld.db`, `thumbs.db`, and `media/`. `Helpers/recalld` remains read-only on `recalld.db` and writes only `audit.db` (`B17`).
- **English + Hebrew ("Hebrish") parity** across selection, diarization, search, and UI.

---

## 1. Unanimous Binding Decisions (`P2-B1` – `P2-B28`)

### Storage, Journal & Compaction (`B1`–`B8`)
- **`P2-B1` — Shared durable `maintenance_jobs` journal (no `media_chunks` table rebuild):** One six-state journal (`planned → staging → verified → published → cleaning → complete`) shared by thinning and forgetting. Existing `media_chunks.status` constraint (`open | finalized | recovered | evicting | pruned`) is **unchanged**; replacement chunks are staged to temp filenames and inserted directly as `finalized` inside the publish transaction.
- **`P2-B2` — Durability ordering & orphan sweep:** Every staged media file is `fsync`'d and the publish DB transaction is durable (explicitly accounting for `synchronous=NORMAL` on `DatabasePool`) before any old file is unlinked. Never lose the last DB/journal reference to an owned file before unlink succeeds. Startup recovery resumes incomplete `cleaning` jobs, repairs survivor thumbnail ownership and byte accounting *before* evicting old thumbnails, rolls back pre-publish `staging`/`verified` jobs, and sweeps unreferenced files in `media/`.
- **`P2-B3` — Single `MaintenanceCoordinator`:** Serializes exclusive per-chunk reservations and scratch-byte budgets across retention, forgetting, thinning, backup, and diarization. Priority order: **emergency low-disk eviction (`C10`) → forgetting → thinning → backup & diarization**. Retention's detached task (`CaptureCoordinator.swift`) moves under this coordinator, and over-budget maintenance thins eligible chunks before evicting them. Preserves `C10`'s `≤ 2,000`-row delete batches.
- **`P2-B4` — `ChunkCompactor` is a verified passthrough remuxer:** Copies compressed `CMSampleBuffer`s directly (preserving original PTS — zero re-encode, zero generation loss, zero thumbnail regeneration for existing keyframes, testable without hardware encoders). Before publish, reopens the staged `.mov` and verifies every surviving sample's PTS, actual sync flag, preceding sync index, dimensions, and decodability using `SampleDecoding` (`CVReadOnlyPixelBuffer`).
- **`P2-B5` — Keyframe-based thinning with segment coverage:** Thinning retains existing sync samples (keyframes) plus a 60 s visual heartbeat, and guarantees **at least one decodable frame per `segment_id`**: its first keyframe, or the minimum necessary GOP prefix through its first frame if title/URL changes created a segment without a forced keyframe. No capture-side keyframe policy change (avoiding title-flap all-intra bloat).
- **`P2-B6` — Thinning eligibility & skip policy:** Eligible iff `kind = 'hevc_mov'`, `status IN ('finalized', 'recovered')`, `thinned_at_ms IS NULL`, `ended_at_ms < nowMS - thin_after_days * 86_400_000` (with wall-clock-jump protection against monotonic/capture anchors), and zero `ocr_status = 'pending'` frames (explicitly handling `failed`/`skipped` OCR). Exact pre-I/O byte estimate: if predicted survivor bytes `>= 80%` of current `byte_size`, skip remuxing and stamp `thinned_at_ms = nowMS`. For `heic_still`/PNG fallback chunks, delete non-survivor stills under the same segment/heartbeat rule.
- **`P2-B7` — Six explicit media availability states & on-read proxy:** Represent `exact`, `approximate`, `pending`, `unavailable`, `pruned`, and `thinned` consistently across HUD, CLI, and MCP. Fix `ArchiveQueries.swift` so a frame with `media_chunk_id IS NULL` is no longer misclassified as `MEDIA_PENDING` when thinned/pruned/recovered. Compute visual proxies **on read** via `idx_frames_segment_time` (same segment, available media, independently authorized under `--apps`/`--since`), never storing a dangling `proxy_frame_id` column, and never drawing exact-frame `RCL1` boxes over a proxy image.
- **`P2-B8` — Strictly additive `Schema.v3`:** No `media_chunks` rebuild, no `proxy_frame_id`, no `runtime_status` backup/thinning columns (since `CaptureRuntime.swift` clears `runtime_status` on clean shutdown). Register migration `.immediate` (avoids launch-blocking full-DB `foreign_key_check` on multi-million-row archives). Add indexes `idx_text_obs_content_id`, `idx_memory_notes_frame`, `idx_memory_notes_meeting`, `idx_media_chunks_thinning`, and `idx_speaker_turns_meeting`. Enable FTS5 `'secure-delete'=1` on all six FTS5 tables (`text_words_fts`, `text_literal_fts`, `transcript_words_fts`, `transcript_literal_fts`, `notes_words_fts`, `notes_literal_fts`).

### Forgetting & Deletion Integrity (`B9`–`B16`)
- **`P2-B9` — Logical-first `[start, end)` forgetting:** Adopt half-open `[start, end)` intervals everywhere (matching `MCP_CONTRACT.md`). Materialize affected logical records independent of whether physical media still exists (covering thinned, crash-recovered, previously pruned, and detached rows). Delete or repair `text_observations`, orphan `text_contents` (preserving content shared by surviving frames), `transcript_chunks`, `meeting_speaker_turns`, `memory_notes` (when `include_notes = true`), split/trim or collect empty `segments` (preventing `activity_summary` from leaking forgotten titles/URLs/durations), collect empty `meetings`, unused `meeting_speakers`, orphan `apps`, and in-range `audit.db` rows. Purge all in-memory caches (`LiveFrameRing`, `HEVCDecoder` previews, HUD model state, playback controllers).
- **`P2-B10` — Video forget: optional verified boundary-tail re-encode with mandatory snap fallback:**
  - **Snap baseline (always available & mandatory fallback):** A sample survives iff no forgotten frame precedes it in its GOP. Every logical frame row and `text_observations` row outside `[start, end)` survives; at most one GOP tail (`<= 29` frames per display) loses pixels and transitions to `thinned` (with on-read proxy). Note: GOP-prefix preservation from `B5` means previously thinned chunks can still contain dependent samples, so collateral image loss is always calculated from actual GOP dependencies and worst-case fallback impact is shown before approval.
  - **Non-gating optimization:** For the surviving tail of a boundary GOP, optionally re-encode those tail frames in a fresh hardware encoder session into a separate staged `.mov` chunk, independently verify every frame via `SampleDecoding`, and publish atomically; any encoder failure/unavailability falls back cleanly to snap.
- **`P2-B11` — Audio forget: fresh sample-anchored AAC slices + clean re-ASR:** Never mutate surviving audio rows in place and never do offset/transcript surgery. For any 25 s `.m4a` segment intersecting `[start, end)`, delete the original `audio_segments` row and its `transcript_chunks`, write 0–2 fresh surviving AAC slices (preserving sample-derived UTC/monotonic anchors, AAC priming correctness, and playback silence gaps) with **new `audio_segments` IDs** and `asr_status = 'pending'`, and let the normal ASR pipeline re-transcribe them. Fresh IDs neutralize stale in-flight ASR jobs automatically via `ArchiveIndexer`'s existing guard. Disclose that boundary words may re-transcribe slightly differently.
- **`P2-B12` — Mutation generation guard:** Maintain a monotonic `mutation_gen` counter incremented on every destructive forget (and speaker/note mutation). All asynchronous pipelines (OCR, ASR, diarization, `get_screenshot` post-read decode, playback, VisionKit analysis, clipboard copy) validate `mutation_gen` before publishing or disclosing results, preventing resurrection or post-forget leaks.
- **`P2-B13` — Honest three-state deletion guarantee:** Replace "zero data residue" with explicit status reporting:
  1. `logical_deletion_complete` — all matching rows deleted/repaired and invisible to queries.
  2. `managed_storage_cleanup_pending` — active WAL checkpoint or storage scrub was blocked (e.g., busy helper reader) and is queued for automatic retry.
  3. `managed_storage_cleanup_complete` — all applicable managed-storage checks succeeded (`PRAGMA secure_delete = ON` on both `recalld.db` and `thumbs.db`, FTS5 `'secure-delete'=1`, verified `wal_checkpoint(TRUNCATE)` returning `busy == 0 && log == checkpointed` on `recalld.db`, and all unlinks complete; `thumbs.db` uses rollback journal so no WAL checkpoint applies). No `VACUUM` or `incremental_vacuum` inline inside forget. Schedule a one-time journaled FTS5 `rebuild` after enabling `'secure-delete'=1` to clear pre-v3 deletion markers (verified by `T8`).
- **`P2-B14` — Backup & physical threat-model disclosure:** Explicitly disclose file-level boundaries: APFS snapshots, SSD wear-leveling, prior MCP client disclosures, and existing backup snapshots are outside active-DB erasure. Every forget plan enumerates affected backup snapshots in the configured backup folder (letting the user re-snapshot and rotate older backups or explicitly accept the residue), and the backup scheduler refuses to publish any snapshot started before a committed forget (`mutation_gen` check).
- **`P2-B15` — App-only human confirmation & durable job lifecycle:** The forget plan IS the `planned` row in `maintenance_jobs` — bound to archive identity, normalized arguments, effective scope, affected-record revisions, expiration TTL (5 min), and single-use execution. **Destructive approval happens ONLY inside a native `Recalld.app` confirmation sheet** (never auto-confirmed by an MCP agent and never confirmed over a CLI TTY that an agent could drive via a PTY). MCP and CLI receive a `job_id` and poll job status (preserving idempotent committed results across dropped responses). Standard error codes: `PLAN_STALE`, `PLAN_EXPIRED`, `ALREADY_COMMITTED`, `APP_NOT_RUNNING`.
- **`P2-B16` — Foreground-attributed app scope:** App-scoped deletion (`apps: [...]`) selects foreground-attributed capture records (`segments.app_id`). Because `SystemAudioTapAdapter` records a global system mix and `SCStream` captures full display pixels, the plan explicitly warns about visible background windows and rejects app-scoped mixed-audio deletion unless the user explicitly accepts its broader impact in the confirmation sheet.

### Control Channel & MCP Surface (`B17`–`B20`)
- **`P2-B17` — App-only writer + instance lock:** `Recalld.app` acquires a non-blocking exclusive `flock` on `$RECALLD_HOME/writer.lock` **before** opening `recalld.db` writable, running migrations, or binding the control socket. `Helpers/recalld` never acquires `writer.lock`, never opens `recalld.db` writable, and returns `APP_NOT_RUNNING` when the app control channel is unavailable.
- **`P2-B18` — Authenticated Unix domain socket (`RecalldPaths.controlSocket`):**
  - Path rule (respecting macOS's 104-byte `sun_path` ceiling): use `$RECALLD_HOME/control.sock` when UTF-8 byte length `<= 103`; otherwise use `<DARWIN_USER_TEMP_DIR>/recalld-<first 16 hex of SHA-256(realpath(home))>.sock` (mode `0600` in per-user dir). Bind rejects longer paths and re-binds cleanly on stale socket removal after `writer.lock` is held.
  - Peer authentication: extract `LOCAL_PEERTOKEN` (`audit_token_t`), resolve `SecCodeCopyGuestWithAttributes` (`kSecGuestAttributeAudit`), and validate code signature against `<app bundle ID>.helper` with the app's own anchor (`SecCodeCheckValidity`). Unsigned dev/CI builds fall back to same-UID (`getpeereid`) and `doctor` reports that explicitly. Document the same-UID trust boundary honestly: signature check is defense in depth, while the **in-app confirmation sheet** is the destructive authorization boundary.
- **`P2-B19` — Exactly two fixed-size, non-paginated MCP resource templates:**
  - `resources/list` always returns `[]`.
  - `resources/templates/list` advertises **`recalld://frame/{id}`** and **`recalld://meeting/{id}`** only (no transcript template, no query-param pagination).
  - `resources/read` returns a fixed-size summary wrapped in `untrusted_evidence: true`, routing through the exact same tool query, `--since`/`--apps` scope enforcement, and `audit.db` logging paths (pointing agents to `get_frame_context` / `get_meeting_transcript` tools for full paginated text).
- **`P2-B20` — `add_memory_note`, cursors & error details:**
  - Exposed only under `--allow-writes` (via `control.sock` to `Recalld.app`).
  - Persists note attribution (`app_bundle_id` / `source_client`) independently of nullable `frame_id`/`meeting_id` anchors, defines explicit behavior for unanchored notes under `--apps` (excluded when `--apps` filter is active unless matching attribution), supports note pagination, includes `mutation_gen` in the search snapshot cursor contract (returning `CURSOR_EXPIRED` across destructive forgets), keeps notes excluded from default `search_memory` `sources` unless requested or returned with explicit provenance, and adds a structured `error_detail` object to the MCP error envelope (`MemoryServer.swift`).

### Core User Features (`B21`–`B26`)
- **`P2-B21` — Meeting speaker turns & verified model provenance:**
  - Persist `meeting_speaker_turns(id, meeting_id, speaker_id, channel, start_ms, end_ms, generation)` in wall-clock ms (surviving audio re-slicing in `B11`, clipped cleanly by forget).
  - `MeetingPlayerView` and `get_meeting_transcript` render per-turn runs on read by intersecting `meeting_speaker_turns` with `word_timings_blob` UTF-8 ranges (falling back to whole-row dominant speaker when word timings are absent).
  - `transcript_chunks.speaker_id` is a compatibility dominant-speaker projection recomputed per generation. Drop `has_overlap` (overlap is derived directly from intersecting turns). Re-diarization atomically replaces generation `N` with `N+1` while carrying forward user speaker renames to the maximally overlapping new cluster.
  - Only **user-assigned** speaker names populate `transcript_chunks.speaker_label` (or scope default `transcript_words_fts` `MATCH` to `text` column so searching `"speaker"` / `"1"` never matches generic `"Speaker 1"` labels!).
  - Start with **one verified CoreML model family** (exact pinned repo/revision, exact filenames matching either `FluidInference` Community-1 OR legacy segmentation-3.0+WeSpeaker — never mixed!), with a checked-in manifest recording URLs, licenses/attributions (`MIT` / `Apache-2.0` / `CC-BY-4.0`), tensor input/output contracts, preprocessing, and per-file **SHA-256 verification** in `scripts/fetch-models.sh`. Drop any model that cannot be fetched anonymously or pinned.
  - Unprovisioned diarization remains `'pending'` (never `'skipped'`), waits for both `mic` and `system` ASR completion (or reconciles late mic publications), and backfills historical meetings only under an AC-power / idle guard. Pruned audio transitions to `'skipped'`.
- **`P2-B22` — Diarization quality & echo guard:** Treat `mic` (`Me`) as a default presentation label rather than cryptographic identity; add a cross-channel acoustic energy/correlation echo guard to avoid transcribing speakerphone bleed twice as `Me`; measure and gate diarization on real English + Hebrew DER/JER fixtures (including 5+ speakers and a 2-hour memory benchmark — bounding clustering memory without an unbounded O(N²) dense matrix).
- **`P2-B23` — Non-blocking targeted AX enrichment:**
  - Keep Phase 1's inline read-only `AXLiteAdapter` (title, URL, focused visible text — feeding exclusions and `OCRHints.needsHebrew`, holding the capture gate `<= 50 ms`).
  - Run expanded bounded tree walks **asynchronously after frame persistence** (never holding the capture gate; zero dropped frames), publishing **exactly one immutable `source_code = 1` row per frame**: for tree-policy apps, hold lite text in memory until the async walk finishes (emitting consolidated text on success, or falling back to lite text on failure/staleness/budget overrun).
  - Yield at node boundaries to the next frame's inline read; use batched `AXUIElementCopyMultipleAttributeValues`, targeted descent from the focused window, visible-range reads (`kAXVisibleCharacterRangeAttribute` + `kAXStringForRangeParameterizedAttribute`) for text areas (never unbounded `AXValue` scrollback), cycle detection, PID/process-instance validation, and per-object `AXUIElementSetMessagingTimeout` (never mutating the system-wide element timeout!) plus an independent wall-clock deadline (`80 ms`).
  - Default policies live in code with user overrides in `ax_app_policies` including an explicit **`off`** mode. `"AXManualAccessibility"` (literal string — not an SDK constant) is **Electron-only, opt-in off by default**, gated by a per-app validation matrix. Persist circuit-breaker trip counters so `recalld doctor --json` can report them.
- **`P2-B24` — Bilingual frame selection (`RCL1` gate first; Live Text deferred & default-off):**
  - **Phase 2 Gate (Layer A):** Multi-line `RCL1` drag-selection in `HistoricalFrameView` with whole-line fallback (preserving grapheme boundaries and logical Unicode order across English, Hebrew, Hebrish, RTL, and BiDi), preserving Phase 1's single-click-line and double-click-whole-frame copy ergonomics, and keeping "Copy AX Text" as a separate explicit action (no heuristic AX-to-OCR line alignment). All copies remain unconditionally `.currentHostOnly` (no Universal Clipboard toggle).
  - **Deferred Optional Layer B (VisionKit Live Text, default-off in a later sub-wave):** Mounted as a **sibling AppKit view** alongside `HistoricalFrameView` inside a container `NSView` (never as a subview of a layer-hosting view), actor-isolated `ImageAnalysis` ownership (not `Sendable`), `.textSelection` only on settled exact non-Hebrew frames (`ImageAnalyzer.isSupported` + `supportedTextRecognitionLanguages` checked at runtime), generation-validated against `mutation_gen`, with app-owned Copy reading `selectedText` and native Look Up / Translate / Share menu items stripped via `ImageAnalysisOverlayViewDelegate`.
- **`P2-B25` — Scheduled backups:** Extend shipped `DatabaseBackupService.run(to:)` (retaining `quick_check`, DELETE-journal conversion, atomic rename, and **per-home filename prefix** + timestamp so dev and prod never clobber each other in a shared folder). Persist schedule/destination/last-backup metadata in `settings.json` (not `runtime_status`). Require a verified encrypted destination (**unknown encryption treated as unencrypted** and refused unless explicitly overridden), detect/warn on cloud-synced folders, rotate snapshots per archive prefix, and abort publication if `mutation_gen` advanced during backup.
- **`P2-B26` — Scrubber settle reuse before compressed caching:** Implemented in `HEVCDecoder.swift`. A foreground preview retains its exact CGImage when both images fit. Media generation, frame and sync checks guard reuse. Do **not** add a multi-GOP compressed cache unless real-hardware benchmarks show a measurable cross-GOP stall afterward (and if added later, bound strictly by actual sample bytes, permit oversized-GOP bypass, and invalidate on media replacement/forget).

---

## 2. Schema Migration (`Schema.v3` — Strictly Additive)

Executed in `Sources/RecalldCore/Schema.swift` registered with `.immediate` foreign-key checks (no table rebuild of `media_chunks`):

```sql
-- 1) Durable maintenance journal (B1, B2, B3, B15)
CREATE TABLE IF NOT EXISTS maintenance_jobs (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    kind                TEXT NOT NULL CHECK (kind IN ('thin', 'forget', 'fts_rebuild')),
    state               TEXT NOT NULL CHECK (state IN ('planned', 'staging', 'verified', 'published', 'cleaning', 'complete', 'rolled_back', 'failed')),
    cleanup_state       TEXT CHECK (cleanup_state IN ('logical_deletion_complete', 'managed_storage_cleanup_pending', 'managed_storage_cleanup_complete')),
    archive_id          TEXT NOT NULL,
    scope_json          TEXT NOT NULL DEFAULT '{}',
    args_json           TEXT NOT NULL,
    plan_json           TEXT NOT NULL DEFAULT '{}',
    result_json         TEXT,
    revision_hash       TEXT NOT NULL,
    created_at_ms       INTEGER NOT NULL,
    expires_at_ms       INTEGER,
    updated_at_ms       INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS maintenance_artifacts (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    job_id              INTEGER NOT NULL REFERENCES maintenance_jobs(id) ON DELETE CASCADE,
    role                TEXT NOT NULL CHECK (role IN ('staged_media', 'old_media', 'staged_audio', 'old_audio')),
    file_rel_path       TEXT NOT NULL,
    is_audio            INTEGER NOT NULL DEFAULT 0 CHECK (is_audio IN (0, 1)),
    target_chunk_id     INTEGER,
    unlinked_at_ms      INTEGER
);
CREATE INDEX IF NOT EXISTS idx_maint_artifacts_job ON maintenance_artifacts(job_id);
CREATE INDEX IF NOT EXISTS idx_maint_jobs_active ON maintenance_jobs(state, id)
    WHERE state NOT IN ('complete', 'rolled_back', 'failed');

-- 2) Monotonic mutation generation for async-invalidation & cursor safety (B12, B20)
CREATE TABLE IF NOT EXISTS archive_state (
    singleton_id        INTEGER PRIMARY KEY CHECK (singleton_id = 1),
    archive_id          TEXT NOT NULL,
    mutation_gen        INTEGER NOT NULL DEFAULT 0 CHECK (mutation_gen >= 0)
);

-- 3) Additive thinning metadata on media_chunks (status CHECK unchanged!) (B1, B6)
ALTER TABLE media_chunks ADD COLUMN thinned_at_ms INTEGER;
ALTER TABLE media_chunks ADD COLUMN compacted_from_chunk_id INTEGER REFERENCES media_chunks(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS idx_media_chunks_thinning
    ON media_chunks (ended_at_ms ASC)
    WHERE status IN ('finalized', 'recovered') AND kind = 'hevc_mov' AND thinned_at_ms IS NULL;

-- 4) Missing orphan-GC index on text_observations (B8)
CREATE INDEX IF NOT EXISTS idx_text_obs_content_id ON text_observations(text_content_id);

-- 5) Meeting diarization & timed speaker turns (B21)
ALTER TABLE meetings ADD COLUMN diarization_status TEXT NOT NULL DEFAULT 'pending'
    CHECK (diarization_status IN ('pending', 'done', 'skipped', 'failed'));
ALTER TABLE meetings ADD COLUMN diarization_generation INTEGER NOT NULL DEFAULT 0;
ALTER TABLE meetings ADD COLUMN diarization_model TEXT;

CREATE TABLE IF NOT EXISTS meeting_speakers (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    meeting_id          INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
    cluster_key         TEXT NOT NULL,      -- 'me' | 'spk_00' | 'spk_01' ...
    display_name        TEXT NOT NULL,      -- 'Me' | 'Speaker 1' | user-renamed 'Noa'
    user_renamed        INTEGER NOT NULL DEFAULT 0 CHECK (user_renamed IN (0, 1)),
    color_index         INTEGER NOT NULL DEFAULT 0 CHECK (color_index >= 0),
    is_me               INTEGER NOT NULL DEFAULT 0 CHECK (is_me IN (0, 1)),
    updated_at_ms       INTEGER NOT NULL,
    UNIQUE(meeting_id, cluster_key)
);

CREATE TABLE IF NOT EXISTS meeting_speaker_turns (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    meeting_id          INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
    speaker_id          INTEGER NOT NULL REFERENCES meeting_speakers(id) ON DELETE CASCADE,
    channel             TEXT NOT NULL CHECK (channel IN ('mic', 'system')),
    start_ms            INTEGER NOT NULL,
    end_ms              INTEGER NOT NULL CHECK (end_ms >= start_ms),
    generation          INTEGER NOT NULL CHECK (generation > 0)
);
CREATE INDEX IF NOT EXISTS idx_speaker_turns_meeting
    ON meeting_speaker_turns(meeting_id, generation, start_ms);

ALTER TABLE transcript_chunks ADD COLUMN speaker_id INTEGER REFERENCES meeting_speakers(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS idx_transcript_speaker ON transcript_chunks(speaker_id);
CREATE INDEX IF NOT EXISTS idx_meetings_diarization_pending
    ON meetings (id DESC) WHERE diarization_status = 'pending' AND ended_at_ms IS NOT NULL;

-- 6) Memory notes with persisted attribution & FTS5 (B20)
CREATE TABLE IF NOT EXISTS memory_notes (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    created_at_ms       INTEGER NOT NULL,
    updated_at_ms       INTEGER NOT NULL,
    anchor_time_ms      INTEGER NOT NULL,
    frame_id            INTEGER REFERENCES frames(id) ON DELETE SET NULL,
    meeting_id          INTEGER REFERENCES meetings(id) ON DELETE SET NULL,
    app_bundle_id       TEXT,               -- persisted independently of nullable frame_id
    published_seq       INTEGER NOT NULL CHECK (published_seq > 0),
    source_client       TEXT NOT NULL DEFAULT 'user',
    title               TEXT NOT NULL DEFAULT '',
    body                TEXT NOT NULL,
    tags_json           TEXT NOT NULL DEFAULT '[]'
);
CREATE INDEX IF NOT EXISTS idx_memory_notes_time ON memory_notes(anchor_time_ms DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_memory_notes_pubseq ON memory_notes(published_seq);
CREATE INDEX IF NOT EXISTS idx_memory_notes_frame ON memory_notes(frame_id);
CREATE INDEX IF NOT EXISTS idx_memory_notes_meeting ON memory_notes(meeting_id);

CREATE VIRTUAL TABLE IF NOT EXISTS notes_words_fts USING fts5(
    title, body, tags_json,
    content='memory_notes', content_rowid='id',
    tokenize='unicode61 remove_diacritics 2'
);
CREATE VIRTUAL TABLE IF NOT EXISTS notes_literal_fts USING fts5(
    title, body,
    content='memory_notes', content_rowid='id',
    tokenize='trigram case_sensitive 0', detail=none, columnsize=0
);
-- Standard AI/AD/AU triggers mirror text_observations triggers.

-- 7) FTS5 secure-delete on ALL six FTS indexes (B8, B13)
INSERT INTO text_words_fts(text_words_fts, rank) VALUES ('secure-delete', 1);
INSERT INTO text_literal_fts(text_literal_fts, rank) VALUES ('secure-delete', 1);
INSERT INTO transcript_words_fts(transcript_words_fts, rank) VALUES ('secure-delete', 1);
INSERT INTO transcript_literal_fts(transcript_literal_fts, rank) VALUES ('secure-delete', 1);
INSERT INTO notes_words_fts(notes_words_fts, rank) VALUES ('secure-delete', 1);
INSERT INTO notes_literal_fts(notes_literal_fts, rank) VALUES ('secure-delete', 1);

-- 8) AX user overrides + persisted breaker diagnostics (B23)
CREATE TABLE IF NOT EXISTS ax_app_policies (
    bundle_id           TEXT PRIMARY KEY,
    mode                TEXT NOT NULL CHECK (mode IN ('off', 'lite_only', 'tree_readonly', 'tree_manual_ax')),
    max_depth           INTEGER NOT NULL DEFAULT 8 CHECK (max_depth BETWEEN 1 AND 16),
    max_nodes           INTEGER NOT NULL DEFAULT 128 CHECK (max_nodes BETWEEN 8 AND 512),
    updated_at_ms       INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS ax_diagnostics (
    bundle_id           TEXT PRIMARY KEY,
    trip_count          INTEGER NOT NULL DEFAULT 0,
    last_tripped_at_ms  INTEGER,
    last_reason         TEXT
);
```

---

## 3. Phased Implementation Waves (`P2-B28`)

```text
┌─────────┬────────────────────────────────────────────────────┬───────────────────────────┐
│ Wave    │ Deliverables                                       │ Focus Area                │
├─────────┼────────────────────────────────────────────────────┼───────────────────────────┤
│ Wave 4A │ Schema.v3, writer.lock, MaintenanceCoordinator,    │ Storage & Maintenance     │
│ Found.  │ maintenance_jobs recovery & sweep, ChunkCompactor  │                           │
│         │ passthrough remuxer, P2-2 Thinning, 6-state media  │                           │
│         │ availability & on-read proxy                       │                           │
├─────────┼────────────────────────────────────────────────────┼───────────────────────────┤
│ Wave 4B │ P2-3 Offline Diarizer (verified CoreML manifest +  │ Diarization, AX & UI      │
│ Feat.   │ turns + echo guard), P2-4 Async AX enrichment +    │                           │
│         │ breaker, P2-1 RCL1 drag-select + Speaker UI,       │                           │
│         │ P2-6 Scheduled backup & full-res settle reuse      │                           │
├─────────┼────────────────────────────────────────────────────┼───────────────────────────┤
│ Wave 4C │ In-app Forget executor + confirmation sheet FIRST, │ Forget & Control Channel  │
│ Destr.  │ optional boundary-tail re-encode + audio slices,   │                           │
│         │ FTS/WAL cleanup states, THEN LocalControlServer    │                           │
│         │ (Unix socket + audit token), MCP writes & 2 URI    │                           │
│         │ templates (frame/{id}, meeting/{id}), memory_notes │                           │
├─────────┼────────────────────────────────────────────────────┼───────────────────────────┤
│ Wave 4D │ Full T1–T17 + fault injection, positive-control    │ End-to-End Verification   │
│ Signoff │ privacy scans, EN/HE DER & replay >=5x             │                           │
│         │ benchmarks, optional Live Text sibling-view gate   │                           │
└─────────┴────────────────────────────────────────────────────┴───────────────────────────┘
```

---

## 4. Mandatory Acceptance Gates (`P2-B27`)

All Phase 1 gates remain mandatory (`swift test` 100% green, 0 warnings under `.treatWarning("DeprecatedDeclaration", as: .error)`, `./scripts/check-no-network.sh` exit 0, `./scripts/bundle.sh --unsigned-ci` exit 0). Hardware/model benchmarks remain separate from the fast TCC-free `swift test` loop.

### Storage, Migration & Maintenance (`T1`–`T4`, `F7`–`F11`)
- **`T1` — Populated `v2 → v3` migration:** Preserves IDs, FKs, indexes, `published_seq`, FTS results, and autoincrement behavior; launch-time budget verified on a 5M-frame DB.
- **`T2` — `SIGKILL` crash recovery at every journal transition:** Kill before/after `staging`, `verified`, `published`, thumbnail ownership repair, and unlink; restart twice to prove idempotence, zero broken thumbnails, and zero unreferenced files on disk after startup sweep.
- **`T3` — Competing maintenance:** Simultaneous retention, thinning, backup, and forget on the same oldest chunk — single owner, priority order respected, thin-before-evict verified, and backup never outlives a committed forget.
- **`T4` — Disk exhaustion (`ENOSPC`) & clock jumps:** ENOSPC during staging/thumbnails/backup/commit leaves original media intact; wall-clock jump years forward does not mass-thin the archive in one pass; handles `recovered` torn-tail chunks, `heic_still`, and Hebrew-pending chunks cleanly.
- **`T-Thin` — Representative thinning gate:** Real-shaped replay fixture achieves `>= 5×` size reduction while preserving 100% of `text_observations`, segment coverage (including keyless segments via GOP prefix), and valid on-read proxies even after subsequent eviction/forget.

### Forgetting, Privacy & Control Channel (`T5`–`T12`, `F1`–`F6`, `F14`, `F18`)
- **`T5` — Media-less & "now" forgetting:** Forget thinned, crash-recovered, pruned, detached, and active-capture/active-meeting (`end` clamped to plan time) records; zero surviving hits across search, context, `activity_summary`, timeline, or resource templates.
- **`T6` — In-flight resurrection prevention:** Hold OCR, ASR, diarization, `get_screenshot`, playback, and clipboard operations across a forget; release afterward — zero stale publication, zero survivors marked `failed`, zero disclosed deleted evidence.
- **`T7` — Busy WAL checkpoint:** Hold a helper read transaction across forget — reports `managed_storage_cleanup_pending` (never falsely claims complete) and transitions to `managed_storage_cleanup_complete` once the reader releases and retry succeeds.
- **`T8` — Widened canary scan with mandatory positive control:** Prove detector finds unique canary tokens (case-folded, NFC/NFD, trigram windows across body, window title, URL, app name, meeting title, speaker name, note) *before* forget, then assert **0 occurrences** after forget (including pre-v3 historical FTS residue after one-time rebuild) across `recalld.db`, `-wal`, `thumbs.db` (+ journal), `audit.db`, and `media/`.
- **`T9` & `T10` — Real media & audio boundary verification:** Delete middle, prefix, and suffix of 44.1/48 kHz AAC segments (both tracks) and HEVC GOPs; decode every surviving frame, thumbnail, and AAC slice and assert absence of synthetic visual/audio markers from `[start, end)` plus intact word seeks and preserved silence gaps.
- **`T11` — Scope crossing & authorization:** Out-of-scope proxy ID, detached/backdated note, app-scoped mixed audio, mismatched URI, expired/stale plan (`PLAN_STALE`/`PLAN_EXPIRED`/`ALREADY_COMMITTED`), and prompt-injected MCP agent attempting self-confirm (must require app sheet).
- **`T12` — Cursor stability:** Speaker renames, backdated notes, late OCR, and forgets between pages produce no silent duplication or skips (`CURSOR_EXPIRED` across destructive `mutation_gen`).
- **`T-Sock` — Control socket hardening:** Path `> 103` bytes uses `<DARWIN_USER_TEMP_DIR>/recalld-<hash>.sock`, stale socket after `SIGKILL`, second app instance refused by `writer.lock`, non-helper peer signature rejected, `SIGPIPE` ignored, `APP_NOT_RUNNING` when app is stopped.

### Selection, AX, Diarization, Backup & Offline (`T13`–`T17`, `F12`–`F13`, `F16`–`F17`)
- **`T13` — Bilingual selection & clipboard safety:** Multi-line `RCL1` drag-select copies exact logical-order English, Hebrew, and Hebrish with `.currentHostOnly`; single-click copies line, double-click copies whole frame; 120 Hz presentation stays within `8.33 ms` budget; if optional Live Text is enabled, `⌘C` and menu Copy each perform exactly one `.currentHostOnly` write with zero Look Up / Translate / Share items.
- **`T14` — AX containment:** Hung target, PID reuse, cyclic tree, 100k-line scrollback under byte cap, oversized child list, focus change mid-walk dropping stale results, partial results on budget overrun, inline hold `<= 50 ms`, zero dropped frames, and breaker counters visible in `recalld doctor --json`.
- **`T15` — Diarization quality & scale:** Multi-turn 25 s utterance rendered per-turn via `meeting_speaker_turns`, speakerphone bleed echo-guard fixture, pruned-audio meeting (`skipped`), rename followed by query `"speaker"` returning zero generic label hits, measured English + Hebrew DER/JER gates, 5+ speakers, and 2-hour memory bound.
- **`T16` — Backup integrity:** Dev/prod sharing one folder (distinct prefixes), destination unplugged mid-run, unknown encryption treated as unencrypted, cloud-synced folder warning, rotation, restore, and backup racing forget.
- **`T17` — Runtime offline enforcement:** Run full capture, OCR, ASR, and diarization inference with outbound networking blocked at OS/sandbox level and confirm zero attempted connections.
