![Telemio · Video, voice and words in sync · Public alpha for macOS](docs/images/telemio.png)

# Telemio

**Replay the moment a conversation changed.** Telemio is a native Mac app that puts facial movement, voice changes and spoken words on one timeline. Open a recording or follow a live window. Pick a moment, slow it down and hear what came next.

[Build the alpha](#build-the-alpha) · [User guide](docs/guide.md) · [Metrics](docs/metrics.md) · [Report a problem](https://github.com/s0br/Telemio/issues/new/choose) · [GPLv3](LICENSE)

![Telemio replaying a NASA interview with a tracked face, audio timeline and meeting goal](docs/images/replay.jpg)

*Telemio running on a [NASA Goddard interview](https://commons.wikimedia.org/wiki/File:Interview_with_Antti_Pulkkinen_3.ogv). This capture used the face-box fallback. Its two graphs show horizontal position and box width.*

## Ask a better follow-up

A buyer has named a success metric. You offered a smaller rollout, and the price came up again. **Sales coach** can connect those turns to **Start a pilot** and suggest one question while the conversation is still happening. Click **Why ask?** to check the exchange, or **Replay** to hear it in context.

![The live pricing prompt and its five supporting turns](docs/images/coach.png)

*Native views with scripted captions. The local rules produced this question. No AI account is required.*

Use **Settings → Coaching** to adjust when captions finish, turn on the floating prompt or opt into on-device question selection. Saved ratings can change future wording. [Implementation and verification plan](docs/adaptive-coaching.md)

## Catch a change while you talk

Choose **Microphone** in a live window to compare rhythm and pitch range with your earlier delivery. Add **App audio** to see when voices overlap or when you resume speaking before a reply. A single prompt explains what changed. With instant replay enabled, listen back to the last 15 seconds.

Click a participant badge to inspect the source of a question, a stated reaction or a reviewer note. A **Speaker?** label keeps uncertain timing matches visible. [Live coaching examples and limits](docs/live-delivery.md)

## Follow one person through a conversation

**New in 0.6.0 alpha.** Click a face in a recording to pin its close-up. If tracking drops, the inspector keeps the last clear frame with its timestamp or follows visible motion under **Zoom only**. Measurements resume when the selected track returns. Set a loop around a moment, check the words and listen to it again at half speed. With a speaker-labelled transcript, Telemio can flag a statement such as “I’m frustrated with setup.” You can correct the label, dismiss it or connect that turn to a visible track after checking the recording.

![Telemio’s reaction timeline, speaker captions, audio and optional sales goal, rendered using generated dialogue](docs/images/reactions.jpg)

*This example uses scripted captions and synthetic voices. The interface is a native render. A labelled turn remains unlinked until a reviewer identifies the speaker in that frame.*

**Reactions** in the right sidebar separates what people said from visible changes. Select a person to inspect the evidence. **Speaker?** marks an experimental match between lip motion and the recording or application audio. Repeated matches on one continuous track can support the timing hint. You still choose the speaker. [How labels work](docs/reaction-signals.md)

Try `frustrated then interested topic:setup within 20s` in **Sequences** after reviewing both turns. Follow the timestamps back to the exchange. **Meeting goals** separately tracks what each side said, which next step was accepted and what still needs clarification. Changing a reaction leaves the sales outcome alone.

## Find a moment worth replaying

Suppose a customer pauses after you mention pricing. Open **Sequences** and search for `pause > 2s then higher pitch`. Select a match to hear the lead-in. Step through the video, check the caption and bookmark the response.

| What you want to check | Where to look |
| --- | --- |
| What moved while someone spoke? | Click a face to open **Pinned zoom** and **Signal history**. Scrub through synchronized brow, eyelid and mouth changes when landmarks are available. **Compare** puts two frames side by side. |
| Where did delivery change? | **Voice** shows pitch, level, pauses and changes in pace. Review experimental voice groups before applying names to captions. |
| What happened just before a question? | **Moments** searches captions, movement and bookmarks. **Sequences** finds changes that occur together or in order. |
| What did the buyer agree to? | **Goal** follows the words of speakers you assign. Check the proposal, reply, owner and date against the recording. |

### Use it on a sales call

Open **Sales coach** to replay a question about pricing, rollout or next steps. Check the exact wording and try a follow-up. Switch to **Observations** for individual movements or open **Diagnostics** to inspect the measurements.

Choose a goal such as **Start a pilot**. Assign your team and the buyer, leaving observers unassigned. As the call plays, the goal strip shows the latest evidence, missing details and a question you could ask next.

For example, a buyer might ask to try the product without naming a kickoff date. Click the milestone to replay the exchange. In **Review & outcome**, correct the proposed next step and confirm what to save. After follow-up, record the real outcome. **Saved reviews** compares patterns across calls once you have enough labelled wins and losses.

Track several actions independently. Replay a counteroffer, correct the person responsible, and keep the literal deadline separate from any calendar date you confirm. A custom objective can look for a phrase from a chosen side. Meeting goals are optional. Open **Settings** (⌘,) and choose **Coaching** to toggle goals, face boxes and labels. **Performance** controls the number of workers and the preferred compute device for the next recording.

## Build the alpha

Use an **Apple Silicon Mac running macOS 14 or later**, Xcode with the macOS 15 SDK or newer, and stable Rust with Cargo. Install FFmpeg for WebM import, fallback decoding and the timing tests.

```sh
git clone https://github.com/s0br/Telemio.git
cd Telemio
./scripts/check.sh
./scripts/build.sh
open dist/Telemio.app
```

The default build is ad hoc signed. It has no Apple notarization. See [packaging and verification](docs/distribution.md) for clean builds and release checks.

- **Recording** — Press ⌘O or drop a movie and an optional SRT, VTT or timed JSON transcript together. WebM import creates a separate MP4 copy. On supported Macs you can also transcribe locally.
- **Live window** — Press ⌘L and choose a window. App audio, microphone input, transcription and 15-second instant replay are opt-in. Use ⇧⌘. to stop capture in Telemio.
- **Playback** — Press Space to pause, ← or → to step one frame, ⌘B to bookmark and ⌘F to search.

## A question you can use on the call

When a speaker says “That’s over our budget,” **Sales coach** can suggest “What range has been approved, and what should we include first?” Open **Why ask?** to check the speaker’s words or replay the exchange. Suggestions use completed English captions or quotes you log. They run locally without a model account. The floating call overlay is opt-in.

- **Turns** lists possible objections, approval steps, pricing questions and follow-ups. Assign speaker roles to check for replies. The recording list spans the full file. A live prompt uses only completed speech through the current time.
- **Pin a face → Insights** brings reviewed words, visible changes and meeting audio together at their source times. Timing guesses stay separate from confirmed links.
- **Ask AI** starts locally with the quoted turn. Going to Jev or ChatGPT requires choosing a destination and reviewing the request.
- **Saved reviews → Compare calls** shows feedback on prompts and compares reviewed examples across distinct meetings. Save the review to keep ratings.

[Set up real-time coaching](docs/guide.md#real-time-coaching)

## Privacy and interpretation

Core analysis runs on your Mac without an account. Get permission from everyone involved before capture. App audio can include other windows of the same app. The optional replay buffer stays in memory and clears when you stop. Saved notes, reviews and exports can contain sensitive information.

**Ask AI** supports Apple Intelligence on compatible Macs, a local llama.cpp server and ChatGPT. Start at 00:00 to review the opening of a recording or choose **Just my question** for general coaching. **Reactions → Review wording on Mac** suggests labels with exact quotes and a follow-up question. Each annotation takes a separate human decision. Inspect the selected captions and measurements before sending to a server. Choosing ChatGPT sends that selection and your question to OpenAI. Raw audio and video stay out of assistant requests.

**Jev** is an optional sales classifier. Open **Sales coach → Jev** or **Ask AI → Jev** and preview a turn for free. To send a request, add a TypeSafe API key under **Settings → Jev** and enable manual reviews. One approved call checks the sales exchange, its topic and optionally a stated reaction. The default limits are 10 requests per UTC day and 100,000 input tokens per UTC month on this Mac. [Setup, prompts and cost controls](docs/guide.md#jev-sales-review)

A change in pitch or facial movement is a reason to replay a moment. It cannot establish deception, emotion, intent or agreement. Tracks are temporary, and the meeting audio may contain several voices. Missing measurements appear as gaps.

## Verify a recording

The local test interface drives the same session as the app. It writes aggregate JSON to standard output and exits. A requested signal that the Mac cannot measure fails the check. No network listener or account is needed.

```sh
./scripts/run-scenarios
./scripts/check-transcripts.sh
dist/Telemio.app/Contents/MacOS/Telemio --metrics "$CLIP" \
  --require-landmarks --require-audio --seek 1.4,0.7 --timeout 240
```

Use a permitted recording longer than 1.4 seconds for the last command. Check the [measurement guide](docs/metrics.md) for track selection, repeated benchmarks, reference labels and failure codes. Scanning a dense grid can be slower than playback. Detector experiments stay opt-in until measured against independent annotations.

[Workflow checks](docs/ui-journey.md) · [Live hardware protocol](docs/hardware-lab.md) · [Voice validation](docs/voice-validation.md) · [Storage and deletion](docs/privacy.md) · [Test coverage](docs/coverage.md)

## Contribute

The [SwiftUI app](Sources/Telemio) handles playback, window capture and Apple Vision. The [Rust engine](engine/src) handles track assignment, temporal baselines and audio measurements. The [C interface](Sources/CMotion/motion.h) connects them.

Useful reports include a timestamp, input format, Mac model and what you expected to see. Keep private footage and transcripts out of public issues.

[Testing guide](CONTRIBUTING.md) · [Offline measurement validation](docs/validation.md) · [Suggest a feature](https://github.com/s0br/Telemio/issues/new/choose)
