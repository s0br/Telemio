# Testing Telemio through its local metrics interface

Build with `./scripts/build.sh`. Run `./scripts/check-metrics.sh` for a black-frame and tone fixture, including a backward seek, actual still decoding, a no-audio control, the required-landmarks failure path and redaction. Run `./scripts/check-timing.sh` for timestamp offsets and compressed audio. Run [Swift coverage](coverage.md) separately.

## Check the recording backend

Run the signed bundle executable with `--check-device` and an optional `automatic`, `gpu`, `cpu` or `neuralEngine` argument. The JSON lists the supported and requested compute devices, image surface availability and measured results on the bundled NASA control. Exit 3 means the control did not yield both landmarks and shoulders. Repeat the test inside **Settings → This Mac** when the command runs in a restricted process. The desktop can have different device access.

For `--metrics` or `--benchmark-pair`, choose `--power light`, `--power balanced` or `--power fast`. Use `--compute automatic`, `--compute gpu`, `--compute cpu` or `--compute neuralEngine` to set the Vision preference. Compare the same media, device access and power state. Use the reported wall time and check frame, face, landmark and audio counts. The optional pose pass counts matched shoulder readings separately from raw pose detections and reports the number of native crop requests and matches.

The optional `--native-video` flag is confined to one-shot measurements. Check `video.decoder` for `avfoundation-nv12`. Other backends indicate that the native decoder was unavailable or was skipped. Hardware-backed recording scans can also select NV12 automatically. The flag adds a color-matrix requirement for the benchmark. Inputs missing that metadata fall back to BGRA before analysis. A desktop comparison on a 29-second group recording found fewer landmark samples with native buffers. Compare event and landmark coverage as well as time.

For independent runs on the same clip, the optional fidelity test compares frame timestamps and cut boundaries before matching tracks. It requires unique overlapping boxes across at least three frames and 90% of each candidate track. Ambiguous, conflicting and unpaired candidates still count against event agreement. No identities or track mappings are carried into the app.

## Probe a recording

The executable accepts one request per process, emits one JSON document on standard output and exits. Use separate standard error for operating system diagnostics. A probe uses the normal Session, AVPlayer, video analysis, voice processing and comparison code. It mutes the player, skips saved reviews and does not launch an interactive window. Run the installed binary locally on permitted MOV, MP4 or M4V media. Convert WebM in Telemio first. Use the same app build for every run in a comparison.

```sh
app=dist/Telemio.app/Contents/MacOS/Telemio
"$app" --metrics /path/to/meeting.mp4 --captions /path/to/meeting.srt \
  --require-audio --require-landmarks --seek 2.08,13.2,28.92,5.16 \
  --timeout 240 > /tmp/telemio-run.json
```

The movie is the only required argument. Each option can appear once.

| Option | Behavior |
| --- | --- |
| `--captions FILE` | Parse timed SRT, VTT or Meetings JSON. Invalid input fails the request. |
| `--posture` | Enable upper-body analysis for the pass. Inspect coverage before drawing conclusions. |
| `--require-audio` | Fail if no complete audio windows are produced. Silence can have measurable level without pitch. |
| `--require-landmarks` | Fail on box-only fallback or zero landmark samples. This checks availability only. |
| `--seek SECONDS,...` | Run 1 to 32 ordered seeks after the scan. The target must be inside the recording. Pause and compare the indexed frames at that instant and one second earlier, clamped to zero. |
| `--timeout SECONDS` | Cooperative wait budget of 1 to 86400 seconds, default 3600. Callers should also set a process deadline for stalled local I/O. |

Use the exit code and validate the JSON. A completed scan can run on a host limited to tracking boxes. Consumers needing facial measurements must request landmarks and check the channel counts.

| Exit | Meaning |
| --- | --- |
| 0 | Requested checks passed. Optional missing audio or landmark data may still be reported. |
| 1 | Input, caption, timeout or encoding error. Read the fixed error code. |
| 2 | Invalid arguments. |
| 3 | Read `failedChecks` for scan, required signal, seek or frame comparison failures. The first failed seek stops subsequent probes. |

