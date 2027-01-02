<p align="center">
  <img src="assets/icon.svg" width="96" height="96" alt="Recalld app icon" />
</p>

<h1 align="center">recalld</h1>

<p align="center">
  <strong>Local-first macOS visual &amp; audio memory engine in Pure Swift 6.4 — with native English &amp; Hebrew ("Hebrish") OCR, meeting transcription, and a 14-tool stdio MCP server.</strong>
</p>

<p align="center">
  <a href="https://github.com/amir-jakoby/recalld/releases/latest"><img src="https://img.shields.io/github/v/release/amir-jakoby/recalld?style=flat-square&label=Release&color=0a84ff" alt="Latest Release" /></a>
  <a href="https://github.com/amir-jakoby/recalld/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/amir-jakoby/recalld/ci.yml?branch=main&style=flat-square&label=CI" alt="CI status" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-blue?style=flat-square" alt="Apache-2.0 License" /></a>
  <img src="https://img.shields.io/badge/macOS-27%2B%20Apple%20Silicon-black?style=flat-square&logo=apple" alt="macOS 27+ Apple Silicon" />
  <img src="https://img.shields.io/badge/Swift-6.4-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.4" />
  <img src="https://img.shields.io/badge/local--first-no%20cloud%20sync-2ea44f?style=flat-square" alt="Local-First" />
</p>

<p align="center">
  <a href="#install">Install</a> &bull;
  <a href="#option-3-install-with-your-coding-agent">Agent Prompt</a> &bull;
  <a href="#60-second-demo-zero-permissions">60s Demo</a> &bull;
  <a href="#why-recalld">Why Recalld</a> &bull;
  <a href="#mcp-for-claude-code-codex--cursor">MCP Setup</a> &bull;
  <a href="#privacy--threat-model">Privacy</a> &bull;
  <a href="#build--install-from-source">Build</a>
</p>

---

> **Press `⌥⇧Space`, type three characters, scrub back smoothly, select text directly off the screenshot in English or Hebrew, and press `⌥⇧Space` (or `Esc` after clearing selection/zoom) to return to your terminal — 100% local.**

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/hud-recent-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="assets/hud-recent-light.png" />
    <img src="assets/hud-recent-dark.png" alt="Recalld native macOS HUD with English and Hebrew visual history and timeline scrubbing" width="100%" />
  </picture>
</p>

## Why Recalld

Most screen-memory tools wrap Electron, phone home to cloud APIs, break on code symbols like `error[E0382]`, or drop right-to-left languages entirely. **Recalld** is built from scratch in **Pure Swift 6.4** and **AppKit** for Apple Silicon:

