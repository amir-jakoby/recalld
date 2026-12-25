# recalld — Live E2E on a Real Mac (`recalld-e2e`)

Layer 4 of [VERIFICATION.md](VERIFICATION.md). `recalld-e2e` starts the real bundled `build/Recalld.app` the way Finder does, drives its real menu bar item through the Accessibility API, and reports what a user would have seen. It links none of the app's modules, so what it expects never comes from the code it checks.

## Run It

```sh
./scripts/e2e-live.sh                 # L1, with the signed bundle when an identity exists
./scripts/e2e-live.sh --l1 --unsigned-ci
RECALLD_LIVE_E2E=1 ./scripts/e2e-live.sh --l2     # records the real screen and audio
RECALLD_LIVE_E2E=1 ./scripts/e2e-live.sh --all
```

The script builds everything, runs `scripts/verify-bundle.sh`, runs the driver and writes `build/e2e-report.json`. It exits non-zero when a check fails or when a test leaves a process or a folder behind. While it runs it holds the display awake with `caffeinate -d`, because a display that sleeps locks the screen.

Each test prints its result as soon as it ends, so a run that is stopped has still said what it found. The report file is removed before the run and written at the end: a file that is there belongs to this run.

To run the driver alone:

```sh
recalld-e2e --app build/Recalld.app --tier l1|l2|all [--json] [--report <file>] [--only <test>]
```

With `--json`, standard output is the report and nothing else. The table goes to standard error.

### What the machine needs

| Need | For | Without it |
|---|---|---|
| An unlocked screen that is awake | Every test that opens the menu | The test is skipped with the reason. If the screen locks while such a test runs, the test fails and the report adds `the desktop stayed usable until the test ended` |
| Accessibility for the app that runs `recalld-e2e` (the terminal) | Reading and pressing Recalld's interface | The test is skipped with the reason |
| Secure Input off | The real key presses in the HUD test | Only the key presses are skipped |
| `RECALLD_LIVE_E2E=1` | All of L2 | L2 is skipped |
| Screen Recording allowed for this exact `build/Recalld.app` | L2 screen and SIGKILL tests | The test **fails** and names the missing permission |
| System Audio Recording for the app that runs `recalld-e2e` | L2 audio tap | The test **fails**: macOS returns zeros, and the message says so |
| `ffmpeg`, `ffprobe` | L2 media checks | Those checks are skipped |

macOS ties a permission to the code signature. An unsigned build loses Screen Recording with every rebuild, so run L2 against a bundle signed by `scripts/dev-sign-setup.sh`.

L2 is never to be run by a coding agent (`AGENTS.md`: no live capture in automated runs). `RECALLD_LIVE_E2E` is the interlock.

### Optional settings

| Variable | Effect |
|---|---|
| `RECALLD_E2E_INDEXED_SCRATCH=<folder>` | Puts the Spotlight test's scratch archive in a folder Spotlight does index. Only then can the test prove isolation. See below. |
| `RECALLD_E2E_MODELS=<folder>` | A provisioned `models` folder. The L2 screen test links it into its scratch archive and then also expects Hebrew OCR. |

## Reading the Result

| Mark | Meaning |
|---|---|
| `PASS` | Every check ran and held. |
| `PASS*` | Every check that ran held, and at least one was skipped. The skipped checks are listed. |
| `SKIP` | Nothing could be checked. The reason is printed. |
| `FAIL` | A check failed, or the test stopped early. |
| `LEAK` | A process or a folder was left behind. The run fails. |

A test passes only on something it checked. A skip always names what was missing. Each test also records what it measured (`observations` in the JSON), for example the access modes `lsof` saw.

## L1 — Runs Anytime, No Screen or Audio Permission

