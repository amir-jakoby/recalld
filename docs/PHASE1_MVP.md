# recalld — Phased Implementation Plan (Phase 0 -> Phase 1 Weekend MVP -> Phase 2/3)

> **Consensus Status:** Unanimously signed off (`C1`–`C12` + `Δ1`–`Δ9`, see [docs/DECISIONS.md](DECISIONS.md)).

---

## Phase 0 — Half-Day Risk Spikes (Before Feature Code)

Each spike directly verifies a load-bearing assumption on macOS 27.0:

1. **Signing & TCC stability:** Create/verify persistent Keychain identity (`scripts/dev-sign-setup.sh`), sign dev bundle `com.amirjakoby.recalld.dev` inside-out, grant Screen Recording + Accessibility once, rebuild twice via `scripts/bundle.sh`, and confirm zero re-prompts.
2. **AX-lite matrix (`Δ1` gate):** Test read-only metadata + `AXVisibleCharacterRange`/`AXStringForRange` (50 ms deadline, 64 KB cap) across **Ghostty, Terminal, Xcode, VS Code, Chrome, and Slack**. Record extraction latency, Hebrew fidelity, terminal punctuation fidelity, and zero window-manager side effects.
   - *Cut line:* If Ghostty and Terminal do not expose focused-element text via read-only AX, defer AX-lite to Phase 2 and track OCR-only as the Phase 1 text gate.
3. **Hardware HEVC & idle `SCStream` cost:** Verify hardware `VTCompressionSession` (`Quality = 0.5`, GOP 30, `MaxKeyFrameIntervalDuration = 60 s`, `movieFragmentInterval = 10 s`, macOS 27 `AVAssetWriter.inputReceiver(for:)`) and measure idle `SCStream` CPU/energy when `SCFrameStatus.idle` suppresses frames.
4. **Bilingual model spikes (`Δ10`, `Δ11`):**
   - Compare the Swift CPU ONNX port of `Rivok/paddleocr-hebrew` against the upstream oracle. Measure full-frame latency as well as crop latency. See [Wave 2](WAVE2.md) for model paths and tests.
   - Check the `eranshir/ivrit-ai-whisper-large-v3-turbo-coreml` and stock English Turbo models via WhisperKit. Phase 0 measured 3.26 GB on disk plus 2.6 GB in Core ML caches. Exercise Core Audio Process Tap teardown and device-switch recovery on an authorized Mac.
5. **Spotlight `.noindex/` probe:** Confirm `mdfind -onlyin` returns 0 hits for a sentinel inside `recalld-dev.noindex/` and 1 hit for a control file outside it.
6. **Optional (if 27.3 beta machine available):** Verify which macOS 27.3 permission bucket read-only AX calls land in.

---

## Phase 1 — Day-1 Bilingual Launch ("See & Hear Everything in English & Hebrew")

**Product Goal (Historical Phase 1 Milestone — now expanded to 13 MCP tools):** Ship a daily-driver `Recalld.app` on macOS 27 with instant `⌥⇧Space` HUD, SOTA English + Hebrew + Hebrish screen OCR AND meeting transcription, smooth visual scrubbing, `RCL1` hit highlights, `recalld` CLI, and read-only MCP tools wired to Claude Code and Codex.

Split into two tightly sequenced builds (**Phase 1A** = Visual + Bilingual OCR + HUD + CLI/MCP; **Phase 1B** = Audio Taps + Dual WhisperKit EN/HE + Meeting Sync) so every milestone stays testable and shippable.

