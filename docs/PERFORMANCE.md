# Reproducing the Release comparisons

Run from the repository root with the macOS 27 SDK, Swift 6.4 and the vendored ONNX runtime. Use the normal test command for the small deterministic parity cases. The slower measurements require an explicit opt-in.

```sh
RECALLD_HOME="$(mktemp -d)" swift test
RECALLD_HOME="$(mktemp -d)" RECALLD_PERF_BENCH=1 swift test -c release --filter PerformanceTests
```

For the real Hebrew recognizer, first provision the pinned offline models in a separate scratch directory. Keep the variable exported for the Release command above. Without it the Rivok timing case is skipped. Other standard measurements still run. Cache correctness tests use synthetic predictions and always run.

```sh
model_home="$(mktemp -d)"
RECALLD_HOME="$model_home" ./scripts/fetch-models.sh --only rivok
export RECALLD_PERF_MODELS="$model_home/models"
```

## Measuring CPU during capture

Use passive process counters for a running recorder. macOS `sample` briefly suspends every thread while collecting stacks (see `man sample`). That includes real-time audio callbacks. Even a short profile can cause skipped audio cycles and gaps. Keep stack profiling and debugger stops confined to isolated synthetic workloads. A call can start during a measurement.

For an already running, verified process, set `pid` to its numeric process ID. The meter reads `proc_pid_rusage` once per second and writes only counters and process identity. Run it separately for Recalld and `replayd`.

```sh
meter_dir="$(mktemp -d)"
xcrun clang -std=c17 -O2 -Wall -Wextra -Werror scripts/energy-meter.c -o "$meter_dir/meter"
"$meter_dir/meter" "${pid:?Set pid to the verified process ID}" 60 1000 > "$meter_dir/counters.csv"
python3 scripts/read-energy-meter.py "$meter_dir/counters.csv" 60 1000 --pid "$pid"
```

Report call state, power source, display setup and indexing activity for each window. Separate process energy from whole-device battery draw. Exclude any interval that overlaps a suspending profiler from normal-use comparisons. Check audio gap timestamps separately from the recording indicator, which can remain on while individual packets are missed.

## Larger sweeps

Set `RECALLD_PERF_STRESS=1` alongside `RECALLD_PERF_BENCH=1` to add the archive-scale sweeps. Expect a longer run and several GiB of free memory. The same SwiftPM filter selects both sizes.

- OCR varies pending counts from zero to 500,000, with limits of 1, 12 and 180 in both GOP orders. Health compares 720 polls at each of 1×, 5× and 10× scale, with capture, completion, eligibility changes, pruning and rollback between pairs.
- Search adds 300,000 text observations and one million mixed vectors at five scope sizes, before and after SQLite statistics. Timeline motion compares 7,200 zoom and pan positions per density. Picker edits cover 500 preset, rolling, reversed and calendar ranges across three time zones including a DST change.
- HEVC compares 1,000 seeks, first every target in the fixture and then a seeded sequence. Each pair starts with fresh decoders so the measured hit is the just-decoded foreground frame. The separate warm scrubber comparison uses persistent decoders and includes the 100 ms debounce through the main actor's exact callback.

## Reading the output

Each `BENCH` row records paired wall-clock median, nearest-rank p95 and median process CPU time in nanoseconds. Rows with at least 100 observations also report nearest-rank p99. Run on an idle machine. The serialized suite alternates which variant runs first, discards three warm-ups per variant, and measures 21 pairs unless the row specifies a larger sample. Compare the same row across runs. Timings are observations, never test thresholds.

`SQLITE` rows give full-scan steps, sorts and VM steps on dedicated connections. `STORAGE` reports database bytes after checkpoint and WAL bytes after 24 committed synthetic insert-and-complete transactions. `RESOURCE` samples peak resident bytes, live allocator blocks and bytes, thermal state and low-power mode outside the timed regions. These resource snapshots cover both variants in one process. They do not isolate allocations per operation.

