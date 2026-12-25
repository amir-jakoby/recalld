# recalld — Zero-Tolerance Verification & Onboarding Craft Plan (`V1`–`V4`)

**Status:** Active verification architecture
**Environment:** macOS 27.0+, Swift 6.4, SQLite 3.54+, Temurin JDK 21+/27 + `tla2tools.jar` (`v1.8.0`+)

---

## 1. Why This Exists

Two real-world bugs surfaced within minutes of running `Recalld` live despite 174 passing unit tests:
1. **`⌘⇧Space` Siri Collision (`#232`):** Unit tests mocked `systemShortcuts: { [] }` instead of testing against live macOS `CopySymbolicHotKeys` and real `CGEventPost`.
2. **`MenuBarExtra` Frozen on `"Checking the archive…"`:** Unit tests mounted `MenuPopoverView` directly instead of launching `Recalld.app` and driving the real status bar popover via `AXUIElement`.

This plan closes every blind spot across **four verification layers** plus an **AppKit status item + Skydive-grade onboarding & 1-click model installer upgrade**.

---

## 2. Four-Layer Verification Architecture

### Layer 1 — Static, Format, Sanitizer & Mach-O Gates (`V2`)
- **Compiler:** `.treatAllWarnings(as: .error)` (SE-0480) across targets and `.strictMemorySafety()` (SE-0458) on safe targets (`RecalldCore`, `RecalldReplay`, `RecalldTool`).
- **Formatting:** Committed `.swift-format` gated by `swift format lint --strict` (bundled in Apple Swift 6.4).
- **Sanitizers:** `swift test --sanitize=address` (ASan) and `swift test --sanitize=thread` (TSan — catches races across C/ObjC boundaries Swift 6 cannot check: Core Audio `IOProc`, VideoToolbox, `onnxruntime`, SQLite).
- **Semantic Invariants (`scripts/check-invariants.sh`):** Zero unannotated `@unchecked Sendable` / `nonisolated(unsafe)` (must carry adjacent `// SAFETY:` comment), zero `Task.sleep` in `Tests/`, zero raw SQL `MATCH` outside `SearchService`, `docs/SCHEMA.sql` parity with `DatabaseMigrator`.
- **Mach-O & Signing Gate (`scripts/verify-bundle.sh`):** Inspects `Recalld.app/Contents/MacOS/Recalld`, `Contents/Helpers/recalld`, and `Contents/Frameworks/libonnxruntime.1.dylib` via `otool -L`, `otool -l` (zero duplicate `LC_RPATH`, zero `/Users/...` or `/opt/homebrew/...` leaks), `nm -u` on `recalld` `.o` files (zero `NSURLSession`/`CFNetwork`/`nw_*`/`PrivateCloudCompute`), and `codesign --verify --deep --strict`.

### Layer 2 — Data Format, SQLite, Fuzzing & MCP Contract Gates (`V2`)
- **SQLite + All-FTS5 Integrity Oracle (`DatabaseStore.verifyIntegrity()`):** Runs `PRAGMA integrity_check == "ok"`, `PRAGMA foreign_key_check` empty, AND `INSERT INTO <fts>(<fts>) VALUES('integrity-check')` on **every** FTS5 virtual table (because `PRAGMA integrity_check` misses FTS5 shadow-table drift).
- **Media Container & Hardware Decode Verification:** `ffprobe` codec/frame/duration validation, fMOV atom (`ftyp`/`moov`/`moof`/`mdat`) verification, and `ffmpeg -v error -xerror -hwaccel videotoolbox -i chunk.mov -f null -`.
- **In-Process ASan/UBSan Fuzzing (`RCL1FuzzTests` + FTS5 Query Compiler):** Seeded structure-aware + havoc mutation fuzzer (Xcode strips `libclang_rt.fuzzer_osx.a`) covering `UInt32.max` allocation bombs, truncated tails, inverted boxes, mid-codepoint Hebrew UTF-8 slicing, and arbitrary FTS5 operator/punctuation inputs; plus Swift Testing Exit Tests (`#expect(processExitsWith:)`).
- **MCP Contract & Stdout Purity (`MCPContractSchemaTests`):** Validates every tool's `inputSchema`, `outputSchema`, and `structuredContent` against JSON Schema Draft 2020-12, fuzzes malformed arguments, and spawns real `Helpers/recalld mcp` asserting 100% clean newline-delimited JSON-RPC on stdout.