### Scope Boundaries
- **In Phase 1A (Visual + Bilingual OCR + HUD):** Signed `Recalld.app` + `Contents/Helpers/recalld`, AppKit `NSPanel` HUD (`RegisterEventHotKey`), `SCStream` -> hardware HEVC GOP 30 + `thumbs.db` (with `StillStore` safety net), 3-tier bilingual screen text (**AX-lite** + async Vision `.accurate` + **`Rivok/paddleocr-hebrew` ONNX** -> `RCL1` geometry), GRDB `WAL` + dual FTS5/compact-trigram search + stateless `published_seq` cursors, 6 visual MCP tools + CLI parity, synthetic EN+HE replay fixtures, `audit.db`, `recalld doctor`, and 40 GB / 20 GiB / 5 GiB retention enforcement.
- **In Phase 1B (Bilingual Meetings + Audio Sync):** Core Audio Process Taps (`AudioHardwareCreateProcessTap`) + meeting-triggered (`kAudioProcessPropertyIsRunningInput`) or manual mic, separate compressed Mic/System AAC tracks with monotonic clock mapping & route recovery, dual-checkpoint **`WhisperKit`** (`ivrit-ai/whisper-large-v3-turbo` HE/Hebrish + stock `openai/whisper-large-v3-turbo` EN) with per-utterance LID routing (`condition_on_previous_text = false`), `meetings`/`audio_segments`/`transcript_chunks` + dual FTS5/trigram transcript indexes, synchronized HUD meeting playback + RTL-aware transcript view, and `list_meetings` / `get_meeting_transcript` MCP tools (8 total).
- **Explicitly Deferred to Phase 2:** VisionKit Live Text settle overlay, bounded AX tree walks + `AXManualAccessibility`, local speaker diarization (`ivrit-ai/spkrec-ecapa-voxceleb-ggml` / `Sortformer`), 30-day HEVC thinning, opt-in SQLite Online Backup snapshots, MCP resources, and `forget_range`.

### Weekend Build Order (Risk-First)

#### Friday Evening (3 hrs) — M0: SwiftPM Skeleton, Signing, `StillStore` & HUD Shell
1. Create `Package.swift` (Swift 6.4, `.macOS(.v27)`, `.treatWarning("DeprecatedDeclaration", as: .error)`, `GRDB.swift`, `modelcontextprotocol/swift-sdk` pinned `1.0.0`) with targets from `docs/ARCHITECTURE.md` §2.
2. Implement `scripts/dev-sign-setup.sh` and `scripts/bundle.sh` (dev bundle ID `com.amirjakoby.recalld.dev`, `RECALLD_HOME` isolation).
3. Implement `RecalldMedia`'s simple HEIC `StillStore` first so HUD, OCR, and search run immediately before the HEVC encoder exists (and serves as automatic encoder-failure fallback).
4. Stand up the pre-built AppKit borderless `NSPanel` HUD + `RegisterEventHotKey` (`⌥⇧Space`) displaying a synthetic replay fixture (`Recalld.app --source fixture:synthetic`).

#### Saturday Morning (3–4 hrs) — M1: GRDB Schema, Dual Search, CLI & Replay Harness
1. Implement `DatabaseMigrator` `v1` matching `docs/SCHEMA.sql` (`apps`, `displays`, `segments`, `media_chunks`, `frames`, `text_contents`, `text_observations` with `id = 4 * frame_id + source_code`, `text_words_fts`, `text_literal_fts`, `runtime_status`, `capture_gaps`, `metrics`).
2. Implement `SearchService`:
   - Substring AND default (compact case-insensitive trigram + ripgrep smart-case `instr()` verification + UTF-8 byte NFC/NFD handling + 40 ms deadline for <3-char queries).
   - Explicit `words` mode (quote-everything `unicode61`, recency-first `rowid DESC`, bounded relevance).
   - Stateless `published_seq` continuation cursors + segment grouping.
3. Implement `RCL1` binary encoder/decoder and byte-offset highlight mapper.
4. Wire `recalld` CLI (`search`, `timeline`, `frame`, `screenshot`, `status`, `doctor`, `replay`, `bench`) and run TCC-free `swift test` against synthetic fixtures (`terminal-compiler-error`, `hebrew-english-terminal`, `small-text-change`, `dual-display-retina`).