| Test | What it does | The failure it exists for |
|---|---|---|
| `l1_app_launch_and_popover_live_update` | Launches the bundle on a fresh archive, presses the status item until the popover opens, waits for the sentence to leave `Checking the archive…` and for `Start Capture` to be enabled. Checks Setup's first page, the three model packs, and that Setup, Settings and the audit log open and close. | The popover frozen on `Checking the archive…`. Unit tests mounted the view directly and never saw it. |
| `l1_hotkey_collision_and_hud_focus` | Saves a shortcut that live `CopySymbolicHotKeys` lists as enabled and expects Recalld to replace it and say so. Takes `⌥⇧Space` exclusively and expects the next free fallback. Opens the HUD with `--hud-fixture demo` and expects the app in front to stay in front; then opens and closes it with real key presses. | `⌘⇧Space` going to Siri on macOS 27. Unit tests passed an empty list of system shortcuts. |
| `l1_live_mcp_ro_and_zero_network` | With the app running, speaks JSON-RPC to `Helpers/recalld mcp` over pipes: `initialize`, `tools/list`, four tool calls in English and Hebrew. Reads `lsof` for the helper and both processes, then `audit.db`. | A helper that writes to `recalld.db`, prints anything but JSON-RPC, opens a socket, or logs search text. |
| `l1_sandbox_zero_network_and_spotlight` | Runs the app's fixture replay and `doctor --json --verify` directly under `sandbox-exec` with all IP traffic denied. Looks for a marker file in Spotlight's index. Compares `doctor` with the index. | A code path that needs the internet, an archive in Spotlight, a `doctor` that misreports either. |

Details that are easy to get wrong:

- **Where the popover's controls are.** They are found by identifier in all of `AXExtrasMenuBar`, not under the item. On a crowded menu bar macOS puts the popover beside the item.
- **The accessibility tree has loops.** An application lists itself among its children. Every search visits a node once.
- **The settled sentence** is `Nothing is being recorded.` when this build may record the screen, and `Allow Screen Recording in Setup, then relaunch.` when it may not, which is the usual case for an unsigned bundle. Both are accepted. `Checking the archive…` after 20 seconds is the failure.
- **The expected shortcut is measured, not assumed.** Before launch the driver asks macOS which fallbacks are reserved and tries each one itself. If another app already holds `⌥⇧Space`, such as a Recalld you have open, that serves as the collision.
- **Key presses are guarded.** They are sent only on an unlocked screen with Secure Input off. `Esc` is sent only once the HUD is seen to have the keyboard.
- **"In front" is what `NSWorkspace` says, not `AXFrontmost`.** Measured on macOS 27.0: an app whose non-activating panel has the keyboard reports `AXFrontmost = true`, while the app in front and the menu bar stay as they were. A bare test panel does the same. The HUD test records Recalld's `AXFrontmost` and does not judge it. Before it shows the HUD it proves the measure: it starts a Recalld, activates it through the Accessibility API and requires `NSWorkspace` to name it as the app in front (`sees_recalld_in_front_when_activated`). If that is not seen, the three "stayed in front" checks are skipped, because they could not have failed.
- **No answer is not "nothing found".** Every child process has a time limit, 30 seconds unless stated, and is killed when it passes it. An `lsof` or `mdfind` that was killed, or that failed, is reported as a failure or a skip with that reason. It is never read as "no socket" or "not in the index".
- **Socket and sandbox checks prove themselves first.** The driver opens a UDP socket of its own and requires `lsof` to show it. It also requires the sandbox to refuse a UDP connect that works outside. Without those, an empty `lsof` or a clean exit would mean nothing.
- **`doctor` exits 1 on a scratch archive.** It reports `healthy: false` for an unsigned build with no models, by design. The test requires one clean JSON report, an exit status that matches `healthy`, and `integrity.ok`.

### What L1 does not do

- It never presses **Install** on the Models page. That would start a real download.
- It never presses **Copy Diagnostics**. That would replace your clipboard.
- It signals only processes it started itself. A Recalld you have open is left alone.
- It never reads or writes `~/Library/Application Support/recalld.noindex/`. Every test gets a new folder under `$TMPDIR` and removes it.
- The sandbox test shows the app works with IP traffic denied. It does not show that no code *tried*. The `lsof` check covers open sockets at one moment only.

### Spotlight, exactly

