# recalld — UX & DX Specification ("Better Than Rewind")

This document defines the user experience (`C2`, `C4`, `C11`) and developer/agent experience (`C1`, `C8`, `C12`) that differentiate `recalld` from CLI-only or Electron-wrapped capture daemons.

---

## 1. Mac UX Architecture (`C2`)

### 1.1 The Core Interaction Loop
1. Press **`⌥⇧Space`** (configurable global hotkey via Carbon `RegisterEventHotKey` — requires zero permissions).
2. The pre-built borderless AppKit `NSPanel` appears in **≤ 50 ms** showing the most recent frame from the in-memory live capture ring (zero decode latency) and recent visual history even with an empty query.
3. Type any substring (`error[E0382]`, `podIP`, a URL fragment, or a Hebrew word): results stream in **≤ 50 ms** (default: Substring AND with ripgrep smart-case, grouped by app segment).
4. Scroll trackpad horizontally or press `←`/`→` to scrub moments at **120 Hz ProMotion**; matching lines highlight immediately via stored `RCL1` boxes.
5. Press **`⌘C`** to copy the matched text (preferring AX-lite text when frame correspondence holds, using `.currentHostOnly` so Universal Clipboard never leaks it), or settle for ~150 ms to select any word/block via native VisionKit Live Text (Phase 2).
6. Press **`Esc`** to dismiss and restore focus to the previously active application.

```text
┌──────────────────────────────────────────────────────────────────┐
│  ⌕  error[E0382]                                  Substring  ⌘K  │
├───────────────────────┬──────────────────────────────────────────┤
│  Ghostty      14:22   │  Ghostty · codexctl · 14:22:18           │
│  error[E0382]: bor…   │  ┌────────────────────────────────────┐  │
│                       │  │                                    │  │
│  VS Code      14:20   │  │       Historical Screenshot        │  │
│  token_claim.rs…      │  │   [RCL1 highlighted match box]     │  │
│                       │  │                                    │  │
│  Slack        13:51   │  └────────────────────────────────────┘  │
│  release blocker…     │                                          │
├───────────────────────┴──────────────────────────────────────────┤
│  14:15   ░░░░  ▓▓▓▓▓▓▓▓  ▒▒▒▒│▒▒▒▒  ░░░░░░  ▓▓▓▓   14:30        │
│               VS Code    Ghostty       Chrome                    │
├──────────────────────────────────────────────────────────────────┤
│  ↵ Inspect   ⌘C Copy   ⌘↵ Open URL   ← → Moment   Esc Return     │
└──────────────────────────────────────────────────────────────────┘
```

### 1.2 Native AppKit Shell + SwiftUI Chrome
- **Window host:** Single pre-created `NSPanel` (`.nonactivatingPanel`, `canBecomeKey = true`, `.canJoinAllSpaces`, `.fullScreenAuxiliary`), hidden rather than destroyed on dismiss. Remember `NSWorkspace.shared.frontmostApplication` on open and reactivate on `Esc`.
- **Rendering split:** AppKit owns the whole HUD panel: the historical frame surface (`NSView` + `CALayer`), the virtualized timeline strip (`NSWindow.displayLink`), result rows, filters and the meeting player. SwiftUI owns the menu bar, settings, and onboarding. See [WAVE3A.md](WAVE3A.md).
- **Cancellation discipline:** Every keystroke and scrub tick increments a monotonic generation counter so stale queries or decodes can never overwrite newer UI state.

### 1.3 Keyboard Shortcut Map

| Shortcut | Action |
| :--- | :--- |
| `⌥⇧Space` | Toggle Recall HUD globally (`RegisterEventHotKey`) |
| Type immediately | Live search-as-you-type (Substring AND + smart-case; `Tab` / toggle switches to `Words`) |
| `↑` / `↓` | Move across grouped search results and update preview |
| `←` / `→` | Step between distinct captured moments (caret keys while a query is being typed) |
| `⌘1` / `⌘2` / `⌘3`, `⌘L` | Source filter `All` / `Screen` / `Meetings`; cycle language `All` / `HE` / `EN` |
| Trackpad horizontal scroll | Continuous momentum scrubbing across timeline |
| Trackpad pinch | Zoom timeline scale (seconds -> hours -> days) |
| `⌘C` | Copy selected text or highlighted match (`.currentHostOnly`) |
| `⌘Return` | Reopen original browser URL or `AXDocument` file path when available |
| `⌘K` or `Return` | Context actions (Copy AX vs OCR text, Open URL/File, Copy Frame Image, Jump in Timeline) |
| `Space` | Play/pause synchronized meeting audio once the viewer has the keys; types a space while a query is being typed |
| `Esc` | Dismiss HUD and restore previous app focus |