### Layer 3 — Formal Verification (TLA+/TLC) + Seeded DST + Trace Validation (`V3`)
- **7 TLA+ Models (`specs/*.tla`, checked by TLC via JDK + `tla2tools.jar`):**
  1. `MaintenanceJournal.tla` — 6-state journal (`planned → staging → verified → published → cleaning → complete`) across 3 independent persistence domains (`recalld.db` WAL under `synchronous=NORMAL` power-loss rollback, `thumbs.db` rollback journal, APFS temp/rename/unlink).
  2. `MutationGenResurrection.tla` — `ArchiveIndexer` (OCR/ASR/diarization) + `get_screenshot` + clipboard vs. `forget_range` `mutation_gen`.
  3. `CaptureCoordinatorLifecycle.tla` — sleep/wake/lock/unlock/low-disk/encoder-fallback/reconciliation (safety + liveness).
  4. `ForgetPlanAuth.tla` — TTL, `PLAN_STALE`, app-only sheet approval, dropped-response retry idempotence.
  5. `MeetingGraceAndIndexing.tla` — actor-reentrant grace-window observation, call-window poller binding, `indexWhilePaused`, `autoTranscribeDuringCalls`, and one-shot `forceIndexNow` drain.
  6. `SearchPaginationSnapshot.tla` — stateless cursor pagination across `published_seq`, `mutation_gen`, and UTF-8 `max_chars` partial-item splits.
  7. `HUDNavigationAndScrub.tla` — monotonic generation cancellation, fidelity lattice, source-tab playhead preservation, in-flight meeting cancellation on `.screen`, and playback mutual exclusion.
  - Every spec includes non-vacuity (`Rejects`) and reachability (`RequireCoverage`) assertions so dead actions or tautological invariants fail immediately.
- **Seeded deterministic simulation** in `RecalldTestKit/RecalldDST.swift` exercises the real database, replay ingest, search, thumbnails and retention worker.
- **Trace validation (5 live Swift trace exporters):** `MaintenanceJournal`, `CaptureCoordinatorLifecycle`, `MeetingGraceAndIndexing`, `SearchPaginationSnapshot`, and `HUDNavigationAndScrub` export `trace.ndjson` / `TraceData.tla` and validate transitions against each spec's `Init`/`Next`/`Safety` in TLC.

#### Running V3

```sh
./scripts/check-formal.sh
RECALLD_HOME=$(mktemp -d) swift test --filter DSTTests
RECALLD_HOME=$(mktemp -d) RECALLD_DST_SEED=0x34 swift test --filter seededArchive
RECALLD_HOME=$(mktemp -d) RECALLD_DST_SEEDS=500 swift test --filter seededArchive
trace_dir=$(mktemp -d)
RECALLD_HOME=$(mktemp -d) RECALLD_DST_TRACE_DIR="$trace_dir" swift test --filter 'export(Maintenance|Capture|MeetingGraceAndIndexing|SearchPagination|HUDNavigationAndScrub)Trace'
```

Run the formal gate separately from `scripts/ci-verify.sh`. It needs a local JDK and a recent TLC with `POSTCONDITION` support. Set `TLA2TOOLS_JAR` to override discovery. The normal test suite runs 25 seeds × 120 actions. A single decimal or hexadecimal seed takes precedence over the seed count. The formal script keeps its traces and TLC state in temporary storage. Set `RECALLD_DST_TRACE_DIR` on the Swift test command to retain both formats.

#### Proof boundaries

TLC explores all reachable states within each model's bounds. `Checks.tla` collects action witnesses during exploration and requires them at completion. Each safety predicate must also reject a concrete invalid state. Deadlock detection stays on. Weak fairness covers worker progress and restart, without forcing human consent.

| Model | Bound and interpretation |
| --- | --- |
| Maintenance | One exclusive reservation, every nonempty subset of five contenders, two interruptions per reservation. A replacement has one survivor and one target. Backup and diarization compete for the reservation only. Eviction must persist its `evicting` marker before deleting thumbnails or files. A busy checkpoint defers cleanup until a later pass. |
| Mutation | One forget, two frames, one replaced audio ID, and one in-flight read per lane. The disclosure boundary is the final return or copy. Prior disclosures remain outside it. |
| Capture | One display, all combinations of pause conditions, movie and still modes, and all-pipeline gap pairing. Progress requires normal conditions to persist. The Swift trace uses replay devices, an abandoned chunk and an injected encoder failure. |
| Authorization | One plan, one revision change, five one-minute ticks and repeatable retries. Approval and commit both recheck freshness. |

