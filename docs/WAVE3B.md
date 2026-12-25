# Wave 3B: settings, setup, menu health and backup

The menu bar item opens a popover with capture controls, live numbers and one health state. From there you reach Settings, Setup and the MCP audit log. Every choice survives a relaunch. All of it is SwiftUI in AppKit windows. The HUD stays as [WAVE3A.md](WAVE3A.md) describes it.

## Settings

`SettingsStore` keeps one file, `$RECALLD_HOME/settings.json`, mode 0600, replaced atomically. Nothing goes to `UserDefaults`, so the dev and prod archives never share a choice. An unreadable field falls back to its default and leaves the others alone. A file that is not JSON is kept as `settings.json.unreadable`.

| Key | Default | Takes effect |
| --- | --- | --- |
| `hotKey` | `⌥⇧Space` | At once. A refused combination keeps the working one and says why. |
| `mediaBudgetGB` | 40 (10, 20, 40, 80) | Written to `retention_policies`. The next retention pass uses it. |
| `meetingLanguage` | `auto` | Through `capture.setMeetingLanguage`. The menu, the HUD and Settings show the same choice. |
| `alwaysBilingualOCR`, `hebrewAppBundles` | off; WhatsApp, Telegram, Slack | Through `capture.setBilingual`. |
| `auditLogRawQueries`, `auditRetentionDays` | off, 30 | On the next MCP call, also in helpers that are already running. |
| `launchAtLogin` | off | `SMAppService.mainApp`. Read-only in an unsigned build or when `RECALLD_HOME` is set. |
| `backupDestinationPath` | none | On "Back Up Text Archive Now". |

`lastBackupAtMS`, `lastBackupEncrypted`, `onboardingDismissed` and `onboardingStep` are records, not choices.

**The media budget cannot shrink by accident.** A smaller budget deletes recordings, so Settings asks first when the archive is already larger. When the file is missing or damaged, the store adopts the budget already in the database instead of the default.

**Exclusions** are rows in `capture_exclusions`, edited in Settings. The list starts empty and Recalld adds nothing to it.

## Hotkey conflicts

`GlobalHotKey` registers with `kEventHotKeyExclusive`. Without that option macOS accepts a combination another app holds and reports no error. With it, a second *exclusive* registration fails with `eventHotKeyExistsErr`. An app that registered the same combination without the option stays invisible.

macOS lists its own shortcuts in `CopySymbolicHotKeys`. Settings shows a note when the chosen combination is on that list. It is a note and not an error, because an entry there does not prove that macOS acts on the keys first.

## Menu bar item

`StatusBarController` owns an `NSStatusItem` and a transient `NSPopover`. Both follow the published values of `CaptureMenu`, `HUDLauncher` and `HotKeyController`, so an open popover changes in place. The popover becomes key without activating Recalld, and the app in front stays in front.

Every control has a fixed accessibility identifier: `recalld.status-item`, `recalld.menu.*`, `recalld.setup.*` and `recalld.models.*`. Two rules for a test that drives the live app, both measured on macOS 27.0:

- **Search the whole menu bar** (`AXExtrasMenuBar`) for popover controls. The popover is a child of the item, or its neighbor when a crowded menu bar has no room for the item.
- **Press until the popover opens.** A press in the first second after launch sometimes opens nothing.

## Setup

Setup opens on the first launch and from the menu. Closing it once stops it from opening by itself. It never opens by itself in fixture mode. Banners in the menu open it at the step that helps.

It shows one step at a time: Welcome, Screen Recording, Accessibility, System Audio, Microphone, Models, Ready. The step is kept as `onboardingStep` in `settings.json`, so Setup continues there after a relaunch. If that permission has been granted by then, it continues at the next step.

- **Welcome.** What Recalld keeps and what it never does, FileVault status from `fdesetup status`, and the demo. The demo builds the invented bilingual archive in `$RECALLD_HOME/demo.noindex` and opens it in a second HUD panel. The hotkey keeps opening real history. Quitting removes the demo.
- **Permissions.** One main button asks macOS and opens the matching pane of System Settings, with Setup moved beside it. Setup reads the state every 0.5 s, shows a checkmark when macOS says yes, and moves on. Reading a state never prompts. Every step except Screen Recording can be skipped.
- **Screen Recording** needs a new process, so its button becomes "Relaunch & Continue", which keeps the same `RECALLD_HOME`.
- **System Audio** has no silent status check in macOS. The button runs an audio tap for one second and discards what it hears, because only that makes macOS ask. After that the button reads "Continue".
- **Bare binary.** When Recalld runs outside an app bundle, macOS gives its permissions to the terminal that started it. Setup says so and offers the two commands that build the signed app.

## Model packs

Setup and Settings › Capture show the same list. Nothing is downloaded before a click on Install.

| Pack | `--only` | Size | Folders under `models/` |
| --- | --- | --- | --- |
| Hebrew & Mixed Screen Text | `rivok` | 124 MB | `rivok-paddleocr-hebrew` |
| Hebrew & Mixed Meeting Speech | `hebrew_speech` | 1.6 GB | `whisper/ivrit-ai-whisper-large-v3-turbo-coreml` |
| English Speech & Auto-Detect | `english_speech` | 1.6 GB | `whisper/openai_whisper-large-v3-v20240930`, `whisper/tokenizer-openai-whisper-large-v3` |