### 1.4 120 Hz ProMotion Scrubbing & Two-Layer Live Text
- **Never show the wrong frame:** While scrubbing fast, show the nearest dimmed 480-px JPEG thumbnail from `media/thumbs.db` (0.8 ms decode) or cached quarter-res GOP texture. Once movement settles, decode the exact full-resolution frame via `VTDecompressionSession` (async prefix decode with `_DoNotOutputFrame`, bounded GOP cache + prefetch of the adjacent GOP). Never present an approximate frame as if it were the exact match.
- **Two-layer text selection:**
  1. **Instant layer (Phase 1):** Stored `RCL1` line boxes draw hit highlights immediately with zero view-time OCR; `⌘C` copies stored verbatim text (preferring AX-lite over OCR when available).
  2. **Text selection in the viewer** uses the word locations on the screenshot and Core Text to map the pointer to a character. The native text pane also supports selection and copy. On a paused, high-resolution frame, zoom or pan to read the visible regions, or open **Select text** to read the full image. Recalld reads up to six overlapping regions after the gesture settles. You can select English words while the local Hebrew reader loads. Changing frames cancels pending work. New text waits until the current selection clears. The app reuses the readings for search on that frame, subject to exclusions and text retention. This adds no background OCR pass.
- **Find Everywhere** in the selection menu searches the highlighted text across all dates, sources and languages. The current image stays in place while results load. This also works in the call window and text pane. Selected text beginning with `@` or a Recalld link is treated as text.
- **Meaning** and **@person** respect the selected source and language, including when search falls back to Words.
- **Export a clip** with Shift-drag on the timeline or a meeting waveform. For the whole call, right-click the waveform and choose **Select Meeting Range**. Drag the range edges to fine-tune it or use ⌘T for exact times. Click the share icon beside the range or right-click the timeline or waveform and choose **Export Selected Clip…**. Keyboard users can find both commands under ⌘K. Check the time span, source, saved frame count and any time without video. Pick a new filename. Recalld checks whether the drive supports saving without overwriting existing files before encoding. If prompted, choose a folder on your Mac. Canceling leaves your recording intact.
- **Meeting privacy.** The initial source is **Meeting window**, even if no window frames were saved. In that case explicitly choose **Desktop** to include all visible apps and notifications. Change meetings in the source menu when a range crosses calls. Each call keeps its own audio and optional timestamped transcript. The whole-range desktop option is silent. Work clips have no audio or transcript controls.
- **Delete a time range** by holding Shift and dragging the timeline in either direction. Adjust the edges or edit the time range, then click the trash icon or choose **Delete Screens in Selection…** from the timeline menu. The editor accepts local timestamps with optional milliseconds, such as `2026-12-24 14:30:02.600`. Reopening a selection preserves both endpoints. Review shows the inclusive times and the number of screen frames, including watched windows. Cancel is the default. Presets, Clear, navigation and ordinary dragging never delete anything. Search filters do not limit the scope. Meeting audio, call windows, transcripts and summaries stay intact.

### 1.5 Performance Latency Targets (Measured Acceptance Gates)

| Interaction | Target |
| :--- | ---: |
| Warm hotkey -> visible HUD (in-memory latest frame) | p95 ≤ 50 ms |
| Keystroke -> first search results | p95 ≤ 50 ms |
| Cached scrub update (ProMotion) | ≤ 4 ms main thread (within 8.3 ms 120 Hz budget) |
| Exact full-res frame after settle | p95 ≤ 120 ms warm (GOP 30 direct VT: ~28 ms p50) |
| Search -> exact text copied | Median < 2 s |

### 1.6 Onboarding, Health States & Day-1 Bilingual Meeting Player
- **Attendance.** The meeting list and player count people seen in the call plus the local user once. They omit the total when no remote attendee was observed. Calendar invitations remain available for speaker review. A headcount does not identify who spoke.
- **Zoom names.** The player lists observed names in the meeting header. In a finished meeting, [Zoom highlights](ZOOM_SPEAKER_CUES.md) can annotate a turn automatically. A likely name stays separate from confirmed transcript text. Clicking the heading still opens review for the original speaker and turn.
- **Zero-friction onboarding:** Launch with a synthetic bilingual (English + Hebrew) searchable demo fixture so the HUD feels alive immediately before asking for permissions. Present one clean checklist with live status + deep links for Screen Recording (with one-click relaunch), Accessibility (optional AX-lite), System Audio (`AudioDeviceStart` probe), Microphone, and local CoreML/ONNX model readiness (`ivrit-ai` + stock `whisper-large-v3-turbo` + `Rivok/paddleocr-hebrew`).
- **Distinct menu-bar health states:** `Recording`, `Paused`, `Permission Required`, `OCR/ASR Backlogged`, `Storage Tight`, `Degraded` (silent audio tap, stalled frames, or encoder fallback), plus a 1-click meeting language switcher (`Auto EN/HE`, `Hebrew / Hebrish`, `English`).
- **Call audio indicator.** A steady red dot and **REC** appear beside the Recalld menu bar icon once the audio writer accepts meeting audio from the mic or system. The cue covers automatic calls and manual recordings, including silent samples and the end-of-call grace period. It disappears when neither input is recording, the meeting closes or capture stops. It indicates recording on this Mac only. Hover or use VoiceOver for a generic status. Health warnings remain visible. The indicator shows no meeting titles or participant names.
- **Day-1 unified meeting viewer (Phase 1B):** Waveform + playhead, separate Mic/System tracks, clickable word-timed English/Hebrew RTL-aware transcript, synchronized historical screenshots, playback speed, and jump-to-surrounding-work.

