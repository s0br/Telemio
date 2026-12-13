# Validate observable events offline

Use a local movie you have permission to analyze. Mark each event at the first visible frame, in seconds from the source clock. Label the whole clip for each category you want to score, including stretches of ordinary speech and inactivity. Finish annotation before looking at the app’s results. For accuracy work, use a separate set of recordings for tuning and reserve independent calls for evaluation.

Build the app and run the validator from the project root.

```sh
./scripts/build.sh
dist/Telemio.app/Contents/MacOS/Telemio --validate /path/to/video.mp4 /path/to/annotations.json
```

The command prints a JSON report to standard output. It uses the recording analyzer and requests upper-body tracking when needed. It sends no data to a service and writes no media, annotations or results. To keep a report, redirect standard output to a local file you control.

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
