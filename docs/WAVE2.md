# Wave 2 integration

The app owns one writable `DatabaseStore` and one `CaptureCoordinator`. Use that same coordinator from the HUD and Settings. The CLI and MCP helper open the archive read-only. Their sole database writes are to the separate audit store.

## App lifecycle

| Action | Entry point | Effect |
| --- | --- | --- |
| Launch | `try await capture.prepare()` | Reconcile interrupted media, close stale meetings and gaps, warm Vision and write health every five seconds. Starts paused. |
| Start | `try await capture.start()` | Start the active display, system mix and input-use monitor. This is the live permission boundary. |
| Pause | `try await capture.pause()` | Stop sources, drain audio, seal media and clear the live ring. Health remains available. |
| Quit | `try await capture.stop()` | Finish pending work and remove this process's heartbeat. Await completion before terminating. |
| Mic | `try await capture.setManualMicrophone(true)` | Hold a meeting open. Turning the toggle off lets external input activity control the mic again. |
| Language | `try await capture.setMeetingLanguage(.auto)` | Set `.auto`, `.he` or `.en` for the current meeting and future meetings. Published transcripts stay unchanged. |
| OCR | `await capture.setBilingual(always: false, appBundles: [])` | Configure user-selected Hebrew app hints. Hebrew keyboard, AX text and title cues remain automatic. |

`await capture.status()` returns the power profile, pause reason, meeting ID, hardware encoder availability, idle signal, audio silence warning and a content-free error code. The app saves user choices in `settings.json` and applies them before `prepare()`. See [WAVE3B.md](WAVE3B.md).

Input idle is advisory. Thirty seconds without a new picture seals the movie. Sleep and lock stop capture immediately. On battery above 10% or serious thermal pressure the app keeps recording and defers new OCR and speech jobs. Disk space below 20 GiB triggers retention. Below 5 GiB, at battery levels of 10% or less, or on critical thermal pressure, the app pauses and records a gap.

## HUD media access

1. Read `capture.liveFrames.latest`, `.snapshot(id:)` or `.newestFirst` synchronously. Each snapshot contains an archive frame ID, metadata and immutable pixels. The ring holds 16 owned buffers and releases them on pause.
2. For older frames, use the JPEG associated with the preceding sync frame in `media/thumbs.db`. Its key is the sync frame's **archive ID**. Resolve the sync frame by matching `media_chunk_id` and `frame_index = preceding_sync_idx`.
3. Keep a single `HEVCDecoder` per scrubber. Pass `SyncPoint(index:ptsNS:)` from the sync row to `image(file:frameIndex:resolution:precedingSync:)`. A window switch can insert a keyframe anywhere. Up to 60 quarter-resolution previews share 96 MiB with one exact foreground frame. Cancel stale `prefetchGOP` requests when direction or chunk changes.
4. Request `.full` on settle. The default 100 ms deadline starts at the last navigation input. Speculative prefetch cannot replace the exact foreground image. Use `MediaArchiveReader` for stills and exact-PTS screenshots. Use `SearchService.callAsync` with that reader for scoped CLI or MCP requests. Open chunks return `MEDIA_PENDING` through the helper. A lost tail keeps previously published text.
5. Convert `RCL1` boxes to the displayed upright image rectangle. Both OCR engines store normalized top-left coordinates. Ranges index UTF-8 bytes in logical Unicode order.

Movies use hardware HEVC, quality 0.5, a 30-frame closed GOP, a 60-second keyframe limit, 10-second fragment intervals and a 15-minute maximum chunk. The writer records the actual encoder sync flag. If hardware fails, the writer tries HEIC, then PNG if the host cannot encode HEIC. Both use the existing still kind. The file extension and codec distinguish them.

## Local inference

The build requires `Vendor/onnxruntime.xcframework`. Run `./scripts/setup-vendor.sh` to stage the pinned arm64 archive if needed. Its dylib is copied into `Contents/Frameworks`. Both executables call `MediaRuntime.prepare()` during startup. `OrtRuntime` forces `ORT_DISABLE_TELEMETRY=1` before any environment creation, then calls `DisableTelemetryEvents`. Keep both safeguards in every new executable.

`./scripts/fetch-models.sh` provisions the following directories under `$RECALLD_HOME/models` outside the app. The test suite requires none of these downloads. [WAVE3B.md](WAVE3B.md#model-packs) describes the three packs, the options and the installer in the app.

| Directory | Use |
| --- | --- |
| `rivok-paddleocr-hebrew` | CPU ONNX word detector, charset, INT8 CTC and NRTR. The FP32 CTC and the line detector are not installed. Only the reference comparisons use them, from the Phase 0 fixtures. |
| `whisper/openai_whisper-large-v3-v20240930` | Acoustic language ID and English transcription |
| `whisper/tokenizer-openai-whisper-large-v3` | Required stock tokenizer files |
| `whisper/ivrit-ai-whisper-large-v3-turbo-coreml` | Hebrew and mixed speech, including its own tokenizer |

WhisperKit 1.2.0 receives explicit model and tokenizer folders with downloads off. The tokenizer override only parses local files. A missing or invalid tokenizer leaves audio pending. Separate 32 kbps AAC tracks are anchored to monotonic time. Each VAD window is independent and retains its original offset. Short tails are zero-padded for inference. Each DTW record is four little-endian UInt32 fields giving UTF-8 start, UTF-8 length, start ms and end ms relative to the transcript chunk. Add `audio_offset_ms` to seek within the audio file.

GRDB migration v2 persists the capture-time Hebrew hint and ASR work state. Vision results remain searchable while the Hebrew models are missing. A later pass fills in the Hebrew observation without republishing Vision. Speech and OCR queues resume newest first. Regenerate [SCHEMA.sql](SCHEMA.sql) with `./scripts/schema.sh`.

## Verification

Use the [scratch workflow](../README.md#build-and-replay-wave-2). The replay tests inject synthetic frames, permissions, device events, clocks, speech and OCR. They never start live capture. Additional model comparisons use the local Phase 0 fixture layout.

```bash
export RECALLD_HOME="$(mktemp -d)"
export RECALLD_PHASE0_FIXTURES=/tmp/recalld-phase0
swift test --filter 'localRivok|localWhisperTokenizers'
RECALLD_TEST_COREML=1 swift test --filter localWhisperSpeech
```

The second command needs functional Core ML and IOSurface services. The regular suite always tests CoreText-to-RCL1 geometry, compressed sample readback, truncation recovery, still fallback, screenshot limits and audio timing. When native services are unavailable, synthetic compressed sample comparisons validate the GOP prefix and PCM files exercise the audio writer. Native Vision recognition requires IOSurface. Run the same suite on an unrestricted Apple Silicon host for the hardware paths.

The remaining interactive checks need a signed app and user authorization. Check permission persistence, app and window exclusions, active display changes, lock and wake, route changes and silence warnings. Measure HUD latency on the target display. A passing headless replay does not establish those device results. A synthetic archive normally reports degraded health because it lacks a live heartbeat and provisioned models. Unavailable system probes appear as `null`.
