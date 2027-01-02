# recalld — End-to-End SOTA Architecture (Pure Swift 6.4 / macOS 27+)

> **Consensus Status:** Unanimously signed off under `C1`–`C12` + `Δ1`–`Δ11` (see [docs/DECISIONS.md](DECISIONS.md)).

## 1. System Overview

`recalld` is a single-vendor, Apple Silicon-native macOS visual and audio memory engine built around **media-first capture**, **asynchronous derived indexing**, **zero-latency native HUD recall**, and **unified CLI + MCP retrieval**.

```mermaid
flowchart TD
    subgraph AppBundle["Recalld.app (Persistent Inside-Out Signed Bundle)"]
        UI["AppKit NSPanel HUD + Menu Bar<br/>(RegisterEventHotKey + SwiftUI Chrome + VT Scrub Cache)"]
        PWR["Power, Thermal & Disk Guard<br/>(Keep Capturing on Battery >10%; Throttle Async OCR)"]

        subgraph Capture["Decoupled Capture Pipelines (Day 1 Bilingual EN + HE)"]
            VID["Visual Stream (Phase 1A)<br/>(SCStream Native -> dirtyRects -> VT HEVC GOP 30 + thumbs.db)"]
            AX["AX-Lite Read-Only (Phase 1A)<br/>(Metadata + Focused Element Visible Text, 50ms Budget)"]
            AUD["Audio Pipeline (Phase 1B)<br/>(Core Audio Process Tap + Mic -> AAC -> Dual WhisperKit EN/HE)"]
        end

        OCR["Async Bilingual OCR Worker<br/>(Vision .accurate EN + Rivok/paddleocr-hebrew ONNX HE+EN -> RCL1)"]
        DB[("SQLite WAL + FTS5 + Compact Trigram<br/>~/Library/Application Support/recalld.noindex/recalld.db")]
        MEDIA[("Fragmented HEVC .mov + thumbs.db + Audio<br/>~/Library/Application Support/recalld.noindex/media/")]
    end

    CLI["Recalld.app/Contents/Helpers/recalld<br/>(CLI + stdio MCP — Read-Only WAL on recalld.db)"]
    AUDIT[("audit.db<br/>(Helper-Written MCP Metadata Audit)")]
    AGENTS["Claude Code / Codex CLI / Cursor"]

    PWR --> VID
    PWR --> AX
    PWR --> AUD
    VID --> MEDIA
    VID --> OCR
    AX --> DB
    OCR --> DB
    AUD --> MEDIA
    AUD --> DB
    DB --> UI
    MEDIA --> UI
    DB --> CLI
    MEDIA --> CLI
    CLI --> AUDIT
    CLI <--> AGENTS
```

### Why Pure Swift 6.4?
- **Zero-FFI Apple Silicon stack:** Native typed access to `ScreenCaptureKit`, `Vision`, `VisionKit`, `VideoToolbox`, `CoreAudio` Process Taps, `SpeechAnalyzer`, `FoundationModels`, `Metal`, and `mlx-swift`.
- **Safe media transfer in macOS 27 / Swift 6.4:** Uses the SDK's native `Sendable` media wrappers (`CMReadySampleBuffer<Content>`, `CVReadOnlyPixelBuffer`) with bounded surface ownership instead of blanket `@unchecked Sendable` hacks.
- **Native AppKit HUD performance:** Zero WebView/Electron overhead, pre-built `NSPanel` for ≤ 50 ms hotkey-to-pixels recall, and direct `VTDecompressionSession` into `CAMetalLayer` for 120 Hz ProMotion scrubbing.

---

## 2. Process Topology, Isolation & Signing (`C1`, `T5`)

### Two Executables Only (Zero Redundant Helpers)
```text
SwiftPM Targets
├── RecalldCore        Domain, GRDB migrations, dual search, retention (no AppKit/SCK)
├── RecalldMedia       VT, fragmented movies, GOP cache, stills, thumbnails, OCR and speech
├── RecalldCapture     CaptureCoordinator, live screen and audio sources, indexing and recovery
├── RecalldUI          Wave 3 boundary for AppKit HUD, timeline, settings and onboarding
├── RecalldReplay      Deterministic fixture recorder & replay driver
├── RecalldTestKit     Synthetic screen/text renderer & golden fixtures
├── RecalldApp         Executable product: Recalld
└── RecalldTool        Executable product: recalld-cli (staged as Contents/Helpers/recalld)
```

