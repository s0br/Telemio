# Check voice grouping and audiovisual timing

In **Voice analysis → Voice groups**, listen to the recording and enter a name only for a group you recognize. Preview labels, accept or reject individual lines, undo choices with ⌘Z, then confirm accepted labels. Skipped, ambiguous and overlapping lines remain unassigned. Existing labels stay intact. Assign meeting roles separately. The group score measures acoustic separation. It cannot verify identity.

## Local evaluation

Run the built executable with a local AVFoundation-readable movie and independent annotations. Use consented recordings. Keep annotations private and outside the repository.

~~~sh
Telemio --validate-voice movie.mov labels.json > scores.json
~~~

~~~json
{
  "audioTrack": 1,
  "speech": [
    {"start": 0.1, "end": 2.6, "speaker": 1},
    {"start": 2.4, "end": 5.2, "speaker": 2}
  ],
  "corrected": [
    {"start": 0.1, "end": 2.6, "speaker": 1},
    {"start": 2.5, "end": 5.2, "speaker": 2}
  ],
  "sync": [
    {"start": 0, "end": 2.2, "target": {"x": 0.25, "y": 0.44}},
    {"start": 2.2, "end": 5.2}
  ]
}
~~~

* Use seconds on the media timeline and positive integer labels local to the recording. Supply the full reference in `speech` with silence left empty. Overlap between speakers counts. A speaker cannot overlap themselves. `audioTrack` is one-based and defaults to 1.
* Optionally supply an independently corrected set of intervals using the reference IDs in `corrected`. Omit it if unavailable. The evaluator does not import private app history.
* Omit `sync` to skip video analysis. Otherwise provide sorted, non-overlapping 2–12 second windows. Place `target` inside the visible speaking face at the first usable frame, normalized from the upper left of the displayed frame. Omit the target for negative examples such as offscreen speakers, dubbing, still photos, tile swaps and simultaneous speech. A candidate on a negative example counts as incorrect. Use `"exclude": true` only for unusable annotations. Exclusions are counted separately.
* Limit annotations to 4 MiB, 40,000 reference intervals, 512 reference speakers, 100,000 corrected intervals, 32 simultaneous speakers per set and 2,000 windows. Exit 0 returns schema version 1 aggregate JSON. Exit 1 indicates invalid annotations or unavailable media. Exit 2 indicates incorrect arguments.

## Interpret the scores

`before` compares acoustic turns with the reference using one optimal one-to-one mapping of anonymous groups across the whole recording. Unassigned active turns count as speech and cannot match a speaker. `after` compares supplied corrections directly with the reference. Error rate equals missed, false-alarm and confused speaker-seconds divided by reference speaker-seconds. Two overlapping speakers contribute two speaker-seconds per second of overlap. A negative `errorRateChange` means correction reduced error. Undefined rates are omitted.

The optional `sync` experiment compares lip opening against the audio envelope at 100 ms steps within ±300 ms. Positive lag means video trails sound. It requires stable tracking, variation, substantial coverage and a clearly separated match. It can still match an unrelated motion. Precision measures correct candidates divided by all candidates. Coverage measures candidates divided by non-excluded windows. Abstentions include missing landmarks. Check `landmarkWindows` before interpreting low coverage.

Scores contain no media, names, transcript, paths, boxes or track IDs. The experiment discards face geometry after each window and cannot assign names or roles. Automated facial suggestions stay off. The deterministic tests check timing, accounting and abstention behavior. Real accuracy requires independent labels on representative recordings.