#### Phase 1A — M2: `SCStream`, Hardware HEVC GOP 30, Bilingual OCR (`Vision` + `paddleocr-hebrew`) & AX-Lite
1. Implement `VisualCaptureAdapter`: active-display native `SCStream`, `0.5 fps` default / `1.0 fps` cap, `queueDepth = 3`, `SCFrameStatus.idle` + `dirtyRects` gating, self-exclusion `SCContentFilter`, live in-memory recent frame ring.
2. Implement `HEVCChunkWriter`: hardware `VTCompressionSession` (`Quality = 0.5`, closed GOP 30, `MaxKeyFrameIntervalDuration = 60 s`, no B-frames, forced switch keyframes recording actual sync flags, monotonic PTS), macOS 27 `AVAssetWriter.inputReceiver(for:)` with `movieFragmentInterval = 10 s`, 30 s idle/sleep/lock seal, per-keyframe 480-px JPEG thumbnails in `media/thumbs.db`, and startup crash reconciliation.
   - *Cut line:* If HEVC fails the `SIGKILL` or seek tests initially, ship 1A cleanly on `StillStore` under the identical schema and flip to HEVC immediately after.
3. Implement `ArchiveIndexer` with `BilingualOCRPipeline` (async newest-first queue):
   - Vision `.accurate` (`usesLanguageCorrection = false`, async launch warm-up -> `RCL1` layout, `source_code = 0`).
   - `RivokOCR` (`Rivok/paddleocr-hebrew` ONNX DBNet + SVTRv2 CTC->NRTR cascade via the ONNX Runtime C API -> `RCL1` logical Unicode layout, `source_code = 2`) triggered on Hebrew keyboard/app/script detection or bilingual mode.
4. Implement `AXLiteAdapter` (read-only metadata + focused-element visible text, 50 ms deadline, 64 KB cap, `source_code = 1`).

#### Phase 1A — M3: Interactive HUD Scrubbing, Highlights & Onboarding
1. Wire the HUD to `SearchService` and `MediaReader`:
   - Instant empty-query recent history from live frame ring.
   - Fast trackpad/keyboard scrubbing via dimmed `thumbs.db` + bounded `VTDecompressionSession` GOP cache (temporary settle fallback: `AVAssetImageGenerator` with `.zero` tolerances).
   - `RCL1` match highlight overlay (English + RTL Hebrew) + `⌘C` `.currentHostOnly` copy (preferring AX-lite when frame correspondence holds) + `⌘Return` URL/file reopen.
2. Build single-window onboarding checklist + menu-bar health indicator + `RetentionWorker` (batched ≤ 2,000-row deletes, 40 GB media cap + 20 GiB stop-growing / 5 GiB pause-visual + thumbnail co-eviction).

#### Phase 1B — M4: Core Audio Process Taps + Dual `WhisperKit` (EN + HE/Hebrish) + Meeting Sync
1. Implement `AudioCaptureAdapter`: Core Audio Process Tap (`AudioHardwareCreateProcessTap`, `CATapDescription`) + meeting-triggered (`kAudioProcessPropertyIsRunningInput`) or manual mic into preallocated lock-free C `IOProc` ring buffers; full teardown/rebuild on device/sample-rate changes; silent-buffer detector; separate Mic/System AAC chunk writers (~14 MB/ch-hr, evicted last).
2. Implement `BilingualWhisperTranscriber` (`WhisperKit` CoreML/ANE):
   - VAD utterance chunker (10–25 s, preserving monotonic offsets) + stock Whisper acoustic LID router (`condition_on_previous_text = false`).
   - Routes Hebrew & Hebrish utterances to `ivrit-ai/whisper-large-v3-turbo` (`language = "he"`) and pure English utterances to stock `openai/whisper-large-v3-turbo` (`language = "en"`), with 1-click meeting override (`Auto EN/HE`, `Hebrew/Hebrish`, `English`).
   - Writes finalized segments + DTW word timings into `transcript_chunks` + `transcript_words_fts`/`transcript_literal_fts`.
3. Add synchronized meeting waveform + RTL-aware clickable transcript viewer in HUD (click any word -> seeks audio + historical frame together).

