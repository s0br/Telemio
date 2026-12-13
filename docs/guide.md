# LieToMe · public alpha guide

![Source chooser](images/start.png)

Choose a recording, a window or a local Meetings library. Nothing is captured on launch. File playback and analysis run independently. When the player is ahead of analysis, give the scanner time to catch up. A blank trace means the app lacks a usable measurement.

## Review a recording

- Open a movie with ⌘O. You can also drop a movie and a WebVTT, SRT or timed JSON file together.
- Click a face or choose its track. Compact mode shows one change. Detailed mode shows landmarks and more readings. Use **Signals** to toggle the overlay and the inspector. **Upper body** restarts the video scan while keeping playback and the audio trace.
- Press Space to play or pause, use the arrow keys to step a frame or slow playback to 0.25×. The clock includes milliseconds. **Compare** retrieves the current frame and a frame one second earlier. Close to the beginning both may be the same.
- The timeline shows the entire recording. Gold bars show peak 100 ms RMS level per display column. Cyan shows the pitch range. Both share the video clock. The sidebar shows the previous 12 seconds of audio and three seconds of movement for the selected or sole face. Click the audio plot to seek.
- Click a movement marker in the inspector to start one second before it. **Moments** (⌘F) searches captions, events and bookmarks. Include the next five seconds to see what follows a line. With audio, a caption may show median pitch and peak level for its interval. At least three pitch estimates are required.
- Use ⌘B to mark the playhead. Edit marks in Moments. **Notes → Save review** stores the position, bookmarks and notes locally. Use the history button to edit or delete saved reviews. Save before switching sources. The File menu returns to the source chooser with ⌘0.

## Live windows

Choose a shareable window with ⌘L or **Go live**. Confirm everyone has agreed to the selected inputs. macOS may request Screen Recording access. Protected, minimized or obscured content can be unavailable. Keep the chosen window in front for the click-through overlay. Switch back to LieToMe for controls. Turn off the overlay before sharing the full display. Changing tabs in the chosen window changes the visible input.

- **App audio** may include other tabs and windows of that application. **Microphone** requires macOS 15 or newer and is independent of a meeting's mute button.
- **Transcribe app audio on this Mac** uses on-device speech recognition when supported and authorized. It transcribes the app mix. Drafts may change and the app does not assign identities.
- **Caption drafts** uses OCR on the lower part of the window. Turn on visible captions in the meeting app. Check text and speaker before logging a quote. The audio transcript and OCR are separate.
- **Stop capture** or ⇧⌘. in LieToMe stops analysis. Live audio and video are not recorded. There is no live rewind. You can export the transcript after capture ends or save notes before leaving.

Capture requests at most 30 fps with a maximum edge of 1920 pixels. The worker can drop busy frames. Input, processed and UI rates use a rolling window. Callback-to-UI timing ends when the main thread accepts a delivered frame. It excludes the screen refresh and any delay before macOS supplies the frame. Analysis timing is separate. No end-to-end latency is guaranteed.

## How measurements work

Face IDs are temporary. A track follows image geometry. IDs can change with cuts, tile swaps, occlusion or lighting. Brow height, eye opening and mouth opening are scaled by eye separation. Percentages compare a track to its own initial median with denominator floors. Calibration requires five valid readings across at least 1.15 seconds. Movement detection uses a noise threshold, 90 ms confirmation and 450 ms cooldown. Sustained opening requires a wide mouth aperture for 1.2 seconds after calibration. Speech can trigger it. It does not establish yawning or fatigue.

An angle sloping down to the viewer’s right is positive. Posture sampling runs at up to 5 Hz. Select a track with clearly visible shoulders for experimental shoulder rhythm. At least 24 seconds of steady bilateral movement are required. The estimate is cycles of visible movement per minute. Camera movement can interfere. Respiratory rate is outside this alpha.

Audio is converted to mono 16 kHz and analyzed in 100 ms windows. Pitch is limited to roughly 65–400 Hz. Music, noise suppression and overlapping speakers can distort results. The app cannot attribute mixed audio to a face. A caption gap does not establish silence.

## Media compatibility

Use local MOV, MP4 or M4V files. AVFoundation handles playback and comparison. If native decoding fails before the first sample, the analyzer can use an existing FFmpeg at `/opt/homebrew/bin/ffmpeg` or `/usr/local/bin/ffmpeg`. Video fallback uses in-memory pipes and source timestamps. Audio fallback uses a private temporary unencrypted PCM file, about 115 MB per hour. The app requests cleanup on completion, error or cancellation. A forced quit may leave temporary files. Analysis fallback cannot make an unsupported codec playable in AVPlayer.

When Apple Vision cannot allocate a required IOSurface, the CPU fallback can provide **Boxes only**. Landmark changes are unavailable in that mode. Detection can miss faces. Long or high-resolution recordings may require substantial processing time and memory.

## Optional transcript tools

Add captions or choose **Transcribe on Mac** to request on-device recognition of the first audio track in the current system language. Verify segment boundaries and label speakers with the pencil in Transcript. Export JSON to retain edits. Edits otherwise last for the current session. VTT voice tags and labels such as `Sam: Hello` work. Meetings JSON uses media-relative seconds in `s` and `e`, text in `t` and optional `sp` or `spk`.

**Signals → Meeting goals** turns on the original optional conversation strip. Under **Goal** map your speaker and teammates. This simple two-sided mode treats all other labelled speakers as buyers. It uses English phrase rules and can miss cross-speaker agreement, count observers, or attach an unrelated date. Check every quote against the recording. These rules are independent of facial and audio measurements.

**Ask AI** is optional. Sign in through the system browser before capturing. The app stores its own credentials in Keychain. Load available models and choose a supported reasoning level. Review the selected completed captions and confirm permission before sending a question. This sends the question, selected speaker labels, times and words to OpenAI and may use account credits. No raw media, movement readings or notes are included. The selection ends at the playhead, with up to 300 completed lines or 48,000 bytes of names and text. Sign out from that panel.

**Meetings** connects to a read-only local service at `http://127.0.0.1:8797` by default. The selected media is temporarily copied locally, with an 8 GiB limit. Unsynchronized wall-clock captions are omitted. A crash may leave a temporary copy.

## Storage

Saved reviews are plain text at `~/Library/Application Support/LieToMe/reviews.json`. Titles, notes, bookmarks, outcome and milestone labels can be sensitive. Automatic quote text, frames and audio stay out of that file. Exported transcripts and snapshots are unencrypted. A snapshot includes the video frame and source name. Check it before sharing.

## Command line

Run these commands from a built checkout. Substitute your own path. The snapshot command writes a new PNG and will not overwrite a file.

```sh
app=dist/LieToMe.app/Contents/MacOS/LieToMe
"$app" --analyze /path/to/recording.mp4
"$app" --snapshot /path/to/recording.mp4 16.4 /tmp/replay.png
"$app" --preview /tmp/source-chooser.png
```

The snapshot renders the native SwiftUI replay view using the decoded frame at or before the requested second, the detector results and the measured audio from that file. Menus are represented by their labels and the movement list is shortened for a fixed-size image. The source chooser uses generated cover art.

## License

The application and source are provided under [GNU GPL version 3 only](../LICENSE). The [interview](https://commons.wikimedia.org/wiki/File:Interview_with_Antti_Pulkkinen_3.ogv) visible in the README screenshot is credited to NASA/Goddard Space Flight Center. The interview is used to show the software in operation. No endorsement is implied.