- Schema comparisons start with identically seeded v7 databases and migrate the candidate through the production migrator. SQL rewrites compare a frozen query with the production query on the same data. Mutation workloads roll back or reset their inputs between repetitions.
- The main archive has 135,000 synthetic frames at two-second intervals across 20 apps. Visits contain 90 frames or six for the dense timeline. The extended sweep also measures 450 frames per visit. For broad unrestricted pages, the time scan includes every tied visit at the page boundary. Scoped pages, deep offsets and ties exceeding the candidate limit use per-visit seeks. The queue starts with 90,000 pending frames. The 4,500-frame drain times selection and status changes, excluding model inference. Health checks add 36,000 audio segments.
- Text fixtures include 30,000 observations. Mention, recent context, scoped semantic and timeline comparisons check ordered rows including cutoffs and authorization. Separate tests cover pagination, ties, changes in clock direction, normalization, wildcard patterns, stale visit boundaries and mixed frame sources.
- Person search counts at most 513 trigram hits. Up to 60 hits fit the screen result limit. With 61 to 512 hits it checks the exact predicate, app scope and snapshot before choosing the newest 60. Tied timestamps that can change result order and denser matches use the original scan. Tests include hits that contain all trigrams in separate words and a tie spanning the last slot. The empty-results cases compare a missing Hebrew name and an archive with all error signatures removed. An empty screen shortlist skips the observation join. Meeting and speech events remain in the paginated timeline.
- Recent context measures 10 minutes, one hour and one day. Unrestricted reads use the time index to stop at 120 rows. With app restrictions SQLite can start from the permitted owners. The 300,000-row sweep includes active, inactive, infrequent and missing apps. Compare VM steps as well as elapsed time because a long index walk can report zero full-scan steps.
- The 40-visit MCP reply measurement includes encoding the disclosure, preparing the text fallback and converting structured content to SDK values. Disk I/O for the audit and the JSON-RPC transport are outside this measurement. Normal tests compare the audit length, serialized wire fields, image separation and the error envelope when the audit fails.
- The picker compares complete range summaries. The HUD layout test compares gap bands and label boundaries for up to 6,000 visits, 2,000 gaps and 500 meetings. The `paint-6000` and `meeting-labels-24` cases compare bitmap bytes for the narrow visit lane and cached English and Hebrew meeting titles. Title drawing uses the original AppKit layout and truncation. The view resolves fallback fonts once for plain Hebrew letters mixed with printable ASCII. Other scripts and combining marks retain automatic per-draw fallback. Display refresh and input-to-present latency require a real interactive session.
- Speaker attribution compares the full plan for a two-hour meeting with 1,440 turns, 4,800 hints and 720 transcript spans. Separate timings measure publication of unchanged and changed labels.
- Rivok reads 100 moving mixed Hebrew and English boxes with 0%, 50%, 90% or 98% byte-identical crops. Each scenario starts with an empty cache. Compare prediction bytes, confidence bits, fallback decisions, boxes, logical text and encoded RCL1. Detection and Vision are outside this interval. The separate `rivokRepeatedAndDenseParity` test checks the same output against uncached inference. Two copies of each of 50 inputs should require 50 inferences on the first pass and zero on the second. A 540-input pass should reuse all 512 retained results when those inputs move, leaving 28 to recompute. `rivokPeerParity` checks two workers loaded with the same recognizer. The second worker must reuse all 12 moved inputs, then run only the one that changes. Both workers must match the uncached predictions and geometry.
- HEVC compares preview followed by an immediate exact request. The smaller budget fits the quarter-size image only. The production 96 MiB budget fits both. Compare pixel bytes and the number of decoder submissions on settle. The immediate settle measurements exclude the HUD debounce. The warm HUD measurements include it. When VideoToolbox returns `-12911`, the test uses a local Homebrew FFmpeg binary to decode the same movie. Its wall time includes subprocess startup and its CPU time excludes the child. The application always uses its production decoder.

## Live OCR

