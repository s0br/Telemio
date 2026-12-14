# Validate observable events offline

Use a local movie you have permission to analyze. Mark each event at the first visible frame, in seconds from the source clock. Label the whole clip for each category you want to score, including stretches of ordinary speech and inactivity. Finish annotation before looking at the app’s results. For accuracy work, use a separate set of recordings for tuning and reserve independent calls for evaluation.

Build the app and run the validator from the project root.

```sh
./scripts/build.sh
dist/Telemio.app/Contents/MacOS/Telemio --validate /path/to/video.mp4 /path/to/annotations.json
```

The command prints a JSON report to standard output. It uses the recording analyzer and requests upper-body tracking when needed. It sends no data to a service and writes no media, annotations or results. To keep a report, redirect standard output to a local file you control.

## Review wording and track links

Use `--validate-wording TRANSCRIPT LABELS.json` for expressed wording. A reference contains `schemaVersion` 1, `labelProvenance` set to `independent_human_dual_blind` only when that review was actually performed, and `wording` rows with zero-based turn indices and label arrays. Empty arrays are reviewed negatives. An optional `accepted` array compares reviewer decisions separately. No internal emotional state is a reference label.

Use `--validate-links REFERENCE.json OBSERVED.json` for anonymous timed links. Each file contains `schemaVersion` 1 and `links` rows with start and end seconds, epoch and positive call-local speaker and track numbers when known. The reference carries label provenance and a tolerance in seconds. Leave uncertain links unassigned. Report precision and coverage separately. A run without independent labels cannot establish real-world accuracy.

For shoulder comparisons, optional `referenceTrace` samples on the reference window use source seconds and normalized midpoint y values. These describe visible motion only. Keep private reference streams and adjudication notes outside the published source.


## Annotation format

The following numbers illustrate the file format. Replace them with independent observations from the same recording.

```json
{
  "toleranceSeconds": 0.25,
  "categories": ["blink", "headNod", "headShake", "sustainedOpening", "handNearFace", "yawn"],
  "events": [
    {"category": "blink", "start": 2.14},
    {"category": "headNod", "start": 5.2},
    {"category": "sustainedOpening", "start": 8.4},
    {"category": "handNearFace", "start": 12.73},
    {"category": "yawn", "start": 18.1}
  ],
  "shoulderWindows": [
    {"track": 1, "start": 0, "end": 24.75, "cycles": 6}
  ]
}
```

- Include `events` even when empty. If `categories` is omitted, only categories appearing in the labels are scored. An explicit category with no labels tests for false positives. Only declare it if the entire clip was checked.
- Optional `track` on an event is a positive temporary video-track number. Supply it for every label in that category or none. With track IDs, a detection on another track cannot match the label. All detections in that category across the recording still count toward precision. Without track IDs, matching uses time alone and may match the wrong person in a grid. Prefer single-person clips for blinded timing work. Track numbers can change across cuts or versions.
- The onset tolerance defaults to 0.25 seconds and accepts 0–2 seconds. Choose the tolerance in advance. Use a tighter interval to test short changes. Annotation files are limited to 4 MiB.
- Categories are `blink`, `headNod`, `headShake`, `headMovement` (nod or shake), `sustainedOpening`, `handNearFace` (either wrist approaching the face) and `yawn`. The optional `yawn` comparison uses the same sustained-opening markers against human yawn labels. It measures exploratory agreement only. Speech can also produce prolonged mouth openings. Never pool overlapping category results.
- Omit `shoulderWindows` unless you counted visible bilateral shoulder cycles in the stated interval. Use a stable track and sorted non-overlapping windows of 24–25 seconds. A 24.75-second window fits the rolling estimator well. Fractional cycles are allowed. Compare the reference rate of 60 × cycles / duration with the measured cycles per minute. Missing pose data, unstable geometry or short coverage can leave a window unmeasured. No respiratory rate is inferred.

## Interpreting the report

For each category, sort labels and detections by onset within each track if specified. Pair the earliest eligible onsets within the tolerance once each. This maximizes the number of chronological matches under a fixed tolerance. A nearby duplicate counts as a false positive unless it independently matches another label.

Precision is matched / predictions. Recall is matched / referenceCount. The report gives both denominators, missed labels, false positives, mean and 95th-percentile absolute onset errors, and signed mean error in milliseconds. A positive signed error means detections ran late. Undefined ratios and timing errors are omitted.

`availableFrames` counts frames containing usable input for a category on at least one track. A box-only detector cannot support facial measurements. Unsupported categories carry the reference count and an explicit status without fabricated scores. When coverage is partial, misses outside the usable frames still count. Record coverage alongside accuracy. Inspect separate results for lighting changes, oblique views, small tiles, cuts and ordinary speech.

The shoulder summary includes only windows with an actual estimate in its average absolute error. Report `shoulderWindowsMeasured` alongside the total number of requested windows. A single run cannot establish performance across devices or people.

## Independent tile labels and review agreement

For a grid, prefer a normalized tile over an internal track number. Coordinates start at the top left of the upright video. Use a tile on every event of the same category and omit `track`. The validator uses the displayed frame at onset, up to 150 ms old. Exactly one face must have at least 75% of its box inside the tile. A missing or ambiguous assignment marks that category `unmapped` and withholds its accuracy scores. Global cuts separate matching epochs. Track IDs are never reused in a scan.

The optional `reviewers` object holds two independent blind annotations of the same subset. Use `events` for the final adjudicated decisions. Fix the subset, tolerance and conditions before looking at detections. Record the held-out call split and the adjudication process separately. This example illustrates the schema.

```json
{
  "categories": ["blink"],
  "events": [{"category":"blink","start":1.02,"tile":{"x":0,"y":0,"width":0.5,"height":1}}],
  "reviewers": {
    "first": [{"category":"blink","start":1.00,"tile":{"x":0,"y":0,"width":0.5,"height":1}}],
    "second": [{"category":"blink","start":1.04,"tile":{"x":0,"y":0,"width":0.5,"height":1}}]
  },
  "conditions": [
    {"kind":"speech","start":0,"end":2},
    {"kind":"control","start":2,"end":4}
  ]
}
```

Reviewer agreement pairs each first-set onset with the earliest unused compatible second-set onset in tolerance. If the two reviewers used tiles, their intersection over union must reach 0.5. The onset F1 score is twice the match count divided by the combined label count. Empty sets on both sides or incompatible scope leave agreement undefined. Scores for the analyzer always use the adjudicated labels.

Condition windows are sorted, non-overlapping and half open. Use `control`, `speech`, `laughter`, `drinking`, `partialFace`, `lowLight`, `smallTile`, `oblique`, `cameraMotion` or `cut`. An onset belongs to the window containing its start. Each window has separate coverage and one-to-one scores. A prediction and label on opposite sides of a boundary may match only in the full-call report.

Each category now includes per-track visible, eligible and abstained frame counts, distinct associated pose samples and calibrated seconds. Seconds sum adjacent eligible measurements **per track**. Dropouts, long gaps and source cuts break continuity. Repeated poses add no time. Eligible minutes are calibrated seconds divided by 60. A zero time denominator leaves false positives per eligible minute undefined. The p50 and p95 onset errors use nearest ranks. Legacy explicitly declared negative controls still count false positives. Omitted categories are never treated as controls.

Signal exports retain start, end and observed peak times. They add a temporary source epoch, typed event category, confirmation time and optional observed recovery. A held movement reports the strongest sample through confirmation. A complete blink or other return cycle is confirmed on its return frame. The full recording overview can navigate confirmed markers across the completed scan. Playhead-limited context excludes markers whose confirmation lies ahead of it.
