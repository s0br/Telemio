# Telemio · Adaptive coaching implementation plan

## 1. Establish the comparison

Keep build 18, its meeting example and the independent performance checkout intact. Give each worker a branch and a separate worktree. Use only invented examples and minimal type definitions in coding model prompts. Review patches before integration. Check visual evidence, sales advice and latency independently.

## 2. Implement six parallel workstreams

| Workstream | Deliverable | Acceptance check |
| --- | --- | --- |
| Speech | Adjustable local speech endpoint timing, finalization and backlog measurements | Short pauses close a window. Clock gaps restart it. Draft text cannot change the goal or prompt. |
| Dialogue | Goal-specific questions that account for prior objections, replies and explicit feedback | Different buyers, later turns, revisions or unrelated goals cannot contaminate the cited exchange. |
| Evidence | Selected-person changes over time, correlated words, visual measurements and meeting audio | Require exact source frames and sufficient observations. Distinguish reviewer notes, uncertain wording and observed changes. |
| Attribution | Recurring speaker suggestions with independent supporting turns | Refuse overlapping faces, gaps, ambiguous matches and scene changes. Keep role assignment manual. |
| Models | Optional, bounded on-device assistance and a reviewed external path | Local fallback remains usable. Cancellation, duplicates, invalid responses and missing devices must never trigger a cloud request. |
| Performance | Audit concurrent decoder, analysis and audio changes | Retain independent reference paths. Reject unmeasured shortcuts, forced device changes and loss of tracking fidelity. |

## 3. Integrate in dependency order

1. Connect speech metrics, user settings and native posture diagnostics.
2. Connect goal context and saved feedback to the completed-turn selection policy. Present the local answer first, then allow on-device assistance if enabled.
3. Attach evidence to its source turns. Suppress duplicate timeline questions in the sidebar and allow the operator to replay the relevant exchange.
4. Invalidate pending work when the operator seeks, changes roles, changes audio tracks, closes the source, changes preferences or stops capture.
5. Check the measurement and release tools against the new modules.

## 4. Verify the integrated app

Run the focused tests and the complete offline suite. Repeat the recording workflow on a permitted clip. Compare the same source, settings and measurement conditions with build 18. Distinguish recognition delay, coach processing time, UI delivery and physical display latency. Use the signed desktop app to check Vision and the actual controls.

## 5. Package and demonstrate

Rebuild, verify signing and checksums, and exercise the packaged app. Keep original media local. Use a separate private walkthrough with source audio, real captions and source-time replay. Keep private media, logs and account details outside the source package.

## 6. Report evidence by scope

Separate local acceptance tests from permissioned live calls and independent human-labelled accuracy measurements. Report missing signals and skipped checks. Do not equate CPU timing with GPU utilization, or predict sales outcomes from gestures. A publicly distributed build needs a separate publication decision and signing identity.

## Build 19 validation

Six isolated branches covered speech, dialogue, participant evidence, speaker attribution, model selection and performance. The integrated app was tested against scripted conversations and short local recordings. The recordings, timed captions and walkthrough are excluded from the public source manifest.

### What was reproduced

- A corrected transcript removed an obsolete prompt. In a five-turn pilot discussion, the prompt cited the buyer’s measure, earlier objections and the intervening reply. Changing the buyer, abandoning the subject or stopping the session prevents inappropriate reuse.
- A recording with 725 frames and 290 audio windows produced its first prompt after the caption ended at 4.30 seconds. The two replay ranges were 0.00–6.80 and 7.04–15.32 seconds. The inspector held the previous crop for three frames and recovered the same track. Both final audio extracts matched the source at zero lag with correlation above 0.9999.
- The native desktop run on Apple M1 Pro produced 4,799 landmark samples, 1,004 pose observations and 806 paired shoulder readings. All three seeks returned the requested frame. The shoulder control succeeded only after the narrow native crop was given a neutral border. No joints in the border qualify. The recording’s eight additional crop attempts produced no additional pairs.
- The on-device model selected a question with a valid citation for one scripted exchange. Other tests cover timeout, invalid references, interrupted requests and unavailability. No external model received a meeting.
- In the CLI environment the same hardware did not expose image surfaces. The software comparison retained all 725 frames, 4,264 face samples and the same audio measurements. Median indexing time across three runs fell from 8.83 to 8.01 seconds. The first batch took 198 ms versus 178 ms previously. These are short, local measurements and include scheduler variation.

### Where the detectors differ

Each result below compares a native desktop scan with a separate serial Vision scan of the same file. The comparison aligns scene boundaries and geometry before comparing the category, label and onset of a movement within 250 ms. Unmatched events remain in the denominator. F1 measures agreement between implementations. No human labels were used.

The initial serial scan missed some pitch readings when it reused the request handler from the landmark pass. For a missing head angle, a fresh handler now runs the pose request on the same image. The regression checks include the number of finite pitch readings at each timestamp. A second native run produced the following results.

| Recording and path | Frames | Landmarks | Pitch readings | Matched / emitted events | F1 | Wall time |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Group, serial | 725 | 4,798 | 4,035 | 164 / 164 | 1.000 | 58.13 s |
| Group, fresh localization each frame | 725 | 4,798 | 4,035 | 164 / 164 | 1.000 | 15.88 s |
| Group, standard parallel | 725 | 4,799 | 4,032 | 138 / 160 | 0.852 | 16.33 s |
| Second clip, serial | 300 | 1,839 | 1,504 | 40 / 40 | 1.000 | 25.81 s |
| Second clip, fresh localization each frame | 300 | 1,839 | 1,504 | 40 / 40 | 1.000 | 5.86 s |
| Second clip, standard parallel | 300 | 1,841 | 1,508 | 36 / 40 | 0.900 | 6.23 s |

Both parallel paths passed their respective checks on these two clips. The standard path uses a 0.80 agreement minimum. Fresh localization requires 0.999 and equal counts. All six scans preserved the presentation timestamps. The fresh localization and serial scans also agreed on recorded face boxes, quality, and dynamics after removing run-specific IDs and sorting within each frame. The comparisons used a native desktop harness. The terminal-only optional Vision test skips when image surfaces are unavailable.

These timings are single runs, with the serial scan first on each clip. The separate pose pass adds work to serial detection. Do not use the table to infer a general speedup. The earlier experimental native buffer path scored 0.625 on the group comparison. These measurements predate the integrated Core ML and Metal pipeline. Normal hardware-backed scans now support NV12, and the optional metrics flag requests tagged NV12 for a stricter comparison. A separate live video experiment was slower and was excluded.

### Limits of the evidence

The tests do not establish human-rated coaching effectiveness, live-call speech accuracy, physical screen latency, individual speaker identification accuracy or GPU utilization. The desktop results measure a local recording. A permissioned call with real microphones, a held-out reference transcript and independently reviewed annotations is needed to measure those outcomes. The alpha is signed for local development only.
