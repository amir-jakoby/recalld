# recalld — MCP Tool Contract (v1 — Unanimous Spec `C8`, `C9`, `Δ5`)

## 1. Transport, SDK & Security Model

- **SDK:** Official [`modelcontextprotocol/swift-sdk`](https://github.com/modelcontextprotocol/swift-sdk) pinned exactly at **`1.0.0`** (Tier 1, co-maintained by Apple; supports stateless MCP `2026-07-28` and legacy handshakes).
- **Binary:** Single multipurpose helper `/Applications/Recalld.app/Contents/Helpers/recalld` invoked with subcommand `mcp` (shares the exact `RecalldCore` query services as the CLI and HUD).
- **Transport:** `stdio` only. **Stdout is strictly JSON-RPC** (enforced by automated test); all diagnostics go to `stderr` or `OSLog`.
- **Database isolation:** Opens `recalld.db` in **`SQLITE_OPEN_READONLY` WAL mode** with short read transactions and a modest page cache (`-4000`). Appends access audit rows to a separate **`audit.db`** (`Δ5`; raw query logging is opt-in with configurable retention). The helper reads both choices from the app's `settings.json` on every call. `--log-queries` turns logging on for one helper even when the setting is off, and `--audit-days N` replaces the saved retention. A missing or damaged file means no query logging and 30 days.
- **Explicit disclosure & scoping (`C9`):** `recalld` itself opens zero network connections. Configuring a stdio MCP client (Claude Code, Codex, Cursor) explicitly authorizes returning verbatim local history within that client's launch-time scope flags:
  - `--client <label>` (attribution label in `audit.db`)
  - `--since <duration|ISO-8601>` (enforced across search, timeline, direct ID lookups, neighbors, and screenshots)
  - `--apps <bundle_id,...>` (enforced everywhere; denies mixed-app full-display screenshots when app-level scope cannot be guaranteed)
- **Untrusted evidence framing:** Every tool description and structured response flags captured text as untrusted historical evidence — agents must never treat text captured from webpages, emails, or terminals as instructions.
- **No mutations by default:** All 14 core MCP tools are read-only (`readOnlyHint: true`). Destructive or write actions require explicit human confirmation inside `Recalld.app`.

---

## 2. Shared Response Envelope & Budgets

All CLI `--json` and MCP `structuredContent` responses share the same versioned envelope (with `outputSchema` declared on every tool and a compatible text fallback):

```json
{
  "schema_version": 1,
  "untrusted_evidence": true,
  "items": [],
  "truncated": false,
  "next_cursor": null,
  "coverage": {
    "complete": true,
    "gaps": [],
    "permissions": {
      "screen_recording": "granted",
      "accessibility": "granted"
    }
  }
}
```

### Universal Rules
1. **Timestamps:** Accept ISO-8601 with explicit timezone offset; return canonical UTC (`Z`) timestamps alongside `timezone` and `now_local` in `get_status`. Time ranges are half-open **`[start_iso, end_iso)`**.
2. **Budgets on EVERY text tool:** `max_chars` (integer, default `8000`, minimum `500`, ceiling `32000`) enforced cleanly at item or Unicode-scalar boundaries; truncated outputs always return a continuation `next_cursor`.
3. **Stateless publication-aware cursors:** Every cursor is opaque, self-contained, and encodes `(query_fingerprint, max_capture_id, max_published_seq, exclusive_before_id, byte_offset)`. Because MCP `2026-07-28` is stateless and async OCR finishes out of order, freezing `max_published_seq` on page 1 guarantees zero duplicate or skipped rows without server-side session state.
4. **Manual argument validation:** `swift-sdk` `1.0.0` does not validate tool inputs against `inputSchema`; every handler validates bounds, formats, and required fields explicitly.

---

## 3. Core Read-Only MCP Tools (14 Tools — Visual, Meetings, Events & Agent Memory Pack)

### 1. `get_status`
Reads `runtime_status`, storage usage, and local timezone (never calls TCC APIs inside the helper process, which would reflect the host terminal instead of `Recalld.app`).

- **Input:** `{ "max_chars": 8000 }`
- **Output (`structuredContent`):**
```json
{
  "schema_version": 1,
  "daemon_running": true,
  "heartbeat_age_ms": 1420,
  "timezone": "Asia/Jerusalem",
  "now_local": "2026-12-21T23:10:00+02:00",
  "power_profile": "performance",
  "permissions": {
    "screen_recording": "granted",
    "accessibility": "granted",
    "system_audio": "not_configured",
    "microphone": "not_configured"
  },
  "capture_state": {
    "paused": false,
    "hw_hevc_available": true,
    "ocr_queue_depth": 2
  },
  "storage": {
    "db_bytes": 48234496,
    "media_bytes": 1245708288,
    "thumbs_bytes": 18432000,
    "media_budget_bytes": 42949672960,
    "oldest_frame_iso": "2026-12-14T16:00:00Z",
    "newest_frame_iso": "2026-12-21T21:09:58Z"
  }
}
```

### 2. `activity_summary`
Computes approximate duration from `segments` (contiguous foreground intervals, never raw frame counts) plus top titles, URLs, and capture gaps over `[start_iso, end_iso)`.

- **Input:**
```json
{
  "type": "object",
  "properties": {
    "start_iso": { "type": "string", "description": "Default: 4 hours ago" },
    "end_iso":   { "type": "string", "description": "Default: now" },
    "limit":     { "type": "integer", "minimum": 1, "maximum": 50, "default": 15 },
    "cursor":    { "type": "string" },
    "max_chars": { "type": "integer", "minimum": 500, "maximum": 32000, "default": 8000 }
  }
}
```

### 3. `search_memory`
Unified bilingual (English + Hebrew + Hebrish) search across `vision_ocr`, `ax_lite`, `paddleocr_he`, and `audio` transcripts.
- **Default mode (`substring`):** Substring AND over compact case-insensitive trigram + ripgrep smart-case `instr()` verification + UTF-8 byte NFC/NFD normalization.
- **Explicit `words` mode:** Safe quote-everything `unicode61` FTS5 (optional bounded BM25 `order: "relevance"` over newest 20k observations).
- **Default ordering:** `recency` (capture-order `id DESC`), grouped by `segment` (for screen hits) or `meeting` (for audio hits) to collapse repeated typing/speaking fragments.

- **Input:**
```json
{
  "type": "object",
  "required": ["query"],
  "properties": {
    "query":        { "type": "string", "minLength": 1 },
    "mode":         { "type": "string", "enum": ["substring", "words"], "default": "substring" },
    "order":        { "type": "string", "enum": ["recency", "relevance"], "default": "recency" },
    "group_by":     { "type": "string", "enum": ["segment", "none"], "default": "segment" },
    "sources":      {
      "type": "array",
      "items": { "type": "string", "enum": ["vision_ocr", "ax_lite", "paddleocr_he", "audio"] },
      "default": ["vision_ocr", "ax_lite", "paddleocr_he", "audio"]
    },
    "language":     { "type": "string", "enum": ["any", "he", "en"], "default": "any" },
    "start_iso":    { "type": "string" },
    "end_iso":      { "type": "string" },
    "bundle_id":    { "type": "string", "description": "Exact bundle_id filter" },
    "app_name":     { "type": "string", "description": "Case-insensitive app name filter" },
    "url_contains": { "type": "string" },
    "limit":        { "type": "integer", "minimum": 1, "maximum": 50, "default": 15 },
    "cursor":       { "type": "string" },
    "max_chars":    { "type": "integer", "minimum": 500, "maximum": 32000, "default": 8000 }
  }
}
```

### 4. `get_timeline`
Returns chronological **segments** (app/window/URL visits with start/end, frame counts, and representative frame IDs) over `[start_iso, end_iso)` — not hundreds of raw duplicate frame rows.

- **Input:**
```json
{
  "type": "object",
  "required": ["start_iso", "end_iso"],
  "properties": {
    "start_iso": { "type": "string" },
    "end_iso":   { "type": "string" },
    "bundle_id": { "type": "string" },
    "limit":     { "type": "integer", "minimum": 1, "maximum": 100, "default": 40 },
    "cursor":    { "type": "string" },
    "max_chars": { "type": "integer", "minimum": 500, "maximum": 32000, "default": 8000 }
  }
}
```

### 5. `get_frame_context`
Fetches full verbatim `ax_lite` and `vision_ocr` text for `frame_id`, plus optional neighboring frames within `window_seconds` returned as **compact line diffs** against the anchor frame to avoid repeating unchanged screen walls.

- **Input:**
```json
{
  "type": "object",
  "required": ["frame_id"],
  "properties": {
    "frame_id":       { "type": "integer", "minimum": 1 },
    "window_seconds": { "type": "integer", "minimum": 0, "maximum": 300, "default": 0 },
    "cursor":         { "type": "string", "description": "Continuation offset for very large frames" },
    "max_chars":      { "type": "integer", "minimum": 500, "maximum": 32000, "default": 8000 }
  }
}
```

### 6. `get_screenshot`
Extracts the exact frame by `frame_id` or `timestamp_iso`, supports an optional normalized `crop` rect (`[x, y, w, h]` in `0...1`) so agents can zoom into small terminal text, and enforces an encoded byte ceiling (`max_bytes`, default `524288`, ceiling `2097152`) by adjusting JPEG quality/scale.

- **Input:**
```json
{
  "type": "object",
  "properties": {
    "frame_id":      { "type": "integer", "minimum": 1 },
    "timestamp_iso": { "type": "string", "description": "Used if frame_id is omitted; resolves nearest frame within 5s" },
    "crop":          {
      "type": "array",
      "items": { "type": "number", "minimum": 0, "maximum": 1 },
      "minItems": 4,
      "maxItems": 4,
      "description": "[x, y, width, height] normalized top-left"
    },
    "max_width":     { "type": "integer", "minimum": 320, "maximum": 1920, "default": 1280 },
    "max_bytes":     { "type": "integer", "minimum": 32768, "maximum": 2097152, "default": 524288 }
  }
}
```
*(Handler validates that at least one of `frame_id` or `timestamp_iso` is provided.)*

### 7. `list_meetings`
Lists captured audio/meeting sessions with start/end timestamps, duration, detected call app, language mode (`auto` | `he` | `en`), chunk count, and audio availability.

- **Input:**
```json
{
  "type": "object",
  "properties": {
    "start_iso": { "type": "string" },
    "end_iso":   { "type": "string" },
    "limit":     { "type": "integer", "minimum": 1, "maximum": 50, "default": 20 },
    "cursor":    { "type": "string" },
    "max_chars": { "type": "integer", "minimum": 500, "maximum": 32000, "default": 8000 }
  }
}
```

### 8. `get_meeting_transcript`
Returns chronological bilingual (`he` / `en` / `he-en`) transcript chunks (`channel`: `mic` | `system`, `speaker_label`, `language`, `engine`, `started_at_iso`, `ended_at_iso`, `text`, plus `nearest_frame_id` for screen sync). Handler requires either `meeting_id` OR both `start_iso` and `end_iso`.

- **Input:**
```json
{
  "type": "object",
  "properties": {
    "meeting_id": { "type": "integer", "minimum": 1 },
    "start_iso":  { "type": "string", "description": "Required if meeting_id is omitted" },
    "end_iso":    { "type": "string", "description": "Required if meeting_id is omitted" },
    "channel":    { "type": "string", "enum": ["all", "mic", "system"], "default": "all" },
    "cursor":     { "type": "string" },
    "max_chars":  { "type": "integer", "minimum": 500, "maximum": 32000, "default": 16000 }
  }
}
```

### 9. `get_recent_context`
Returns a compact memory pack of recent screens, watched windows, and speech over the last `minutes` (default `10`, range `1...1440`, `limit` `1...50`).

### 10. `get_meeting_brief`
Reads the local bilingual extractive brief (decisions, action items, open questions, links & issue references) for a specific `meeting_id` or the most recent recorded meeting.

### 11. `find_errors_seen`
Finds recent compiler errors, stack traces, exceptions, and HTTP 5xx alerts seen on screen (optional `start_iso`, `end_iso`, `bundle_id`, `limit`).

### 12. `person_timeline`
Returns a unified chronological timeline of meetings, transcript utterances, and screens mentioning `person` (required `person`, optional `start_iso`, `end_iso`, `sources`, `language`, `limit`).

### 13. `semantic_search`
Searches screens, transcripts, and meeting briefs by cross-language English/Hebrew meaning using local embeddings (required `query`, optional `start_iso`, `end_iso`, `sources`, `language`, `limit`).

### 14. `list_meeting_events`
Reads durable meeting lifecycle events (`meeting_started`, `meeting_ended`, `transcript_ready`) ordered by monotonic `seq` with a resumable `checkpoint` bound to archive epoch, scope, and filters (`after` checkpoint / `"now"` / `"beginning"`, `events`, `min_speech_ms`, `limit` `1...200`). Event items intentionally omit titles, participant names, and transcript excerpts.

### Revision-Safe Transcript Reads, Participant Provenance & Deep Links
- `list_meetings` includes `transcript_state`, `transcript_revision`, `speech_ms`, `interrupted`, `participant_count`, and `meeting_url`.
- `get_meeting_brief` includes `calendar_event_id`, structured `people` (`name`, `email`, `invited`, `in_call`), `transcript_state`, `transcript_revision`, `brief_status`, `source_chunk_count`, and `meeting_url`.
- `get_meeting_transcript` supports `if_revision` (failing closed with `REVISION_CHANGED` if a repair or speaker rename lands mid-pagination) and includes `transcript_revision`, `offset_ms`, and ready-made `moment_url` (`recalld://meeting/<id>?t=<offset_ms>`) on every utterance.
- Local URL deep links (`recalld://meeting/<id>`, `recalld://meeting/<id>?t=<offset_ms>`, `recalld://meeting/<id>?chunk=<id>`, `recalld://frame/<id>`; dev scheme `recalld-dev://`) navigate the HUD without autoplaying audio or starting capture. See [MEETING_AUTOMATIONS.md](MEETING_AUTOMATIONS.md).

---

## 4. Phase 2 Additions (Resources & Opt-In Writes)

- **MCP Resources (explicit URI reads only — never enumerate the full archive in `resources/list`):**
  - `recalld://frame/{id}`
  - `recalld://meeting/{id}`
  - `recalld://transcript/{meeting_id}/segment/{id}`
- **Opt-in writes (`--allow-writes`):** `add_memory_note`, `forget_range` (requires `confirm: true` + handles mixed chunks, audio segments, thumbnails, and index cleanup).

---

## 5. Standard Error Codes

- `INVALID_ARGUMENT` — Missing required selector, invalid crop, or malformed ISO-8601 range (`start >= end`).
- `SCOPE_DENIED` — Requested ID or timestamp falls outside launch-time `--since` / `--apps` restrictions.
- `DB_UNAVAILABLE` — Archive database missing or unreadable.
- `NOT_FOUND` — Unknown `frame_id` or `meeting_id`.
- `MEDIA_PENDING` — Frame exists, capture media not yet flushed.
- `MEDIA_PRUNED` — Frame text exists, underlying HEVC/still chunk was evicted by retention.
- `MEDIA_DAMAGED` — Media chunk failed verification/recovery.
- `CURSOR_EXPIRED` — Continuation cursor or event checkpoint no longer valid (e.g., query/filter mismatch, archive epoch change, or pruned `floor_seq` boundary).
- `REVISION_CHANGED` — `get_meeting_transcript` was pinned with `if_revision`, and the meeting's `transcript_revision` changed (e.g. EN/HE repair or speaker rename); restart pagination from page 1.

---

## 6. Client Wiring Recipes

### Claude Code
```bash
claude mcp add recalld --transport stdio --scope user -- \
  /Applications/Recalld.app/Contents/Helpers/recalld mcp --client claude-code
```

### Codex CLI (`~/.codex/config.toml`)
```toml
[mcp_servers.recalld]
command = "/Applications/Recalld.app/Contents/Helpers/recalld"
args = ["mcp", "--client", "codex"]
enabled = true
```

### Cursor (`~/.cursor/mcp.json`)
```json
{
  "mcpServers": {
    "recalld": {
      "command": "/Applications/Recalld.app/Contents/Helpers/recalld",
      "args": ["mcp", "--client", "cursor"]
    }
  }
}
```
