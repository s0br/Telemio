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
