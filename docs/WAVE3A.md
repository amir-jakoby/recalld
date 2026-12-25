# Wave 3A: the Recall HUD

`⌥⇧Space` opens one borderless panel: search as you type, a frame viewer with `RCL1` line boxes, a timeline you scrub with the trackpad, and a meeting player whose transcript, audio and screenshots move together. The whole HUD is AppKit. SwiftUI stays in the menu bar and its windows. See [WAVE3B.md](WAVE3B.md) for setup, settings and the audit log.

## Try it without any permission

```bash
export RECALLD_HOME="$(mktemp -d)"
swift build
.build/debug/Recalld --hud-fixture demo
```

`--hud-fixture` needs `RECALLD_HOME`, opens no capture coordinator and asks for nothing. `demo` generates an invented bilingual morning that ends now: a compiler error and its fix, a Hebrish chat, a web page, a 66-second meeting with separate microphone and system tracks, and one stretch with capture paused. Any `RecalldTestKit` fixture name works too, for example `--hud-fixture bilingual-meeting`. The archive is filled only when it is empty, so a second launch on the same home reuses it. Try `error[E0382]`, `שלום` and `ה-deploy`.

Replay fixtures carry text but rarely pictures or sound. `HUDFixture` draws each frame from its text with CoreText and sends it through the same `HEVCChunkWriter` that live capture uses, so the scrubber reads real chunks, thumbnails and sync points. Audio chunks without a file get a soft tone per word. Transcripts without word timings get evenly spread ones.

## App wiring

`HUDLauncher` in `RecalldApp` owns the panel controller and the hot key. `RecalldApp.init` calls `HUDLauncher.shared.attach(store:menu:)` after `menu.configure(store)`. The menu opens the HUD too, and shows a banner when another app holds the shortcut.

The HUD needs two properties of `CaptureMenu`: `mode` is settable from outside, so the HUD's language switch and the menu show the same choice, and `capture` is readable, so the HUD uses the app's one coordinator.

## Files

| File | Role |
| --- | --- |
| `GlobalHotKey.swift` | Carbon `RegisterEventHotKey`, exclusive so that a conflict is reported. No permission. Unregisters on deinit and on quit. |
| `HUDPanelController.swift` | `HUDPanel`, built once and hidden on dismiss. Key routing, focus capture and restore. |
| `HUDViewModel.swift` | All HUD state and behavior. No view code. Every dependency can be replaced in tests. |
| `HUDArchive.swift` | `HUDDataSource` over the app's reader pool. Search goes through `SearchService`. |
| `ScrubEngine.swift` | Picks what to draw for a moment: live ring, cached preview, dimmed stand-in, exact frame. |
| `HistoricalFrameView.swift` | Layer-backed frame surface, aspect-fit math and `RCL1` box projection and hit testing. |
| `TimelineScrubView.swift` | Virtualized strip driven by `NSWindow.displayLink`. `TimelineLayout` is the pure math. |
| `MeetingPlaybackController.swift` | One master clock over separate audio files. Word-timing blob decoding. |
| `MeetingPlayerView.swift` | Transport, track lanes, language switch and the bidirectional transcript. |
| `SpeechEnvelope.swift` | The shape of the two track lanes, computed from word timings. |
| `HUDContentView.swift` | Field, chips, result list, header, footer and the `⌘K` list. Manual layout. |
| `QueryMatcher.swift` | Literal match ranges for highlights, and `CopyResolver`. |
| `HUDFixture.swift` | Fixture installer and the generated demo archive. |
| `HUDTheme.swift` | Every color, radius and font, each with a dark, a light and an Increase Contrast value. App categories. |
| `HUDSurfaces.swift` | `SurfaceView`, a card with its rim, and `GlassCard`, glass that turns solid on request. |
| `HUDModels.swift`, `HUDControls.swift` | Value types and small controls. |

## Keys

| Key | Action |
| --- | --- |
| `⌥⇧Space` | Show or hide the HUD. Settings can change it |
| typing | Search. Substring by default |
| `Tab` | Switch between Substring and Words |
| `⌘1` `⌘2` `⌘3` | All, Screen, Meetings |
| `⌘L` | Cycle language: All, HE, EN |
| `↑` `↓` | Previous or next result |
| `←` `→` | Previous or next captured frame. While a query is being typed they move the caret, until `↑` `↓` or the timeline is used |
| `⌘C` | Copy the clicked line, else the line with the match, else the frame's text. A selection in the search field wins |
| `⌘↩` | Reopen the captured URL or file |
| `↩` or `⌘K` | Actions: Copy AX Text, Copy OCR Text, Copy Frame Image, Open URL or File, Jump to Surrounding Timeline |
| `Space` | Play or pause the open meeting, once the viewer has the keys. In the field it types a space |
| `Esc` | Close the action list, else hide the HUD and return focus to the previous app |