Measured on macOS 27.0 (26A428): `mdfind -onlyin <archive>.noindex "kMDItemFSName == '<file>'"` returns a file that the index does not hold. The same query without `-onlyin` returns nothing, `mdls` shows no `kMDItemDateAdded`, and the same scoped query on a plain folder beside it returns nothing. So a scoped name search is not evidence of indexing.

The test therefore asks the index itself, with unscoped queries by name and by content, and reports the scoped count as an observation only.

`$TMPDIR` is not indexed at all, so "not found" there says nothing about the `.noindex` suffix. The test writes the same marker into a plain folder beside the archive. Only when Spotlight indexes that one does the isolation check count; otherwise it is reported as skipped, and the test shows `PASS*`. To make it count:

```sh
RECALLD_E2E_INDEXED_SCRATCH="$HOME/Documents" ./scripts/e2e-live.sh --l1
```

The driver creates and removes one `recalld-e2e-<uuid>` folder there.

When `mdfind` gives no answer at all, the three Spotlight checks are skipped with that reason.

## L2 — `RECALLD_LIVE_E2E=1`

| Test | What it does | The failure it exists for |
|---|---|---|
| `l2_live_screen_capture_ocr_search` | Shows a window from a second process with `RECALLD_LIVE_<id>` and `שלום עולם`, starts capture from the menu, waits for frames and an HEVC `.mov`, then requires a `vision_ocr` match from `recalld search` and from MCP. Quits and decodes the movie with `ffprobe` and `ffmpeg -xerror -hwaccel videotoolbox`. | Capture that runs and saves nothing searchable, or a movie the hardware decoder rejects. |
| `l2_live_pid_audio_tap` | Plays a 440 Hz tone from a helper process, waits for `kAudioHardwarePropertyTranslatePIDToProcessObject`, taps that one process with `muteBehavior = .mutedWhenTapped`, and requires two seconds above -50 dBFS at 440 Hz, written as `.m4a` and read back by `ffprobe`. | macOS returning silent zeros for a tap without permission. |
| `l2_live_sigkill_mid_chunk_recovery` | Records until a movie has two complete `moof` fragments and the WAL is not empty, sends `SIGKILL`, runs `doctor --json` at once, relaunches, waits for the menu to settle, quits, then runs `doctor --json --verify` and decodes every movie. | A crash that corrupts the database, an FTS5 index or the open movie. |

The helper window belongs to another process because Recalld leaves its own windows out of capture. The helper player stays silent until the tap is reading, so the tone never reaches the speakers.

## What Has Been Run

- **L1** has run live on macOS 27.0 (26A428) against an unsigned bundle, with Accessibility granted to the terminal and Screen Recording not granted to the bundle. All four tests pass there. The popover then settles on `Permission Required`. The other settled state, `Paused`, with Screen Recording granted, has not been seen by this driver.
- **L2 has never been run.** It compiles and its rules are unit-tested. A coding agent may not start live capture. Expect to correct selectors and timings on the first real run.
- `RECALLD_E2E_INDEXED_SCRATCH` and `RECALLD_E2E_MODELS` have never been used, and `--helper-window` and `--helper-audio` have never been started. All four belong to paths only a person runs.

## Layout

| File | Holds |
|---|---|
| `Sources/RecalldE2E/RecalldE2E.swift` | Arguments, the helper modes, the report |
| `Suite.swift`, `Report.swift` | The runner and the pass, skip, fail rules |
| `AX.swift`, `AppSession.swift` | Accessibility tree, launch, teardown, the leak ledger |
| `HotKeys.swift`, `MCPClient.swift`, `Shell.swift` | Carbon and `CGEvent`, JSON-RPC over pipes, child processes |
| `L1Tests.swift`, `L2Tests.swift` | The tests |
| `Helpers.swift`, `AudioTap.swift` | The fixture window, the tone, the process tap |
| `Tests/RecalldE2ETests/` | The rules that decide a result, tested without a screen |

`Sources/RecalldE2E/` is scanned by `scripts/check-no-network.sh` and its objects by `scripts/verify-bundle.sh` like every other target.
