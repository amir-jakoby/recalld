# Changelog

All notable changes to `recalld` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.18] - 2027-01-02

### Fixed

- Live Hebrew OCR can now recover missing digits at the end of a word, including repeated digits. For example, searching for `עד22` can find a screen where the first pass read only `עד2`.
- The new on-device neural reader runs automatically with the supported Rivok Hebrew pack. It uses the same privacy-filtered image. No additional download or capture permission is needed. Existing recordings and video indexing stay unchanged.

## [0.1.17] - 2027-01-01

### Added

- **● REC** appears in the menu bar once Recalld starts saving call audio. A warning lets you know if one audio source drops out.
- Open a finished Zoom meeting to see who was in the call and where Zoom highlighted someone during the transcript. Select a numbered speaker to review a segment. Preview names stay local and leave the transcript and voice profiles unchanged.

### Fixed

- The meeting list and player count people seen in the call and include you once. Calendar invitations no longer inflate the count.
- Recalld ignores inactive speaker labels and Zoom controls when looking for a speaker name. If one numbered label covers several people, you can review individual segments.
- Call detection and screen recording recover more reliably when you switch displays or disconnect a dock. Recalld finishes saving the previous video and stops a screen recovery gap at the first usable display frame.

### Changed

- Live OCR processes new words faster by reading independent rows of the recognition model together. Verified identical frames can reuse both English and Hebrew results. Workers reading overlapping frames can share identical word recognition work, including during video indexing. Changed screens still get a full read.

## [0.1.16] - 2027-01-01

### Fixed

- Fixed a cause of gaps in browser history when the Mac is idle. Recalld checks the foreground browser window directly. If page text or a URL is slow to load, a verified frame can still be saved and searched with OCR. Recalld continues to skip private windows and frames it cannot verify while Accessibility is enabled.
- Changing which windows are excluded no longer requires restarting screen capture on an unchanged display. Recalld discards frames that precede confirmation of the new filter.

### Changed

- Live OCR can reuse verified results from recent frames. Video indexing keeps its existing reader.
- Search indexing uses less temporary memory and does less work per embedding while preserving the existing search vectors.

## [0.1.15] - 2026-12-31

### Fixed

- Reduced CPU use in Apple’s `replayd` service when Recalld excludes windows from screen recordings. Private browsing, app and window exclusions stay in effect.
- Fixed a case where the search indexer could keep processing the same screen text and delay indexing newer text.

### Changed

- Live OCR now shares work when overlapping frames contain identical text crops. Video indexing keeps its existing reader.
- Background search indexing uses less CPU while your Mac is plugged in and idle. Large backlogs may take longer to finish.

## [0.1.14] - 2026-12-31

### Added

- Export a selected time range as a local MP4. Shift-drag the timeline or a meeting waveform, then use **Export Selected Clip…**. Meeting clips default to the call window with available audio and an optional timestamped transcript. Choose **Desktop** explicitly to include other apps. Work sessions export silently. Review any gaps before saving.

### Changed

- Faster live Hebrew and mixed-language OCR turns on automatically with the supported Rivok pack. Recalld prepares the reader on your Mac, reuses it across launches and falls back to the original reader if needed. Video indexing still uses the original reader.

## [0.1.13] - 2026-12-31

### Added

- Opt into `--speaker-review` in the bundled recap example to see names and timestamps in a private recap. Repeated, consistent Zoom highlights can suggest a speaker. Mixed or incomplete evidence stays separate from action owners and voice profiles.

### Changed

- `recalld speaker-cues` now checks samples across the whole call first and reports how much of the scan finished. A slow nameplate read no longer holds up the scan past its OCR deadline.
- Release checks now verify the signed tag and GitHub identity before Apple signing and again before publication.

## [0.1.12] - 2026-12-30

### Added

- Shift-drag the timeline to select a section. Use the trash icon or right-click and choose **Delete Screens in Selection…** to review the times and frame count. This permanently removes screen recordings, watched windows, thumbnails and indexed screen text across all apps. Meetings, call windows and existing backups stay intact.
- Highlight text in a screenshot, companion window or text pane and right-click **Find Everywhere** to look for it across screens and meetings.

### Fixed

- Small print recognized when you zoom in or open **Select text** stays searchable after reopening Recalld. The app reuses those readings without scanning your archive again.
- Source and language filters now apply to Meaning and `@person` searches, including Words fallback.

## [0.1.11] - 2026-12-30

Selecting small text in a recorded screen is easier, especially on wide displays.