Scroll or drag the timeline to scrub. Pinch to zoom from seconds to days. Click to jump. Click a line box to copy that line. Double-click the frame to copy all of its text. Click a transcript word to seek the audio and show the frame that was on screen at that instant. `⌘C` reads the key from what the layout types with `⌘` held, so it works on a Hebrew layout.

## Look

The HUD follows the system between its dark and its light look. It has two layers. Liquid Glass is only the chassis, the `⌘K` palette and the skim card. Everything you read sits on a near-opaque card above it, so a bright wallpaper never costs legibility. The menu and the windows of [WAVE3B.md](WAVE3B.md) use the same tokens through `SurfaceKit.swift`.

- **One accent.** Cobalt marks focus, selection and the playhead. Amber marks a query match. The dot of a result and its block on the strip share a color per kind of app: developer tools, browsers, conversations, documents, everything else.
- **Hovering the strip skims.** A thin line and a card with the time, app, title and picture follow the pointer. The playhead, the open frame and every request in flight stay as they are until a click, a drag or a scroll. When only an earlier keyframe of the same window is cached, the picture is dimmed. A picture of another window is never shown.
- **Track lanes show speech, not loudness.** Their height comes from the word timings. No audio file is opened to draw them.
- **A result snippet starts near its match.** When the match is far into a line, the text begins about twelve characters before it.

## Rules the HUD keeps

- **One generation counter.** Every keystroke, selection and scrub tick takes a new number. A search answer older than the newest keystroke is dropped. A search answer older than the newest navigation fills the list and leaves the viewer alone. A decode or window read older than the newest frame request is dropped.
- **Never an approximate frame as exact.** Order of preference: live ring pixels, a cached preview of the frame itself, the preceding sync frame's thumbnail drawn dimmed with "Seeking exact frame…", then the quarter-resolution and full decodes. Line boxes are drawn only over the frame they belong to.
- **Nothing of a moment that is not the selection.** While the selected moment is still loading, the text, link and picture of the previous one cannot be copied or reopened. After 60 ms the previous picture is dimmed as well.
- **A recorded capture gap shows nothing.** The last frame before a pause was not on screen during the pause, so the viewer says "Capture was off" and the reason. The strip hatches the gap.
- **Copy prefers verbatim text.** AX text of the frame, then `paddleocr_he`, then `vision_ocr`. A clicked OCR line is replaced by the AX line with the same letters and digits when that choice is unambiguous. Every copy uses `.currentHostOnly`.
- **Captured metadata is untrusted.** Only `http`, `https` and `file` targets open. Executables and shell scripts are revealed in Finder, never launched.
- **Accessibility settings apply at once, also while the HUD is open.** Reduce Motion removes the glide. Reduce Transparency and Increase Contrast swap the glass for solid cards. Increase Contrast also strengthens text, borders and fills. The colors read that setting directly, because `NSAppearance(named:)` returns plain Aqua for the high-contrast names.

## Tests

`swift test --filter RecalldUITests` runs in about three seconds with no window on screen, no permission prompt, no live capture and no write to the general pasteboard. Copies go to a uniquely named pasteboard that each test releases. Model tests use fakes that hold a search, a window read or a decode until the test releases it, which makes arrival order a test input. Fixture tests run the real chunk writer, archive reads and decoder.

`RECALLD_HUD_SNAPSHOT=/some/dir swift test --filter SnapshotTests` renders the HUD over the demo archive into PNG files without ordering the panel front. It is off by default. Use it to review layout changes. Dark files have the plain name, light ones end in `-light`, and `1-recent-solid` shows Increase Contrast with Reduce Transparency. Glass needs the window server, so in these files it is a flat fill.

`CraftTests` checks the visual rules that need no screen: text contrast in all four appearances, the solid fallback, the skimmer, highlights, lanes and snippets.

## Left for later

- The latency gates in [UX_AND_DX.md](UX_AND_DX.md) §1.5 need a measurement on the target display. `HUDPanelController.lastShowMS` and `TimelineScrubView.worstTickMS` record the two main-thread numbers.
- The VisionKit Live Text layer of §1.4 is Phase 2. Stored `RCL1` boxes stay authoritative for highlights.
- A changed meeting language applies to new speech. Published transcript chunks keep their text, as in Wave 2.
