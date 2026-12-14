#!/usr/bin/env python3
"""Drive the dedicated debug QA bundle over NDJSON. No live input paths."""
import argparse
import json
import math
import os
from pathlib import Path
import re
import signal
import subprocess
import sys

OPS = {"open", "play", "pause", "seek", "select", "assign", "correct", "react",
       "loop", "search", "goal", "save", "relink", "reopen", "replace", "stop"}
REPLACES = {"open", "replace", "reopen", "stop"}
DIGEST = re.compile(r"[0-9a-f]{64}")
DEFAULT = Path(__file__).resolve().parents[1] / "scripts" / "review-scenarios.json"


def check(condition, detail):
    if not condition:
        raise ValueError(detail)


def commands(plan):
    check(isinstance(plan, dict) and plan.get("schemaVersion") == 1, "Wrong plan version")
    steps = plan.get("steps")
    check(isinstance(steps, list) and 1 <= len(steps) <= 128, "Invalid step count")
    generation = 0
    requests = []
    for index, step in enumerate(steps, 1):
        check(isinstance(step, dict) and step.keys() <= {"op", "value", "seconds", "index", "expect"},
              f"Invalid fields at step {index}")
        op = step.get("op")
        check(isinstance(op, str) and op in OPS and (op == "open") == (index == 1)
              and (op == "stop") == (index == len(steps)), f"Invalid operation at step {index}")
        check(isinstance(step.get("expect", {}), dict), f"Invalid expectations at step {index}")
        if op in ("open", "replace"):
            check(step.get("value") == ("pattern" if op == "open" else "alternate"),
                  f"Unknown test fixture at step {index}")
        req = {k: v for k, v in step.items() if k != "expect"}
        req.update(schemaVersion=1, sequence=index, generation=generation)
        raw = json.dumps(req, allow_nan=False, separators=(",", ":")).encode()
        check(len(raw) <= 2048, f"Request too long at step {index}")
        requests.append(raw)
        generation += int(op in REPLACES)
    return b"\n".join(requests) + b"\n"


def validate(plan, output):
    lines = output.splitlines()
    steps = plan["steps"]
    generation = 0
    media = archive = None
    replies = []
    for index, step in enumerate(steps, 1):
        check(index <= len(lines), f"Missing reply at step {index}")
        row = json.loads(lines[index-1])
        op = step["op"]
        generation += int(op in REPLACES)
        check(isinstance(row, dict) and row.get("schemaVersion") == 1 and row.get("sequence") == index,
              f"Invalid envelope at step {index}")
        check(row.get("status") == "passed", f"App rejected step {index} ({op})")
        check(row.get("generation") == generation and row.get("op") == op,
              f"Stale or mismatched reply at step {index}")
        if op != "stop":
            fresh = row.get("mediaHash")
            check(isinstance(fresh, str) and DIGEST.fullmatch(fresh), f"Invalid media digest at step {index}")
            if op == "replace":
                check(media != fresh, "Replacement did not change the recording")
            elif media is not None:
                check(fresh == media, f"Unexpected media change at step {index}")
            media = fresh
        if op in ("save", "reopen"):
            digest = row.get("archiveHash")
            check(isinstance(digest, str) and DIGEST.fullmatch(digest), "Missing review digest")
            if op == "reopen":
                check(archive == digest, "Reopening mutated the review")
            archive = digest
        for key, expected in step.get("expect", {}).items():
            check(key in row, f"Missing field {key} at step {index}")
            value = row[key]
            if key in ("playhead", "framePTS", "leadIn"):
                ok = (type(value) in (int, float) and type(expected) in (int, float)
                      and math.isfinite(value) and abs(value - expected) <= 0.002)
            else:
                ok = type(value) is type(expected) and value == expected
            check(ok, f"Expectation failed for {key} at step {index} ({op})")
        replies.append(row)
    check(len(lines) == len(steps), "Extra replies")
    return replies


def run(binary, plan, timeout=120):
    data = commands(plan)
    with subprocess.Popen([str(binary.resolve()), "--scenario"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, start_new_session=True) as proc:
        try:
            output, _ = proc.communicate(input=data, timeout=timeout)
        except (subprocess.TimeoutExpired, KeyboardInterrupt):
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            proc.wait()
            raise
        replies = validate(plan, output)
        check(proc.returncode == 0, f"App failed with exit {proc.returncode}")
    return {"kind": "reviewScenario", "schemaVersion": 1, "status": "passed", "steps": replies}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("plan", type=Path, nargs="?", default=DEFAULT)
    args = parser.parse_args()
    try:
        result = run(args.binary, json.loads(args.plan.read_bytes()))
    except (ValueError, OSError, subprocess.TimeoutExpired) as error:
        detail = str(error) if type(error) is ValueError else type(error).__name__
        print(json.dumps({"kind": "reviewScenario", "schemaVersion": 1, "status": "failed",
                          "error": detail}), file=sys.stderr)
        return 1
    print(json.dumps(result, sort_keys=True, allow_nan=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