## Measure the coaching path

Run the Swift test target with the filter \`CoachPolicyTests\`. The delivery test prints p50 and p95 for 100 synthetic final captions, from submitting the bounded local analysis to the main-actor result. It excludes transcription, screen rendering, network and model latency. \`CoachingPerfTests\` separately exercises synthetic mouth-to-audio attribution, including ambiguous input. Compare like-for-like build configurations.

\`ReplayScenarioTests/testCoachSeekPromptReplayAndSavedRating\` tests seeking, selecting one exact turn, saving an anchored rating, replaying context and rewinding. Set \`TELEMIO_COACH_MOVIE\` to a permitted local MP4 with a matching SRT beside it to run that journey on real media. Choose a recording with a distinct, actionable English turn. The test prints the first prompt category and time. These checks measure software behavior. Classification accuracy needs a separately annotated set of calls.

Run `AdaptiveIntegrationTests` for the live mailbox, transcript correction, stop, settings migration and shoulder border checks. Set `TELEMIO_COACH_PREVIEW` to a new PNG filename when running that test to capture the native card and evidence views with fixed scripted turns only. The test refuses to replace an existing file.

## Read a version 1 recording report

In the app, choose **Signals → Export recording metrics…** after analysis finishes. This exports the current recording’s aggregate metrics without running additional seeks. The CLI adds check results. Neither mode includes paths, names, caption text, notes, track identities, landmarks or media. Timing and counts can still characterize a session. Keep the files private unless you mean to share them.

- `kind` is `recording`. Media timestamps are in seconds from the asset’s presentation clock. Audio window times mark the end of each 100 ms window. A later first audio window can reflect a real edit. `labelledCaptions` counts nonempty speaker fields, without verifying roles.
- `video.frames` counts accepted increasing frame timestamps. `firstPTS`, `lastPTS` and `largestGapSeconds` describe the sampled timeline. A large gap alone cannot distinguish a dropped frame from a variable-rate source.
- `framesWithFaces`, `framesWithLandmarks` and `framesWithPose` count frames with any such sample. Pose results can persist across frames. Check `postureEnabled` first. `faceSamples` counts appearances across frames. `landmarkSamples` counts faces with nonempty geometry. Brow, eye and mouth counts only include finite calibrated readings. A measured zero change counts as a reading.
- `analysisMS` measures per-frame processing after decode, including `detectorMS`. `batchDeliveryMS` measures a batch from submission through any backpressure to the main queue. Distributions use nearest-rank percentiles and carry counts. First-batch times are measured at receipt. The video pass wall clock starts at scan request and ends on its completion callback. `mediaSecondsPerSecond` divides the last minus first video timestamp by this elapsed time. It does not measure live latency.
- `processPeakResidentBytes` is the macOS process high-water mark at report creation, before optional seek probes. In the GUI it can include prior sessions. Use a fresh process for comparisons. It excludes helper processes.
- Requested seeks check the actual playhead and decoded frame timestamps to within 2 ms of their respective targets. A frame can precede the playhead. Results preserve both values, the two actual still timestamps, and whether either still needed the sequential reader fallback. Waits poll at 10 ms intervals, so `seekMS` and `comparisonMS` include polling delay. The fallback can take longer near the end of a file.
- Omitted optional values have no observation. A zero count is the number of observed items. No field gives behavioral accuracy. Use [independent annotations](validation.md) to score events.

## Inspect a live session

Use **Go live** with an authorized window and inputs. In the signal inspector choose **Export live metrics…** after stopping. One aggregate snapshot freezes immediately before the buffer is cleared. It is discarded on switching sources. Tests inside the app can call `Session.liveMetricsSnapshot()` on the main actor while capture runs. Polling does not acknowledge frames. There is no listening port, unattended window selection or command to start a microphone.

- `kind` is `live`. Input, busy-drop, worker completion and timed-receipt counters distinguish work stages. Selected audio queues count offers, busy drops, deliveries, skips and in-flight buffers separately. Disabled inputs are omitted.
- Throughput uses a recent 1–3 second interval. Timing summaries use up to 300 samples. Callback and comparable presentation timestamps end at UI receipt. Physical monitor refresh is outside the measurement. Always report each sample count. A missing clock cannot establish a latency target.
- Video coverage refers to the recent three seconds of fresh UI data. Preview lag compares its sample with the latest processed frame. The preview image and its own overlay share a single packet. Audio coverage uses the last 12 seconds. Replay counts and retained media span describe the buffer immediately before stop. They do not establish that cleanup succeeded.
- Validate use of these metrics against a known moving test window. Headless file probes cannot establish screen-capture permissions, live timing or microphone behavior.

## Repeatable checks

Run `./scripts/run-scenarios` after the release build. The version 1 manifest in `scripts/scenarios.json` specifies generated inputs, independent expectations and required capabilities. Each invocation creates a new `.build/evidence/<runID>/summary.json`. A required failure, skip or block exits nonzero. `--require-all` promotes optional cases to required. Use `--manifest FILE` for additional local cases. The optional reference case reads `TELEMIO_EVAL_CLIP`, `TELEMIO_EVAL_SHA256` and `TELEMIO_EVAL_LABELS`. Pin the local digest before annotation. A successful scoring pass confirms that the data could be scored. It imposes no minimum accuracy. Role counts in the manifest describe the fixture. Run the separate `ReplayScenarioTests` to exercise assigning roles and confirming evidence.

Set `TELEMIO_TRACK_FIXTURE` to a permitted short movie and `TELEMIO_TRACK_SECONDS` to a time with a visible face before running the test suite to include positive track selection. Without the movie, the test is explicitly skipped. The replay scenario also verifies a generated clock with independent pixel checks, correcting a turn, saving and reopening in a temporary store. The test suite has a 1,200 second external timeout, adjustable through `TELEMIO_TEST_TIMEOUT` in seconds.

For a controlled window use `./scripts/fixture-window.sh --tiles 7` or `--file /absolute/path/to/movie.mp4` with optional `--audio`. From a second terminal use `./scripts/fixture-window.sh --monitor`. Choose **Go live**, select the test window and confirm the inputs. The debug monitor writes one redacted JSON line per second to stdout for up to one hour only for the fixture app. Gaps stay gaps. No script automatically selects a window, grants access or enables a microphone. Use `--check` and `--check-monitor` separately for the host self-test and monitor build check.

### Recording experiments

On hosts that support Vision, the default recording scan overlaps face localization, full-resolution landmarks and playback indexing. A short group of consecutive frames can share the initial face rectangles. Each frame receives its own landmark pass. Frames return to the analyzer in presentation order. The number of input buffers is bounded by their size. A higher scan rate can coexist with a longer per-frame detector p95. Check both metrics and peak resident memory.

The `parallel` CLI mode uses the same pipelined path. Other CLI-only experiments include
`scaled` (960-pixel long edge) and `regions` (fresh detections inside the recent
face envelope, with full-frame reacquisition at least every fourth frame and on
discontinuities or poor coverage). A requested experiment that never ran returns
`detectorUnavailable`. All modes can miss events. Do not use performance alone
to select a new default. Check independently labelled short events, negative
examples and identity switches on held-out recordings first.

Use `--benchmark-pair` in place of `--metrics` to run a fresh session and then
another in the same process. Each invocation reports `cold` and `warm` recording
objects. Cold means a fresh process, without flushing system file or GPU caches.
The peak resident figure is the process high-water mark shared by the pair.
Run three separate pairs on the same source and configuration without competing
builds. Pass the same flags as for recording metrics. A failed first session exits
early with its failure report.

Video distributions measure time waiting for the next decoded frame (including
reader setup and any decoder conversions), additional working image conversion,
detection, tracking including cut detection and Swift/Rust dynamics, and main
queue delivery. These stages can overlap. Pose has a separate pass and wall
clock. Frame percentiles are exact through 4,096 observations and use 0.1 ms bins
thereafter, with the maximum as a conservative estimate for values over 1 s.
Global reset and retired-track counts use separate keys. An evicted frame has no
stored geometry, even when the media timestamp is still available for seeking.

### Repeatable checks

Run these after building the release. The scale manifest creates its own media
and runs one hour of source timestamps faster or slower than playback. It checks
36,000 frame times at 10 fps on blank 160×90 MJPEG, five comparison seeks and a
128 MiB budget for growth in process peak RSS after the first five minutes of
media. This is a storage and timing stress test. Its results do not establish
multi-person throughput or an hour of real-time capture. Separate short cases
cover 720p at 24 and 60 fps, rotated 25 fps and 1080p at 30 fps.

```sh
./scripts/check-transcripts.sh
./scripts/run-scenarios --manifest scripts/recording-scale.json
./scripts/benchmark-recording "$CLIP" --require-audio --modes reference parallel scaled regions
```

The benchmark alternates order, requires real landmarks and matching frame,
time and audio denominators, and writes medians only for complete modes. No
successful benchmark enables an experiment automatically. For multitrack
files use `--metrics "$CLIP" --audio-track 2` to choose the second track.
Track numbers start at one. Missing tracks fail the command. Zero pitch counts
can be legitimate, including silence or ineligible mixed audio.

### Caption and coaching labels

```sh
app=dist/Telemio.app/Contents/MacOS/Telemio
"$app" --validate-captions reference.srt observed.vtt
"$app" --validate-coaching reviewed.srt labels.json
```

Provide local, independently reviewed source text. Caption scoring uses
lowercased letter and number runs, exact word edit distance, chronological
one-to-one pairing by positive time overlap, absolute boundary errors,
overlapping duplicate cue counts and union duration of unnamed speech.
The last-cue field concerns time overlap, so also check word errors. No text is
returned. Split very long inputs at the same independently chosen boundaries
on each side. The scorer rejects files over 8 MiB, more than 150,000 tokens and
edit matrices over 64 million cells after trimming shared prefixes and suffixes.
Aggregate counts before dividing. Never average percentages across segments.

Coaching labels are checkpoints against the primary action for a specified
goal. The four preset indices in order are next step, budget, pilot and decision.
Use any order of checkpoints, including reverse play. Turn indices start at zero
in start-time order. Example for the controlled dialogue in
`scripts/check-transcripts.sh` follows.

```json
{
  "schemaVersion": 1,
  "sellers": ["Lee"],
  "buyers": ["Ari"],
  "checks": [
    {"through": 6, "preset": 0, "expected": "Accepted", "owner": "Ari",
     "deadline": "Wednesday", "turns": [0,1,2], "corrected": false},
    {"through": 2, "preset": 0, "expected": "Proposed", "turns": [0]}
  ]
}
```

Use Open, Proposed, Accepted, Conditional or Declined. Accepted is positive
for action precision and recall. Open counts as abstention. Literal owner,
deadline, evidence order and subsequent human correction are scored only
where independently annotated. Absent denominators omit the corresponding
rate. A checkpoint describes transcript evidence at that time. It cannot
establish that a goal was achieved, a sale closed or a suggestion was correct.
Keep labels outside the release. Do not use self-generated labels for accuracy.

## Audio integrity

The `--analyze-audio` command includes a PCM audit of the delivered samples. On a contiguous 32-second 16 kHz fixture, check for 512,000 samples, 320 complete windows, a 32-second endpoint, and no clock breaks, missing samples, nonfinite samples or overlap. Counts come from the decoder and resampler. Matching timestamps cannot rule out substitutions of different audio with the same duration. Missing audit fields leave sample integrity unverified.

Measure synchronization on timestamped stimuli. A pooled p95 uses individual errors across clips. The average of clip p95 values answers a different question. Neither measures physical display latency.