Trace checks cover the exported runs. They do not certify future Phase 2 production code, physical media decoding or actual device power-loss behavior.

### Layer 4 — Real Live macOS 27 E2E Harness (`V4` — `RecalldE2E`)
- Standalone SwiftPM executable driving the **real signed `build/Recalld.app`** launched via `NSWorkspace.openApplication` (preserving macOS TCC responsible-process attribution) against isolated `RECALLD_HOME=$(mktemp -d)/recalld.noindex`, using `AXUIElementCreateApplication(pid)` + `CGEventPost`:
  - **L1 (UI, Hotkey, MCP, Zero-Network, Spotlight — runs anytime):** Opens real `NSStatusItem` popover, verifies `"Checking the archive…"` → `"Nothing is being recorded."` + enabled `Start Capture`; verifies real `CopySymbolicHotKeys` collision + exclusive Carbon collision + live `CGEventPost` (`⌥⇧Space`, guarding `!IsSecureEventInputEnabled()`) opening `HUDPanel` without stealing `frontmostApplication`, searching EN+HE, copying `.currentHostOnly`, and restoring focus on `Esc`; tests Onboarding, Settings, and Audit windows; runs live stdio MCP roundtrip + `lsof` proving strictly read-only `recalld.db` (`r`) and zero TCP/UDP sockets; runs direct-exec `sandbox-exec` `(allow default)(deny network*)` kernel zero-network check and Spotlight `mdfind -onlyin` = 0 hits.
  - **L2 (`RECALLD_LIVE_E2E=1` — Live Capture, Audio Tap & `SIGKILL` Soak):** Renders an external ASCII + Hebrew RTL marker window → live `ScreenCaptureKit` → HEVC `.mov` → `ffmpeg -xerror -hwaccel videotoolbox` → Vision + Rivok OCR → FTS5 → MCP → HUD AX match; plays deterministic EN + HE WAV from a helper PID → PID-isolated `CATapDescription` (`muteBehavior = .mutedWhenTapped`) → asserts non-zero RMS (> -50 dBFS) → `ffprobe` + WhisperKit transcript; delivers real `SIGKILL` mid-chunk (`>= 2` `moof` fragments + active `-wal`) → verifies read-only `doctor` resilience + relaunch recovery + full SQLite/FK/all-FTS5 integrity.

---

## 3. AppKit Status Item, Skydive Onboarding & 1-Click Model Installer (`V1`)

1. **AppKit `NSStatusItem` + `NSPopover`:** Replaces SwiftUI `MenuBarExtra` trigger in `RecalldApp` (keeping the exact Liquid Glass `MenuPopoverView` inside `NSHostingController`), eliminating macOS 26/27 `MenuBarExtra` silent-termination and SwiftUI observation bugs while giving stable AX identifiers for `RecalldE2E`.
2. **Skydive-Style Step-by-Step Permission Wizard (`OnboardingView`):**
   - Clean stepper flow (`Welcome → Permissions (1-by-1) → Bilingual Models → Ready`) with animated progress indicator and smooth step transitions.
   - Detects bare-binary vs. `.app` bundle launch so users see clearly when to bundle `Recalld.app` for persistent TCC attribution.
   - Each permission card has **one primary `Grant` CTA** that both triggers native TCC registration and opens the exact System Settings pane side-by-side, polls every `0.5 s` with animated checkmark auto-advance, persists current onboarding step across Screen Recording **Relaunch & Continue**, and provides a clean **Skip** for optional permissions.
3. **Top-Notch In-App Model Installer (Preserving Zero-Network `Recalld.app`):**
   - Pure-`curl` `scripts/fetch-models.sh` (zero `uvx`/Python dependency, resumable `-C -`, atomic `.tmp` rename, SHA-256 verification, `--only rivok|hebrew_speech|english_speech|all`, `--json-progress` structured JSONL byte/speed/stage output), bundled into `Recalld.app/Contents/Resources/fetch-models.sh` by `scripts/bundle.sh`.
   - `Recalld.app` spawns the bundled helper **only on explicit user click** (`Install All` or per-pack `Install`, with live progress bars, MB/total/speed, `Cancel`, `Retry`, and free-space preflight). Presents **3 clean user-facing capability cards** (hiding the English tokenizer inside *English Meeting Speech & Auto-Detect*) in both Onboarding and Settings, and immediately wakes `ArchiveIndexer` on completion.
   - Zero `URLSession`, `Network`, or `CFNetwork` ever enters `Sources/`.
