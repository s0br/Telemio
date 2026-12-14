# Telemio · public alpha guide

![Source chooser](images/start.png)

Choose a recording, a window or a local Meetings library. Nothing is captured on launch. File playback and analysis run independently. When the player is ahead of analysis, give the scanner time to catch up. A blank trace means the app lacks a usable measurement.

## Review a recording

- Open a movie with ⌘O. You can also drop a movie and a WebVTT, SRT or timed JSON file together.
- Open **Settings** with ⌘, from either screen. **Coaching** controls the timeline, goals and independent face boxes and labels. A person number is a temporary track. Names require a confirmed speaker link and matching evidence. Click a face to pin the inspector. Use × to release the pin. A new track in the same position requires a new click to select its measurements.
- **Sales coach** shows a question to try, the source wording and a timed replay. English-language rules look for topics such as pricing, approval, implementation, measurement and next steps. If no transcript is attached, choose **Transcribe on Mac** or import timed captions. Only assigned roles are described as buyer or seller. A pause is measured on the whole mix. A visual change near a question can flag a moment to review, without attributing the words to the person on screen. A gesture cannot establish intent, interest or agreement.
- Use the arrows by **Sales coach** to switch to **Observations** for individual movements. **Diagnostics** contains signal values, detector detail and tracking performance.
- **Performance** sets a bounded worker pool for the next recording. Choose **Automatic** to let Vision schedule each supported stage. CPU, GPU and Neural Engine preferences apply to the recording index where supported. Device selection cannot guarantee utilization or speed. Upper body runs separately. The current recording has its own upper-body switch.
- **This Mac** checks the bundled [NASA Goddard interview](https://commons.wikimedia.org/wiki/File:Interview_with_Antti_Pulkkinen_3.ogv) frame and shows counts for the loaded recording separately. A completed request can yield no usable shoulders. A usable shoulder reading must be associated with one current track. The check uses a local still and never opens a camera.

- Press Space to play or pause, use the arrow keys to step a frame or slow playback to 0.25×. The clock includes milliseconds. **Compare** retrieves the current frame and a frame one second earlier. Close to the beginning both may be the same.
- The default timeline shows replay ranges over the waveform. In **Diagnostics**, gold bars show peak 100 ms RMS level per display column. Cyan shows the pitch range. Both share the video clock. Labelled speakers get separate caption lanes. Turn off **Signals → Separate speaker lanes** to collapse them. With no selection, the sidebar shows the previous 12 seconds of audio and three seconds of movement for a lone face. Click the audio plot to seek.
- **Pinned zoom** follows a selected track in the original recording. During a face detection gap the app can follow visible movement for up to ten seconds if the picture stays consistent in every intervening frame. **Zoom only** means the crop is moving without new readings from the selected track. **Separate track** means the detector has given the area a different number. The new measurements stay separate. If the picture becomes ambiguous, **Held at** shows the last available crop and its age. Seek back to the original track to see its readings again. Live capture uses only the current paired preview and clears the picture when that preview expires.
- In **Signal history**, choose 10 seconds, 30 seconds or two minutes. Each graph scales independently to show movement. Blank sections mean a measurement was unavailable. The audio lane contains the full selected audio mix, including other speakers. Click a graph or drag and release to pause and seek every lane together. Gold dots mark confirmed movement onsets. Select a change under **Near the playhead** to jump to its onset. A track number belongs to this recording and can change after a cut or a long absence.
- During live capture, selecting a face in Telemio shows the last 10 or 30 seconds of measurements. This view cannot seek live video. Stopping capture clears the live graph index.
- Click a movement marker in the inspector to start one second before it. **Moments** (⌘F) searches captions, events and bookmarks. Include the next five seconds to see what follows a line. With audio, a caption may show median pitch and peak level for its interval. At least three pitch estimates are required.
- Use ⌘B to mark the playhead. Edit marks in Moments. **Review & outcome → Save review** (or **Notes** with goals off) stores the position, bookmarks and notes locally. Use the history button to edit or delete saved reviews. Save before switching sources. The File menu returns to the source chooser with ⌘0.

## Real-time coaching

1. Choose **Settings → Coaching**. Turn on question suggestions and keep the **Sales coach** timeline visible. **Essential** prioritizes barriers and assigned buyer issues. **Balanced** also picks up price questions, deadlines and success measures. **All** includes broader discovery questions.
2. For live calls, get permission, select the window, then enable app audio and local transcription. You can also confirm a quote manually. Screen-caption drafts and unfinished speech never trigger the coach. For a recording, import timed captions or transcribe on this Mac.
3. Watch the top of the sidebar for one suggested question. It uses up to 80 completed turns and expires after 18 seconds of meeting time. A recognized seller turn cannot trigger a new question. **Unassigned** means role information is missing. Review those words before acting. Dismiss a suggestion, pause suggestions for 60 seconds of meeting time, or resume early. Playback pauses also stop the coaching clock.
4. Open **Why ask?** for the wording, time and reason. Each related turn has its own replay control. For recordings, **Replay** includes up to two seconds before the turn and two and a half seconds after it. Live replay requires the optional rolling buffer and an unexpired turn. It starts muted. Select an authorized audio source to hear the replay. The separate floating overlay shows only the topic and suggested question. Keep it off when sharing a screen unless you want those prompts visible.
5. **Ask AI** on a prompt selects that exact line. You can change the time range in the editor. The route hint considers the task, available evidence and local limits. You choose the destination. A single ambiguous sales question can be reviewed in Jev, while a comparison across several turns may warrant ChatGPT.
6. Open **Turns** to review the whole file or the completed part of a live call. Assigned roles let the coach flag a potential reply, change of topic or explicit closure. The matching rules can miss paraphrases and irony. Check both turns before drawing conclusions. A sales question, response or rating never confirms a commitment.

### Tailor a question to the conversation

Assign both sides and choose a goal. For example, if the buyer gives a success measure, raises a price objection and returns to price after your reply, the pilot goal can prompt a question about a smaller pilot focused on that measure. The coach checks up to two minutes of recent turns. Check the quoted evidence before you rely on it. A possible reply does not establish that the issue was resolved.

- **Adapt questions using my saved ratings** changes the wording for a topic after at least three different meetings rate it unhelpful and at least 75% of the eligible meeting votes are negative. The open recording is excluded. Turn this off to ignore those preferences.
- **Use Apple Intelligence to refine the question** is optional. The normal question appears immediately. The local model can choose from three questions or abstain. The choice must cite the correct turn and matching words. A timeout or rejected citation leaves the original question in place.
- **Live captions** offers Fast, Balanced and Accuracy settings for the next capture. Their maximum continuous windows are 5, 8 and 14 seconds. Pauses can close a window sooner. Try Balanced first. **This Mac** shows recognition delay, queued audio and local question processing separately.

## Participant evidence and learning

Select a face and click **Insights** in the pinned header. The panel uses exact source frames for confirmed links, shows possible speakers separately and compares reviewed reactions to the same topic. A missing face or ambiguous frame leaves a gap. Pitch and pauses refer to meeting audio. Caption pace is a words-per-minute estimate over the caption duration. A visible change alone cannot establish that someone is interested, frustrated or convinced.

Mark a prompt helpful or unhelpful, then save the review. **Saved reviews → Compare calls → Coaching feedback** counts one vote per category per meeting, with conflicting votes shown as mixed. The outcomes view uses reviewed examples and separates unknown results. Reopen the matching recording and captions to follow a verified time link. These are descriptive comparisons. A difference in outcomes does not show that a particular question caused the result.

A repeated **Speaker?** hint requires distinct supporting turns on an uninterrupted track within 18 seconds. Inconsistent names or overlapping turns can suppress it. The app never applies a name or a buyer role from movement. The inspector can show a change in caption pace, two reviewed reactions on a shared topic, visible eye movement and sustained mouth opening. It cannot distinguish an open mouth from a yawn or identify what a person is looking at. Rhythmic shoulder movement is a visual observation and provides no respiratory measurement.

## Review one change

1. Open a recording and its timed transcript together. Under **Transcript**, correct the speaker names in a batch. Play a candidate voice group before applying a label. Without captions, the player, voice measurements and visual timeline work independently. Local speech recognition depends on the language files available on the Mac.
2. Select a face. The inspector follows that track in the current scene. **Inspect original pixels** uses a second local pass on the recorded frame when available. Compare its detail and quality with the original. It leaves the indexed timeline unchanged. If the comparison is ambiguous or the face has disappeared, select a clearer frame.
3. Click **Reactions** beside **Sales coach** in the right sidebar. Stated and possible cues come from completed English wording. The 20 labels include concerned, skeptical, surprised, disappointed, overwhelmed, reassured, relieved, hopeful, confident, impatient and satisfied alongside frustrated, bored, interested, annoyed, happy, curious, enthusiastic, hesitant and confused. “I’m concerned about migration” gives a stated cue. “That’s outside our budget” gives a possible concern. Replay the sentence to decide how to follow up. Use the review controls to accept, dismiss or correct a cue. Press ⌥⇧⌘R to record your own interpretation, or ⌥⌘Z to undo a review edit. A reviewer tag records your judgment. A visible change or a change in voice alone cannot create a feeling label.
4. To attribute a caption, open **Voice → Speaker links**. Inspect the sampled frame, competing tracks, possible lag and audio coverage. You can link the turn manually or reject a suggestion. One link covers one turn. Crosstalk, an off-camera voice, dubbing or a cut can all mislead a synchrony check. A link does not identify someone across scenes.
5. Replay a change. Future markers are navigation targets. A current label requires recent evidence and expires. The graph preserves gaps. Use ⇧⌘[ and ⇧⌘] to mark an interval, ⇧⌘R to repeat and ⇧⌘K to clear. The loop menu also offers half speed. Movement labels such as **Mark yawn** are review bookmarks. A shoulder cycle is a visible movement and has no respiratory interpretation.
6. Save the review to retain your decisions. Reopen the same recording, audio track and transcript to check the linked turns. Correcting a speaker, changing words or switching media invalidates mismatched evidence. Unavailable context stays unassigned.

### Reading reaction labels

A face can show a label without being pinned. Select it to inspect the timestamp and evidence. **Reactions** separates wording and notes from **Visible reactions**. Recording entries replay up to 2.5 seconds on either side. Pinning filters the visible list to that track and scene. The full recording list can include later events. The picture only shows cues that have already happened.

| Label | Meaning |
| --- | --- |
| Stated · interested | The speaker used direct language about interest. Check the quoted words. |
| Possible · hesitant | The words could express hesitation, for example “I have reservations about pricing.” |
| Speaker? | Mouth movement and the audio mix suggest a speaker for this one turn. The match is uncertain and does not change the speaker name. |
| Note | A reviewer recorded an impression. |
| Possible smile | Both lip corners rose and the mouth widened relative to that track’s baseline for at least 0.32 seconds. Speech can mimic this shape. |
| Head turned, head tilt changed, possible nod, possible head shake or lean changed | A measured change in direction or posture. A head turn does not establish a change in attention. |

Choose **Settings → Coaching** to control reaction labels and tentative speaker matching. **Labels and pin status** must be on for labels over faces. Live speaker matching also needs **App audio** and **Transcribe app audio on this Mac** at capture start. The app never enables those inputs automatically. Caption drafts and microphone audio are excluded. Wording badges expire after eight seconds of source time and visible cues after three. A paused recording keeps the same source time. If the corresponding face is missing or ambiguous, the badge disappears without unpinning the person.

A timing match requires a single completed 2–12 second turn with enough clear audio and visible mouths. If multiple speakers overlap, landmarks are missing, or timing is ambiguous, use the unlinked wording in **Reactions** and review the speaker yourself. A pause and pitch change belong to the audio mix. Automatic matches do not change a goal or create a saved speaker link. This alpha uses local English rules and experimental visual thresholds. See the [reaction plan and validation criteria](reaction-signals.md).

**Sequences** supports a query such as `frustrated then interested topic:setup within 20s`. It uses reviewed reactions, checks the speaker and topic, and rejects mismatched tracks or epochs. Search for `reaction:curious evidence:reviewer` to focus on reviewer comments. Including reviewed reaction metadata in a CSV or JSON file is a separate choice. Check each export before sharing.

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

When head pitch is missing, a second Vision request checks the same source image. Telemio keeps the original face tracks and requires an unambiguous match before attaching a pitch angle. A head tilt can also be measured from the change in angle between eye centers. These checks do not measure attention or agreement.

An angle sloping down to the viewer’s right is positive. Posture sampling runs at up to 5 Hz. Select a track with clearly visible shoulders for experimental shoulder rhythm. At least 24 seconds of steady bilateral movement are required. The estimate is cycles of visible movement per minute. Camera movement can interfere. Respiratory rate is outside this alpha.

Audio is converted to mono 16 kHz and analyzed in 100 ms windows. Pitch is limited to roughly 65–400 Hz. Music, noise suppression and overlapping speakers can distort results. The app cannot attribute mixed audio to a face. A caption gap does not establish silence.

## Media compatibility

Open a local MOV, MP4 or M4V file. To use a WebM, select or drop it and choose a **new** MP4 path. Local FFmpeg converts the video to H.264 and available audio to AAC, leaving the WebM intact. You can cancel conversion. The completed playback copy remains at the destination you choose. AVFoundation handles playback and comparison. If native decoding fails before the first sample, the analyzer can use an existing FFmpeg at `/opt/homebrew/bin/ffmpeg` or `/usr/local/bin/ffmpeg`. Video fallback uses in-memory pipes and source timestamps. Audio fallback uses a private temporary unencrypted PCM file, about 115 MB per hour. The app requests cleanup on completion, error or cancellation. A forced quit may leave temporary files. See [retention and recovery](privacy.md) for cleanup rules. Analysis fallback cannot make an unsupported codec playable in AVPlayer.

When Apple Vision cannot allocate a required IOSurface, the CPU fallback can provide **Boxes only**. In this mode graph labels such as **Center X** and **Box width** show position and size as percentages of the image. There are no landmark measurements. Detection can miss faces. Long or high-resolution recordings may require substantial processing time and memory.

## Optional transcript tools

At the end of a live session, let speech finish before saving. Draft text never counts as a confirmed turn. An interrupted finalization can leave the last line missing. Check the transcript against the recording when available.

The transcript editor supports speaker changes across multiple cues, timing edits, splits, merges and undo. Check the JSON preview before exporting. Voice Lab shows tentative groups. Accept or reject each cue and review the chosen names before applying them. Reconfirm roles after assigning names. The app does not assign a face to a voice.


For recordings with multiple audio tracks, choose **Signals → Audio track**. Switching pauses playback and restarts audio analysis. Caption edits and speaker roles are held separately in memory until you close the recording. Add captions or choose **Transcribe on Mac** to request on-device recognition of the selected audio track in the current system language. Verify segment boundaries and label speakers with the pencil in Transcript. Export JSON to retain edits. Edits otherwise last for the current session. VTT voice tags and labels such as `Sam: Hello` work. Meetings JSON uses media-relative seconds in `s` and `e`, text in `t` and optional `sp` or `spk`.

## Voice and sequence search

Open **Voice → Voice groups** to listen to candidate segments in a recording. These experimental groups use spectral similarity and pitch. Different people may sound alike and one person can appear in several groups. Enter a name only for groups you have checked. Preview and apply the proposal to unlabelled lines with sufficient coverage. Existing labels remain unchanged. Export corrected captions to keep them.

**Delivery** uses speaker-labelled caption durations, words, gaps and overlaps to estimate speaking pace, pace changes, handoffs and repeated words. **Changes** locates shifts in pitch and level. Jitter, shimmer and harmonicity require periodic, stable audio. Compression, music and overlapping voices limit their usefulness. The audio timeline represents the mix even with separate caption lanes.

In **Sequences**, try `pause > 2s then higher pitch`, `"budget" + blink` or `goal + pitch`. “Then” requires strictly increasing onset times. A plus sign searches within the chosen window. Use `blink during "budget"` to require overlapping intervals. At a caption boundary, a blink that starts exactly when the caption ends falls outside that caption.

- Try `role:buyer "pilot" + blink track 2 from 0:10 to 1:20`. Role filters apply to assigned captions only. Use `buyer`, `seller` or `unassigned`. A label never identifies a face or gives the speaker ownership of an audio signal.
- Try `source:mic higher pitch` or `source:app pause` in live review. A pause requires measured quiet with audio on both sides. A caption gap describes text coverage only. A sequence cannot mix the microphone with app audio or bridge two visual tracks.
- Select a recording result for a one-second lead-in, clipped at the start of the recording or search range. Bookmark it to mark the exact onset. Save the review before closing to retain those bookmarks.
- **Saved → Save new search** asks before saving query text, including quoted words, and controls in `~/Library/Application Support/Telemio/searches.json`. No search history is recorded automatically. Choose a preset to restore it. Change its settings and choose **Update selected search**, or choose **Delete selected search** to remove it. Presets stay on the Mac until deleted, independently of review history.
- JSON and CSV contain labelled measurements, timestamps, temporary track numbers, input types and assigned caption roles. File names, speaker names, caption text and queries stay out of these reports. Only an explicit transcript export includes the transcript. Timing alone cannot establish cause or agreement.

## Meeting goals and learning

1. Select a goal before opening a recording or choosing a live window. **Goal** offers four presets and a custom objective. For a custom goal, define an optional literal phrase, the speaker side and whether a related action must appear. Without criteria it remains a manual prompt. English presets explain their evidence rules. Turn the strip off in **Signals** at any time.
2. Assign **Me**, **My team** and **Buyer**. Keep observers unassigned. For live speech use **Review line** to confirm and correct an existing line or enter a quote. The strip uses completed words up to the playhead. Talk share uses labelled caption durations and is omitted for live quotes.
3. Replay the evidence for a proposal, buyer response, qualification or reversal. The progress graph follows the order and level of explicit milestones. A question is a suggestion, never a sales forecast. Only transcript content and mapped roles drive these rules.
4. **Review & outcome** covers the whole recording or confirmed live lines. Review separate actions and their proposals, replies, corrections and reversals. Edit the owner and literal deadline. Record a resolved time and time zone only when known. Check each exchange before confirming it for local storage. A saved reference uses the turn timing and a digest of speaker and words. Use history to locate a byte-identical copy of the recording and attach the reviewed, speaker-labelled transcript. Verify the selected audio track before seeking. Changed words or names no longer match. Use **Save review** before switching sources.
5. Set the actual result independently of the proposed step. In **Saved reviews**, update a result after follow-up. Record follow-up and flag conflicting evidence separately. The comparison deduplicates verified sources and shows exclusions. Earlier and later groups each need at least three wins and three losses with usable markers and a distinct date boundary. Results describe the observed reviews only.

A stated need and an expression of interest are separate markers. Neither creates a promise. Click through the proposal, other party’s reply, later qualifications and any retraction. A suggested deadline preserves the actual words, including “Friday at ten”. A calendar time requires independent confirmation. Review each action separately when two promises share one turn. Corrections, exclusions and saved outcomes support retrospective comparisons.

Use the follow-up export in **Review & outcome** for reviewed actions only. Inspect the destination and plain-text fields before exporting. The local JSON includes a key for deduplication. Changing an unanchored manual action or its owner may change that key. Telemio never submits it to a CRM or sends an invitation.

## Optional assistant

Open **Ask AI** at 00:00 to review a short recording or the first two minutes of a longer one. At other positions the default is the last two minutes. Change the range to **Whole recording** to include later turns. The panel shows which lines fit the request limit. During live capture, only completed turns through the frozen playhead are available. Use **Just my question** for general coaching without any caption, name or measurement.

- **On Mac** uses Apple Intelligence on supported Macs running macOS 26 or later with the system model available. Choose **Ask on this Mac** to run the selected request locally. For long selections, shorten the window or uncheck lines.
- **Local server** uses an existing llama.cpp server on this Mac. Enter its loopback port and model alias. The app calls only `127.0.0.1` for that provider and has no automatic cloud fallback. The server and model are separate installations. Check the server’s own logging settings.

- **ChatGPT** loads available models for the connected account automatically. Use **Load available models** to retry if needed. For a new account, sign in through the system browser before capture. Credentials stay in Keychain. Choose the model and a supported reasoning level. Requests may use account credits.

For ChatGPT or a local server, select captions and optionally include measured signals and goal markers. Choose **Review & send…** to inspect the destination and request. Check the permission box, then send. Changing the request requires a new review. Raw audio, video and saved notes stay out of these requests. Check cited times in the recording.

**Meetings** connects to a read-only local service at `http://127.0.0.1:8797` by default. The selected media is temporarily copied locally, with an 8 GiB limit. Unsynchronized wall-clock captions are omitted. A crash may leave a temporary copy.

For wording suggestions, choose **Reactions → Review wording on Mac** or **Ask AI → Wording**. Select the relevant transcript lines. A topic is optional on the Mac and required for the other providers. Use a term that appears in the captions. Inspect the provider, model, reasoning choice and outgoing request. Changing the request invalidates approval. A returned suggestion must cite a selected turn and quote it exactly. Check that the interpretation fits, then accept it separately. A failed or cancelled request leaves local playback and existing annotations available.

## Jev sales review

**Use Jev for one turn at a time.** Use Ask AI’s other providers for free-form writing or long meeting summaries. Jev returns a choice from a short list. Telemio supplies the follow-up question locally.

1. Open a captioned recording. From **Sales coach**, right-click a moment and choose **Review words near this moment with Jev**. The **Jev** button starts near the playhead. **Ask AI → Jev** opens the same review. Live review uses a snapshot of completed captions from the last 30 seconds.
2. Check the selected words. **Preview prompt** works without an account or network request. Add the previous and next caption only when you need context, for example to see which proposal “Yes, that works” refers to. Check for identifying information in the words.
3. Open **Settings → Jev**. Create a key in the [TypeSafe console](https://console.typesafe.ai), paste just the key, enable manual reviews and save. Saving makes no API call. Replace it by saving a new key, or choose **Remove key** to delete the local copy and disable Jev. Revoke the key separately at TypeSafe if needed.
4. Choose **Review request…** to see the exact JSON and the estimated reservation. Check permission and select **Send once to Jev**. A cached result appears without another request. Return to the timestamp to verify the words.

### How the prompt works

Each request sends one target and up to two neighboring turns in a shared text state. The [Choice questions](https://docs.typesafe.ai/primitives/choice) distinguish the target’s words from context. The model can choose “unclear” for each question.

| Question | Example | What to check |
| --- | --- | --- |
| Sales exchange | “How much does it cost?” vs. “That exceeds our budget.” | A request for information and an objection merit different follow-ups. |
| Topic | “Legal needs to review the terms.” | Check whether approval, timing or another requirement is explicit. |
| Stated reaction, optional | “I’m concerned about migration.” | The selected speaker must describe their own reaction. Jev and the local wording check must agree. |

The app withholds weak choices. Display thresholds of 0.75 for sales and topic and 0.85 for reaction are initial review settings in code, without a measured accuracy guarantee. No automatic assignment to a face, saved annotation, goal completion or deal status follows from a result.

### Usage limits

- **No background requests.** Loading, indexing, scrubbing, playback, key changes and previews cost no Jev calls. A reviewed request batches all questions. The app makes no automatic retry or provider fallback.
- **Local caps.** The defaults allow 10 attempts per UTC day and reserve up to 100,000 input tokens per UTC month. The ledger is shared by Telemio builds and keys under the same macOS user. Changing keys or removing one preserves usage. The caps cannot control other apps, devices or the provider’s invoice.
- **Accounting.** The body is limited to 8,192 bytes. Each caption is limited to 2,048 UTF-8 bytes. Oversize input is rejected. Before sending, the app reserves the JSON byte count plus 512 tokens as a conservative estimate. A valid reply replaces the reservation with TypeSafe’s input token count. Actual usage can differ from the estimate. Unconfirmed requests keep their reservation through month end.
- **Reuse.** Telemio holds up to 64 results in memory. Identical request bytes within the same transcript revision and settings can reuse a result. Changing captions, options or settings, or restarting the app, can require another call.
- **Example.** At the published [TypeSafe price](https://typesafe.ai/pricing) of $0.042 per million input tokens, 100,000 reported tokens cost about $0.0042. Output tokens are currently free. Check your console for account-wide usage and current pricing.

## Storage

New installations start with unencrypted reviews at `~/Library/Application Support/Telemio/reviews.json`. If you upgrade from LieToMe, Telemio uses the existing reviews file in place until a Telemio archive exists. Titles, notes, bookmarks, outcome, verified action details, turn references and milestone labels can be sensitive. Automatic quote text, frames and audio stay out of that file. **Saved reviews → Local history privacy** lets you protect reviews and saved searches independently using this Mac’s Keychain. Choose **Encrypt**, check the new data, then choose **Remove original** to clean up the old plaintext. The original remains until you take that separate step. There is no automatic recovery if the key is lost. Saved participant annotations have a separate encrypted store. Exported transcripts and snapshots are unencrypted. A snapshot includes the video frame and source name. Check it before sharing.

## Command line

For structured scan metrics, automated seeks and live export, see the [metrics interface](metrics.md). See [test coverage](coverage.md) for the separate Swift report.

Run these commands from a built checkout. Substitute your own path. The snapshot command writes a new PNG and will not overwrite a file.

```sh
app=dist/Telemio.app/Contents/MacOS/Telemio
"$app" --analyze /path/to/recording.mp4
"$app" --snapshot /path/to/recording.mp4 16.4 /tmp/replay.png /path/to/captions.srt
"$app" --snapshot-track /path/to/recording.mp4 16.4 /tmp/track.png auto /path/to/captions.srt
"$app" --analyze-audio /path/to/recording.mp4
"$app" --analyze-audio /path/to/recording.mp4 /path/to/captions.srt /tmp/changes.csv "pause > 2s then higher pitch"
"$app" --preview /tmp/source-chooser.png
```

The caption path is optional for snapshots. For a focused snapshot, use a visible track number or use `auto` to select the widest detected face at that instant. The command exits with code 3 if no requested track is available. Snapshot analysis stops at the displayed frame while audio covers the recording. Audio reports accept an optional CSV or JSON destination after the transcript path. The final search expression is optional. Outputs use new filenames.

The snapshot renders the native SwiftUI replay view using the decoded frame at or before the requested second, the detector results and the measured audio from that file. Menus are represented by their labels and the movement list is shortened for a fixed-size image. The source chooser uses a decorative waveform in the Telemio wordmark.

## License

The application and source are provided under [GNU GPL version 3 only](../LICENSE). The [interview](https://commons.wikimedia.org/wiki/File:Interview_with_Antti_Pulkkinen_3.ogv) visible in the README screenshot is credited to NASA/Goddard Space Flight Center. The interview is used to show the software in operation. No endorsement is implied.
