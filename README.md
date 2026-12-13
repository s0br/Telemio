[![LieToMe · Meeting analysis for macOS · Public alpha](Assets/Cover.jpg)](https://github.com/s0br/LieToMe/releases)

# LieToMe

**See what changed in a face. Hear what changed in a voice. Replay both at the same instant.**

LieToMe is a native Mac app for close review of video calls, interviews and recordings. Open a movie or pick a live window. Watch each face’s trace beside the video and replay the matching voice changes. For sales calls, choose a goal, check what the buyer actually said and record the outcome. You can use the core tools locally without signing in.

**[Get the Mac alpha](https://github.com/s0br/LieToMe/releases)** · [Build from source](#build-from-source) · [User guide](docs/guide.md) · [Report a problem](https://github.com/s0br/LieToMe/issues/new/choose)

> **Public alpha** · Apple Silicon · macOS 14+ · SwiftUI + Rust · [GPLv3](LICENSE)  
> The downloadable build is ad hoc signed and has no Apple notarization. If macOS blocks it, build from source.

![Native replay view with a public interview, measured pitch and level, and a shared playback cursor](docs/images/replay.jpg)

*Replay output from the 0.3 alpha using a [NASA Goddard interview](https://commons.wikimedia.org/wiki/File:Interview_with_Antti_Pulkkinen_3.ogv). This run used the face-box fallback. Unavailable landmark measurements stay blank. The cover is artwork.*

## What’s new in the 0.4 source

- **On-video HUD** with individual track graphs, calibration indicators and a compact view for crowded calls.
- **Voice analysis** with pitch and level changes, delivery by labelled speaker and experimental voice groups you can review in bulk.
- **Meeting goals** with a progress strip, a suggested question, linked quotes and editable action, owner and date. Compare actual wins and losses across saved reviews.
- **Sequence search** across movement, pitch, pauses, captions and goals. Export local JSON or CSV, or preview selected measurements before asking a local model or ChatGPT.
- **Instant replay** for live windows. Enable a 15-second memory buffer before capture. Stopping clears it.

## Try it with your own footage

1. **Open a recording** you have permission to analyze. Drag a MOV, MP4 or M4V onto the window. For WebM, select a destination for a local FFmpeg playback copy. Drop a timed transcript alongside it if you have one.
2. **Follow a change.** Click a face to isolate its track. Play through a few seconds of steady footage to establish a baseline. The inspector plots brow height, eye opening and mouth opening. The recording’s audio mix remains separate.
3. **Check the timing.** Drag across the gold level bars and cyan pitch trace. Press Space to pause, step with ← and →, then use **Compare** to see the preceding second alongside the selected frame.
4. **Mark what matters.** Press ⌘B to bookmark a time. Use ⌘F to find nearby words and movement. Try `pause > 2s then higher pitch` in **Sequences**.
5. **Review a sales call.** Select **Goal**, label your team and the buyer, then click a milestone to replay it. Check any suggested next step and save the real result in **Review & outcome**. Turn goals off under **Signals** for a clean audiovisual view.

For a live session choose **Choose window** and select one shareable window. Optional app audio, microphone, on-device speech recognition and upper-body tracking have separate controls. Get everyone's permission before starting. Stop with ⇧⌘. in the app. [Read the capture limits](docs/guide.md#live-windows).

## What the traces mean

| Signal | What you can inspect |
| --- | --- |
| Face | Calibrated brow, eyelid and mouth geometry, blink candidates and head movement |
| Voice | Pitch in Hz, level in dBFS, stable-window jitter, shimmer and harmonicity |
| Body | Shoulder tilt, upper-body movement, hand proximity and experimental shoulder rhythm |
| Timing | A shared playhead for video, audio, movement markers, captions and bookmarks |

A change tells you **where to look**. It cannot establish a lie, emotion, intent, fatigue or medical condition. A face track does not identify a person or isolate a speaker. The app leaves gaps when measurements are unavailable.

## Build from source

Install Xcode with a macOS 15 or newer SDK and stable Rust with Cargo. The project has no third-party Swift packages or Rust crate dependencies. Install FFmpeg for WebM import, fallback decoding and timing tests. [Verification and packaging](docs/distribution.md) · [Offline evaluation](docs/validation.md)

```sh
git clone https://github.com/s0br/LieToMe.git
cd LieToMe
./scripts/check.sh
./scripts/build.sh
open dist/LieToMe.app
```

The [Swift app](Sources/LieToMe) owns the window picker, AVFoundation playback, Apple Vision requests and overlay. The [Rust engine](engine/src) handles track assignment, temporal calibration and audio measurements. See the [guide](docs/guide.md) for command-line analysis, still exports, optional transcript tools and storage details.

## Help test the alpha

Especially useful reports include a **timestamp** and a reproducible example of a tile swap, a missed movement, pitch dropping out or a seek that puts the audio and video out of sync. Please keep private clips and meeting data out of public issues.

[File a report](https://github.com/s0br/LieToMe/issues/new/choose) · [Testing and contributing](CONTRIBUTING.md) · [Follow releases](https://github.com/s0br/LieToMe/releases)