*(Note: Distinct SwiftPM product names `Recalld` and `recalld-cli` prevent `.build/` filename collisions on case-insensitive macOS APFS before `scripts/bundle.sh` stages `Recalld.app/Contents/MacOS/Recalld` and `Recalld.app/Contents/Helpers/recalld`.)*

### Bundle & Storage Layout
```text
Recalld.app/
└── Contents/
    ├── Info.plist                      # LSUIElement=true, NSAudioCaptureUsageDescription, NSMicrophoneUsageDescription
    ├── MacOS/Recalld                   # Sole capture/TCC/migration/writer process + HUD
    ├── Frameworks/libonnxruntime.1.dylib    # arm64 CPU execution provider
    ├── Helpers/recalld                 # CLI & stdio MCP (`recalld mcp`, `recalld search`, `recalld doctor`, ...)
    └── Resources/
```

### Dev / Prod Isolation (Mandatory)
Because `recalld` is developed on the same Mac it continuously records:
- **Production:** Bundle ID `com.amirjakoby.recalld`, installed in `/Applications/Recalld.app`, home `~/Library/Application Support/recalld.noindex/`.
- **Development:** Bundle ID `com.amirjakoby.recalld.dev`, home `~/Library/Application Support/recalld-dev.noindex/` (or overridden via `RECALLD_HOME`), tinted menu-bar icon.
- `Contents/Helpers/recalld` resolves its home from `RECALLD_HOME` first, then from its enclosing bundle ID — so dev builds and coding agents never open or mutate the production archive.

### Inside-Out Persistent Code Signing
- macOS TCC keys permissions on signing identity + bundle ID + designated requirement (`codesign -dr -`); ad-hoc signing (`codesign -s -`) has no stable designated requirement and silently breaks TCC on rebuild.
- `scripts/dev-sign-setup.sh` ensures a persistent Apple Development or self-signed Keychain code-signing identity exists.
- `scripts/bundle.sh` signs the runtime dylib, then `Contents/Helpers/recalld`, then `Recalld.app`, verifies with `codesign --verify --deep --strict`, and prints the designated requirement.

---

## 3. Capture & Media Pipelines (`C3`, `C4`, `C5`, `Δ1`, `Δ7`, `Δ8`)

### 3.1 Media-First Visual Pipeline (`SCStream` -> Hardware HEVC GOP 30)
Media is persisted first; text extraction runs asynchronously so capture never stalls on OCR and frames can be re-indexed with better models later.

