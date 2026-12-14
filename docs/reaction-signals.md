# Reaction cues for live calls and replay

## Goal

Help the reviewer find who said what, what changed nearby and what question to ask next. A badge describes a brief event. It does not estimate a person's private feelings, truthfulness, attention or buying intent.

## Implementation order

1. **Define the evidence.** Preserve the distinction between explicit wording, tentative interpretations, reviewer notes and visible changes. Keep each reaction tied to a completed turn or an observed movement. A silent participant can have a visible cue.
2. **Develop independent inputs in parallel.** Extend English phrasing with counterexamples. Compare the application or recording audio with each visible mouth for one turn. Measure nearby pauses, changes in the mix, head movements and posture separately. Detect a possible smile only after a personal baseline, sustained bilateral corner lift and widening.
3. **Integrate by source time.** Prefer verified links. Treat a unique audiovisual match as tentative for that turn only. Hold back unmatched words from faces. Keep them in the conversation timeline. Respect cuts, collisions, stale previews, dropped samples, paused playback, seeks, corrections and explicit dismissals.
4. **Present the result.** Show brief labels on all eligible visible tracks, independent of selection. Use the inspector for the source and follow-up question. A replay button opens the surrounding exchange. Preserve original audio. Keep diagnostics separate.
5. **Audit independently.** Exercise real synchronization code with controlled measurements and test missing data, ties, contrary wording, track reuse, edits, consent and clock skew. Run the project checks and verify an isolated app bundle. Keep recordings and transcripts private.

## Evidence used for head movement

The recorded and live paths share a tilt detector. It compares the line between the eye centers across stable groups of frames on one track. A change of at least 10° can create a replay cue. A tilt carries its own timestamp and scene, and cannot assign a speaker or change a sales goal.

If the 76-point landmark pass omits head pitch, a separate [Vision face pose request](https://developer.apple.com/documentation/vision/vndetectfacerectanglesrequestrevision3) checks that image. A match requires at least 70% intersection over union with no competing overlap of 45% or more in either direction. Failure leaves the pitch absent. The extra request costs processing time. A pitch excursion and return is a possible nod. Visible movements should be checked in context, especially during speech, camera movement or occlusion.

## Validation still needed before treating an estimate as reliable

Use permissioned, independent sales calls and split development and evaluation data by meeting and participant. Have two reviewers separately mark who spoke, the exact words, visible actions, their timing and uncertain cases. Keep optional speaker self-reports separate from observers’ impressions. Score speaker attribution, wording, gestures and transitions individually. Report precision, recall, coverage, abstentions, wrong-person labels, time to first label and stale-label duration by camera size and audio quality. Include silence, off-camera speakers, simultaneous voices, low light, overlapping tiles, edits and screen sharing. Check capture latency and resource use on multiple Macs. Do not turn thresholds or correlation into emotion probabilities.

## Research behind the design

- [Barrett et al., 2019](https://pubmed.ncbi.nlm.nih.gov/31313636/) review how context and individual variability limit inference from facial movements.
- [MELD](https://aclanthology.org/P19-1050/) illustrates combining dialogue context with audio, video and words. Its scripted television conversations do not establish sales-call accuracy.
- [K-EmoCon](https://www.nature.com/articles/s41597-020-00630-y) distinguishes the speaker’s report from the partner’s and observers’ impressions in timed conversational data.