---

## 2. Developer & Coding-Agent Experience (`C1`, `C8`, `C12`)

### 2.1 SwiftPM + Thin Deterministic Bundle Script
- Stay on pure **SwiftPM** (`swift build` / `swift test`); do not add XcodeGen or Tuist unless multi-target entitlements force it later.
- Enforce `.treatWarning("DeprecatedDeclaration", as: .error)` in `Package.swift` (Swift 6.4 fine-grained warning control) so coding agents cannot ship macOS 27–deprecated `AVAssetWriter` / `Vision` calls.
- `scripts/bundle.sh`:
  1. Resolves binary paths via `swift build --show-bin-path`.
  2. Assembles `Recalld.app/Contents/MacOS/Recalld` and `Recalld.app/Contents/Helpers/recalld` (+ resources & `Info.plist`).
  3. Stages `libonnxruntime.1.dylib` in `Contents/Frameworks` and signs it first, followed by the helper and the app, using the persistent Keychain identity (`scripts/dev-sign-setup.sh`).
  4. Verifies via `codesign --verify --deep --strict` and prints `codesign -dr -`.

### 2.2 TCC-Free Inner Loop & Deterministic Fixture Replay
All live OS integrations sit behind `Sendable` protocols (`VisualCapturing`, `AXInspecting`, `AudioCapturing`, `MeetingDetecting`, `CaptureEnvironment`, `CaptureLifecycleObserving`) with live implementations isolated to `RecalldCapture`:
- **`swift test`** uses mock devices and synthetic media without requesting Screen Recording, Accessibility or microphone permissions, targeting a **< 5 s warm filtered test loop**.
- **MCP contract tests** run in-process using `modelcontextprotocol/swift-sdk`'s `InMemoryTransport.makePair()`, plus a subprocess test asserting every stdout line of `recalld mcp` parses as valid JSON-RPC.
- **Record once, replay forever:**
  - `Recalld --source fixture:<path>` runs the headless ingestion path with a scratch home. `RecalldCaptureTests` exercises the coordinator through replay sources. Recording fixtures from live input is separate work.
  - `Recalld --hud-fixture <name|demo>` opens the HUD over a synthetic archive under `RECALLD_HOME` with no capture and no permission.
  - `RecalldTestKit` ships a synthetic screen/text generator committed in Git covering golden fixtures: `terminal-compiler-error`, `hebrew-english-terminal`, `small-text-change`, `dual-display-retina`, `same-text-different-window`, `truncated-fragment-kill`, `retention-during-seek`, and `permission-revoked`.
  - Real-content fixtures never enter Git.

### 2.3 First-Class CLI Parity (`recalld`)
`Contents/Helpers/recalld` serves both human debugging and coding agents over the exact same `RecalldCore` query layer as MCP:

```bash
recalld status --json
recalld doctor --json

recalld search 'error[E0382]'                 # default: substring AND + smart-case
recalld search 'rust borrow' --mode words     # explicit BM25 / unicode61 mode
recalld search 'token_claim' --app Ghostty --since 2h --json
recalld search 'שלום' --json                  # bilingual Hebrew/English literal search
recalld timeline --since 30m
recalld frame 44120 --window 30 --json
recalld screenshot 44120 --crop 0,0.5,1,0.5 --output /tmp/frame.jpg
recalld meetings --today --json
recalld transcript --meeting 42 --json

recalld replay terminal-compiler-error --speed unlimited
recalld bench search --docs 150000
recalld bench seek --gop 15,30,60
recalld mcp --since 24h                       # stdio MCP server
```

### 2.4 Observability & `recalld doctor`
- Structured `Logger` + `OSSignposter` per pipeline stage, plus a `metrics` SQLite table (frames kept/dropped, bytes/active-hr, OCR ms, queue depth, seek ms, WAL size). **Never log captured screen or transcript text to `OSLog` or stdout.**
- `recalld doctor --json` (non-zero exit when degraded) checks:
  1. Code signature & designated requirement (`codesign -dr -`).
  2. Live TCC permission states (read from `runtime_status`, never guessing from the terminal process) + stale daemon heartbeat check.
  3. Hardware HEVC encoder availability.
  4. SQLite `PRAGMA quick_check`, WAL size, chunk reconciliation state, and disk budget (`40 GB` / `20 GiB` / `5 GiB`).
  5. FileVault status (`fdesetup status`).
  6. Spotlight isolation sentinel test (an `mdfind` name query against the index, counted only for this archive's own sentinel; not `-onlyin`, which on macOS 27.0 names files in a `.noindex/` directory that the index does not hold) + Time Machine exclusion (`tmutil isexcluded`).
  7. Warning if indefinite text archive has no configured encrypted DB backup.
  8. Local bilingual model readiness (`Rivok/paddleocr-hebrew` ONNX weights, `WhisperKit` `ivrit-ai` + stock `whisper-large-v3-turbo` CoreML models) & silent-buffer audio tap health.