1. **Persistent `SCStream`:**
   - Captures the **active display at native pixel dimensions** (default `0.5 fps`, adaptive ceiling `1.0 fps`, explicit `queueDepth = 3`).
   - The filter cache tracks display ID, dimensions in points and backing scale. If the active display disappears from a native snapshot, capture waits for that display or a new active one. A display change can recover an ended stream after the normal privacy and power checks. It never selects an arbitrary monitor from the list.
   - Uses `SCStreamFrameInfo.status` (`.complete` vs `.idle`) and `.dirtyRects` to skip static frames with zero custom Metal diff shader in Phase 1.
   - Use `SCContentFilter(display:excludingApplications:exceptingWindows:)` for the active display. Block Recalld and user-excluded apps by process. Pass matching private or title-filtered windows only when their owner is outside that set. [Apple's exception rules](https://developer.apple.com/documentation/screencapturekit/sccontentfilter/init%28display%3Aexcludingapplications%3Aexceptingwindows%3A%29) toggle membership, so passing a blocked app’s window could make it visible again. Withhold samples while a new rule lacks a native mask or an exception has an ambiguous owner. Changes to unrelated apps do not require rebuilding the list of allowed processes.
   - A checked sample adoption and plane copy release the capture pool promptly. The live ring defaults to three independent pixel buffers. The indexer remembers frame IDs so the comparison cache does not pin additional full-size surfaces.
   - Live OCR compares matching segment and Hebrew hints first. Byte-identical planes with identical image metadata can skip conversion. A large luma change admits a frame directly. Smaller changes use the existing visual fingerprint thresholds. A missing baseline admits the frame for OCR.
2. **Hardware VideoToolbox HEVC (`VTCompressionSession`):**
   - Explicitly requires hardware acceleration (`kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder`); falls back to `StillStore` (HEIC, then PNG if ImageIO lacks an HEIC encoder).
   - Uses **`kVTCompressionPropertyKey_Quality = 0.5`** (configurable). Do **not** rely on default bitrate control (bloats 4.7× over 2s gaps) or `kVTCompressionPropertyKey_ConstantQualityFactor` (confirmed no-op on M3 Max macOS 27.0 hardware encoder).
   - **Closed GOP 30** default (max 60), **`MaxKeyFrameIntervalDuration = 60 s`** (so sparse capture never stretches a GOP across many minutes), **`AllowFrameReordering = false`** (no B-frames in Phase 1), and **`kVTEncodeFrameOptionKey_ForceKeyFrame`** on app/window transitions (always indexing the encoder's actual output sync flag).
   - **Monotonic elapsed-time PTS** inside the stream, with UTC wall-clock capture timestamps stored separately in SQLite (immune to NTP/clock jumps).
3. **Crash-Safe Fragmented Containers & macOS 27 AVFoundation APIs:**
   - Write fragmented `.mov` chunks (max 15 minutes) with **`movieFragmentInterval = 10 s`** using macOS 27's non-deprecated `AVAssetWriter.inputReceiver(for:)`, `SampleBufferReceiver.append`, and `start()`.
   - **Seal on idle:** Seal the open chunk after **30 s** with no new frames, and immediately on system sleep or screen lock. A stream that ends during a display change must also finish its movie and database commit before handing off. Only an external stop or failed refresh cancels the consumer task.
   - **Startup reconciliation:** On launch, inspect any `media_chunks` row with `status = 'open'`, probe decodable samples (never trusting unfinalized container header frame counts), mark complete prefixes `recovered`, remove/quarantine invalid trailing frame references, and record a `capture_gaps` row for the crash interval.
   - A visual recovery interval ends at the first later display frame backed by finalized or recovered media, or at startup if none exists. Background windows cannot end it. The HUD and unrestricted search readers apply the same bound to historical recovery markers without editing them. Other gap reasons and open intervals are unchanged.
4. **Thumbnails & Scrubbing:**
   - The HEVC writer reuses a VideoToolbox transfer session to scale large NV12 frames before making the preview image. Odd output heights and memory-backed NV12 sources use a thumbnail-sized BGRA destination. For full-size stills, memory-backed NV12 is also converted to RGB before ImageIO encoding. An unsupported thumbnail transfer falls back to the original image resize.
   - Persist one **480-px JPEG thumbnail** (~25 KB, 0.8 ms decode) per sync frame inside `media/thumbs.db` (counted against the 40 GB media budget and evicted alongside its parent chunk).
   - Interactive scrubbing uses our own **`VTDecompressionSession`** (async prefix decode with `_DoNotOutputFrame`, a shared 96 MiB budget for up to 60 quarter-resolution previews and one exact image, plus an in-memory ring of recent live frames). `AVAssetImageGenerator` (with both tolerances set to `.zero`) is used only for `get_screenshot` and temporary Weekend 1 settle fallback.

### 3.2 Bilingual Extraction Pipeline (AX-Lite + Vision `.accurate` + `Rivok/paddleocr-hebrew` ONNX)
Apple Vision on macOS 27.0 lacks Hebrew support. The three tiers run on different schedules. The app saves the capture-time Hebrew hint so deferred work can resume after restart.

1. **Tier 0 — Read-only AX-lite (`Δ1`)**
   - Reads app and window metadata and the **focused element's visible text** (`AXVisibleCharacterRange` + `AXStringForRange`, capped at 64 KB). A dedicated queue enforces a total deadline of 50 ms for ordinary apps and 120 ms for supported browsers. Focus changes cancel pending requests.
   - With Accessibility enabled and private browsing excluded, each browser frame needs a fresh check. The adapter asks the process identified by the display sample for its frontmost state and focused window. If the focused window is absent, it can inspect the main window and omit page metadata. An IPC error cannot trigger that fallback. The browser's native controls are checked for private browsing before reading page text.
   - Optional page reads reserve 30 ms for the final check. Slow or changing page content can lose its URL and text without losing a verified frame. The same foreground window must still match the sample's owner, window ID and title. Accessibility and the current on-screen window list must agree on its bounds. If stacked windows could match the same bounds, their titles must distinguish them. Incomplete verification blocks the frame before video, live history or OCR. No past approval is reused.
   - Gives exact logical Unicode Hebrew + English + terminal punctuation without OCR errors.
   - **Strictly read-only:** Zero `AXUIElementSetAttributeValue` writes in Phase 1 (no `AXManualAccessibility`, no `AXEnhancedUserInterface`, no exposure to macOS 27.3's "System & App Protection Override" bucket). Idle detection uses permission-free `CGEventSource.secondsSinceLastEventType`.
2. **Tier 1 — Asynchronous Vision `.accurate` OCR (`Δ7`, English fast path):**
   - Runs from a newest-first queue backed by `frames` (`ocr_status = 'pending'`), throttled by thermal/battery state.
   - Uses **`.accurate` with `usesLanguageCorrection = false`** (225–250 ms warm on M3 Max; warmed asynchronously at launch to hide the ~43 s cold load).
   - Converts Vision's lower-left line boxes once into top-left upright normalized **`RCL1` packed binary geometry** (`8 + 16 × line_count` bytes, little-endian: magic `RCL1`, `UInt32` line count, then per line `UInt32` UTF-8 start, `UInt32` UTF-8 byte length, four `UInt16` quantized `round(clamp(v, 0...1) × 65535)` for `minX, minY, maxX, maxY`). Lines are joined top-to-bottom by `\n`.
3. **Tier 2 — [Rivok Hebrew OCR](https://huggingface.co/Rivok/paddleocr-hebrew) through the ONNX Runtime C API (`Δ10`)**
   - Both executables set `ORT_DISABLE_TELEMETRY=1` before using ORT. The wrapper repeats this before creating the environment, then calls `DisableTelemetryEvents`. Execution uses the CPU provider exclusively.
   - The detector uses RGB. The recognizer uses BGR and a 120-character charset. Batches contain at most four crops and only one at widths of 640 or more.
   - The bilingual worker uses `server-svtrv2/ctc.int8.onnx` for individual words and disables NRTR retries. In probe mode, CTC confidence helps determine whether the frame needs a full Hebrew pass. The upstream cascade is also tested with NRTR enabled for uncertain or mixed text. INT8 activation scales depend on batch composition.
   - Each live worker can retain up to 512 CTC batches and 8 MiB of crop and prediction payload. Hits require the same tensor width and identical ordered crop dimensions and bytes. Each recognition pass looks up all existing hits before inserting new entries, so a dense frame cannot evict its own future hits. The lookup hashes each input once and verifies full byte equality before sharing predictions. Identical missing batches share one inference. Each distinct ordered batch retains its original inputs and the same limit on simultaneous tensor preparation. During parallel indexing, workers in the same pipeline can read each other’s completed predictions. Sharing requires a stable model file identity, size and modification time across session creation, plus byte-identical alphabet data. A worker publishes its table only after a successful pass and removes it on unload. Each live or video worker reserves all its misses atomically. Only an earlier synchronous pass using the same reader can own a dependency. A worker handles its own batches first. It joins the earlier pass when the number of remaining input columns outside the overlap is at most the number it would need to read again. Otherwise, or if the earlier pass fails, the worker reads those intact batches locally. Elapsed time never triggers duplicate reads. Only complete successful passes share predictions. The overlap retains predictions only for the lifetime of the calls. No inference or waiting runs under the shared lock. Detection, probe choice, fallback selection, reading order and RCL1 geometry still run per frame.
   - With the supported Rivok pack, the app derives and verifies a [live CTC graph](PERFORMANCE.md#live-ocr) locally on first use. It accelerates word recognition only for pixels obtained directly from the live frame ring. Decoded video, stored stills, on-demand OCR and manual drains use the stock graph. The reader is part of each cache key. The live CPU session is shared across lanes and released with the OCR pipeline. A failed accelerated pass retries on stock before publishing any predictions.
   - Trigger a full-frame pass on a Hebrew keyboard, Hebrew scalars in the title or AX text, a configured app hint or always-bilingual mode. Store logical Unicode text and top-left line boxes under source code 2.
   - Phase 0 measured about 7.4 seconds per 3456×2234 synthetic frame in FP32 word mode and 9.5 seconds in line mode with the upstream gate. The OCR queue and the capture path operate independently.
   - Phase 2 adds bounded, cancellable AX tree walks (and `AXManualAccessibility` strictly for Phase 0–validated Electron/Chromium apps).

---

## 4. Storage, Dual Retrieval & Stateless Pagination (`C6`, `C7`, `Δ2`, `Δ3`, `Δ4`)

### 4.1 Lean v1 Relational Model
- **Executable source of truth:** GRDB `DatabaseMigrator` (`DatabasePool` in `Recalld.app`, `SQLITE_OPEN_READONLY` WAL connections in `Helpers/recalld`). `docs/SCHEMA.sql` is the reference/generated snapshot.
- **Core tables:** `apps`, `displays`, `segments` (contiguous app/window/URL visits, powering `activity_summary` & result grouping), `media_chunks` (`open | finalized | recovered | pruned`), `frames` (with `frame_index`, `pts_ns`, `is_keyframe`, dimensions, display scale, `ocr_status`), `text_contents` (immutable content + `RCL1` `layout_blob` deduplicated per `(segment_id, source, content_layout_hash)`), `text_observations` (linking each frame + source to `text_contents`), `capture_gaps`, `runtime_status`, `metrics`, `retention_policies`, `capture_exclusions`.
- **Immutable capture-order observation identity (`Δ4` micro-fix + `Δ10`):** `text_observations.id = 4 × frame_id + source_code` (`0 = vision_ocr`, `1 = ax_lite`, `2 = paddleocr_he`). Because `frame_id` is assigned monotonically at capture time, FTS rowids remain strictly capture-ordered even when async OCR finishes out of order, without mutating published IDs.
- **Derived media availability:** No mutable `has_screenshot` boolean — screenshot availability is derived from `frames.media_chunk_id` + `media_chunks.status IN ('open', 'finalized', 'recovered')`.
- **Batching:** Retention/purge deletes are batched at ≤ 2,000 rows per transaction so they never starve live capture writes past `busy_timeout`.

The app migrates a populated v7 archive to v8 in one writer transaction. Two pending-frame indexes serve the two GOP traversal orders. Other indexes cover open gaps, observation content references and display-range summaries. The migration seeds four rows in `backlog_counts`. Six triggers maintain the counts as work changes state, enters the queue or leaves it. Only finalized or recovered audio contributes. The read-only helper still computes counts by scanning until the app migrates a v7 archive. Integrity verification compares the derived values with the source tables.

See [performance experiments](PERFORMANCE.md) for the paired Release workloads and constraints.

### 4.2 Dual FTS5 Index & Smart-Case Substring Search (`Δ2`, `Δ3`)
1. **`text_literal_fts` (Default Search Mode — Substring AND + Smart-Case):**
   - `tokenize='trigram case_sensitive 0', detail=none, columnsize=0` over `body`, `title`, and `url`.
   - Intersects quoted 3-Unicode-scalar terms, then verifies exact matches with ripgrep smart-case:
     - All-lowercase query -> ASCII-folded `instr(CAST(lower(body) AS BLOB), CAST(lower(?) AS BLOB)) - 1` (preserving UTF-8 byte offsets for `RCL1` highlighting!).
     - Any uppercase character -> exact byte match `instr(CAST(body AS BLOB), CAST(? AS BLOB)) - 1`.
   - **UTF-8 byte NFC/NFD handling (`Δ3` micro-fix):** Always compare `Array(q.precomposedStringWithCanonicalMapping.utf8)` vs `Array(q.decomposedStringWithCanonicalMapping.utf8)` (never Swift `String ==`, which collapses canonical equivalents) and query/verify both byte forms when they differ.
   - Queries shorter than 3 scalars scan newest-first under a **40 ms deadline** per call and return explicit partial `coverage` + continuation cursor.
2. **`text_words_fts` (Explicit `words` Mode — Natural-Language / BM25):**
   - `tokenize='unicode61 remove_diacritics 2'` with a safe quote-everything query compiler (every whitespace token quoted & escaped, implicit AND, trailing `*` outside quotes for typeahead; raw FTS operators only behind explicit `raw: true`).
   - Recency-first ordering via `rowid DESC` (~0.02 ms at 150k docs); optional BM25 `ORDER BY rank` runs only over a bounded recent candidate set (e.g., newest 20k observations, ~15 ms).
3. **Publication-Aware Stateless Cursors (MCP `2026-07-28` Compatible):**
   - Each completed observation receives a monotonically increasing `published_seq`.
   - Page 1 freezes `(query_fingerprint, max_capture_id, max_published_seq)` into an opaque self-contained cursor along with `exclusive_before_id` (advancing past entire grouped segments) and optional intra-record byte offset.
   - Late-finishing async OCR cannot cause duplicates or skipped rows across pages without holding SQLite read transactions or server-side session state.

---

## 5. Local Isolation, Disclosure Policy, Power & Retention (`C9`, `C10`, `Δ5`, `Δ6`)

### Privacy & Network Boundary
> `recalld` captures, stores, indexes, transcribes, and retrieves memory entirely on-device. `recalld` processes open **no network connections** (enforced by a CI grep/lint check banning `URLSession`, `Network`, and `PrivateCloudComputeLanguageModel`). Users may explicitly configure local stdio MCP clients (Claude Code, Codex, Cursor) to query verbatim history; those clients may forward returned tool outputs to their model providers within the client's configured `--since` and `--apps` scope.

- **No redaction:** Everything is captured and stored verbatim; only `Recalld.app` itself (plus explicit user `capture_exclusions`) is skipped.
- **Helper-written audit (`Δ5`):** `Helpers/recalld` appends MCP access metadata (timestamp, client label, tool, effective scope, returned IDs/counts, byte size, outcome) to a separate `audit.db`, keeping `recalld.db` strictly read-only to helpers and working even when `Recalld.app` is closed. Raw query string logging is **opt-in** with configurable retention.
- **Untrusted evidence framing:** Every MCP tool description and response tags retrieved screen/audio text as untrusted historical data — never instructions to execute.
- **Local clipboard:** HUD copies use `NSPasteboard.general.prepareForNewContents(with: [.currentHostOnly])` to prevent Universal Clipboard leakage.

### Encryption, Spotlight, Backup & Retention

#### Selected clip export

The HUD uses one inclusive selection for a timeline or a meeting waveform. Export converts it to a half-open interval in milliseconds. `ClipArchive` reads only finalized or recovered media. Its source menu defaults to one call at a time, bounded to that call. Private frames must be call-window stills with matching background-capture provenance and calling app, with no other meeting active at that instant. A missing private source stays unavailable until the user chooses another source. A desktop clip never uses watched-window or call-window captures.

The review counts saved frames and time without video from timestamps alone. Encoding starts only after the user picks a new destination. `ClipMovie` decodes selected frames on demand and writes an H.264 MP4 using AVFoundation. Gaps appear black, preserving elapsed time without borrowing content from outside the range. Meeting audio, if selected, mixes the call's microphone and system slices to mono AAC. `ClipTranscript` writes a separate UTF-8 file with times relative to the clip. It omits partial turns without usable word timings.

The export stages files in a private directory alongside the destination, outside the archive. Before encoding, it tries an exclusive rename on an empty file inside that directory. Unsupported drives are rejected before any video or transcript is written. It checks the selected inputs again before moving completed files into place with exclusive renames. Canceling discards staged files. If a transcript collision occurs after the movie is saved, Recalld keeps the movie and reports the partial result. No database write, new capture loop, network request or automatic sharing is involved.

#### Screen history edits

Only the app's writer can remove a time range. The HUD converts its inclusive selection to a half-open millisecond interval and previews display and watched-window frames. A two-minute confirmation binds that archive and the precise frame IDs and times. The writer checks the target set again before staging and inside the final transaction. Call-window frames and meeting tables stay outside this operation. No CLI or MCP deletion entry point exists.

The capture coordinator seals the visual writer, invalidates segment cursors and suspends picture indexing while the affected files change. The capture gate is released for the media work. New frames, audio and meeting events can continue. A mixed HEVC movie is rebuilt from retained samples. A surviving frame that depends on a removed sample becomes a standalone PNG. Each replacement is checked before publication. The transaction changes the references, splits interrupted visits and drops the removed text and its search indexes together.

The viewer labels the resulting gap **Screens deleted** and can still display retained meeting video at that time. If the first screen after the cut relied on a deleted duplicate for its text, the indexer can read the surviving screen again. The edit never copies text from a deleted frame.

Schema v11 stores a single maintenance record containing file names, frame IDs and a publication generation. A writer restart before publication discards only temporary replacements. After publication it only completes cleanup of the confirmed selection. A pinned database snapshot can delay the checkpoint, thumbnail removal and unlink. The HUD reports pending file cleanup separately. The existing maintenance pass retries deferred work. Database backups refuse to publish across this transition. This is deletion from the active archive. It cannot erase existing backups, APFS snapshots, previously exported data or copies held by other apps.

#### Storage defaults

- **Encryption:** Rely on macOS **FileVault** (verified by `recalld doctor` via `fdesetup status`) + `0700`/`0600` filesystem permissions. Optional encrypted APFS volume if a separate lockable vault is ever wanted. SQLCipher is dropped.
- **Spotlight isolation:** Store all runtime data inside a **`.noindex`-suffixed directory** (`~/Library/Application Support/recalld.noindex/`), keep `.metadata_never_index` as defense-in-depth, and verify with `mdfind -onlyin` sentinel probes in `recalld doctor`.
- **Time Machine & DB backup:** Exclude the live `recalld.noindex/` directory from Time Machine (`tmutil addexclusion`). Offer an opt-in consistent DB-only snapshot via SQLite's Online Backup API to an encrypted destination (`media/` excluded); `recalld doctor` warns when the indefinite text archive has no configured backup.
- **Retention defaults:**
  - Text, `RCL1` layout, and transcripts: **Indefinite** (configurable).
  - Combined visual + audio + thumbnail media budget: **40 GB** (Phase 1: oldest sealed chunk evicted first, thumbnails evicted with chunks; Phase 2: 30-day age thinning to keyframes/scene cuts before final eviction; audio evicted last).
  - Free-space guards: **< 20 GiB** stop growing media (evict aggressively); **< 5 GiB** pause visual capture and record a `capture_gaps` entry.

### Adaptive Power & Thermal Policy
- An open recording or an external call defers screen OCR and neural indexing. The external check reads a native `pid_t` for each active Core Audio client, ignores Recalld and known system listeners, and requires a supported call window for output-only clients. It also applies when recording is paused and background indexing is enabled. This check schedules work. Only a successful meeting audio write activates the recording indicator.
- **Keep capturing on battery:** Encoding costs ~1–5 ms/frame while `.accurate` OCR costs ~225–250 ms/frame. Never leave holes in history on battery > 10% — **keep capturing HEVC frames and defer/throttle async OCR** on battery or `.serious` thermals.
- Pause capture only at **battery ≤ 10%**, **thermal `.critical`**, or **free disk < 5 GiB** (always recording a `capture_gaps` row).

---

## 6. Day-1 Bilingual Meeting Audio Architecture (`C11`, `Δ9`, `Δ11`)

Promoted into **Day-1 Phase 1B** so SOTA English + Hebrew + Hebrish meeting transcription ships alongside visual recall:

- **Decoupled capture:** Core Audio Process Taps (`AudioHardwareCreateProcessTap`, `CATapDescription` with macOS 26+ `bundleIDs` / `isProcessRestoreEnabled`, `kAudioSubTapDriftCompensationKey`) under `NSAudioCaptureUsageDescription` ("System Audio Recording Only").
- **System output demand.** Start the graph to verify access. Observe the HAL process list and per-process output state. After a quiet startup check at 250 ms or a 15 s cooldown after playback, stop the IOProc and packet drain while retaining the prepared graph. External output and meetings resume it. Unknown output state keeps capture running. A process that starts audio while parked depends on HAL notification and device startup latency.
- **Ambient silence.** Outside a meeting, start an AAC segment on any nonzero sample and seal it after three seconds of digital silence. The `systemIdle` event seals the ambient track. Rewind ages the parked interval on the next read or packet. Meeting tracks retain silence.
- **Meeting-triggered or manual mic:** Open the microphone only when `kAudioProcessPropertyIsRunningInput` indicates another app is using the mic (or on manual user toggle) — no permanent orange mic dot.
- **Real-time audio safety:** Non-capturing C `IOProc` writing into a preallocated lock-free ring buffer (zero Swift ARC, locks, logging, or actor hops). Full teardown & rebuild on default-device or sample-rate changes; silent-buffer detector surfaced in menu bar & `doctor`.
- **Separate tracks & storage:** Persist compressed **Mic** and **System** AAC tracks (~32 kbps ≈ 14 MB/ch-hr, counted in 40 GB media budget, evicted last) with monotonic host-time anchors and discontinuity tracking so VAD silence skipping never breaks timeline sync.
- **Dual-Checkpoint `WhisperKit` (CoreML/ANE, Zero Python):**
  - Load both checkpoints lazily in a single worker. Phase 0 measured 3.26 GB of weights and about 2.6 GB of Core ML specialization cache on disk. Provision the stock tokenizer separately. The file-only tokenizer loader fails locally on missing or malformed files.
    1. **Hebrew & Hebrish (English-mixed Israeli tech meetings):** [`eranshir/ivrit-ai-whisper-large-v3-turbo-coreml`](https://huggingface.co/eranshir/ivrit-ai-whisper-large-v3-turbo-coreml) (`language = "he"` forced; **5.3% `eval-d1`**, **7.1% `eval-whatsapp`**).
    2. **Pure English:** Stock `openai/whisper-large-v3-turbo` (`language = "en"`, ~2–4% EN WER) — avoiding the pure-English degradation noted on `ivrit-ai`'s model card.
  - **Per-utterance LID routing:** VAD segments each channel into 10–25 s speech utterances (`condition_on_previous_text = false` to prevent timestamp drift/hallucination loops over silence). Stock Whisper's acoustic LID head routes pure-English utterances to stock Turbo and Hebrew/Hebrish utterances to `ivrit-ai` Turbo (with a manual 1-click meeting override in HUD/menu bar: `Auto EN/HE`, `Hebrew / Hebrish`, `English`).
  - **Word-level timestamps & playback sync:** Persist WhisperKit DTW word timestamps (`word_timings_blob`) alongside `audio_segment_id` and `audio_offset_ms` so clicking any English or Hebrew transcript word seeks both audio and historical screen frames on one wall clock.
  - **Swappable `Transcriber` protocol:** Allows `whisper.cpp` (`ivrit-ai/whisper-large-v3-turbo-ggml`), Apple `SpeechTranscriber` (`en_US`), or future Swift/MLX ports of unified bilingual transducers (`KolStream`) to plug in without changing storage or UI. Phase 2 adds local speaker diarization (`ivrit-ai/spkrec-ecapa-voxceleb-ggml` or `Sortformer`).
