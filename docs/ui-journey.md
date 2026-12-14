# Packaged workflow checks

Run from the checkout on macOS with the Xcode toolchain, Rust and local FFmpeg with MJPEG, VP8 and H.264 encoders. Each command builds an ad hoc debug package with its own bundle identifier and generates five seconds of test patterns, a tone, four fictional transcript turns and a private temporary review archive. It never opens a customer recording, sends a model request, starts hardware capture or drives another app. The runner is excluded from release builds.

| Command | Scope |
| --- | --- |
| `scripts/ui-journey.sh --model` | Run the packaged app without a window. Exercise the drop receiver, decode, search and seek, frame comparison, request body, goal evidence, review persistence and relinking, conversion, cancellation, source reset and stop while a sheet is active. |
| `scripts/ui-journey.sh --desktop` | Run in a logged-in desktop session. Check the app's own accessibility elements, HUD modes, search field, comparison, return to the main window, assistant preview, history, small-window sheet stop and keyboard stop. |
| `scripts/ui-journey.sh --prepare-desktop` | Build for a separate desktop session. Open the printed Telemio.app once with no arguments. A flag inside the signed QA bundle activates the same desktop checks. The app exits on completion. |

The script prints a private output directory under `.build`. Read `report.json` there. A successful run has the intended journey kind, no failed stage and an ordered list of checks. An absent report, missing expected stage, failure, crash or timeout leaves the journey open. The direct commands enforce a 150 second deadline after build. Use the same limit when launching separately. Keep the desktop foregrounded and avoid other interaction until the runner exits. Repeat with a new package for each run.

In the isolated desktop test, **Ask AI** targets a fixture local server and stops before dispatch. It opens the request review, checks the included and excluded captions, enables consent and verifies the Send control responds. Back must clear consent for the next preview. The test never presses Send.

The transcript check selects two turns, edits the name through the native field editor, opens the export preview, verifies the sheet controls fit, and undoes the change. It requires one native transcript sheet, including any queued sheets. Close must clear both the session choice and the window’s entire sheet queue. The reaction check opens the review sidebar and validates topic length in the popover before exercising apply, cancellation, undo, replay and looping.

## Visual and accessibility review

The desktop path captures `sources.png`, `recording.png`, `transcript.png` and `reactions.png`. These cache the fixture window content view, excluding other apps. A hardware-backed video layer may be absent. Establish approved reference images separately per OS, scale, display style and accessibility settings. Compare at actual size and reject clipped actions, unreadable captions, inaccessible sheet controls or unexpected layout shifts. Repeat with Reduce Motion enabled and use VoiceOver to check navigation order and announced names. The automated contrast test covers foreground tokens against the inspector panel. It cannot certify contrast over arbitrary moving video.

The drop check calls the same handler as Finder after URL delivery. Physical drag gestures, file and save panel interaction, camera or microphone permission prompts, screen capture and a live meeting need separate supervised checks. The stop exercise uses the real review state without starting a capture device. The cancellation check cancels a queued conversion before starting its replacement. In-flight process stalls have separate media tests. A passing model report supplies no desktop or hardware verdict.

## Repeatable dialogue and native snapshots

Run `./scripts/ui-journey.sh --scenario` for the packaged, sequence-checked review scenario. It verifies source and command ordering, the actual decoder timestamp, edits, a completed loop, save and reopen, and source replacement. The scenario accepts only named QA fixtures. It cannot select arbitrary files, start a capture or dispatch an AI request. A desktop command without a usable WindowServer session reports a blocked result with exit code 77.

For a local video of the native Desk, first run the debug journey, then run the following in a clean output directory. This requires espeak-ng and FFmpeg with drawtext.

```sh
python3 -B Tools/replay_demo.py --app .build/debug/Telemio --output dist/Telemio-Walkthrough.mp4
python3 -B Tools/replay_demo.py --output dist/Telemio-Walkthrough.mp4 --verify
```

The generated dialogue is scripted and labelled. The program reads actual source frames, analyzes them on the media timeline and renders SwiftUI at ten output frames per second. It checks decoded audio, image changes and reviewed cues. This is an offline native render, not a screen recording or a display-latency benchmark. With permission, supply `--source` and `--captions` for a separate introductory clip of at least 12 seconds. That output includes the selected footage and sound. Use a new destination on every run.