### Fixed

- Drag directly over words in a dense terminal row without grabbing the shorter line above it. Selection follows the positions of the words on screen and survives a sharper redraw of the same frame.
- Zoom in or open **Select text** on a paused, high-resolution frame to recover small print missed by the index. Recalld reads overlapping regions on device and keeps the extra text in memory.
- The text pane accepts the first drag. `⌘C` follows your selection across the image, the second window and the text pane. `⌘A` in the pane selects its text.

Upgrading from 0.1.9 also brings the [meeting links and speaker corrections in 0.1.10](https://github.com/amir-jakoby/recalld/releases/tag/v0.1.10).

## [0.1.10] - 2026-12-29

Open a meeting link at the moment you wanted, then check who was speaking before you change a name.

### Fixed

- Recent results no longer replace the meeting you opened. The latest link wins, even when you open two links in quick succession. Playback stays paused.
- Keep the exact timestamp when speakers overlap. A link can specify both a time and a transcript segment. If your chat app blocks the link, paste it into Recalld search and press Return.
- Repeated Zoom highlights during one turn now count once. When the highlighted person changes within a turn, Recalld flags the handoff and withholds a name.

### Added

- Click a speaker label to listen to the selected segment, correct just that turn or rename the entire label. You can keep a correction within the meeting by disabling voice learning.
- Review suggestions alongside people seen in the call, invitees and saved voices. The new `recalld speaker-cues` command lets a local companion check Zoom evidence against a specific transcript revision.

## [0.1.9] - 2026-12-28

Recalld can tell your agent when a meeting starts, ends, or has a transcript ready. No transcript text appears in the event feed.

### Added

- Follow meetings locally with `recalld watch`, resume from a checkpoint with `recalld events`, or use the new `list_meeting_events` MCP tool.
- Jump to a transcript moment or a frame from a local link. Pin transcript reads to one revision, even across pages.
- Both downloads include optional Python companions for meeting follow-ups. The Claude Code example creates a summary and action items. Slack delivery requires a separate opt-in and checks the DM receipt. Recalld itself stays offline. The optional example sends transcript text to your configured Claude provider.

### Fixed

- Improved English and Hebrew detection, speaker cleanup, and calendar matching for back-to-back calls. Brief locks and sleep can resume the same meeting.
- Reopen stale event readers at the last checkpoint. Preserve the stored revision during historical replay and save the first checkpoint before waiting.
- Fixed argument ordering and XML escaping for the example login agent. Replaying a meeting no longer marks live work complete.

## [0.1.7] - 2026-12-27

Improves MCP agent ergonomics, token efficiency, and bilingual semantic recall across large archives.

### Fixed
- **Scoped `coverage.gaps` on point and bounded MCP queries ([#11](https://github.com/amir-jakoby/recalld/pull/11)):** `get_screenshot`, `get_frame_context`, `get_recent_context`, `get_meeting_brief`, and `get_meeting_transcript(meeting_id)` now report only capture gaps that overlap the queried item or window instead of dumping up to 50 archive-wide historical gaps (~4 KB per call).
- **Accurate `activity_summary` totals ([#11](https://github.com/amir-jakoby/recalld/pull/11)):** Excludes transient macOS authentication and lock-overlay agents (`coreautha` / `com.apple.LocalAuthentication.UIAgent`, `SecurityAgent`, `loginwindow`, `ScreenSaver.Engine`, `UserNotificationCenter`) from default foreground activity totals while still honoring explicit `--apps` filters.
- **Cross-lingual `semantic_search` recall & deduplication ([#11](https://github.com/amir-jakoby/recalld/pull/11)):** Adds bounded full-archive FTS5 concept-expanded candidate retrieval (English ↔ Hebrew, including double-prefix Hebrew morphology like `והסוללה`), hybrid concept/lexical re-ranking that suppresses menu-bar hash collisions, match-centered excerpts, O(1) concept lookups, and per-segment frame deduplication.

## [0.1.6] - 2026-12-27

Makes scrubbing back through days, weeks, and months effortless with calendar-aligned ruler landmarks and an expanded multi-month zoom range.

### Added
- **Day, Week, and Month timeline markers ([#9](https://github.com/amir-jakoby/recalld/pull/9)):** Replaces anonymous `00:00` midnight ticks with true local-calendar landmarks (`Today`, `Yesterday`, `Fri 25`, `W52 · Sun 27`, `Dec 1`, `Jan '27`) prioritized cleanly (**Playhead > Month > Week > Day > clock ticks**) with zero label overlap and live adaptation when your Mac's timezone changes mid-flight.
- **Multi-month zoom range ([#9](https://github.com/amir-jakoby/recalld/pull/9)):** Expands timeline zoom-out from 4.5 days to 100 days (~3.3 months) and raises the time-range filter span cap to 90 days so `Last 7d`, `Last 30d`, and custom multi-week ranges fit cleanly on screen (`7d`, `3w`, `2.5mo`).

## [0.1.5] - 2026-12-27

Eliminates false **"Needs Attention — System audio is silent"** alerts when your Mac's speakers are muted or when browsers and chat apps keep an idle audio stream open.

### Fixed
- **Muted speakers & idle audio tabs ([#7](https://github.com/amir-jakoby/recalld/pull/7)):** `SilenceDetector` now remembers once real system audio has flowed in the session (persisting across tap park/resume and audio route changes) and checks whether macOS default output is muted (`kAudioDevicePropertyMute`) lazily at the 10 s threshold. Real System Audio Recording permission denials on an unmuted Mac still alert immediately.

## [0.1.4] - 2026-12-27

Cuts background energy consumption and memory footprint across both active desktop work and idle sessions without reducing capture fidelity or features. In live battery measurements on Apple Silicon, `replayd`-billed energy dropped **75%** (`4.0×`), interrupt wakeups dropped **89%** (`9.3×`), and median physical memory footprint dropped **32%**.

### Performance & Energy
- **Per-window blank-title meeting cache ([#6](https://github.com/amir-jakoby/recalld/pull/6)):** Stops blank background windows from forcing full off-screen `SCShareableContent` scans every 6 seconds, with 60 s reconciliation, automatic per-app fallback if a hidden meeting window is ever discovered, and deterministic matcher filtering for unsupported dedicated apps.
- **Selective NV12 two-plane locality bound ([#6](https://github.com/amir-jakoby/recalld/pull/6)):** Proves small localized screen edits (typing, caret blink, chat messages) are fuzzy duplicates directly on memory-backed `420v` Y/CbCr planes before paying for full-resolution RGB conversion, with color-matrix metadata guards, an exact `Uq` upper bound, and zero overhead during scrolling.
- **Verified PID-to-bundle cache & late termination check ([#6](https://github.com/amir-jakoby/recalld/pull/6)):** Caches process start-time-verified bundle identities for meeting discovery and checks `isTerminated` only on matching apps.
- **Closed-menu EventKit skip & shared disk capacity ([#6](https://github.com/amir-jakoby/recalld/pull/6)):** Stops polling EventKit every 5 s while the menu bar popover is closed, reuses `CaptureCoordinator`'s fresh capacity reading (`<= 5 s`), and switches meeting transitions to a dedicated external-call probe.
- **Warm Hebrew OCR worker pool ([#6](https://github.com/amir-jakoby/recalld/pull/6)):** Reuses an already-loaded Rivok ONNX worker for serial Hebrew frames instead of cold-loading duplicate ~106 MiB sessions, while spilling cleanly to parallel lanes on backlog overlap.
- **Energy telemetry & passive `v6` meter ([#6](https://github.com/amir-jakoby/recalld/pull/6)):** Adds bounded integer counters, independent `RECALLD_ENERGY_*` rollback switches, and `scripts/energy-meter.c` + `scripts/read-energy-meter.py` for `proc_pid_rusage` v6 measurement.

## [0.1.3] - 2026-12-26

Hardens private/incognito browsing protection to fail closed under load and eliminates future-looking ghost boxes on the HUD timeline.

### Security & Privacy
- **Fail-closed incognito & private browsing detection ([#5](https://github.com/amir-jakoby/recalld/pull/5)):** Uses batched `AXUIElementCopyMultipleAttributeValues`, a `< 1 ms` top-level `AXWindow` check, a `120 ms` browser AX budget, and a fail-closed gate with per-window privacy caching so Dia, Chrome, Safari, and other private windows never leak during slow page loads or tab switches. Visible background private windows are also masked out of `SCStream` via public AX window bounds.

### Fixed
- **HUD timeline bounds & quiet tails ([#5](https://github.com/amir-jakoby/recalld/pull/5)):** Clamps active segments, quiet tails, meeting spans, and time-picker jumps to `min(now, archive bounds)` so no ghost box appears past the playhead and quiet tails never bleed across `"Capture off"` gaps.

## [0.1.2] - 2026-12-26

Improves bilingual Hebrew + English ("Hebrish") OCR accuracy on dark-mode chat apps and mixed-script screens.

### Fixed
- **Configured Hebrew apps & mixed-script probing ([#4](https://github.com/amir-jakoby/recalld/pull/4)):** Wires configured Hebrew app bundles (including Slack, WhatsApp, Telegram, and Messages) through to `ArchiveIndexer`, keeps confirmed-Hebrew windows on full Rivok passes, preserves untouched parent Hebrew lines during ROI merges, and focuses fallback Hebrew probing on Vision-uncovered non-Latin crops (`maxSide = 1280`).

## [0.1.1] - 2026-12-26

Delivers major speedups across storage, search, HUD scrubbing, OCR throughput, and MCP queries alongside HUD time-range controls.

### Added
- **HUD time range & jump-to-time picker ([#1](https://github.com/amir-jakoby/recalld/pull/1)):** Narrow the timeline to preset or custom ranges (e.g. last 30 m, 1 h, today, custom calendar dates) and jump directly to an exact timestamp.

### Performance
- **100× performance autoresearch across core subsystems ([#3](https://github.com/amir-jakoby/recalld/pull/3)):** Accelerates retention pruning, HUD archive bounds, backlog health queries, OCR queue selection, and Hebrew CTC crop caching, with an additive `v7 → v8` SQLite migration.

### Fixed
- **Low-disk protection & meeting visibility ([#2](https://github.com/amir-jakoby/recalld/pull/2)):** Protects small archives under the low-disk guard, surfaces recent meetings in the HUD `All` rail, and isolates test scratch directories.

## [0.1.0] - 2026-12-25

Initial public release of `recalld` — a local-first macOS visual and audio memory engine in Pure Swift 6.4 for Apple Silicon (macOS 27+).

### Added
- **Local-first visual & audio capture:** Hardware HEVC `.mov` recording, background meeting window capture (`Zoom`, `Microsoft Teams`, `Slack`, `Google Meet`, `FaceTime`), Core Audio Process Taps + mic recording, and local-only `.noindex` storage with zero first-party network code.
- **Instant AppKit Recall HUD (`⌥⇧Space`):** 120 Hz trackpad scrubbing, cursor-anchored zoom (`1×–6×`), bidirectional English + Hebrew Live Text selection, and dual-window call view (`Both` / `My Screen` / `Call Window` + PiP).
- **3-tier bilingual extraction & transcription:** AX-lite, Apple Vision `.accurate`, local ONNX `Rivok/paddleocr-hebrew` (`RCL1` boxes), dual-checkpoint `WhisperKit` (`ivrit-ai` Hebrew + `whisper-large-v3-turbo` English), offline speaker diarization, and voiceprint learning.
- **13-tool read-only stdio MCP server & CLI:** `recalld` helper binary with `--since`/`--apps` scoping and separate `audit.db`.
- **Verification & licensing:** Deterministic replay harness, ASan/TSan CI, TLA+ formal models, SLSA release attestations, Apple Developer ID signing/notarization, and Apache-2.0 license.

[Unreleased]: https://github.com/amir-jakoby/recalld/compare/v0.1.18...HEAD
[0.1.18]: https://github.com/amir-jakoby/recalld/compare/v0.1.17...v0.1.18
[0.1.17]: https://github.com/amir-jakoby/recalld/compare/v0.1.16...v0.1.17
[0.1.16]: https://github.com/amir-jakoby/recalld/compare/v0.1.15...v0.1.16
[0.1.15]: https://github.com/amir-jakoby/recalld/compare/v0.1.14...v0.1.15
[0.1.14]: https://github.com/amir-jakoby/recalld/compare/v0.1.13...v0.1.14
[0.1.13]: https://github.com/amir-jakoby/recalld/compare/v0.1.12...v0.1.13
[0.1.12]: https://github.com/amir-jakoby/recalld/compare/v0.1.11...v0.1.12
[0.1.6]: https://github.com/amir-jakoby/recalld/compare/v0.1.5...v0.1.6
[0.1.5]: https://github.com/amir-jakoby/recalld/compare/v0.1.4...v0.1.5
[0.1.4]: https://github.com/amir-jakoby/recalld/compare/v0.1.3...v0.1.4
[0.1.3]: https://github.com/amir-jakoby/recalld/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/amir-jakoby/recalld/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/amir-jakoby/recalld/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/amir-jakoby/recalld/releases/tag/v0.1.0