The released app automatically accelerates word recognition for eligible live frames when the pinned Rivok pack is installed. On the first request it uses the packaged ONNX Runtime (ORT) to optimize the original INT8 graph, then rewrites it locally in Swift. No extra download, Python runtime or model installation step is required. The source weights stay unchanged. The app can reuse a verified 19.7 MB file named `.recalld-live-<digest>.onnx` alongside the source. A missing or damaged cache is rebuilt. If the directory is read-only, the graph stays in memory.

Only pixels from the live frame ring qualify, even in a batch that also contains decoded video. Manual drains, video catch-up and on-demand OCR use the stock reader. Prediction cache keys distinguish readers within one shared budget. Set `RECALLD_ENERGY_LIVE_CTC=0` at launch to use stock throughout.

The app checks the runtime version, original model and alphabet, the optimized graph body and the final graph digest before running new code. It checks cached graphs against the same final digest. The accelerated graph replaces 65 dense operations and ten convolutions with Accelerate kernels. The reference compiler checks that the sum of absolute products is below 2²⁴ for every output. Quantization stays in ORT. Scaling and bias addition use separate operations to preserve rounding. Detection, Vision, language hints, crop selection and decoding stay unchanged.

The live reader also runs 43 normalization operations across independent rows. Each SIMD lane visits a single row in order. It uses the same Welford updates, residual addition, epsilon, division and fused multiply-adds as the pinned arm64 runtime. Short tails use the same scalar recurrence. The reference compiler checks the node type, output count, scale, bias and attributes. A new graph digest keeps older compiled files separate.

Unsupported configurations use stock. A load or inference failure disables acceleration for that pipeline and retries the pass on stock. Cancellation stops the pass. Pausing releases the session. The last overlapping pass releases the scratch mappings.

### Verify a packaged app

Use a scratch model pack as above. The following command exercises both readers on synthetic crops without opening a database or starting capture. Run twice to check preparation and reuse.

```sh
export RECALLD_HOME="$(mktemp -d)"
pack=rivok-paddleocr-hebrew
mkdir -p "$RECALLD_HOME/models/$pack/server-svtrv2"
cp "$RECALLD_PERF_MODELS/$pack/charset_v2f.txt" "$RECALLD_HOME/models/$pack/"
cp "$RECALLD_PERF_MODELS/$pack/server-svtrv2/ctc.int8.onnx" "$RECALLD_HOME/models/$pack/server-svtrv2/"
/Applications/Recalld.app/Contents/MacOS/Recalld --bench live-ocr
```

A successful run reports 230,580 bit-identical scores across 15 widths, including warm-up. The two medians measure inference on one sweep of synthetic crops. They exclude session preparation, detection, screen capture and indexing. They do not measure whole-app CPU or battery use.

### Hebrew digit recovery

Recalld includes `hebrew-digits.f16` in every app bundle. Digit recovery runs by default on eligible live frames with the supported Rivok pack. The `live-ocr` probe reports `digit_reader` when acceleration is enabled and still measures raw word scores. Set `RECALLD_LIVE_DIGITS=0` at launch to disable recovery independently of CTC acceleration. Missing, damaged or unrecognized weights leave the existing prediction intact.

To exercise the bundled network without installing Rivok, run the following offline check. It uses a fixed synthetic crop and never opens the archive. A healthy bundle reports `digit_reader`, `recovered` and `preserved` as true. The test recovers a repeated digit and leaves a conflicting digit alone.

```sh
RECALLD_HOME="$(mktemp -d)" /Applications/Recalld.app/Contents/MacOS/Recalld --bench live-digits
```

The live reader keeps the word image whole. Splitting a Hebrew word from its number can duplicate a letter or lose an interior or repeated digit. A small network checks the visible glyphs after the accelerated reader finishes. It can insert missing ASCII digits in an attached numeric suffix only when every Hebrew letter agrees, every existing digit stays in order, and spacing and digit confidence pass. It leaves the raw CTC prediction in the shared cache. Video indexing, stock fallback, Vision, capture exclusions and stored history use their existing paths.

