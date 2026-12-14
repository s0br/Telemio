# Live delivery coaching

## Try it

Choose **Live window** (⌘L) and select **Microphone** for rhythm and pitch cues. Add **App audio** for turn timing. For a replay button, enable instant replay before starting capture. Microphone capture requires macOS 15 or later. Choose the inputs only with permission from everyone involved.

Use **Settings → Coaching** to turn off delivery feedback, change prompt frequency or enable the floating banner. **Essential** keeps repeated-overlap warnings and the highest-priority sales prompts. The default **Balanced** adds reply timing, sustained delivery changes and conversational reminders. **All** also shortens the interval between delivery reminders. The floating coaching banner starts off. Sharing an entire display can reveal it.

## What to expect

| What Telemio observes | Suggested action | How to check |
| --- | --- | --- |
| Two distinct meeting entries overlap an ongoing mic turn in 15 seconds | Give them room. | Look for amber bands across both audio lanes. |
| The mic resumes after a short quiet gap with no meeting reply | Wait a beat. | Listen to the end of your last turn in replay. |
| A mic turn reaches 45 seconds and the mic accounts for more than 72% of measured speech time | Invite a response. | Check the turn length and recent mic share. |
| Voiced energy rises arrive more frequently in two successive five-second windows | Slow down a little. | Compare the displayed change with what you hear. |
| Pitch covers a narrower range in both windows | Vary your emphasis. | Listen for whether the change was intentional. |
| A buyer repeats a concern or a seller changes topic after a direct question | Return to the topic. | Open the source caption or replay it. |
| Other people have taken the last four turns since an earlier contributor spoke | Invite that person to weigh in. | Review their last attributed turn and the intervening exchange. |

A timing warning takes priority. During a measured meeting reply, follow-up prompts wait. Otherwise a repeated issue or skipped question comes first, followed by the ordinary sales question, a participation reminder, then delivery suggestions. Dismiss the current prompt or pause coaching for one minute. The floating banner omits microphone statistics and names from participation reminders.

## How the pieces fit together

1. **Measure each input independently.** On the source clock, the app reads up to two minutes of 100 ms measurements and runs one background calculation at a time. Speech timing uses voiced windows, pauses and measured coverage. It rejects likely copies of one channel on the other. Overlap requires at least 650 ms of intersecting phrases with 350 ms of simultaneous voicing. Mic share divides mic speech time by the sum for both streams, counting overlap on each channel.
2. **Compare with this microphone.** At least three earlier five-second samples form a reference. Both current windows must exceed a minimum size of change and twice the baseline median absolute deviation. Rhythm measures voiced energy bursts. It does not count words. A mic can pick up multiple people. Music, room echo, clipping and call processing can affect both measurements.
3. **Read completed turns.** English rules inspect up to 80 completed captions. Role-based reminders require assigned speakers. In a live review, log or confirm the quote as **Buyer** or **Me**. These roles do not identify individuals. An invitation requires named buyers, two previous turns from the candidate, at least 35 seconds and four subsequent turns involving both sides. Silence alone never qualifies. A check-in links to that person's earlier caption. The suggestion expires within 18 seconds of the latest exchange.
4. **Show evidence near the person.** Corner marks track visible people. Click a colored badge in the preview to pin the track and inspect the wording. A verified link on a recording can show a speaker name or **Pricing question**. **Stated** reflects expressed wording, **Possible** marks tentative wording and **Note** identifies a reviewed annotation. **Speaker?** indicates uncertain association from mouth and audio timing. The floating overlay uses person numbers. Visible movement stays available in the inspector. A head turn cannot establish distraction, interest, agreement or intent.

These features run locally and make no new model requests. Optional replay keeps up to 15 seconds in memory. Losing a capture channel clears the relevant live hints. Stopping capture clears timing state and replay. Recording playback uses caption and reviewed speaker evidence, without treating a mixed recording as separate microphone and meeting channels.

## Verification

Run `./scripts/check.sh` for the native, Swift and Python suites. The new tests use generated measurements, captions and frames. They cover silence, channel loss, delayed copies, stale evidence, input consent, role corrections, source changes, mute controls, replay position, compact layout and ambiguous speaker links.

For a live acceptance check, use a consenting two-person call with headphones. Compare uninterrupted speech, a short acknowledgment, two overlapping entries, and a pause followed by a genuine reply. Repeat on speakers to check for echo. Verify the selected person survives a brief occlusion and that a stale badge disappears. Record false prompts and missed prompts separately. The numerical thresholds are heuristics and have not been calibrated on customer calls.
