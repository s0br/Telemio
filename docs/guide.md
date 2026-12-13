# Telemio · public alpha guide

![Source chooser](images/start.png)

Choose a recording, a window or a local Meetings library. Nothing is captured on launch. File playback and analysis run independently. When the player is ahead of analysis, give the scanner time to catch up. A blank trace means the app lacks a usable measurement.

## Review a recording

- Open a movie with ⌘O. You can also drop a movie and a WebVTT, SRT or timed JSON file together.
- Click a face or choose its track. The detailed HUD places two real measurements and short traces next to each track where there is room. Switch to compact view for crowded grids. Click the sidebar icon for detailed geometry and recent changes. Use **Signals** to toggle the overlay and the inspector. **Upper body** restarts the video scan while keeping playback and the audio trace.
- Press Space to play or pause, use the arrow keys to step a frame or slow playback to 0.25×. The clock includes milliseconds. **Compare** retrieves the current frame and a frame one second earlier. Close to the beginning both may be the same.
- The timeline shows the entire recording. Gold bars show peak 100 ms RMS level per display column. Cyan shows the pitch range. Both share the video clock. Labelled speakers get separate caption lanes. Turn off **Signals → Separate speaker lanes** to collapse them. The sidebar shows the previous 12 seconds of audio and three seconds of movement for the selected or sole face. Click the audio plot to seek.
- Click a movement marker in the inspector to start one second before it. **Moments** (⌘F) searches captions, events and bookmarks. Include the next five seconds to see what follows a line. With audio, a caption may show median pitch and peak level for its interval. At least three pitch estimates are required.
- Use ⌘B to mark the playhead. Edit marks in Moments. **Review & outcome → Save review** (or **Notes** with goals off) stores the position, bookmarks and notes locally. Use the history button to edit or delete saved reviews. Save before switching sources. The File menu returns to the source chooser with ⌘0.

## Live windows

Choose a shareable window with ⌘L or **Go live**. Confirm everyone has agreed to the selected inputs. macOS may request Screen Recording access. Protected, minimized or obscured content can be unavailable. Keep the chosen window in front for the click-through overlay. Switch back to Telemio for controls. Turn off the overlay before sharing the full display. Changing tabs in the chosen window changes the visible input.

- **App audio** may include other tabs and windows of that application. **Microphone** requires macOS 15 or newer and is independent of a meeting's mute button.
- **Transcribe app audio on this Mac** uses on-device speech recognition when supported and authorized. It transcribes the app mix. Drafts may change and the app does not assign identities.
- **Caption drafts** uses OCR on the lower part of the window. Turn on visible captions in the meeting app. Check text and speaker before logging a quote. The audio transcript and OCR are separate.
- **Stop capture** or ⇧⌘. in Telemio stops analysis. **Instant replay** is off by default. Turn it on before capture for up to 15 seconds of sampled video and selected audio held in memory. Replay starts muted and live capture continues while you review. Use headphones. Stopping clears the buffer. No live media file is written. You can export the transcript after capture ends or save notes before leaving.

Capture requests at most 30 fps with a maximum edge of 1920 pixels. The worker can drop busy frames. Input, processed and UI rates use a rolling window. The inspector separates analysis time, callback-to-UI delay and, for comparable host clocks, presentation timestamp to UI receipt. The latter includes time before callback delivery. Percentiles cover up to 300 delivered frames. The panel also shows the current thermal state. These measurements end at UI receipt and exclude physical display refresh. No end-to-end latency is guaranteed.

## How measurements work

Face IDs are temporary. A track follows image geometry. IDs can change with cuts, tile swaps, occlusion or lighting. Brow height, eye opening and mouth opening are scaled by eye separation. Percentages compare a track to an initial median with slow adaptation during quiet intervals and denominator floors. Calibration requires five valid readings across at least 1.15 seconds. Movement detection uses a noise threshold, 60 ms confirmation and 450 ms cooldown. Sustained opening requires a wide mouth aperture for 1.2 seconds after calibration. Speech can trigger it. It does not establish yawning or fatigue.

Use the inspector to check left/right geometry, lip and eye changes, and available head orientation. Movement intervals can include a peak time. Blink, nod, shake and hand-near-face candidates need visual review. Pupil offsets describe image geometry only. [Evaluate labelled clips](validation.md) before quoting detection accuracy.

An angle sloping down to the viewer’s right is positive. Posture sampling runs at up to 5 Hz. Select a track with clearly visible shoulders for experimental shoulder rhythm. At least 24 seconds of steady bilateral movement are required. The estimate is cycles of visible movement per minute. Camera movement can interfere. Respiratory rate is outside this alpha.

Audio is converted to mono 16 kHz and analyzed in 100 ms windows. Pitch is limited to roughly 65–400 Hz. Music, noise suppression and overlapping speakers can distort results. The app cannot attribute mixed audio to a face. A caption gap does not establish silence.

## Media compatibility

Open a local MOV, MP4 or M4V file. To use a WebM, select or drop it and choose a **new** MP4 path. Local FFmpeg converts the video to H.264 and available audio to AAC, leaving the WebM intact. You can cancel conversion. The completed playback copy remains at the destination you choose. AVFoundation handles playback and comparison. If native decoding fails before the first sample, the analyzer can use an existing FFmpeg at `/opt/homebrew/bin/ffmpeg` or `/usr/local/bin/ffmpeg`. Video fallback uses in-memory pipes and source timestamps. Audio fallback uses a private temporary unencrypted PCM file, about 115 MB per hour. The app requests cleanup on completion, error or cancellation. A forced quit may leave temporary files. Analysis fallback cannot make an unsupported codec playable in AVPlayer.