If a detector box cuts through ink, a six can resemble a five. The reader follows connected strokes to a clear border on the same filtered frame before classifying. It skips the repair if it reaches an unclosed screen edge, finds a disconnected mark along the extension, changes the number of glyph runs, or would have to infer most of an outer glyph. If the box ends between digits, nearby ink within half a digit height of the first digit can veto the repair. It never changes the recorded word box or requests another frame.

The reader checks for faint leading digits and punctuation, uneven digit heights and baselines, excessive spacing and joined shapes. It compares strokes along the same row so that slanted or narrow letters are less likely to hide a space. Inside a longer number, it can separate an unusually wide pair if no row connects the two shapes. A lone digit must beat its nearest alternative by at least 8 logit units. In a longer suffix the margin is 6 for 0, 1, 5 and 6, which resemble O, l, S and €, and 4 for other digits. These margins were calibrated on synthetic full and partial omissions. They apply even when the first pass found some of the digits. A failed check keeps the first prediction.

OCR can still miss punctuation, merge adjacent text or misread a number. Check the original frame before relying on an amount, date or identifier.

Each glyph contributes 96 grayscale samples, four shape features and four spacing features. The network takes 104 inputs, with a 128-unit ReLU hidden layer and 40 output classes. Its 18,600 parameters occupy 37,200 bytes in little-endian binary16. Inference uses Float and Accelerate.

The app never trains on captured data. The optional offline trainer renders 192,000 synthetic words with Core Text and uses the glyph positions as labels. It includes resized images, similar-looking letters and punctuation, plus 4,096 synthetic cursor examples. The trainer needs NumPy and MLX. Neither is needed to build or run the app.

To reproduce the weights on the reference system (Apple Silicon, macOS 27.0, NumPy 2.6.0, MLX 0.33.0), run the following from the repository root. System fonts and rasterization affect the result. Review any changed digest before using new weights.

```sh
export RECALLD_HOME="$(mktemp -d)"
python3 -B scripts/train-live-digits.py "$RECALLD_HOME/hebrew-digits.f16"
cmp assets/hebrew-digits.f16 "$RECALLD_HOME/hebrew-digits.f16"
RECALLD_HOME="$(mktemp -d)" swift test --filter LiveDigitReaderTests
```

Set `RECALLD_PERF_MODELS` to a test model directory to include the integration test for raw score preservation, peer reuse, live recovery, invalid graph fallback and archive isolation. Evaluate exact words, lost correct words, and search hits separately. Clipping, merged glyphs and detector misses can still prevent recovery. A gain on isolated generated words does not predict accuracy on a personal screen.

### Verify the graph independently

For development, build a reference file from the vendored ORT and scratch models. The opt-in tests compare the Swift output with this file and exercise 592,920 scores, concurrent loads, cache repair, fallback and reloads.

```sh
export RECALLD_HOME="$(mktemp -d)"
export RECALLD_LIVE_CTC_MODEL="$RECALLD_HOME/ctc.live.onnx"
python3 scripts/pack-live-ctc.py \
  "$RECALLD_PERF_MODELS/rivok-paddleocr-hebrew/server-svtrv2/ctc.int8.onnx" \
  "$RECALLD_LIVE_CTC_MODEL"
RECALLD_PERF_BENCH=1 swift test --no-parallel --filter 'liveCTC|LiveCTCReader|readerFollowsPixels'
```

For fresh-word timing, run `RECALLD_PERF_BENCH=1 RECALLD_PERF_STRESS=1 swift test -c release --no-parallel --filter liveCTCUncachedWords` in that environment. The `FRESH` rows time recognition of 24, 160 and 480 synthetic word crops with both recognition caches disabled. Each run must infer every word and match the stock reader's text, confidence bits, fallback decisions and geometry. Detection and model preparation are outside the measured interval.

Release builds contain no Rivok weights. For a local comparison, `RECALLD_LIVE_CTC_MODEL` also lets `scripts/bundle.sh` include the verified reference graph. To confirm routing, compare `live_ctc_loads`, `live_ctc_batches`, `live_ctc_fallbacks` and `stock_ctc_batches` in the in-process energy counters. Keep the first frame, steady use, overlapping frames and video controls separate.