Transcripts need both speech packs, because the English one also detects the language.

**Recalld opens no connections.** `ModelInstaller` starts `fetch-models.sh` as a separate process, one pack at a time, and reads one JSON event per line from it. Cancel ends the script and its `curl` processes. So does quitting. A finished pack wakes the indexer, which then reads the pictures and audio that were waiting.

The script uses `curl`, `shasum` and `awk` from macOS. It fetches pinned revisions and checks each file against the hash that revision lists. A file is a `.tmp` until it passes, then it is renamed. A stopped download continues from its `.tmp`. The installer refuses to start unless the remaining bytes plus 1 GB are free.

```bash
RECALLD_HOME=/path/to/archive ./scripts/fetch-models.sh --only rivok --json-progress
```

`FORCE=1` downloads files again. `HF_ENDPOINT` names a mirror, which can be a `file://` folder. The tests use that to run the real script without a network.

## Menu health

The first match wins.

| State | When |
| --- | --- |
| Needs Attention | The archive could not be opened |
| Paused | The archive is still being checked |
| Storage Tight | Capture paused below 5 GiB free |
| Permission Required | Screen Recording is not granted |
| Paused | The user, a lock, sleep, heat or low battery |
| Needs Attention | A capture error, silent system audio, or no hardware encoder |
| Storage Tight | Less than 20 GiB free |
| Indexing Is Behind | 60 pictures or 4 audio files are waiting |
| Recording | None of the above |

Each state has its own SF Symbol and tone: emerald for Recording, amber for Paused, coral for a problem. The mark breathes only while recording, and not at all with Reduce Motion. Banners add silent audio, missing models, a hotkey conflict and low disk space. Missing models are a banner and not a fault, because screen capture and English OCR work without them. A build without the production identifier shows "Dev" next to the icon.

"Copy Diagnostics" writes codes, counts and sizes. It holds no captured text, window title or path.

## Audit log

The window lists MCP calls from `audit.db`, newest first: client, tool, outcome and size. It opens the file read-only and does not create it. Query text appears only for calls made while query logging was on.

## Backup

`DatabaseBackupService` copies `recalld.db` and nothing else, with SQLite's online backup, while capture runs. Pictures, movies, audio, thumbnails and `audit.db` are not in it. There is no schedule. A backup runs when the button is pressed.

1. The folder must exist and lie outside the archive. A missing folder usually means an unplugged drive, so it is reported and never created.
2. The copy goes to a temporary file in that folder, mode 0600, and must pass `PRAGMA quick_check`.
3. Only then does it replace the previous `<archive>-backup.db`. A failure leaves the previous backup as it was.

**The backup file is not encrypted by Recalld.** It is as private as the volume it is on. Settings warns when `diskutil` reports a volume without encryption, and `recalld doctor` keeps `backup_warning` until a backup exists on a volume that is not known to be unencrypted. `last_backup_iso` holds the time of the last one. `URLResourceValues.volumeIsEncrypted` is not used: it returned false for a startup disk with FileVault on.

To restore, quit Recalld and copy the backup over `recalld.db` after removing `recalld.db-wal` and `recalld.db-shm`. Search and transcripts return. Frames whose media is gone have no picture.

## Files

| File | Role |
| --- | --- |
| `RecalldCore/ArchiveSettings.swift` | Exclusion rules, media budget, statistics, backlog, audit reads |
| `RecalldCore/DatabaseBackupService.swift` | The backup above |
| `RecalldCore/HelperSettings.swift` | The keys of `settings.json` the helper obeys |
| `RecalldCore/SystemProbe.swift` | Runs a system tool for at most 5 s. FileVault and volume encryption checks. Shared with `doctor` |
| `RecalldUI/SettingsStore.swift`, `SettingsView.swift` | The file and its window |
| `RecalldUI/HotKeyController.swift` | Applies, refuses and suspends the shortcut |
| `RecalldUI/OnboardingModel.swift`, `OnboardingView.swift` | The steps of Setup and their pages, the demo |
| `RecalldUI/PermissionInspector.swift` | Permission states, requests and System Settings panes |
| `RecalldUI/ModelInstaller.swift`, `ModelPackListView.swift` | The three packs, the process that installs them, and their list |
| `RecalldUI/MenuBarHealth.swift`, `AuditLogView.swift` | Health, popover, audit window |
| `RecalldUI/SurfaceKit.swift` | Cards, pills, keycaps and buttons shared by the menu and the windows |
| `RecalldApp/StatusBarController.swift` | The menu bar item and its popover |
| `RecalldApp/AppWindows.swift` | One window each for Setup, Settings and the audit log, with its opening size |

## Tests

`SettingsAndMenuTests`, `OnboardingTests` and `ModelInstallerTests` cover this page. Each test uses its own temporary archive, a private pasteboard, a fake hotkey registrar and fake permission states. They prompt for nothing and download nothing.

`RECALLD_HUD_SNAPSHOT=/some/dir swift test --filter SnapshotTests` also renders the menu, each Settings pane, the audit log and Setup, dark and light.

These need a signed app and a person: a live hotkey conflict, the permission buttons, relaunch after a Screen Recording grant, mouse clicks on the menu bar item, and the login item.
