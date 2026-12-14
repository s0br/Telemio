# Live hardware lab

This is a desktop experiment on a Mac with permission to use the chosen recording, voices and window. No script selects a target, answers consent prompts, changes permissions or starts a microphone. Unit-test data is only for checking the scorer. A hardware result needs a fresh supervised session.

## Run a controlled trial

1. Inspect the versioned matrix with `./scripts/run-hardware --matrix`. Run on native Apple silicon with macOS 14 and separately the current supported macOS. Microphone profiles need 15 or later. Choose a 1× or 2× display and keep the test window on it, unobscured and frontmost. Close private windows, stop competing builds and silence unrelated audio from the fixture app. Keep private recordings outside the checkout.
2. A cold trial is the first run of a freshly launched monitor. For a warm trial do one unscored run in that process first, then keep only the new capture's complete JSON lines from its first sample through its liveEnd event. Use a fresh output file for every trial. Retain its revision and the independent clip digest privately. Never submit one sampleRunID twice.
3. In terminal A use the moving grid command below. For a participant trial replace that command with the movie command and an approved recording containing the specified number of visible people. Supply continuous motion, audible speech for speech trials and at least the declared duration plus setup time. The grid draws clock patterns, not people. It cannot verify face or pose analysis.

~~~sh
./scripts/fixture-window.sh --tiles 7
# For a reference trial use this instead
./scripts/fixture-window.sh --file /absolute/path/to/approved.mov --audio
~~~

4. In terminal B prepare a private output directory and launch the debug monitor.

~~~sh
umask 077
run=$(mktemp -d)
./scripts/fixture-window.sh --monitor > "$run/live.ndjson"
~~~

5. In Go live select the fixture window, check the exact inputs and confirm consent. Use normal macOS prompts. Keep HUD and overlay enabled for the grid. For profiles without HUD, turn off the overlay within three seconds. Bring the fixture to the front. After at least 30 seconds of grid motion choose Stop, allow the end event to flush, then quit the monitor. For the 60-second reference profile enable HUD, pose, app audio, speech and replay. Other profiles and durations are declared in the matrix.
6. Only use the confirmation flag after personally checking the source, consent, workload, operating system group and trial conditions.

~~~sh
./scripts/run-hardware --profile grid --source fixture --trial cold \
  --scale 2 --count 7 --cohort minimum --confirm \
  --input "$run/live.ndjson" > "$run/result.json"
~~~

Repeat for 1, 5, 7 and 16 tiles or independently counted participants. The proposed reference is seven participants at 2× with the reference profile. Score the hour profile on a continuous approved video for 3,600 seconds. Sampling stops after that hour. A delayed final sample may require repeating a blocked run. For recovery, close the fixture after 30 seconds, wait for capture to stop, relaunch the fixture and reselect it through Go live. Record another 30 seconds and stop manually. Supply both runs in one file, profile recovery and flag --confirm-recovery. Only the operator can establish that the interruption was deliberate window closure. A generic capture failure alone proves no such thing.

## Interpreting results

- The monitor is debug-only and restricts the picker and capture to the controlled host. It checks the bundle, stimulus class and title. It writes redacted, one-second aggregate rows and a terminal event. A random run ID separates successive sessions. The scorer accepts files or standard input and never launches an app.
- Use the ordinary app's live metrics export for a separately authorized browser meeting or ordinary app window. Select source browser or app and the relevant movie workload. Export after stopping. This produces a diagnostic result marked blocked for continuous monitoring. No unrestricted external-window sampling is enabled. App audio may include other windows in the same process. Use a dedicated isolated app and close unrelated tabs.
- Frame PTS to UI receipt ends at the main actor. The count within 100 ms covers the full run through the last sampled second. Nearest-rank p50 and p95 are rounded up to whole milliseconds. A rank above one second is omitted and reported through the overflow count. The comparison uses exact counts. The denominator for 95% clock coverage is all UI analyses, with at least 300 receipts. The other stage timings describe the latest 300 samples at most. Never average per-second percentiles.
- The matrix adds provisional safeguards for the moving 30 Hz workload. It requires 15 input fps, at most 20% busy drops, at least 75% of input frames received by the UI and 95% one-second monitor coverage. An observed UI stall over two seconds fails the trial. A monitor gap over 2.5 seconds blocks it. Hourly memory growth compares median RSS during minutes two and three to the final two minutes with a provisional 256 MiB limit. Peak RSS spans the process lifetime. Thermal and power transitions are observations, not battery consumption estimates.
- Pass applies only to the tested workload. Missing clocks, configuration mismatches, insufficient observed capabilities and missing evidence block the trial. Unsupported configurations are ineligible. All nonpassing statuses return a nonzero exit. Physical display latency remains unmeasured until separately checked with an external time reference. A visible camera recording of the fixture clock and its matching on-screen presentation is one possible independent measurement.

## Movement, clock and display evidence

Run `./scripts/run-hardware --instructions` for the current protocol. Use the private debug fixture only. Never capture customer material for a synthetic trial.

- Start the moving grid with `./scripts/fixture-window.sh --tiles 7 --move`. Run the motion profile. For the move profile, drag the fixture between displays at 8 and 16 seconds. Record actual display scale and power conditions.
- Use `./scripts/fixture-window.sh --flash-click` for flash, separation and display trials. For separation, feed the microphone the independent `--mic-tone` from another Mac and isolate application sound with headphones. A missing stream is a missing observation.
- For a display trial, film the fixture and the overlay together at 120 fps or faster. Record at least ten consecutive pairs of camera frame numbers for the center flash and top-left marker. Supply the measured pairs with `--external-display`. Software delivery time and draw callbacks alone do not measure a physical screen.
- Supply the observed trial conditions via `--conditions`. Match the observed run IDs and their order, cold or warm start, power mode, display count and routing. Store these records with the corresponding run and never copy a prior run’s conditions.
- The accelerated one-hour monitor tests its clock, counters and missing observations. A physical hour-long trial still needs the full hour. Report capture, analysis, UI receipt and external-camera measurements independently.
