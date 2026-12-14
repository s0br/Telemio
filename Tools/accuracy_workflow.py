#!/usr/bin/env python3
"""Local blind two-reviewer labeling, adjudication, split-freeze & redacted scorecard CLI.

Enforces Phase 2 Area 3 accuracy integrity rules:
- Pins local media inputs strictly by SHA-256 digest (no raw private paths in exports).
- Freezes whole-call and participant-disjoint train/dev/holdout splits.
- Requires blind independent human annotation (Reviewer A and Reviewer B) before any
  Telemio output is shown; rejects missing provenance or Telemio/model/consensus/synthetic labels.
- Computes inter-reviewer onset F1 & tile IoU agreement and exports unresolved conflicts for
  human adjudication.
- Produces adjudicated reference JSON directly compatible with `Telemio --validate`,
  `--validate-voice`, and `--validate-captions`.
- Exports redacted aggregate scorecards compatible with `.build/mission/scorer.py`, keeping
  synthetic engineering checks strictly separate from real-world accuracy (marking real-world
  gates BLOCKED when genuine independent human labels are absent or under-powered).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import random
import re
import sys
from pathlib import Path
from typing import Any, Dict, List, Mapping, Optional, Sequence, Set, Tuple

sys.dont_write_bytecode = True

SUPPORTED_VISUAL_CLASSES = (
    "blink",
    "headNod",
    "headShake",
    "sustainedOpening",
    "handNearFace",
)
EXPLORATORY_VISUAL_CLASSES = ("yawn",)
ALL_VISUAL_CLASSES = SUPPORTED_VISUAL_CLASSES + EXPLORATORY_VISUAL_CLASSES

CONDITION_KINDS = (
    "control",
    "speech",
    "speechOverlap",
    "laughter",
    "drinking",
    "partialFace",
    "occlusion",
    "glare",
    "crossing",
    "lowLight",
    "smallTile",
    "oblique",
    "cameraMotion",
    "cut",
    "noFace",
)

ALLOWED_BLIND_PROVENANCES = {"independent_human_blind"}
ALLOWED_ADJUDICATED_PROVENANCES = {"independent_human_dual_blind"}
FORBIDDEN_PROVENANCES = {
    "",
    "telemio",
    "telemio_output",
    "agent_consensus",
    "consensus",
    "ai_model",
    "model",
    "llm",
    "auto",
    "machine",
    "synthetic",
    "synthetic_engineering",
    "unverified",
}

PARTICIPANT_RE = re.compile(r"^P[1-9][0-9]*$")
TOKEN_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")

# Redaction patterns aligned 1:1 with .build/mission/scorer.py
REDACTION_STRING_PATTERNS: Tuple[Tuple[str, re.Pattern[str]], ...] = (
    ("private_path_unix_users", re.compile(r"(?<![A-Za-z0-9_])/(Users|home)/[^\s\"',;)}\]]+")),
    ("private_path_macos_tmp", re.compile(r"(?<![A-Za-z0-9_])/private/var/folders/[^\s\"',;)}\]]+")),
    ("private_path_file_uri", re.compile(r"file:///(Users|home)/[^\s\"',;)}\]]+")),
    ("private_path_windows", re.compile(r"(?<![A-Za-z0-9_])[A-Za-z]:\\Users\\[^\s\"',;)}\]]+")),
    ("raw_transcript_srt", re.compile(r"\d{2}:\d{2}:\d{2}[,\.]\d{3}\s*-->\s*\d{2}:\d{2}:\d{2}[,\.]\d{3}")),
    ("raw_transcript_vtt", re.compile(r"(?m)^\s*WEBVTT\b")),
    ("raw_transcript_dialogue", re.compile(r"(?m)^[A-Z][A-Za-z0-9_ ]{1,24}:\s+\S.+\n[A-Z][A-Za-z0-9_ ]{1,24}:\s+\S+")),
    ("secret_bearer_token", re.compile(r"\bBearer\s+[A-Za-z0-9\-._~+/]{12,}=*")),
    ("secret_openai_key", re.compile(r"\bsk-[A-Za-z0-9]{16,}\b")),
    ("secret_google_key", re.compile(r"\bAIza[0-9A-Za-z\-_]{20,}\b")),
)

PRIVATE_PATH_RE = re.compile(
    r"(?<![A-Za-z0-9_])/(Users|home)/[^\s\"',;)}\]]+"
    r"|(?<![A-Za-z0-9_])/private/var/folders/[^\s\"',;)}\]]+"
    r"|file:///(Users|home)/[^\s\"',;)}\]]+"
    r"|(?<![A-Za-z0-9_])[A-Za-z]:\\Users\\[^\s\"',;)}\]]+"
)

FORBIDDEN_REDACTION_KEYS = frozenset({
    "transcript",
    "transcripts",
    "rawtranscript",
    "raw_transcript",
    "captiontext",
    "caption_text",
    "rawcaptions",
    "raw_captions",
    "utterance",
    "utterances",
    "dialogue",
    "speechtext",
    "speech_text",
    "quote",
    "quotes",
    "verbatim",
    "srt_text",
    "vtt_text",
    "raw_notes",
    "api_key",
    "apikey",
    "secret",
    "password",
    "authorization",
    "tile",
    "width",
    "height",
    "text",
})


class WorkflowError(ValueError):
    """Raised on validation, provenance, split-leakage, or privacy violations."""


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def _require(cond: bool, msg: str) -> None:
    if not cond:
        raise WorkflowError(msg)


def _check_token(value: Any, field: str) -> str:
    _require(isinstance(value, str) and bool(TOKEN_RE.fullmatch(value)), f"Invalid {field}: must match {TOKEN_RE.pattern}")
    return value


def _check_participant(value: Any, field: str = "participant") -> str:
    _require(
        isinstance(value, str) and bool(PARTICIPANT_RE.fullmatch(value)),
        f"Invalid {field}: must be an anonymous local ID like P1, P2 (never personal names)",
    )
    return value


def _check_sha256(value: Any, field: str = "mediaSha256") -> str:
    _require(isinstance(value, str) and bool(SHA256_RE.fullmatch(value)), f"Invalid {field}: expected 64-char hex sha256")
    return value


def _check_provenance(doc: Mapping[str, Any], allowed: Set[str]) -> str:
    raw = doc.get("labelProvenance")
    _require(isinstance(raw, str), "Missing required labelProvenance field")
    norm = raw.strip().lower()
    _require(norm not in FORBIDDEN_PROVENANCES, f"Forbidden labelProvenance: {raw!r}")
    _require(norm in allowed, f"Unexpected labelProvenance {raw!r}; expected one of {sorted(allowed)}")
    if doc.get("syntheticEngineeringOnly") is True:
        raise WorkflowError("Synthetic engineering fixtures cannot enter the independent human labeling workflow")
    return norm


def _valid_tile(tile: Any) -> bool:
    if not isinstance(tile, Mapping):
        return False
    try:
        x = float(tile["x"])
        y = float(tile["y"])
        w = float(tile["width"])
        h = float(tile["height"])
    except (KeyError, TypeError, ValueError):
        return False
    if not all(math.isfinite(v) for v in (x, y, w, h)):
        return False
    return x >= 0.0 and y >= 0.0 and w > 0.0 and h > 0.0 and x + w <= 1.0 + 1e-9 and y + h <= 1.0 + 1e-9


def tile_iou(a: Mapping[str, Any], b: Mapping[str, Any]) -> float:
    ax0, ay0 = float(a["x"]), float(a["y"])
    ax1, ay1 = ax0 + float(a["width"]), ay0 + float(a["height"])
    bx0, by0 = float(b["x"]), float(b["y"])
    bx1, by1 = bx0 + float(b["width"]), by0 + float(b["height"])
    ix = max(0.0, min(ax1, bx1) - max(ax0, bx0))
    iy = max(0.0, min(ay1, by1) - max(ay0, by0))
    inter = ix * iy
    if inter <= 0.0:
        return 0.0
    area_a = float(a["width"]) * float(a["height"])
    area_b = float(b["width"]) * float(b["height"])
    union = area_a + area_b - inter
    return inter / union if union > 0.0 else 0.0


# ---------------------------------------------------------------------------
# Frozen Call & Participant Split Registry (prevents dev/holdout leakage!)
# ---------------------------------------------------------------------------

def load_split_registry(path: Path) -> Dict[str, Any]:
    if not path.exists():
        return {"schemaVersion": 1, "kind": "accuracySplitRegistry", "calls": {}, "personSplits": {}}
    doc = json.loads(path.read_text(encoding="utf-8"))
    _require(doc.get("kind") == "accuracySplitRegistry", "Invalid split registry kind")
    return doc


def register_call_split(
    registry_path: Path,
    *,
    call_id: str,
    media_sha256: str,
    split: str,
    person_ids: Sequence[str],
) -> Dict[str, Any]:
    """Freeze a call and its anonymous person IDs into train/dev/holdout.

    Strictly forbids:
    - Reassigning an already-registered call or media digest to a different split.
    - Any person appearing in more than one split.
    """
    _check_token(call_id, "callId")
    _check_sha256(media_sha256, "mediaSha256")
    _require(split in ("train", "dev", "holdout"), f"Invalid split {split!r}; expected train, dev, or holdout")
    _require(len(person_ids) > 0, "At least one anonymous personId is required to enforce participant-disjoint splits")
    clean_persons = sorted({_check_token(p, "personId") for p in person_ids})

    _require(len(person_ids) == len(clean_persons), "Duplicate person in call roster")
    reg = load_split_registry(registry_path)
    assert_registry_disjoint(reg)
    calls: Dict[str, Any] = reg.setdefault("calls", {})
    person_splits: Dict[str, str] = reg.setdefault("personSplits", {})

    # Check media digest uniqueness across splits
    for existing_id, info in calls.items():
        if info["mediaSha256"] == media_sha256:
            _require(
                existing_id == call_id and info["split"] == split,
                f"Media digest already frozen under call {existing_id!r} split={info['split']!r}",
            )

    if call_id in calls:
        existing = calls[call_id]
        _require(existing["split"] == split, f"Cannot change frozen split for call {call_id!r} ({existing['split']} -> {split})")
        _require(existing["mediaSha256"] == media_sha256, f"Media SHA-256 mismatch for frozen call {call_id!r}")
        _require(existing["personIds"] == clean_persons, f"Person roster mismatch for frozen call {call_id!r}")
        return reg

    # Enforce strict participant-disjointness between holdout and train/dev!
    for pid in clean_persons:
        prior_split = person_splits.get(pid)
        if prior_split is not None:
            if prior_split != split:
                raise WorkflowError(
                    f"Participant split leakage: {pid!r} is already frozen in {prior_split!r} and cannot enter {split!r}"
                )

    calls[call_id] = {
        "callId": call_id,
        "mediaSha256": media_sha256,
        "split": split,
        "personIds": clean_persons,
    }
    for pid in clean_persons:
        person_splits[pid] = split

    registry_path.parent.mkdir(parents=True, exist_ok=True)
    registry_path.write_text(json.dumps(reg, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return reg


def assert_registry_disjoint(reg: Mapping[str, Any]) -> None:
    """Rebuild the participant index from complete calls before trusting it."""
    _require(reg.get("kind") == "accuracySplitRegistry" and reg.get("schemaVersion") == 1, "Invalid registry")
    _require(isinstance(reg.get("calls"), Mapping), "Missing calls registry")
    frozen: Dict[str, str] = {}
    digests: Set[str] = set()
    for call_id, info in reg["calls"].items():
        _check_token(call_id, "callId")
        _require(info.get("callId") == call_id, "Mismatched call index")
        split = info.get("split")
        _require(split in ("train", "dev", "holdout"), "Invalid split")
        digest = _check_sha256(info.get("mediaSha256"))
        _require(digest not in digests, "Repeated media under another call")
        digests.add(digest)
        people = info.get("personIds")
        _require(isinstance(people, list) and bool(people), "Missing person roster")
        for pid in people:
            _check_token(pid, "personId")
            _require(frozen.setdefault(pid, split) == split, "Participant split leakage")
        _require(len(people) == len(set(people)), "Duplicate person in roster")
    _require(reg.get("personSplits") == frozen, "Stale participant index")


# ---------------------------------------------------------------------------
# Template Initialization (Blinded Reviewer A & Reviewer B)
# ---------------------------------------------------------------------------

def init_blind_templates(
    *,
    media_path: Path,
    out_dir: Path,
    call_id: str,
    split: str,
    person_ids: Sequence[str],
    registry_path: Path,
    duration_seconds: Optional[float] = None,
    tolerance_seconds: float = 0.25,
    include_exploratory_yawn: bool = False,
) -> Tuple[Path, Path]:
    _require(media_path.is_file(), f"Local media file not found: {media_path.name}")
    _require(0.0 <= tolerance_seconds <= 2.0, "toleranceSeconds must be in [0, 2]")
    if duration_seconds is not None:
        _require(math.isfinite(duration_seconds) and duration_seconds > 0.0, "durationSeconds must be positive")
    digest = sha256_file(media_path)
    register_call_split(
        registry_path,
        call_id=call_id,
        media_sha256=digest,
        split=split,
        person_ids=person_ids,
    )

    categories = list(SUPPORTED_VISUAL_CLASSES)
    if include_exploratory_yawn:
        categories.extend(EXPLORATORY_VISUAL_CLASSES)

    out_dir.mkdir(parents=True, exist_ok=True)
    _require(all(not (out_dir / f"{call_id}_reviewer_{slot}.json").exists() for slot in ("a", "b")),
             "Reviewer templates already exist. Choose a new directory.")
    paths: List[Path] = []
    for slot in ("A", "B"):
        template: Dict[str, Any] = {
            "schemaVersion": 1,
            "kind": "blindReviewAnnotation",
            "callId": call_id,
            "split": split,
            "mediaSha256": digest,
            "mediaSizeBytes": media_path.stat().st_size,
            "durationSeconds": duration_seconds,
            "reviewerSlot": slot,
            "reviewerId": f"REVIEWER_{slot}_REPLACE_ME",
            "blindedToTelemioOutput": True,
            "labelProvenance": "independent_human_blind",
            "toleranceSeconds": tolerance_seconds,
            "categories": categories,
            "exploratoryCategories": list(EXPLORATORY_VISUAL_CLASSES) if include_exploratory_yawn else [],
            "events": [],
            "trackAnnotations": [],
            "conditions": [],
            "audioTrack": 1,
            "speech": [],
            "sync": [],
            "wording": [],
            "links": [],
            "shoulderWindows": [],
        }
        dest = out_dir / f"{call_id}_reviewer_{slot.lower()}.json"
        dest.write_text(json.dumps(template, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        paths.append(dest)
    return paths[0], paths[1]


# ---------------------------------------------------------------------------
# Independent Blind Annotation Validation
# ---------------------------------------------------------------------------

REVIEW_STREAMS = ("wording", "links", "shoulderWindows")
WORDING = {"frustrated", "bored", "interested", "annoyed", "happy",
           "curious", "enthusiastic", "hesitant", "confused",
           "concerned", "skeptical", "surprised", "disappointed", "overwhelmed",
           "reassured", "relieved", "hopeful", "confident", "impatient", "satisfied"}


def _review_rows(doc: Mapping[str, Any], stream: str, duration: float) -> Dict[Any, Dict[str, Any]]:
    """Validate a complete independent stream, including explicit negatives."""
    rows = doc.get(stream, [])
    _require(isinstance(rows, list), f"{stream} must be a list")
    keyed: Dict[Any, Dict[str, Any]] = {}
    end = 0.0
    epoch = 0
    for row in rows:
        _require(isinstance(row, Mapping), f"Invalid {stream} row")
        if stream == "wording":
            turn, labels = row.get("turn"), row.get("labels")
            _require(type(turn) is int and turn >= 0, "Invalid zero-based transcript turn")
            _require(isinstance(labels, list) and all(isinstance(v, str) and v in WORDING for v in labels)
                     and len(labels) == len(set(labels)), "Invalid wording labels")
            _require(turn not in keyed, "Duplicate wording turn")
            keyed[turn] = {"turn": turn, "labels": sorted(labels)}
            continue
        start, stop = row.get("start"), row.get("end")
        _require(all(type(n) in (int, float) and math.isfinite(n) for n in (start, stop))
                 and end <= start < stop <= duration, f"Invalid or duplicate {stream} window")
        end = stop
        clean = {"start": start, "end": stop}
        if stream == "links":
            _require(type(row.get("epoch")) is int and row["epoch"] >= epoch, "Invalid link epoch")
            clean["epoch"] = epoch = row["epoch"]
            for field in ("speaker", "track"):
                value = row.get(field)
                if value is not None:
                    _require(type(value) is int and value > 0, "Use local positive speaker and track numbers")
                    clean[field] = value
            _require("track" not in clean or "speaker" in clean, "Link needs a speaker")
        else:
            count, track = row.get("cycles"), row.get("track")
            _require(type(count) in (float, int) and 0 <= count <= 1000 and type(track) is int and track > 0
                     and 24 <= stop - start <= 25, "Invalid shoulder window")
            clean.update(cycles=count, track=track)
            if "referenceTrace" in row:
                points = row["referenceTrace"]
                _require(isinstance(points, list), "Trace must be a list")
                last = -math.inf
                clean["referenceTrace"] = []
                for point in points:
                    _require(isinstance(point, Mapping), "Invalid trace sample")
                    t, y = point.get("time"), point.get("y")
                    _require(type(t) in (int, float) and type(y) in (int, float) and last < t
                             and start <= t <= stop and 0 <= y <= 1, "Invalid trace sample")
                    clean["referenceTrace"].append({"time": t, "y": y})
                    last = t
        keyed[start] = clean
    return keyed


def _compare_streams(a: Mapping[str, Any], b: Mapping[str, Any],
                     conflicts: List[Dict[str, Any]]) -> Tuple[Dict[str, Any], Dict[str, Any]]:
    """Conservative exact-window agreement. Boundary differences require review."""
    agreements, merged = {}, {}
    for stream in REVIEW_STREAMS:
        left, right = (_review_rows(doc, stream, math.inf) for doc in (a, b))
        rows = []
        keys = sorted(set(left) | set(right))
        for key in keys:
            x, y = left.get(key), right.get(key)
            if x == y:
                rows.append(x)
            else:
                conflicts.append({"kind": "review_disagreement", "stream": stream,
                                  "conflictId": f"C{len(conflicts)+1:04d}", "reviewerA": x, "reviewerB": y})
        agreements[stream] = {"firstCount": len(left), "secondCount": len(right), "exact": len(rows),
                              "exactFraction": len(rows) / len(keys) if keys else None}
        merged[stream] = rows
    return agreements, merged


def validate_blind_annotation(
    doc: Mapping[str, Any],
    *,
    expected_sha256: Optional[str] = None,
    expected_slot: Optional[str] = None,
) -> Dict[str, Any]:
    _require(isinstance(doc, Mapping), "Annotation must be a JSON object")
    _require(doc.get("schemaVersion") == 1, "Unsupported schemaVersion")
    _check_provenance(doc, ALLOWED_BLIND_PROVENANCES)
    _require(doc.get("blindedToTelemioOutput") is True, "blindedToTelemioOutput must be explicitly true")
    _check_token(doc.get("callId"), "callId")
    _require(doc.get("split") in ("train", "dev", "holdout"), "Invalid split")
    digest = _check_sha256(doc.get("mediaSha256"))
    if expected_sha256 is not None:
        _require(digest == expected_sha256, "mediaSha256 does not match pinned local media file")
    slot = doc.get("reviewerSlot")
    _require(slot in ("A", "B"), "reviewerSlot must be 'A' or 'B'")
    if expected_slot is not None:
        _require(slot == expected_slot, f"Expected reviewerSlot={expected_slot!r}, got {slot!r}")
    reviewer_id = _check_token(doc.get("reviewerId"), "reviewerId")
    _require("REPLACE_ME" not in reviewer_id, "reviewerId still holds template placeholder")

    tol = float(doc.get("toleranceSeconds", 0.25))
    _require(math.isfinite(tol) and 0.0 <= tol <= 2.0, "toleranceSeconds out of range [0, 2]")

    dur = doc.get("durationSeconds")
    duration = float(dur) if dur is not None else math.inf
    _require(dur is None or (math.isfinite(duration) and duration > 0.0), "Invalid durationSeconds")

    cats = doc.get("categories", [])
    _require(isinstance(cats, list) and all(c in ALL_VISUAL_CLASSES for c in cats), "Invalid categories")
    cat_set = set(cats)
    _require(len(cat_set) == len(cats), "Duplicate class")
    for stream in REVIEW_STREAMS:
        _review_rows(doc, stream, duration)
    event_keys = set()

    events = doc.get("events", [])
    _require(isinstance(events, list), "events must be a list")
    by_cat: Dict[str, List[Mapping[str, Any]]] = {}
    for ev in events:
        _require(isinstance(ev, Mapping), "Each event must be an object")
        cat = ev.get("category")
        _require(cat in ALL_VISUAL_CLASSES, f"Unknown category {cat!r}")
        if cat_set:
            _require(cat in cat_set, f"Event category {cat!r} not declared in categories")
        _require(type(ev.get("start")) in (float, int), "Missing or invalid event onset")
        start = float(ev["start"])
        _require(math.isfinite(start) and 0.0 <= start < duration, f"Invalid event start {start}")
        if "participant" in ev and ev["participant"] is not None:
            _check_participant(ev["participant"])
        if "tile" in ev and ev["tile"] is not None:
            _require(_valid_tile(ev["tile"]), "Invalid normalized tile on event")
            _require(ev.get("track") is None, "Use tile without internal track IDs")
        _require(ev.get("track") is None, "Blind event references cannot use measured track IDs")
        key = (cat, start, ev.get("participant"), json.dumps(ev.get("tile"), sort_keys=True))
        _require(key not in event_keys, "Duplicate event reference")
        event_keys.add(key)
        previous = start
        for timing in ("peak", "recovery"):
            if timing in ev:
                value = ev[timing]
                _require(type(value) in (int, float) and math.isfinite(value) and previous <= value <= duration,
                         f"Invalid event {timing}")
                previous = value
        by_cat.setdefault(cat, []).append(ev)

    for cat, items in by_cat.items():
        has_tile = any(it.get("tile") is not None for it in items)
        all_tile = all(it.get("tile") is not None for it in items)
        _require(not has_tile or all_tile, f"Category {cat!r} mixes tiled and untiled events")

    # Validate conditions (sorted, non-overlapping)
    conditions = doc.get("conditions", [])
    _require(isinstance(conditions, list), "conditions must be a list")
    prev_end = 0.0
    for c in conditions:
        _require(c.get("kind") in CONDITION_KINDS, f"Unknown condition kind {c.get('kind')!r}")
        s, e = float(c["start"]), float(c["end"])
        _require(math.isfinite(s) and math.isfinite(e) and s >= prev_end and e > s and e <= duration,
                 f"Invalid or overlapping condition [{s}, {e})")
        prev_end = e

    # Validate trackAnnotations (sorted, non-overlapping per anonymous participant)
    tracks = doc.get("trackAnnotations", [])
    _require(isinstance(tracks, list), "trackAnnotations must be a list")
    track_end: Dict[str, float] = {}
    for span in tracks:
        pid = _check_participant(span.get("participant"))
        s, e = float(span["start"]), float(span["end"])
        _require(math.isfinite(s) and math.isfinite(e) and s >= 0.0 and e > s and e <= duration,
                 f"Invalid trackAnnotation span [{s}, {e})")
        _require(s >= track_end.get(pid, 0.0), f"Overlapping trackAnnotations for {pid}")
        _require(_valid_tile(span.get("tile")), f"Invalid tile in trackAnnotation for {pid}")
        if span.get("endTile") is not None:
            _require(_valid_tile(span.get("endTile")), f"Invalid endTile in trackAnnotation for {pid}")
        epoch = int(span.get("cutEpoch", 0))
        _require(epoch >= 0, "cutEpoch must be non-negative")
        track_end[pid] = e

    # Validate speech intervals (positive local integer speakers, no self-overlap)
    speech = doc.get("speech", [])
    _require(isinstance(speech, list), "speech must be a list")
    spk_spans: Dict[int, List[Tuple[float, float]]] = {}
    for iv in speech:
        s, e = float(iv["start"]), float(iv["end"])
        spk = iv.get("speaker")
        _require(isinstance(spk, int) and not isinstance(spk, bool) and spk > 0, "speech speaker must be positive int")
        _require(math.isfinite(s) and math.isfinite(e) and s >= 0.0 and e > s and e <= duration, "Invalid speech span")
        spk_spans.setdefault(spk, []).append((s, e))
    for spk, spans in spk_spans.items():
        spans.sort()
        for (_, e1), (s2, _) in zip(spans, spans[1:]):
            _require(s2 >= e1 - 1e-9, f"Speaker {spk} self-overlaps in speech annotations")

    # Validate sync windows (sorted, non-overlapping, 2-12s)
    sync_ws = doc.get("sync", [])
    _require(isinstance(sync_ws, list), "sync must be a list")
    prev_sync = 0.0
    for w in sync_ws:
        s, e = float(w["start"]), float(w["end"])
        _require(math.isfinite(s) and math.isfinite(e) and s >= prev_sync and 2.0 <= e - s <= 12.0 and e <= duration,
                 f"Invalid sync window [{s}, {e})")
        if w.get("target") is not None:
            tx, ty = float(w["target"]["x"]), float(w["target"]["y"])
            _require(0.0 <= tx <= 1.0 and 0.0 <= ty <= 1.0, "Invalid sync target point")
        prev_sync = e

    return dict(doc)


# ---------------------------------------------------------------------------
# Inter-Reviewer Agreement & Conflict Extraction
# ---------------------------------------------------------------------------

def compare_reviewers(
    rev_a: Mapping[str, Any],
    rev_b: Mapping[str, Any],
    *,
    expected_sha256: Optional[str] = None,
    onset_conflict_ms: float = 100.0,
    iou_conflict_threshold: float = 0.70,
) -> Dict[str, Any]:
    a = validate_blind_annotation(rev_a, expected_sha256=expected_sha256, expected_slot="A")
    b = validate_blind_annotation(rev_b, expected_sha256=expected_sha256, expected_slot="B")
    _require(a["mediaSha256"] == b["mediaSha256"], "Reviewers A and B annotated different media SHA-256 digests")
    _require(a["callId"] == b["callId"], "Reviewers A and B have different callId values")
    _require(a["split"] == b["split"], "Reviewers A and B have different split assignments")
    _require(a["reviewerId"] != b["reviewerId"], "Reviewers A and B must be two distinct human reviewers")

    _require(a.get("durationSeconds") == b.get("durationSeconds"), "Reviewer durations differ")
    _require(set(a.get("categories", [])) == set(b.get("categories", [])), "Review scopes differ")
    tol = float(a.get("toleranceSeconds", 0.25))
    _require(abs(tol - float(b.get("toleranceSeconds", 0.25))) < 1e-9, "Reviewers used different onset tolerances")

    categories = [c for c in ALL_VISUAL_CLASSES if c in set(a.get("categories", [])) | set(b.get("categories", []))]
    agreement_rows: List[Dict[str, Any]] = []
    conflicts: List[Dict[str, Any]] = []
    auto_agreed: List[Dict[str, Any]] = []
    conflict_counter = 0

    for cat in categories:
        la = sorted([ev for ev in a.get("events", []) if ev["category"] == cat], key=lambda x: float(x["start"]))
        lb = sorted([ev for ev in b.get("events", []) if ev["category"] == cat], key=lambda x: float(x["start"]))
        row: Dict[str, Any] = {
            "category": cat,
            "firstCount": len(la),
            "secondCount": len(lb),
            "exploratory": cat in EXPLORATORY_VISUAL_CLASSES,
        }
        if not la and not lb:
            agreement_rows.append(row)
            continue

        # Unmatched tile scopes are kept as individual conflicts so that an
        # adjudicator can recover every event rather than dropping a category.
        used_b: Set[int] = set()
        diffs_ms: List[float] = []
        ious: List[float] = []
        idx_b = 0
        for ia, ev_a in enumerate(la):
            ta = float(ev_a["start"])
            while idx_b < len(lb) and float(lb[idx_b]["start"]) < ta - tol - 1e-9:
                idx_b += 1
            matched_j: Optional[int] = None
            matched_iou: Optional[float] = None
            for j in range(idx_b, len(lb)):
                tb = float(lb[j]["start"])
                if tb > ta + tol + 1e-9:
                    break
                if j in used_b:
                    continue
                if (ev_a.get("tile") is None) != (lb[j].get("tile") is None):
                    continue
                if ev_a.get("participant") != lb[j].get("participant"):
                    continue
                if ev_a.get("tile") is not None:
                    iou = tile_iou(ev_a["tile"], lb[j]["tile"])
                    if iou < 0.5:
                        continue
                    matched_iou = iou
                matched_j = j
                break

            if matched_j is not None:
                used_b.add(matched_j)
                ev_b = lb[matched_j]
                diff_ms = 1000.0 * abs(ta - float(ev_b["start"]))
                diffs_ms.append(diff_ms)
                if matched_iou is not None:
                    ious.append(matched_iou)
                needs_review = diff_ms > onset_conflict_ms or (matched_iou is not None and matched_iou < iou_conflict_threshold)
                for timing in ("peak", "recovery"):
                    if (timing in ev_a) != (timing in ev_b):
                        needs_review = True
                    elif timing in ev_a and 1000 * abs(ev_a[timing] - ev_b[timing]) > onset_conflict_ms:
                        needs_review = True
                if needs_review:
                    conflict_counter += 1
                    conflicts.append({
                        "conflictId": f"C{conflict_counter:04d}",
                        "kind": "timing_or_tile_disagreement",
                        "category": cat,
                        "onsetDifferenceMS": round(diff_ms, 3),
                        "tileIoU": round(matched_iou, 4) if matched_iou is not None else None,
                        "reviewerA": ev_a,
                        "reviewerB": ev_b,
                    })
                else:
                    merged = dict(ev_a)
                    merged["start"] = round(0.5 * (ta + float(ev_b["start"])), 4)
                    for timing in ("peak", "recovery"):
                        if timing in ev_a:
                            merged[timing] = round(0.5 * (ev_a[timing] + ev_b[timing]), 4)
                    auto_agreed.append(merged)
            else:
                conflict_counter += 1
                conflicts.append({
                    "conflictId": f"C{conflict_counter:04d}",
                    "kind": "only_in_reviewer_a",
                    "category": cat,
                    "reviewerA": ev_a,
                    "reviewerB": None,
                })

        for j, ev_b in enumerate(lb):
            if j not in used_b:
                conflict_counter += 1
                conflicts.append({
                    "conflictId": f"C{conflict_counter:04d}",
                    "kind": "only_in_reviewer_b",
                    "category": cat,
                    "reviewerA": None,
                    "reviewerB": ev_b,
                })

        row["matched"] = len(used_b)
        row["onsetF1"] = (2.0 * len(used_b)) / float(len(la) + len(lb))
        if diffs_ms:
            row["meanAbsoluteDifferenceMS"] = sum(diffs_ms) / len(diffs_ms)
        if ious:
            row["meanTileIoU"] = sum(ious) / len(ious)
        agreement_rows.append(row)

    agreement, merged_streams = _compare_streams(a, b, conflicts)
    # Track annotation tile IoU agreement
    track_agreement = _compare_track_annotations(a.get("trackAnnotations", []), b.get("trackAnnotations", []))

    return {
        "schemaVersion": 1,
        "kind": "interReviewerAgreement",
        "callId": a["callId"],
        "split": a["split"],
        "mediaSha256": a["mediaSha256"],
        "toleranceSeconds": tol,
        "categories": categories,
        "agreement": agreement_rows,
        "trackAnnotationAgreement": track_agreement,
        "streamAgreement": agreement,
        "agreedStreams": merged_streams,
        "autoAgreedEvents": sorted(auto_agreed, key=lambda x: (x["category"], float(x["start"]))),
        "conflictCount": len(conflicts),
        "conflicts": conflicts,
    }


def _compare_track_annotations(
    spans_a: Sequence[Mapping[str, Any]],
    spans_b: Sequence[Mapping[str, Any]],
) -> Dict[str, Any]:
    if not spans_a and not spans_b:
        return {"annotatedByFirst": 0, "annotatedBySecond": 0, "comparedSpans": 0}
    ious: List[float] = []
    for sa in spans_a:
        for sb in spans_b:
            if sa["participant"] != sb["participant"]:
                continue
            ov = min(float(sa["end"]), float(sb["end"])) - max(float(sa["start"]), float(sb["start"]))
            if ov > 0.0:
                ious.append(tile_iou(sa["tile"], sb["tile"]))
    out: Dict[str, Any] = {
        "annotatedByFirst": len(spans_a),
        "annotatedBySecond": len(spans_b),
        "comparedSpans": len(ious),
    }
    if ious:
        out["meanTileIoU"] = sum(ious) / len(ious)
        out["minTileIoU"] = min(ious)
    return out


# ---------------------------------------------------------------------------
# Human Adjudication -> Telemio-Compatible Reference Exports
# ---------------------------------------------------------------------------

def adjudicate_annotations(
    rev_a: Mapping[str, Any],
    rev_b: Mapping[str, Any],
    decisions: Mapping[str, Any],
    *,
    expected_sha256: Optional[str] = None,
) -> Dict[str, Any]:
    """Produce adjudicated Telemio-compatible visual & voice reference objects.

    Every flagged conflict MUST have an explicit human decision (`keep_a`, `keep_b`,
    `keep_custom`, or `drop`). Never uses Telemio or model output.
    """
    _check_provenance(decisions, ALLOWED_ADJUDICATED_PROVENANCES)
    _require(decisions.get("blindedToTelemioOutput") is True, "Adjudication must confirm blindedToTelemioOutput=true")
    adjudicator = _check_token(decisions.get("adjudicatorId"), "adjudicatorId")
    _require("REPLACE_ME" not in adjudicator, "adjudicatorId still holds template placeholder")

    summary = compare_reviewers(rev_a, rev_b, expected_sha256=expected_sha256)
    resolutions = decisions.get("resolutions", [])
    _require(isinstance(resolutions, list) and all(isinstance(item, Mapping) and
             isinstance(item.get("conflictId"), str) for item in resolutions), "Invalid decisions")
    decision_map = {d["conflictId"]: d for d in resolutions}

    _require(adjudicator not in (rev_a.get("reviewerId"), rev_b.get("reviewerId")), "Adjudicator must be independent")
    _require(len(decision_map) == len(decisions.get("resolutions", [])) and
             set(decision_map) == {c["conflictId"] for c in summary["conflicts"]},
             "Each conflict requires exactly one decision")
    streams = summary["agreedStreams"]
    final_events: List[Dict[str, Any]] = list(summary["autoAgreedEvents"])
    for conflict in summary["conflicts"]:
        cid = conflict["conflictId"]
        _require(cid in decision_map, f"Missing human adjudication decision for conflict {cid}")
        dec = decision_map[cid]
        action = dec.get("action")
        _require(action in ("keep_a", "keep_b", "keep_custom", "drop"), f"Invalid action {action!r} for {cid}")
        if "stream" in conflict:
            if action != "drop":
                chosen = (dec.get("row") if action == "keep_custom" else
                          conflict["reviewerA" if action == "keep_a" else "reviewerB"])
                _require(isinstance(chosen, Mapping), "Chosen review row is missing")
                streams[conflict["stream"]].append(dict(chosen))
            continue
        if action == "keep_a":
            _require(conflict.get("reviewerA") is not None, f"Cannot keep_a for {cid} (absent in reviewer A)")
            final_events.append(dict(conflict["reviewerA"]))
        elif action == "keep_b":
            _require(conflict.get("reviewerB") is not None, f"Cannot keep_b for {cid} (absent in reviewer B)")
            final_events.append(dict(conflict["reviewerB"]))
        elif action == "keep_custom":
            ev = dec.get("event")
            _require(isinstance(ev, Mapping) and ev.get("category") in ALL_VISUAL_CLASSES and
                     type(ev.get("start")) in (int, float), f"Invalid custom event for {cid}")
            if ev.get("tile") is not None:
                _require(_valid_tile(ev["tile"]), f"Invalid custom tile for {cid}")
            final_events.append(dict(ev))

    final_events.sort(key=lambda x: (float(x["start"]), x["category"]))

    # Strip reviewer-private fields when emitting Telemio --validate reference
    def _clean_event(ev: Mapping[str, Any]) -> Dict[str, Any]:
        out: Dict[str, Any] = {"category": ev["category"], "start": float(ev["start"])}
        for key in ("peak", "recovery"):
            if key in ev:
                out[key] = ev[key]
        if ev.get("tile") is not None:
            out["tile"] = {
                "x": float(ev["tile"]["x"]),
                "y": float(ev["tile"]["y"]),
                "width": float(ev["tile"]["width"]),
                "height": float(ev["tile"]["height"]),
            }
        if ev.get("participant") is not None:
            out["participant"] = ev["participant"]
        return out

    adjudicated_conditions = decisions.get("conditions", rev_a.get("conditions", []))
    adjudicated_tracks = decisions.get("trackAnnotations", rev_a.get("trackAnnotations", []))
    adjudicated_speech = decisions.get("speech", rev_a.get("speech", []))
    adjudicated_sync = decisions.get("sync", rev_a.get("sync", []))

    for stream, rows in streams.items():
        field = "turn" if stream == "wording" else "start"
        rows.sort(key=lambda r: r.get(field, -1))
        streams[stream] = list(_review_rows(streams, stream, float(rev_a.get("durationSeconds") or math.inf)).values())
    validate_blind_annotation(dict(rev_a, **streams, events=final_events, conditions=adjudicated_conditions,
                                   trackAnnotations=adjudicated_tracks, speech=adjudicated_speech, sync=adjudicated_sync))
    visual_reference: Dict[str, Any] = {
        "labelProvenance": "independent_human_dual_blind",
        "toleranceSeconds": summary["toleranceSeconds"],
        "categories": summary["categories"],
        "events": [_clean_event(e) for e in final_events],
        "reviewers": {
            "first": [_clean_event(e) for e in rev_a.get("events", [])],
            "second": [_clean_event(e) for e in rev_b.get("events", [])],
        },
    }
    if streams["shoulderWindows"]:
        visual_reference["shoulderWindows"] = streams["shoulderWindows"]
    if adjudicated_conditions:
        visual_reference["conditions"] = adjudicated_conditions
    if adjudicated_tracks:
        visual_reference["trackAnnotations"] = adjudicated_tracks

    voice_reference: Optional[Dict[str, Any]] = None
    if adjudicated_speech or adjudicated_sync:
        voice_reference = {
            "labelProvenance": "independent_human_dual_blind",
            "audioTrack": int(decisions.get("audioTrack", rev_a.get("audioTrack", 1))),
            "speech": adjudicated_speech,
        }
        if adjudicated_sync:
            voice_reference["sync"] = adjudicated_sync

    bundle = {
        "schemaVersion": 1,
        "kind": "adjudicatedReferenceBundle",
        "callId": summary["callId"],
        "split": summary["split"],
        "mediaSha256": summary["mediaSha256"],
        "labelProvenance": "independent_human_dual_blind",
        "blindedToTelemioOutput": True,
        "reviewerAgreement": summary["agreement"],
        "trackAnnotationAgreement": summary["trackAnnotationAgreement"],
        "resolvedConflicts": len(summary["conflicts"]),
        "streamAgreement": summary["streamAgreement"],
        "visualReference": visual_reference,
        "voiceReference": voice_reference,
    }
    for key in ("wording", "links"):
        if streams[key]:
            bundle[key + "Reference"] = {"schemaVersion": 1, "labelProvenance": bundle["labelProvenance"],
                                         "toleranceSeconds": summary["toleranceSeconds"], key: streams[key]}
    return bundle


# ---------------------------------------------------------------------------
# Redacted Aggregate Scorecard Export (Compatible with .build/mission/scorer.py)
# ---------------------------------------------------------------------------

def _paired_bootstrap_reduction_ci(
    paired_sessions: Sequence[Mapping[str, Any]],
    *,
    is_bounded_f1: bool,
    n_resamples: int = 2000,
    seed: int = 20261213,
) -> Optional[Dict[str, float]]:
    """Resample WHOLE CALLS (never frames) and aggregate counts before dividing."""
    k = len(paired_sessions)
    if k < 2:
        return None
    rng = random.Random(seed)
    samples: List[float] = []
    for _ in range(n_resamples):
        idxs = [rng.randrange(k) for _ in range(k)]
        if is_bounded_f1:
            b_tp = sum(float(paired_sessions[i]["baseline"]["tp"]) for i in idxs)
            b_fp = sum(float(paired_sessions[i]["baseline"]["fp"]) for i in idxs)
            b_fn = sum(float(paired_sessions[i]["baseline"]["fn"]) for i in idxs)
            c_tp = sum(float(paired_sessions[i]["candidate"]["tp"]) for i in idxs)
            c_fp = sum(float(paired_sessions[i]["candidate"]["fp"]) for i in idxs)
            c_fn = sum(float(paired_sessions[i]["candidate"]["fn"]) for i in idxs)
            b_den = 2.0 * b_tp + b_fp + b_fn
            c_den = 2.0 * c_tp + c_fp + c_fn
            if b_den <= 0.0 or c_den <= 0.0:
                continue
            eb = 1.0 - (2.0 * b_tp / b_den)
            ec = 1.0 - (2.0 * c_tp / c_den)
            if eb <= 1e-12:
                continue
            samples.append((1.0 - ec / eb) * 100.0)
        else:
            b_num = sum(float(paired_sessions[i]["baseline"]["numerator"]) for i in idxs)
            b_den = sum(float(paired_sessions[i]["baseline"]["denominator"]) for i in idxs)
            c_num = sum(float(paired_sessions[i]["candidate"]["numerator"]) for i in idxs)
            c_den = sum(float(paired_sessions[i]["candidate"]["denominator"]) for i in idxs)
            if b_den <= 0.0 or c_den <= 0.0:
                continue
            mb = b_num / b_den
            mc = c_num / c_den
            if mb <= 1e-12:
                continue
            samples.append((1.0 - mc / mb) * 100.0)
    if not samples:
        return None
    samples.sort()
    lo = samples[max(0, int(math.floor(0.025 * len(samples))))]
    hi = samples[min(len(samples) - 1, int(math.ceil(0.975 * len(samples))) - 1)]
    return {"lowPct": lo, "highPct": hi, "calls": k}


def find_redaction_violations(obj: Any, path: str = "$") -> List[str]:
    """Recursively audit JSON structures using the exact scorer.py redaction rules."""
    violations: List[str] = []
    if isinstance(obj, str):
        for name, pattern in REDACTION_STRING_PATTERNS:
            if pattern.search(obj):
                violations.append(f"{path}:{name}")
        return violations
    if isinstance(obj, Mapping):
        for k, v in obj.items():
            key_str = str(k)
            norm_key = key_str.strip().lower()
            child_path = f"{path}.{key_str}"
            if norm_key in FORBIDDEN_REDACTION_KEYS and v not in (None, "", [], {}):
                violations.append(f"{child_path}:forbidden_key({norm_key})")
            for name, pattern in REDACTION_STRING_PATTERNS:
                if pattern.search(key_str):
                    violations.append(f"{child_path}:key_{name}")
            violations.extend(find_redaction_violations(v, child_path))
        return violations
    if isinstance(obj, (list, tuple)):
        for idx, item in enumerate(obj):
            violations.extend(find_redaction_violations(item, f"{path}[{idx}]"))
        return violations
    return violations


def assert_redacted_json(payload: Mapping[str, Any], forbidden_tokens: Sequence[str] = ()) -> str:
    """Serialize JSON and assert zero private paths, raw geometry, transcripts, or secrets."""
    violations = find_redaction_violations(payload)
    _require(not violations, "Redaction violation in scorecard export: " + "; ".join(violations[:5]))
    text = json.dumps(payload, indent=2, sort_keys=True, allow_nan=False) + "\n"
    _require(not PRIVATE_PATH_RE.search(text), "Private local user/temp path leaked into scorecard export")
    for tok in forbidden_tokens:
        if tok:
            _require(tok not in text, "Private token leaked into redacted scorecard export")
    return text


def export_accuracy_scorecard(
    *,
    call_records: Sequence[Mapping[str, Any]],
    registry: Optional[Mapping[str, Any]] = None,
    split_filter: str = "holdout",
    synthetic_checks: Optional[Sequence[Mapping[str, Any]]] = None,
    min_calls: int = 3,
    min_events_per_class: int = 30,
    forbidden_tokens: Sequence[str] = (),
) -> Dict[str, Any]:
    """Export a redacted aggregate Area 3 accuracy scorecard compatible with scorer.py.

    - Strictly separates `syntheticEngineeringChecks` from real-world `accuracy` gates.
    - Rejects any call record lacking `labelProvenance == "independent_human_dual_blind"` or
      containing duplicate `callId`s.
    - Marks `independentLabelsVerified: True` ONLY when `len(verified_calls) >= min_calls`
      and every evaluated supported visual event class meets `min_events_per_class`;
      otherwise keeps `independentLabelsVerified: False` and `status: "BLOCKED"`.
    """
    if registry is not None:
        assert_registry_disjoint(registry)

    # Filter & strictly audit every real-world call record
    verified_calls: List[Mapping[str, Any]] = []
    seen_call_ids: Set[str] = set()
    media_seen: Set[str] = set()
    for rec in call_records:
        if rec.get("syntheticEngineeringOnly") is True:
            raise WorkflowError("Synthetic engineering fixture passed as real-world call record")
        _check_provenance(rec, ALLOWED_ADJUDICATED_PROVENANCES)
        call_id = _check_token(rec.get("callId"), "callId")
        _require(call_id not in seen_call_ids, f"Duplicate callId in call_records: {call_id!r}")
        seen_call_ids.add(call_id)
        media_sha = _check_sha256(rec.get("mediaSha256"))
        _require(media_sha not in media_seen, "Duplicate media in scorecard")
        media_seen.add(media_sha)
        for key in ("baselineVisual", "candidateVisual"):
            report = rec.get(key) or {}
            _require(report.get("realWorldStatus") != "BLOCKED", "Missing independent visual reference")
            scored = report.get("scores", [])
            _require(len({row.get("category") for row in scored}) == len(scored), "Duplicate category in call")
        if registry is not None:
            calls_reg = registry.get("calls", {})
            _require(call_id in calls_reg, f"Call {call_id!r} not frozen in split registry")
            _require(calls_reg[call_id]["mediaSha256"] == media_sha, f"Media SHA-256 mismatch for {call_id!r}")
            _require(calls_reg[call_id]["split"] == split_filter,
                     f"Call {call_id!r} belongs to split {calls_reg[call_id]['split']!r}, expected {split_filter!r}")
        verified_calls.append(rec)

    synthetic_section = [
        {
            "id": str(chk.get("id", "unnamed")),
            "syntheticEngineeringOnly": True,
            "countsTowardRealWorldAccuracy": False,
            "metrics": chk.get("metrics", {}),
        }
        for chk in (synthetic_checks or [])
    ]

    if not verified_calls:
        empty_result: Dict[str, Any] = {
            "schemaVersion": 1,
            "kind": "accuracyScorecard",
            "area": "accuracy",
            "status": "BLOCKED",
            "independentLabelsVerified": False,
            "labelSource": "none",
            "splitByWholeCall": True,
            "syntheticKeptSeparate": True,
            "missingTreatedAsTrueNegatives": False,
            "callCount": 0,
            "blockers": ["missing_independent_human_labels"],
            "blocker": "No independent human blind two-reviewer annotated calls are available locally.",
            "supportedVisualClasses": list(SUPPORTED_VISUAL_CLASSES),
            "exploratoryVisualClasses": list(EXPLORATORY_VISUAL_CLASSES),
            "eventClasses": {},
            "syntheticEngineeringChecks": synthetic_section,
        }
        assert_redacted_json(empty_result, forbidden_tokens=forbidden_tokens)
        return empty_result

    # Aggregate supported visual event classes across independent calls (never pooling exploratory yawn!)
    event_classes: Dict[str, Any] = {}
    exploratory_classes: Dict[str, Any] = {}
    for cls in ALL_VISUAL_CLASSES:
        b_tp = b_pred = b_ref = b_abs = 0
        c_tp = c_pred = c_ref = c_abs = 0
        b_avail = b_frames = c_avail = c_frames = 0
        b_cal_s = c_cal_s = 0.0
        paired_sessions: List[Dict[str, Any]] = []

        for rec in verified_calls:
            b_rep = rec.get("baselineVisual") or {}
            c_rep = rec.get("candidateVisual") or {}
            b_sc = next((s for s in b_rep.get("scores", []) if s.get("category") == cls), None)
            c_sc = next((s for s in c_rep.get("scores", []) if s.get("category") == cls), None)
            if not b_sc or not c_sc:
                continue
            if b_sc.get("status") != "scored" or c_sc.get("status") != "scored":
                continue
            call_b_tp = int(b_sc.get("matched", 0))
            call_b_pred = int(b_sc.get("predictions", 0))
            call_b_ref = int(b_sc.get("referenceCount", 0))
            call_b_fp = max(0, call_b_pred - call_b_tp)
            call_b_fn = max(0, call_b_ref - call_b_tp)
            call_c_tp = int(c_sc.get("matched", 0))
            call_c_pred = int(c_sc.get("predictions", 0))
            call_c_ref = int(c_sc.get("referenceCount", 0))
            call_c_fp = max(0, call_c_pred - call_c_tp)
            call_c_fn = max(0, call_c_ref - call_c_tp)

            _require(call_b_ref == call_c_ref and 0 <= call_b_tp <= min(call_b_ref, call_b_pred)
                     and 0 <= call_c_tp <= min(call_c_ref, call_c_pred), "Inconsistent paired event counts")
            b_tp += call_b_tp
            b_pred += call_b_pred
            b_ref += call_b_ref
            b_abs += int(b_sc.get("abstentions", 0))
            c_tp += call_c_tp
            c_pred += call_c_pred
            c_ref += call_c_ref
            c_abs += int(c_sc.get("abstentions", 0))

            bcov = b_sc.get("coverage") or {}
            ccov = c_sc.get("coverage") or {}
            b_avail += int(bcov.get("availableFrames", 0))
            b_frames += int(bcov.get("frames", 0))
            b_cal_s += float(bcov.get("calibratedSeconds", 0.0))
            c_avail += int(ccov.get("availableFrames", 0))
            c_frames += int(ccov.get("frames", 0))
            c_cal_s += float(ccov.get("calibratedSeconds", 0.0))

            if (2 * call_b_tp + call_b_fp + call_b_fn) > 0 and (2 * call_c_tp + call_c_fp + call_c_fn) > 0:
                paired_sessions.append({
                    "callId": rec["callId"],
                    "baseline": {"tp": call_b_tp, "fp": call_b_fp, "fn": call_b_fn},
                    "candidate": {"tp": call_c_tp, "fp": call_c_fp, "fn": call_c_fn},
                })

        if b_ref == 0 and c_ref == 0:
            continue

        b_p = (b_tp / b_pred) if b_pred > 0 else None
        b_r = (b_tp / b_ref) if b_ref > 0 else None
        b_f1 = (2.0 * b_tp / (b_pred + b_ref)) if (b_p is not None and b_r is not None) else None
        c_p = (c_tp / c_pred) if c_pred > 0 else None
        c_r = (c_tp / c_ref) if c_ref > 0 else None
        c_f1 = (2.0 * c_tp / (c_pred + c_ref)) if (c_p is not None and c_r is not None) else None

        entry: Dict[str, Any] = {
            "referenceCount": c_ref,
            "baselinePredictions": b_pred,
            "candidatePredictions": c_pred,
            "baselineMatched": b_tp,
            "candidateMatched": c_tp,
            "baselinePrecision": b_p,
            "candidatePrecision": c_p,
            "baselineRecall": b_r,
            "candidateRecall": c_r,
            "baselineF1": b_f1,
            "candidateF1": c_f1,
            "baselineError1MinusF1": (1.0 - b_f1) if b_f1 is not None else None,
            "candidateError1MinusF1": (1.0 - c_f1) if c_f1 is not None else None,
            "baselineCoverage": (b_avail / b_frames) if b_frames > 0 else None,
            "candidateCoverage": (c_avail / c_frames) if c_frames > 0 else None,
            "baselineAbstentions": b_abs,
            "candidateAbstentions": c_abs,
            "baselineFPPerEligibleMin": (60.0 * (b_pred - b_tp) / b_cal_s) if b_cal_s > 0 else None,
            "candidateFPPerEligibleMin": (60.0 * (c_pred - c_tp) / c_cal_s) if c_cal_s > 0 else None,
            "pairedSessions": paired_sessions,
            "resamplingUnit": "call",
            "uncertainty95": _paired_bootstrap_reduction_ci(paired_sessions, is_bounded_f1=True),
            "meetsMinDenominator": (
                b_ref >= min_events_per_class
                and c_ref >= min_events_per_class
                and len(verified_calls) >= min_calls
            ),
        }
        if cls in EXPLORATORY_VISUAL_CLASSES:
            exploratory_classes[cls] = entry
        else:
            event_classes[cls] = entry

    # Aggregate Track ID-Switch Rate, Caption WER, Speaker DER (omitted when not applicable)
    track_gate = _aggregate_track_continuity(verified_calls)
    wer_gate = _aggregate_caption_wer(verified_calls)
    der_gate = _aggregate_speaker_der(verified_calls)

    blockers: List[str] = []
    if registry is None:
        blockers.append("missing_split_registry")
    if len(verified_calls) < min_calls:
        blockers.append(f"insufficient_independent_calls({len(verified_calls)}<{min_calls})")
    if not event_classes:
        blockers.append("no_supported_visual_classes_evaluated")
    else:
        for cls, entry in sorted(event_classes.items()):
            if not entry["meetsMinDenominator"]:
                blockers.append(f"insufficient_events:{cls}({entry['referenceCount']}<{min_events_per_class})")

    verified_ok = not blockers
    result: Dict[str, Any] = {
        "schemaVersion": 1,
        "kind": "accuracyScorecard",
        "area": "accuracy",
        "status": "READY" if verified_ok else "BLOCKED",
        "workload": f"{split_filter}_{len(verified_calls)}_independent_calls",
        "independentLabelsVerified": verified_ok,
        "labelSource": "independent_human_dual_blind",
        "splitByWholeCall": True,
        "syntheticKeptSeparate": True,
        "missingTreatedAsTrueNegatives": False,
        "resamplingUnit": "call",
        "callCount": len(verified_calls),
        "meetsMinCallCount": len(verified_calls) >= min_calls,
        "supportedVisualClasses": list(SUPPORTED_VISUAL_CLASSES),
        "exploratoryVisualClasses": list(EXPLORATORY_VISUAL_CLASSES),
        "eventClasses": event_classes,
        "exploratoryClasses": exploratory_classes,
        "trackIdSwitchRate": track_gate,
        "captionWer": wer_gate,
        "speakerDer": der_gate,
        "syntheticEngineeringChecks": synthetic_section,
    }
    if blockers:
        result["blockers"] = blockers
    assert_redacted_json(result, forbidden_tokens=forbidden_tokens)
    return result


def _aggregate_track_continuity(calls: Sequence[Mapping[str, Any]]) -> Dict[str, Any]:
    b_sw = b_tr = b_frag = c_sw = c_tr = c_frag = 0
    paired: List[Dict[str, Any]] = []
    for rec in calls:
        bo = ((rec.get("baselineVisual") or {}).get("trackContinuity") or {}).get("overall")
        co = ((rec.get("candidateVisual") or {}).get("trackContinuity") or {}).get("overall")
        if not bo or not co:
            continue
        call_b_sw = int(bo.get("identitySwitches", 0))
        call_b_tr = int(bo.get("comparableTransitions", 0))
        call_c_sw = int(co.get("identitySwitches", 0))
        call_c_tr = int(co.get("comparableTransitions", 0))
        b_sw += call_b_sw
        b_tr += call_b_tr
        b_frag += int(bo.get("fragmentation") or 0)
        c_sw += call_c_sw
        c_tr += call_c_tr
        c_frag += int(co.get("fragmentation") or 0)
        if call_b_tr > 0 and call_c_tr > 0:
            paired.append({
                "callId": rec["callId"],
                "baseline": {"numerator": call_b_sw, "denominator": call_b_tr},
                "candidate": {"numerator": call_c_sw, "denominator": call_c_tr},
            })
    if b_tr == 0 or c_tr == 0:
        return {"applicable": False}
    return {
        "applicable": True,
        "denominator": c_tr,
        "baseline": b_sw / b_tr,
        "candidate": c_sw / c_tr,
        "baselineFragmentation": b_frag,
        "candidateFragmentation": c_frag,
        "pairedSessions": paired,
        "uncertainty95": _paired_bootstrap_reduction_ci(paired, is_bounded_f1=False),
    }


def _aggregate_caption_wer(calls: Sequence[Mapping[str, Any]]) -> Dict[str, Any]:
    b_err = b_words = c_err = c_words = 0
    paired: List[Dict[str, Any]] = []
    for rec in calls:
        bc = rec.get("baselineCaptions")
        cc = rec.get("candidateCaptions")
        if not bc or not cc:
            continue
        call_b_err = int(bc.get("wordErrors", 0))
        call_b_words = int(bc.get("referenceWords", 0))
        call_c_err = int(cc.get("wordErrors", 0))
        call_c_words = int(cc.get("referenceWords", 0))
        b_err += call_b_err
        b_words += call_b_words
        c_err += call_c_err
        c_words += call_c_words
        if call_b_words > 0 and call_c_words > 0:
            paired.append({
                "callId": rec["callId"],
                "baseline": {"numerator": call_b_err, "denominator": call_b_words},
                "candidate": {"numerator": call_c_err, "denominator": call_c_words},
            })
    if b_words == 0 or c_words == 0:
        return {"applicable": False}
    return {
        "applicable": True,
        "denominator": c_words,
        "baseline": b_err / b_words,
        "candidate": c_err / c_words,
        "pairedSessions": paired,
        "uncertainty95": _paired_bootstrap_reduction_ci(paired, is_bounded_f1=False),
    }


def _aggregate_speaker_der(calls: Sequence[Mapping[str, Any]]) -> Dict[str, Any]:
    b_err = b_ref = c_err = c_ref = 0.0
    paired: List[Dict[str, Any]] = []
    for rec in calls:
        bv = (rec.get("baselineVoice") or {}).get("before")
        cv = (rec.get("candidateVoice") or {}).get("before")
        if not bv or not cv:
            continue
        call_b_ref = float(bv.get("referenceSeconds", 0.0))
        call_b_err = (
            float(bv.get("missSeconds", 0.0))
            + float(bv.get("falseAlarmSeconds", 0.0))
            + float(bv.get("confusionSeconds", 0.0))
        )
        call_c_ref = float(cv.get("referenceSeconds", 0.0))
        call_c_err = (
            float(cv.get("missSeconds", 0.0))
            + float(cv.get("falseAlarmSeconds", 0.0))
            + float(cv.get("confusionSeconds", 0.0))
        )
        b_ref += call_b_ref
        b_err += call_b_err
        c_ref += call_c_ref
        c_err += call_c_err
        if call_b_ref > 0.0 and call_c_ref > 0.0:
            paired.append({
                "callId": rec["callId"],
                "baseline": {"numerator": call_b_err, "denominator": call_b_ref},
                "candidate": {"numerator": call_c_err, "denominator": call_c_ref},
            })
    if b_ref <= 0.0 or c_ref <= 0.0:
        return {"applicable": False}
    return {
        "applicable": True,
        "denominator": c_ref,
        "baseline": b_err / b_ref,
        "candidate": c_err / c_ref,
        "pairedSessions": paired,
        "uncertainty95": _paired_bootstrap_reduction_ci(paired, is_bounded_f1=False),
    }


# ---------------------------------------------------------------------------
# CLI Entry Point
# ---------------------------------------------------------------------------

def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_init = sub.add_parser("init", help="Create blinded reviewer A/B templates and freeze split.")
    p_init.add_argument("--media", type=Path, required=True)
    p_init.add_argument("--out-dir", type=Path, required=True)
    p_init.add_argument("--registry", type=Path, required=True)
    p_init.add_argument("--call-id", required=True)
    p_init.add_argument("--split", choices=("train", "dev", "holdout"), required=True)
    p_init.add_argument("--persons", nargs="+", required=True, help="Anonymous person IDs for split disjointness.")
    p_init.add_argument("--duration", type=float, default=None)
    p_init.add_argument("--tolerance", type=float, default=0.25)
    p_init.add_argument("--include-yawn", action="store_true")

    p_cmp = sub.add_parser("compare", help="Validate blind reviewer A & B files and flag conflicts.")
    p_cmp.add_argument("--reviewer-a", type=Path, required=True)
    p_cmp.add_argument("--reviewer-b", type=Path, required=True)
    p_cmp.add_argument("--media", type=Path, default=None)
    p_cmp.add_argument("--out", type=Path, default=None)

    p_adj = sub.add_parser("adjudicate", help="Produce Telemio-compatible adjudicated reference JSONs.")
    p_adj.add_argument("--reviewer-a", type=Path, required=True)
    p_adj.add_argument("--reviewer-b", type=Path, required=True)
    p_adj.add_argument("--decisions", type=Path, required=True)
    p_adj.add_argument("--out-dir", type=Path, required=True)
    p_adj.add_argument("--media", type=Path, default=None)

    p_exp = sub.add_parser("export-scorecard", help="Export redacted Area 3 accuracy scorecard JSON.")
    p_exp.add_argument("--inputs", type=Path, required=True, help="JSON file with callRecords and optional syntheticChecks.")
    p_exp.add_argument("--registry", type=Path, default=None)
    p_exp.add_argument("--split", choices=("train", "dev", "holdout"), default="holdout")
    p_exp.add_argument("--out", type=Path, default=None)

    args = parser.parse_args(argv)
    try:
        if args.cmd == "init":
            pa, pb = init_blind_templates(
                media_path=args.media,
                out_dir=args.out_dir,
                call_id=args.call_id,
                split=args.split,
                person_ids=args.persons,
                registry_path=args.registry,
                duration_seconds=args.duration,
                tolerance_seconds=args.tolerance,
                include_exploratory_yawn=args.include_yawn,
            )
            print(json.dumps({"initialized": [pa.name, pb.name], "callId": args.call_id, "split": args.split}, sort_keys=True))
            return 0
        if args.cmd == "compare":
            sha = sha256_file(args.media) if args.media else None
            ra = json.loads(args.reviewer_a.read_text(encoding="utf-8"))
            rb = json.loads(args.reviewer_b.read_text(encoding="utf-8"))
            res = compare_reviewers(ra, rb, expected_sha256=sha)
            out_text = json.dumps(res, indent=2, sort_keys=True) + "\n"
            if args.out:
                args.out.write_text(out_text, encoding="utf-8")
            else:
                print(out_text, end="")
            return 0
        if args.cmd == "adjudicate":
            sha = sha256_file(args.media) if args.media else None
            ra = json.loads(args.reviewer_a.read_text(encoding="utf-8"))
            rb = json.loads(args.reviewer_b.read_text(encoding="utf-8"))
            dec = json.loads(args.decisions.read_text(encoding="utf-8"))
            bundle = adjudicate_annotations(ra, rb, dec, expected_sha256=sha)
            args.out_dir.mkdir(parents=True, exist_ok=True)
            cid = bundle["callId"]
            (args.out_dir / f"{cid}_bundle.json").write_text(json.dumps(bundle, indent=2, sort_keys=True) + "\n", encoding="utf-8")
            (args.out_dir / f"{cid}_visual_ref.json").write_text(
                json.dumps(bundle["visualReference"], indent=2, sort_keys=True) + "\n", encoding="utf-8"
            )
            for key in ("wording", "links"):
                if key + "Reference" in bundle:
                    (args.out_dir / f"{cid}_{key}_ref.json").write_text(
                        json.dumps(bundle[key + "Reference"], indent=2, sort_keys=True) + "\n", encoding="utf-8")
            if bundle["voiceReference"] is not None:
                (args.out_dir / f"{cid}_voice_ref.json").write_text(
                    json.dumps(bundle["voiceReference"], indent=2, sort_keys=True) + "\n", encoding="utf-8"
                )
            print(json.dumps({
                "callId": cid,
                "resolvedConflicts": bundle["resolvedConflicts"],
                "visualEvents": len(bundle["visualReference"]["events"]),
                "hasVoiceReference": bundle["voiceReference"] is not None,
            }, sort_keys=True))
            return 0
        if args.cmd == "export-scorecard":
            doc = json.loads(args.inputs.read_text(encoding="utf-8"))
            reg = load_split_registry(args.registry) if args.registry else None
            sc = export_accuracy_scorecard(
                call_records=doc.get("callRecords", []),
                registry=reg,
                split_filter=args.split,
                synthetic_checks=doc.get("syntheticChecks", []),
            )
            text = assert_redacted_json(sc)
            if args.out:
                args.out.write_text(text, encoding="utf-8")
            else:
                print(text, end="")
            return 0
    except WorkflowError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2
    return 1


if __name__ == "__main__":
    sys.exit(main())