- **Instant Native AppKit HUD (`⌥⇧Space`):** Pre-built borderless `NSPanel`, smooth trackpad scrubbing (up to 120 Hz on ProMotion displays), cursor-anchored `1×–6×` image zoom, full-screen inspection, and Preview-style bidirectional Live Text selection directly over historical screenshots.
- **First-Class English + Hebrew ("Hebrish"):** 3-tier screen text extraction combining read-only **AX-lite**, Apple **Vision `.accurate`**, and local ONNX **[`Rivok/paddleocr-hebrew`](https://huggingface.co/Rivok/paddleocr-hebrew)** — storing logical Unicode order and packed `RCL1` line geometry.
- **Bilingual Meetings & Background Call Windows:** Core Audio Process Taps record system audio whenever capture is active, while microphone capture follows meeting detection or manual recording into separate compressed AAC tracks. Dual-checkpoint **`WhisperKit`** (`ivrit-ai` Hebrew/Hebrish + stock `whisper-large-v3-turbo` English on ANE), offline speaker diarization & voiceprint learning, auto-transcribe during calls, and side-by-side / PiP dual-window capture support Zoom, Microsoft Teams, Slack, Google Meet, and FaceTime.
- **Code-Safe Literal Search:** Dual SQLite FTS5 (`unicode61` + compact case-insensitive trigram) with ripgrep-style smart-case matching and UTF-8 NFC/NFD verification so `error[E0382]`, URLs, `snake_case`, and `ה-deploy` work reliably (index lookups measured at **0.28–1.6 ms** over 150,000 documents on M3 Max).
- **[Meeting follow-ups](docs/MEETING_AUTOMATIONS.md)** — Subscribe to start, end, and transcript-ready events locally. Use your own agent or opt into a Claude Code recap. You can add a [speaker review](docs/MEETING_AUTOMATIONS.md#optional-speaker-review) with timestamps and deliver the recap to your own Slack DM.
- **[Check who spoke](docs/ZOOM_SPEAKER_CUES.md)** — Open a timestamp, listen to one turn and correct the speaker. Recalld can check saved Zoom nameplates on your Mac and flag a speaker change within a turn.
- **14-Tool Read-Only MCP Server & CLI:** Give Claude Code, Codex CLI, or Cursor scoped (`--since`, `--apps`), audited access to your screen history, compiler errors, meeting transcripts, extractive briefs, and cross-lingual semantic search over stdio.
- **Formally Checked Core:** Seven **TLA+ (`TLC`)** formal models and five Swift trace-validation checks verify storage maintenance, mutation-generation resurrection guards, capture lifecycle, destructive forget authorization, meeting grace-window reentrancy & indexing gates, stateless search pagination, and HUD scrubbing ([`specs/`](specs/)).

<table>
  <tr>
    <td width="50%">
      <img src="assets/hud-hebrish-dark.png" alt="Bilingual Hebrew and English search inside Recalld HUD" />
      <p align="center"><sub>Bilingual English + Hebrew ("Hebrish") search &amp; RCL1 highlights</sub></p>
    </td>
    <td width="50%">
      <img src="assets/hud-meeting-dark.png" alt="Synchronized bilingual meeting player with audio tracks and transcript" />
      <p align="center"><sub>Synchronized meeting audio, clickable transcript &amp; visual moments</sub></p>
    </td>
  </tr>
</table>

---

## Install

### Option 1: Homebrew (Recommended)

Installs the Apple Developer ID signed & notarized `/Applications/Recalld.app` and puts the `recalld` CLI & stdio MCP server on your `PATH`:

```bash
brew install --cask amir-jakoby/tap/recalld
open /Applications/Recalld.app
```

Upgrade anytime with `brew upgrade --cask recalld`.

To wait for your next transcript locally, run `recalld watch --events transcript_ready --once --json`. The [optional follow-up scripts](docs/MEETING_AUTOMATIONS.md) ship inside the app. They remain off until you run them. The Claude example shares transcript text with your configured provider. Slack delivery requires a separate opt-in.

### Option 2: Download the Signed & Notarized macOS DMG

Every GitHub release ships a **Developer ID signed, Apple-notarized, and SLSA-attested** macOS `.dmg` for Apple Silicon (`macOS 27.0+`):

1. Download **`Recalld-<version>-arm64.dmg`** from [**GitHub Releases**](https://github.com/amir-jakoby/recalld/releases/latest).
2. Open the `.dmg` and drag **`Recalld.app`** into **`/Applications`**.
3. Launch **`/Applications/Recalld.app`**, grant **Screen Recording**, **Accessibility**, and (optional) **Microphone / Calendar** permissions when prompted, and click **Start Capture** in the menu bar.
4. *(Optional)* To enable local Hebrew OCR, WhisperKit meeting transcription, and speaker diarization (~3.4 GB), click **Install** in Setup / Settings › Capture, or run:
   ```bash
   /Applications/Recalld.app/Contents/Resources/fetch-models.sh --prod
   ```

Or install straight from Terminal with SHA-256 verification:

```bash
tmp=$(mktemp -d)
gh release download -R amir-jakoby/recalld --pattern 'Recalld-*-arm64.dmg' --pattern 'SHA256SUMS.txt' -D "$tmp"
(cd "$tmp" && shasum -a 256 -c --ignore-missing SHA256SUMS.txt)
mnt=$(hdiutil attach "$tmp"/Recalld-*-arm64.dmg -nobrowse -readonly | awk '/\/Volumes\// {print substr($0, index($0, "/Volumes/"))}')
ditto "$mnt/Recalld.app" /Applications/Recalld.app
hdiutil detach "$mnt" -quiet && rm -rf "$tmp"
open /Applications/Recalld.app
```

*(Prefer building from source? Jump to [Build & Install From Source](#build--install-from-source).)*

### Option 3: Install With Your Coding Agent

Paste this prompt into **Claude Code**, **Codex CLI**, **Cursor**, **Windsurf**, or **Antigravity** for a guided end-to-end install (Homebrew or signed release DMG, integrity check, optional local models, MCP wiring, and `recalld doctor` verification):

````markdown
Install Recalld (https://github.com/amir-jakoby/recalld) on this Mac end-to-end:

1. Preflight: verify this Mac is Apple Silicon (`arm64`) on macOS 27.0+ and has at least 6 GB free disk space (10 GB if installing local speech/Hebrew OCR models). Stop and explain clearly if requirements aren't met.
2. Install `/Applications/Recalld.app`:
   - If Homebrew is installed, run `brew install --cask amir-jakoby/tap/recalld` (which installs the signed & notarized `/Applications/Recalld.app` and links `recalld` onto `PATH`).
   - Otherwise, fetch the latest signed & notarized `Recalld-*-arm64.dmg` and `SHA256SUMS.txt` from https://github.com/amir-jakoby/recalld/releases/latest, verify the SHA-256 checksum, mount the DMG, install `Recalld.app` to `/Applications/Recalld.app` with `ditto`, detach the volume, and clean up the temp folder.
   - Verify Gatekeeper & signature with `codesign --verify --deep --strict /Applications/Recalld.app` and `spctl --assess --type execute --verbose /Applications/Recalld.app`.
   - (Only if I explicitly ask to build from source instead of the release DMG: clone `https://github.com/amir-jakoby/recalld.git`, run `./scripts/setup-vendor.sh`, `./scripts/dev-sign-setup.sh`, `./scripts/bundle.sh --prod`, `./scripts/verify-bundle.sh build/Recalld.app`, and `ditto build/Recalld.app /Applications/Recalld.app`.)
3. Ask me two quick questions before continuing:
   - Whether I want the optional ~3.4 GB on-device models (Hebrew OCR + WhisperKit HE/EN + SpeakerKit diarization). If yes, run `/Applications/Recalld.app/Contents/Resources/fetch-models.sh --prod`.
   - Which coding agents I want to connect via MCP (Claude Code, Codex CLI, Cursor, or none) and whether I want to scope access with `--since` / `--apps`. Register `/Applications/Recalld.app/Contents/Helpers/recalld` with `mcp --client <agent>` for each chosen agent.
4. Launch `/Applications/Recalld.app`, run `/Applications/Recalld.app/Contents/Helpers/recalld doctor --json` to check health, and tell me the exact macOS System Settings permissions to approve (Screen Recording, Accessibility, and optionally Microphone/Calendar) plus how to open the HUD (`⌥⇧Space`) and click **Start Capture**.
````

---

## 60-Second Demo (Zero Permissions)

Try the full HUD, search, timeline scrubbing, and bilingual meeting player on a synthetic demo archive — **no Screen Recording, Accessibility, or Microphone permissions required**:

```bash
git clone https://github.com/amir-jakoby/recalld.git
cd recalld
./scripts/setup-vendor.sh
swift build
RECALLD_HOME="$(mktemp -d)" .build/debug/Recalld --hud-fixture demo
```

Inside the demo HUD, try searching `error[E0382]`, `שלום`, or `ה-deploy`, scrub the timeline with two fingers, click into the recorded meeting to play synchronized audio, or drag across any screenshot to select and copy text.

For small print, pause on a screen and zoom in or click **Select text**. Recalld reads the smaller regions locally and saves newly recognized text on that frame so you can search for it later. Drag over the image or highlight a phrase in the pane below. Press `⌘C` to copy, or right-click and choose **Find Everywhere** to search all your screens and meetings. If a word is still missing, hold Option and drag a box around it to open the crop menu.

### Export a meeting or work clip

1. Shift-drag on the timeline or a meeting waveform. For the full call, right-click the waveform and choose **Select Meeting Range**. Drag either edge on the timeline or press **⌘T** to enter exact times.
2. Click the share icon beside the selected range, or right-click the timeline or waveform and choose **Export Selected Clip…**.
   Both commands are also available from **⌘K**.
3. Check the source, duration and any gaps. Click **Choose Location…** and save under a new name. Recalld keeps the original recording intact.

**Meetings** default to **Meeting window**, which includes anything visible inside the call, including shared screens and chat. If the window wasn't captured, choose **Desktop** explicitly to include everything visible on screen, even with search filters on. Available microphone and system audio start enabled. Turn on **Save transcript** for a matching UTF-8 `.txt` file with timestamps relative to your clip. At a cut, only complete timed words are included.

**Work sessions** export as silent desktop MP4s. If a selection spans work and calls, choose one meeting in the source menu to keep its audio, or choose the full silent desktop range. Recalld uses saved frames and preserves elapsed time. Long gaps appear black. During a call, the newest media may still be saving.

### Delete part of your screen history

Shift-drag across the timeline and drag either edge to adjust the selection. Click the trash icon beside **Clear**, or right-click the timeline and choose **Delete Screens in Selection…**. Check both times and the frame count before clicking **Delete Screens**. **Clear** only removes the time filter.

Deletion applies to **all apps**, even with a filter on. It removes recorded screens and watched windows, their thumbnails and indexed text. It keeps meeting recordings, call windows, transcripts and summaries. You can’t undo a deletion. Existing backups, copies you sent elsewhere and system snapshots are unaffected.

---

## MCP for Claude Code, Codex & Cursor

> **Explicit disclosure & scoping:** Configuring a stdio MCP client authorizes that client to read verbatim local history from your archive. Restrict any client at launch with `--since 24h` (or ISO-8601) and `--apps com.apple.Terminal,com.microsoft.VSCode`. App-scoped clients are automatically denied full-display screenshots.

`Contents/Helpers/recalld` (installed at `/Applications/Recalld.app/Contents/Helpers/recalld` after [building & installing](#build--install-from-source)) exposes **14 read-only tools** over strict JSON-RPC `stdio`, opening `recalld.db` strictly `SQLITE_OPEN_READONLY` and logging tool-call metadata to a separate `audit.db`.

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

<details>
<summary><strong>All 14 read-only MCP tools &amp; CLI parity</strong> (click to expand)</summary>

| Tool | Purpose |
| :--- | :--- |
| `get_status` | Daemon health, permissions, storage budget, and local timezone |
| `activity_summary` | Active time by app, top titles/URLs, and capture gaps over a range |
| `search_memory` | Bilingual substring/word search across AX, Vision OCR, Hebrew OCR, and audio |
| `get_timeline` | Chronological foreground app/window segments |
| `get_frame_context` | Full verbatim frame text + compact line diffs for neighboring frames |
| `get_screenshot` | Exact JPEG by `frame_id` or timestamp, with optional normalized `crop` and byte cap |
| `list_meetings` | Recorded call sessions, detected apps, language mode, and audio availability |
| `list_meeting_events` | Content-free start, end, and transcript-ready events with a resumable checkpoint |
| `get_meeting_transcript` | Chronological bilingual transcript chunks with timestamps (`mic` / `system` channels) |
| `get_recent_context` | Compact memory pack of recent screens, watched windows, and speech |
| `get_meeting_brief` | Local extractive brief (decisions, action items, open questions, links) |
| `find_errors_seen` | Recent compiler errors, stack traces, exceptions, and HTTP 5xx alerts |
| `person_timeline` | Unified timeline of meetings, utterances, and screens mentioning a person |
| `semantic_search` | Cross-language English/Hebrew meaning search over recent screens, transcripts, and briefs |

Every MCP tool has an equivalent CLI subcommand returning the same structured JSON payload with `--json` (see [docs/MCP_CONTRACT.md](docs/MCP_CONTRACT.md)).

</details>

---

## Privacy & Threat Model

Recalld is designed around verifiable, structural privacy boundaries rather than marketing promises:

| Property | How Recalld Enforces It |
| :--- | :--- |
| **No first-party network code** | Recalld's own Swift code uses no networking APIs (enforced in source by [`scripts/check-no-network.sh`](scripts/check-no-network.sh) and in object files by [`scripts/verify-bundle.sh`](scripts/verify-bundle.sh)), and the CLI/MCP helper binary links zero networking symbols and is verified under `sandbox-exec` with IP networking denied. The app binary links third-party libraries that contain networking symbols: WhisperKit is configured with downloads disabled, and ONNX Runtime telemetry is disabled before initialization and regression-tested (`OrtRuntimeTests`). |
| **Out-of-process model downloads** | Optional local speech & Hebrew OCR weights (~3.4 GB) are downloaded only when you explicitly run `./scripts/fetch-models.sh` or click **Install** in Setup/Settings. |
| **Explicit capture consent & audio scope** | Capture starts **off** by default and begins only after you click **Start Capture** (your choice then persists across relaunches). While capture is active, system audio is recorded via Core Audio Process Taps alongside screen capture; microphone capture records only during detected calls or manual recording. Bundle-ID exclusions apply to both visual and system-audio capture; window-title regex exclusions apply to visual capture only. |
| **Private browsing & verbatim capture** | Private/incognito browser windows (Dia, Chrome, Safari, Arc, Brave, Edge, Firefox, Comet, and more) are skipped automatically by default using window titles and native Accessibility chrome (configurable in **Settings › Exclusions**). Outside excluded apps/windows, Recalld captures verbatim and does **not** claim to auto-detect or redact passwords or Secure Input fields. |
| **Local storage hygiene** | Archive lives inside a `.noindex/` folder (`0700`/`0600`), marked excluded from Time Machine (`isExcludedFromBackup`) and Spotlight (`mdfind`), relying on macOS FileVault (checked by `recalld doctor`). |
| **Audited, untrusted MCP framing** | Every MCP tool-call result sets `"untrusted_evidence": true` to guard agents against indirect prompt injection from captured screens, and logs metadata to `audit.db` (raw query logging is opt-in). |

See [SECURITY.md](SECURITY.md) for vulnerability reporting and full security details.

---

## Architecture

```mermaid
flowchart LR
  subgraph App["Recalld.app (Single Writer · Local Only)"]
    SC["SCStream + Call Windows"] --> HEVC["Hardware HEVC GOP-30<br/>.mov + thumbs.db"]
    CA["Core Audio Process Taps<br/>+ Meeting/Manual Mic"] --> AAC["Separate Mic / System<br/>AAC Tracks"]
    SC --> EXT["AX-lite + Vision OCR<br/>+ Rivok ONNX Hebrew OCR"]
    AAC --> ASR["Dual WhisperKit (ANE)<br/>ivrit-ai HE + Turbo EN<br/>+ SpeakerKit Diarizer"]
    HUD["AppKit HUD (⌥⇧Space)<br/>Scrub · Live Text · Dual View<br/>Speaker Rename"]
  end

  subgraph Store["Local .noindex Archive (SQLite WAL · Schema v8)"]
    DB[("recalld.db<br/>FTS5 + Compact Trigram<br/>RCL1 Boxes + Vectors")]
    MEDIA[("media/<br/>HEVC · AAC · thumbs.db")]
  end

  HEVC --> MEDIA
  AAC --> MEDIA
  EXT --> DB
  ASR --> DB
  DB <--> HUD
  MEDIA --> HUD

  subgraph Helper["Read-Only External Consumer (Zero Network Symbols)"]
    MCP["Helpers/recalld (CLI &amp; stdio MCP)<br/>14 Tools · --since/--apps · audit.db"]
  end

  DB -->|SQLITE_OPEN_READONLY| MCP
  MEDIA --> MCP
```

---

## Build & Install From Source

### Requirements
- **Apple Silicon Mac (`arm64`)** running **macOS 27.0+**
- **Xcode 27.0+** (Swift 6.4+)
- `ffmpeg` & `ffprobe` (`brew install ffmpeg`) for media verification tests

### Build, Sign & Install `Recalld.app`

Persistent code signing preserves macOS Screen Recording, Accessibility, Calendar, and Audio permissions across rebuilds:

```bash
# 1. Bootstrap vendored arm64 ONNX Runtime (SHA-256 verified)
./scripts/setup-vendor.sh

# 2. One-time local signing identity in your login keychain
./scripts/dev-sign-setup.sh

# 3. Build, inside-out sign, verify, and install to /Applications
./scripts/bundle.sh --prod && ./scripts/verify-bundle.sh build/Recalld.app
ditto build/Recalld.app /Applications/Recalld.app
open /Applications/Recalld.app
```

*(Forks and custom builds can override `RECALLD_BUNDLE_ID` and `RECALLD_SIGN_IDENTITY`.)*

### Optional On-Device Models (Hebrew OCR + Dual WhisperKit + Diarization)

Recalld runs immediately with Apple Vision English OCR and AX-lite. To enable local Hebrew/Hebrish OCR, meeting transcription, and speaker diarization, click **Install** in Setup / Settings › Capture, or run:

```bash
./scripts/fetch-models.sh --prod
```

*(Omit `--prod` — or set `RECALLD_HOME` explicitly — when targeting the development archive `recalld-dev.noindex`.)*

With the supported Rivok pack, faster live OCR turns on automatically. Recalld prepares about 20 MB of local data on first use. An included neural reader checks Hebrew words for missing digits, so a label like `עד22` is easier to find. It runs on your Mac using the same filtered frame. No additional download is needed. Video indexing keeps using the original reader. [How it works](docs/PERFORMANCE.md#live-ocr)

<details>
<summary><strong>Model packs &amp; full local verification commands</strong> (click to expand)</summary>

| Pack | Engine | Role |
| :--- | :--- | :--- |
| `Rivok/paddleocr-hebrew` | ONNX Runtime (CPU) | Mixed Hebrew + English OCR with `RCL1` line boxes |
| `ivrit-ai/whisper-large-v3-turbo` (CoreML) | WhisperKit (ANE) | Hebrew &amp; Hebrish meeting transcription |
| `openai/whisper-large-v3-turbo` (CoreML) | WhisperKit (ANE) | Pure English meeting transcription &amp; LID routing |
| `argmaxinc/speakerkit-coreml` | SpeakerKit (ANE) | Offline speaker turns &amp; local voiceprint learning |

### Run Full CI & Formal Verification Locally

```bash
# Invariants, schema parity, strict repo-wide Swift format, normal/ASan/TSan tests,
# unsigned scratch bundle verification, and 14-tool black-box E2E suite
./scripts/ci-verify.sh

# Shell script lint
shellcheck scripts/*.sh

# TLA+ model checking (7 specs) + 5 Swift trace checks (requires Java 21 + tla2tools.jar)
./scripts/check-formal.sh
```

### Performance comparisons

See [Release benchmarks](docs/PERFORMANCE.md) for model setup, larger sweeps and the timing methodology.

```bash
RECALLD_HOME="$(mktemp -d)" RECALLD_PERF_BENCH=1 swift test -c release --filter PerformanceTests
```

### Replay & Diagnostics CLI Smoke Test

```bash
export RECALLD_HOME="$(mktemp -d)"
.build/debug/recalld-cli replay terminal-compiler-error --json
.build/debug/recalld-cli replay bilingual-meeting --json
.build/debug/recalld-cli search 'error[E0382]' --json
.build/debug/recalld-cli search 'שלום' --json
.build/debug/recalld-cli transcript --meeting 1 --json
.build/debug/recalld-cli bench search --docs 1000 --json
# Note: doctor exits nonzero on a scratch replay archive (no live heartbeat/models);
# check integrity.ok == true separately from overall healthy.
.build/debug/recalld-cli doctor --verify --json || true
```

</details>

---

## Documentation Map

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — End-to-end Pure Swift 6.4 system architecture, capture/media/extraction/search pipelines, and meeting transcription.
- [docs/MCP_CONTRACT.md](docs/MCP_CONTRACT.md) — Stateless MCP contract, all 14 read-only tools, response envelopes, budgets, and client configs.
- [docs/UX_AND_DX.md](docs/UX_AND_DX.md) — Native HUD UX spec, scrubbing & latency budgets, Live Text, and `recalld doctor`.
- [docs/DECISIONS.md](docs/DECISIONS.md) — Binding design decisions (`C1`–`C12`, `Δ1`–`Δ11`) and Apple Silicon hardware benchmarks.
- [docs/SCHEMA.sql](docs/SCHEMA.sql) — Reference SQLite schema snapshot (GRDB `DatabaseMigrator` in `Sources/RecalldCore/Schema.swift` is the executable source of truth).
- [docs/WAVE2.md](docs/WAVE2.md), [docs/WAVE3A.md](docs/WAVE3A.md), [docs/WAVE3B.md](docs/WAVE3B.md), [docs/PHASE2.md](docs/PHASE2.md) — Subsystem implementation guides and specifications.
- [specs/](specs/) — 7 TLA+ formal specifications (`MaintenanceJournal`, `MutationGenResurrection`, `CaptureCoordinatorLifecycle`, `ForgetPlanAuth`, `MeetingGraceAndIndexing`, `SearchPaginationSnapshot`, `HUDNavigationAndScrub`) + 5 Swift trace-validation specs.
- [CONTRIBUTING.md](CONTRIBUTING.md) &bull; [SECURITY.md](SECURITY.md) &bull; [CHANGELOG.md](CHANGELOG.md) &bull; [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) &bull; [AGENTS.md](AGENTS.md)

---

## License

Licensed under the **Apache License, Version 2.0**. See [LICENSE](LICENSE), [NOTICE](NOTICE), and [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) for details.