### Overlapping live frames and video indexing

With the same scratch models and environment, run `liveCTCPairedScreens` and `archiveCTCPairedScreens` in Release. Each compares two simultaneous frames against independent stock reads with no cache. The fixtures check text, confidence bits and position data. The archive test also verifies that the accelerated reader stays unused. Compare the `PAIRED` lines for two disjoint 160-word frames, two with 144 common words and two 600-word frames with 580 common words. Scheduling can affect inference counts. Use repeated runs on the same hardware and compare both CPU time and wall time.

Set `RECALLD_PERF_STRESS=1` to start each test with two fresh 1,200-word frames that share 1,180 crops. One inference per unique batch requires 1,220 calls. The test compares both frames with independent stock reads, even when the work takes longer than eight seconds.

Workers on the same model revision and alphabet can share a pass only if the reader, tensor width, crop dimensions, ordered pixels and batch boundaries match. Video workers use the stock model even when catching up after a call. Live and stock predictions stay separate.

A worker first finishes its independent batches. For each earlier pass it estimates remaining work by counting input columns across crops at the model’s fixed height. If the remaining work outside the overlap costs more than redoing the shared batches, the worker handles them locally. Otherwise it waits for the complete result. A failed or cancelled owner triggers a local retry. A stuck owner can delay a dependent worker until cancellation, checked every 20 ms. A slow but productive owner no longer triggers a second copy of the same work after eight seconds. No extra pixels are retained.

### Reusing live Vision results

After duplicate detection, the live reader can consult the two preceding capture slots for up to eight seconds. A match requires the same filtered stream, window, display, segment, movie chunk and language settings. Both NV12 planes and their attachments must match for a full return. A changed image always gets a new full-page read. English-only live reads keep the full text and line geometry and skip auxiliary Latin word rectangles used only by Hebrew recognition. Bilingual reads can reuse word boxes outside changed rows only when the surrounding pixels, line bounds, UTF-8 bytes, confidence and Vision candidate all agree.

On an exact bilingual return, the same slot can supply the second observation if both reads succeeded, the same recognizer is still loaded and the installed model revisions match. A failed check runs Hebrew OCR. The slot holds at most 512 lines and 64 KiB of UTF-8 per engine. It retains no additional image, model or worker. The `live_bilingual_exact` counter counts these returns as a subset of `live_vision_exact`.

With the scratch models and environment above, run `swift test -c release --no-parallel --filter liveScreenExtractionCost`. The fixture generates two synthetic 3456 × 2234 screens per language and alternates edits with exact returns. It checks output bytes and line boxes against independent archive reads, then checks model unloading. Compare `SCREEN` samples separately by language and exactness. `energy_nj` measures the test process only. Measure battery discharge separately on an unplugged Mac.

The ring keeps results in memory and releases them on eviction, pause, screen deletion or suspension of screen indexing. Video indexing, manual screenshot selection and export use their existing paths. Set `RECALLD_ENERGY_LIVE_VISION=0` in a scratch process to disable reuse. Compare the `live_vision_exact` and `live_vision_rows` counters separately for returns to an earlier screen, small edits and scrolling. Run `swift test --filter liveVision` in an isolated test home for the pixel, lifecycle and geometry checks.

## Idle indexing

The exact Bekko encoder scales and gates four FP32 values at a time directly from the projected row. Each lane retains the scalar error function and the same multiply order used for existing search vectors. Only the approximate model allocates the temporary activation buffer. Run `swift test --filter RecalldEmbedTests` with a temporary `RECALLD_HOME` to check scalar equivalence, odd row widths, both activation modes and maximum-length inputs.

On AC power the capture coordinator waits for user inactivity or display sleep. The production worker pauses 40 ms between embedding windows and checks eligibility before each encode and after pacing. Catch-up can take longer. This delay does not change capture frequency, the live OCR reader, speech recognition or the number of windows per item.

The first pass walks briefs, final transcript chunks and visits in that order. Within each visit it uses capture order and checks the exact observation revision before committing. A cursor advances even when an item cannot be embedded. The worker reuses vectors for matching model inputs within one model lease and releases them on pause, memory pressure or completion.

