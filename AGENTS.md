# AGENTS.md

## Project

- `recalld` is a local-first macOS visual and audio memory engine written in **Pure Swift 6.4** for Apple Silicon (macOS 27+).
- Binding design spec lives in [docs/DECISIONS.md](docs/DECISIONS.md) (`C1`–`C12` + `Δ1`–`Δ11`), with full details in `docs/ARCHITECTURE.md`, `docs/UX_AND_DX.md`, `docs/SCHEMA.sql`, `docs/MCP_CONTRACT.md`, and `docs/PHASE1_MVP.md`.

## Commands

- Bootstrap vendored ONNX Runtime: `./scripts/setup-vendor.sh`
- Build SwiftPM targets: `swift build`
- Run TCC-free unit & replay tests: `RECALLD_HOME="$(mktemp -d)" swift test`
- Run full CI verification locally (invariants, format, normal/ASan/TSan tests, unsigned bundle): `./scripts/ci-verify.sh`
- Run formal TLA+ & DST trace verification: `./scripts/check-formal.sh`
- Bundle & inside-out sign dev app: `./scripts/bundle.sh && ./scripts/verify-bundle.sh`
- Run health diagnostics: `RECALLD_HOME="$(mktemp -d)" .build/debug/recalld-cli doctor --verify --json`

## Engineering Rules

### 1. macOS 27 SDK Verification (Read Before Writing Apple APIs)
- **Your training data predates macOS 27 / Swift 6.4.** Before calling any Apple framework API (`AVFoundation`, `ScreenCaptureKit`, `Vision`, `VisionKit`, `Speech`, `CoreAudio`, `VideoToolbox`, `FoundationModels`), inspect the local `.swiftinterface` and headers under `xcrun --show-sdk-path`.
- Enforce `.treatWarning("DeprecatedDeclaration", as: .error)` in `Package.swift` — classic `AVAssetWriter`/`AVAssetReader` APIs are deprecated in macOS 27.
- Verify hardware encoder properties empirically: use `kVTCompressionPropertyKey_Quality`, **not** `ConstantQualityFactor` (confirmed no-op on M3 Max macOS 27.0) and **not** default bitrate control.

### 2. Swift 6.4 Concurrency & Real-Time Boundaries
- Prefer macOS 27's native `Sendable` wrappers (`CMReadySampleBuffer<Content>`, `CVReadOnlyPixelBuffer`) with bounded surface ownership. Avoid blind `@unchecked Sendable` or `nonisolated(unsafe)`; allow only narrowly scoped boxes with an explicit safety comment.
- At ≤ 1 fps, the visual frame loop is **not** a real-time thread — do not over-engineer `InlineArray`/`Span`/custom Metal shaders without a benchmark proving need.
- The **Core Audio `IOProc` callback IS a hard real-time thread**: non-capturing C function, preallocated lock-free ring buffer, zero Swift ARC allocations, locks, ObjC messages, or logging.
- `AudioObjectID` is a `UInt32` typedef; serialize tap/aggregate lifecycle operations, not the integer ID.

### 3. Local-Only, Verbatim Capture & Safety Invariants
- **Zero network egress from `recalld`:** Never import or call `URLSession`, `Network`, or `PrivateCloudComputeLanguageModel` anywhere in `recalld` targets (enforced by CI check).
- **No automatic redaction (with default private browsing exclusion):** Preserve all captured screen and audio text verbatim — no secret scrubbing, no default password-manager or Secure-Input skipping. Exclude `Recalld.app` itself, explicit user rows in `capture_exclusions`, and (enabled by default, configurable in **Settings › Exclusions**) private/incognito windows of supported browsers via fail-closed Accessibility and window-title checks.
- **Never log captured content:** Keep screen text, OCR output, and transcript strings out of `OSLog`, stdout, and crash diagnostics.
- **Dev/prod isolation (strict for coding agents):**
  - Never open or touch `~/Library/Application Support/recalld.noindex/` (production archive).
  - Always run tests and CLI probes with `RECALLD_HOME=$(mktemp -d)`.
  - Never launch live capture in automated agent runs; use synthetic replay fixtures (`--source fixture:<path>`).
  - Never commit real-content fixtures to Git.
  - Never run `tccutil reset`.

### 4. Storage, Search & MCP Discipline
- **Single writer:** Only `Recalld.app` runs GRDB migrations, capture writes, retention deletes (batched ≤ 2,000 rows), and WAL checkpoints. `Contents/Helpers/recalld` opens `recalld.db` strictly `SQLITE_OPEN_READONLY` and writes MCP audit rows only to separate `audit.db`.
- **Migrations are truth:** GRDB `DatabaseMigrator` owns the schema; regenerate `docs/SCHEMA.sql` from migrations rather than editing them independently.
- **Query safety:** Never pass raw user strings into FTS5 `MATCH`; always route through `SearchService`'s query compiler. Compare NFC/NFD query variants by UTF-8 bytes (`Array(str.utf8)`), never Swift `String ==`.
- **Bilingual EN/HE invariants (`Δ10`, `Δ11`):**
  - Store all OCR (`paddleocr_he`, `vision_ocr`), AX, and transcript strings in **logical Unicode order** (never apply BiDi visual reversal before storage).
  - Always use `4 * frame_id + source_code` (`0 = vision_ocr`, `1 = ax_lite`, `2 = paddleocr_he`) for immutable capture-order `text_observations.id`.
  - When invoking `ivrit-ai/whisper-large-v3-turbo`, always force `language = "he"` and set `condition_on_previous_text = false` on VAD chunks (10–25 s) to avoid timestamp drift/hallucination loops; route pure-English utterances to stock `openai/whisper-large-v3-turbo` (`language = "en"`).
- **MCP stdout purity:** `recalld mcp` must emit **only** JSON-RPC lines on stdout; validate all tool arguments manually (`swift-sdk` `1.0.0` does not enforce `inputSchema`).
- **Signing:** Never use ad-hoc signing (`codesign -s -`). Always sign nested executables first, then `Recalld.app`, and verify `codesign --verify --deep --strict`.
- **Regressions:** Every bug fix must ship with a deterministic TCC-free test or replay fixture.