When Apple Vision cannot allocate a required IOSurface, the CPU fallback can provide **Boxes only**. In this mode graph labels such as **Center X** and **Box width** show position and size as percentages of the image. There are no landmark measurements. Detection can miss faces. Long or high-resolution recordings may require substantial processing time and memory.

## Optional transcript tools

Add captions or choose **Transcribe on Mac** to request on-device recognition of the first audio track in the current system language. Verify segment boundaries and label speakers with the pencil in Transcript. Export JSON to retain edits. Edits otherwise last for the current session. VTT voice tags and labels such as `Sam: Hello` work. Meetings JSON uses media-relative seconds in `s` and `e`, text in `t` and optional `sp` or `spk`.

## Voice and sequence search

Open **Voice → Voice groups** to listen to candidate segments in a recording. These experimental groups use spectral similarity and pitch. Different people may sound alike and one person can appear in several groups. Enter a name only for groups you have checked. Preview and apply the proposal to unlabelled lines with sufficient coverage. Existing labels remain unchanged. Export corrected captions to keep them.

**Delivery** uses speaker-labelled caption durations, words, gaps and overlaps to estimate speaking pace, pace changes, handoffs and repeated words. **Changes** locates shifts in pitch and level. Jitter, shimmer and harmonicity require periodic, stable audio. Compression, music and overlapping voices limit their usefulness. The audio timeline represents the mix even with separate caption lanes.

In **Sequences**, try `pause > 2s then higher pitch`, `"budget" + blink` or `goal + pitch`. Adjust the search interval or limit it to a track. Select a recording result for a one-second lead-in. The CSV and JSON exports contain labelled measurements and timestamps without source names, transcript excerpts or the search string. A correlation is a replay cue.

## Meeting goals and learning

1. Select a goal before opening a recording or choosing a live window. **Goal** offers four presets and a custom objective. Custom text is a review prompt. Automated English rules are tailored to the presets. Turn the strip off in **Signals** at any time.
2. Assign **Me**, **My team** and **Buyer**. Keep observers unassigned. For live speech use **Review line** to confirm and correct an existing line or enter a quote. The strip uses completed words up to the playhead. Talk share uses labelled caption durations and is omitted for live quotes.
3. Replay the evidence for a proposal, buyer response, qualification or reversal. The progress graph follows the order and level of explicit milestones. A question is a suggestion, never a sales forecast. Only transcript content and mapped roles drive these rules.
4. **Review & outcome** covers the whole recording or confirmed live lines. Edit the next step, owner and literal date. Check the evidence before confirming details for local storage. A saved reference uses the turn timing and a digest of speaker and words. Reopen the same movie and load the same labelled transcript to resolve it. Changed words or names no longer match. Use **Save review** before switching sources.
5. Set the actual result independently of the proposed step. In **Saved reviews**, update a result after follow-up. The report compares early milestones once three distinct wins and three losses have usable markers. With enough reviews it separates earlier calls from the latest third. Results describe this collection only.

## Optional assistant

In **Ask AI**, choose **Local model** for an existing llama.cpp server on this Mac. Enter its loopback port and model alias. The app calls only `127.0.0.1` for that provider and has no automatic cloud fallback. The server and model are separate installations. Check the server’s own logging settings.

For ChatGPT, sign in through the system browser before capturing. The app keeps its own credentials in Keychain. Load available models and select a supported reasoning level. Review the selected completed captions and optionally include measured signals and goal markers. Inspect the preview and confirm each request. ChatGPT sends the approved context and question to OpenAI and may use account credits. Neither provider receives raw video, audio or saved notes. Check cited times in the recording. Sign out from this panel.

**Meetings** connects to a read-only local service at `http://127.0.0.1:8797` by default. The selected media is temporarily copied locally, with an 8 GiB limit. Unsynchronized wall-clock captions are omitted. A crash may leave a temporary copy.

## Storage

New installations save reviews as plain text at `~/Library/Application Support/Telemio/reviews.json`. If you upgrade from LieToMe, Telemio uses the existing reviews file in place until a Telemio archive exists. Titles, notes, bookmarks, outcome, verified action details, turn references and milestone labels can be sensitive. Automatic quote text, frames and audio stay out of that file. Exported transcripts and snapshots are unencrypted. A snapshot includes the video frame and source name. Check it before sharing.

## Command line

Run these commands from a built checkout. Substitute your own path. The snapshot command writes a new PNG and will not overwrite a file.

```sh
app=dist/Telemio.app/Contents/MacOS/Telemio
"$app" --analyze /path/to/recording.mp4
"$app" --snapshot /path/to/recording.mp4 16.4 /tmp/replay.png /path/to/captions.srt
"$app" --analyze-audio /path/to/recording.mp4
"$app" --analyze-audio /path/to/recording.mp4 /path/to/captions.srt /tmp/changes.csv "pause > 2s then higher pitch"
"$app" --preview /tmp/source-chooser.png
```

The caption path is optional for snapshots. Snapshot analysis stops at the displayed frame while audio covers the recording. Audio reports accept an optional CSV or JSON destination after the transcript path. The final search expression is optional. Outputs use new filenames.

The snapshot renders the native SwiftUI replay view using the decoded frame at or before the requested second, the detector results and the measured audio from that file. Menus are represented by their labels and the movement list is shortened for a fixed-size image. The source chooser uses a decorative waveform in the Telemio wordmark.

## License

The application and source are provided under [GNU GPL version 3 only](../LICENSE). The [interview](https://commons.wikimedia.org/wiki/File:Interview_with_Antti_Pulkkinen_3.ogv) visible in the README screenshot is credited to NASA/Goddard Space Flight Center. The interview is used to show the software in operation. No endorsement is implied.