After draining, committed screen inserts wake the affected visits. The worker keeps up to 256 observation IDs in memory. Edits, deletions, meeting changes, larger bursts and interrupted or restarted sessions request a full pass. Rollbacks and the indexer's own writes do not wake it.

For the optional comparison, point `RECALLD_TEST_BEKKO_PACK` at a scratch test pack. Run the same command again with `RECALLD_TEST_NEURAL_PACING=1` to reproduce the production delay. Compare the counts and vector digests as well as CPU and wall time. The fixtures use synthetic text.

```sh
RECALLD_HOME="$(mktemp -d)" swift test -c release --no-parallel --filter measureSyntheticIndex
```

## Measuring display filtering

Recalld updates exclusions on the running ScreenCaptureKit stream when the display, pixel dimensions and scale are unchanged. During an update it withholds frames, rotates the live OCR cache identity and discards samples whose original display time is at or before filter confirmation. A missing display clock or an update error requires a clean stream for filter changes. Geometry changes still recreate the stream. Separate rate limits bound native updates and restarts.

The first complete frame after filter confirmation is eligible even when the screen has no dirty rectangles. An incomplete Accessibility scan preserves a previously matched browser window while its window ID and owner remain visible. A complete scan can clear it. The native filter still excludes blocked owners and applies window exceptions only to other owners. The `VisualFilter` debug category reports cumulative counts every twelve refreshes, without window names, process identifiers or screen content.

Run `RECALLD_HOME="$(mktemp -d)" swift test --filter VisualStreamFilterTests` to exercise the filter lifecycle and delayed sample checks without starting capture.

### Distinguishing capture from storage

`VisualFilter.published` counts samples offered to the coordinator. The separate `FrameAdmission` debug category reports cumulative counts every twelve active heartbeats. Compare changes over the same interval. `received` counts samples that reached the coordinator, `saved` counts successful writes, `withheld` combines exclusions, `unverified` counts inconclusive privacy checks and `failed` counts write errors. Within `unverified`, `focus` counts missing foreground evidence, `chrome` counts incomplete native control scans and `window` counts unstable or ambiguous window matches. The remainder includes timeouts and cancellations. `omitted` is the subset of saved frames that skipped optional page metadata. Neither log includes titles, URLs, text, or window identities. A static screen may produce no changed frames at all.

Run `RECALLD_HOME="$(mktemp -d)" swift test --filter 'BrowserInspectionTests|CaptureCoordinatorTests.*[bB]rowser'` to replay the checks without inspecting a real browser.

Measure Recalld and the same system `replayd` process separately. Match power source, display configuration, time since last input and capture health, and exclude builds or benchmark runs. Compare periods with and without a synthetic excluded window. Record process lookup counts and stream starts without saving raw window metadata. A temporary drop after reinitializing a stream is insufficient evidence. Continue through subsequent filter changes. Other capture clients may also use the daemon.

## Synthetic HEVC fixture

`Tests/RecalldBenchTests/hevc-seek.fixture` is a 102-frame MOV with a moving rectangle and closed GOPs of 12, 30 and 60 frames. The checked-in bytes keep tests independent of encoder availability and version. To recreate the scene in scratch space with FFmpeg and libx265, run

```sh
ffmpeg -hide_banner -loglevel error -f lavfi \
  -i "color=0x223344:s=1280x720:r=1/2:d=204[bg];color=0x88ff99:s=64x64:r=1/2:d=204[fg];[bg][fg]overlay=x='mod(10*n,1180)':y='mod(6*n,640)':shortest=1" \
  -pix_fmt yuv420p -c:v libx265 -x265-params 'log-level=error:info=0:pools=2:frame-threads=1:keyint=60:min-keyint=1:open-gop=0:bframes=0:scenecut=0' \
  -force_key_frames 0,24,84 -crf 18 -tag:v hvc1 -video_track_timescale 1000 -f mov "$(mktemp -d)/seek.mov"
```