#### Phase 1B — M5: `recalld mcp` (8 Tools), `audit.db` & Golden Verification
1. Implement `recalld mcp` using `modelcontextprotocol/swift-sdk` `1.0.0` (all 8 Phase 1 read-only tools including `list_meetings` and `get_meeting_transcript`, `outputSchema`/`structuredContent`/`readOnlyHint`, `max_chars` + continuations, `--since`/`--apps` scoping, `audit.db` metadata writer).
2. Add `InMemoryTransport` contract tests + stdout JSON-RPC purity test + CLI/MCP parity tests.
3. Wire Claude Code and Codex CLI to dev/prod `recalld mcp` and run all Phase 1 Release Gates below.

---

## Phase 1 Release Gates (Reproducible Acceptance Criteria)

- [ ] **Signing & TCC:** Persistent dev identity survives two `scripts/bundle.sh` rebuilds without re-toggling System Settings; dev/prod stores stay completely isolated.
- [ ] **DX inner loop:** `swift test` passes with **zero TCC prompts** in < 5 s warm; `recalld replay` produces deterministic results; `recalld doctor --json` passes on dev bundle.
- [ ] **HUD speed:** Warm `⌥⇧Space` -> visible latest frame p95 **≤ 50 ms**; keystroke -> first results p95 **≤ 50 ms**; exact frame after settle p95 **≤ 120 ms** warm.
- [ ] **Bilingual search & geometry:** All literal regression fixtures pass (`error[E0382]`, `C++`, `token_claim`, URLs, pure Hebrew & mixed Hebrish via both AX-lite and `Rivok/paddleocr-hebrew` ONNX, NFC/NFD, emoji); `RCL1` boxes align cleanly on Retina and mixed-DPI displays.
- [ ] **Bilingual meeting ASR proof:** Replaying a mixed English + Hebrew + Hebrish tech call routes English turns to stock Turbo and Hebrew/Hebrish turns to `ivrit-ai` Turbo with synced word timings, clickable HUD playback, and verbatim `search_memory` / `get_meeting_transcript` hits.
- [ ] **Crash recovery:** `SIGKILL` mid-chunk leaves zero dangling published frame/audio references and recovers complete prior fragments cleanly on restart.
- [ ] **Storage & isolation:** Retention evicts oldest sealed chunks + matching `thumbs.db` rows cleanly (audio evicted last); `mdfind -onlyin` returns 0 hits inside `.noindex/`; `tmutil isexcluded` confirms live archive exclusion; `fdesetup status` verified.
- [ ] **CLI/MCP parity & safety:** CLI `--json` and `recalld mcp` return matching payloads across all 13 tools; stdout is 100% JSON-RPC; `--since`/`--apps` scopes are enforced; `audit.db` logs metadata; CI lint confirms zero `URLSession`/`Network`/`PrivateCloudComputeLanguageModel` imports in first-party source.
- [ ] **Measured telemetry report:** Record real-fixture CPU, RSS, energy impact, and media MB/active-hour.

---

## Phase 2 — "Select & Trust"
1. Full `VTDecompressionSession` async GOP cache (if 1A shipped with `AVAssetImageGenerator` settle fallback).
2. VisionKit `ImageAnalyzer` + `ImageAnalysisOverlayView` Live Text settle layer + optional word geometry.
3. Validated targeted AX tree walks (terminals/editors + Phase 0–cleared Electron/Chromium apps).
4. Local speaker diarization (`ivrit-ai/spkrec-ecapa-voxceleb-ggml` or `Sortformer`).
5. 30-day age thinning to keyframes/scene cuts, opt-in SQLite Online Backup API encrypted DB snapshot, MCP resources (`recalld://frame/{id}`), and `forget_range` deletion planner.

## Phase 3 — "Understand"
1. Measured semantic/hybrid RRF retrieval (`USearch` or brute-force once recall gain is proven on a real eval set).
2. On-device summaries via `FoundationModels` (`SystemLanguageModel.contextSize` queried at runtime) or `MLX-Swift` (`FastVLM` / `Qwen3-VL` / `Gemma 4`, AC power only).
3. Evaluate Swift/MLX ports of unified Hebrew+English streaming transducers (`KolStream` / `MaorB/embeddinggemma-2-asr-hebrew-english-streaming`) if ported off PyTorch.
4. Optional bi-temporal knowledge graph & dynamic `SkyLight` Spaces enrichment only if a concrete user query justifies them.
