#!/usr/bin/env python3
"""Run the fixed Telemio checks, keeping a private, resumable failure record."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time
import uuid

STEPS = [
    ["./scripts/check-abi.sh"], ["./scripts/check.sh"], ["./scripts/check-timing.sh"],
    ["./scripts/check-metrics.sh"], ["./scripts/check-transcripts.sh"],
    ["./scripts/run-scenarios"], ["./scripts/run-scenarios", "--manifest", "scripts/recording-scale.json"],
    ["./scripts/ui-journey.sh", "--model"]
]


def fingerprint(root):
    paths = [root / name for name in ("Package.swift", "Info.plist", "engine/Cargo.lock",
             "engine/Cargo.toml", "dist/Telemio.app/Contents/MacOS/Telemio")]
    for folder in ("Sources", "Tests", "scripts", "Tools", "engine/src"):
        paths.extend(f for f in (root / folder).rglob("*") if f.is_file() and "__pycache__" not in f.parts)
    h = hashlib.sha256()
    for f in sorted(paths):
        h.update(str(f.relative_to(root)).encode() + b"\0" + hashlib.sha256(f.read_bytes()).digest())
    for k in ("TELEMIO_PERF_CLIP", "TELEMIO_TRACK_FIXTURE"):
        val = os.environ.get(k)
        if val:
            h.update(k.encode() + hashlib.sha256(Path(val).read_bytes()).digest())
    return h.hexdigest()


def persist(file, report):
    tmp = file.with_suffix(".next")
    tmp.write_text(json.dumps(report, indent=2) + "\n")
    tmp.replace(file)


def tail(log):
    log.seek(max(0, log.tell() - 65536))
    text = log.read().decode("utf-8", "replace")
    text = re.sub(r'/(?:Users|private/var/folders|home)/[^\s:]+', '<private>', text)
    return "\n".join(line[:1000] for line in text.splitlines()
                     if not re.search(r"(?i)password|authorization|bearer |token[=:]|transcript[=:]|caption[=:]", line))


def run(root, out, stamp, commands=STEPS, timeout=1800, resume=False):
    out.mkdir(mode=0o700, parents=True, exist_ok=True)
    state = out / "result.json"
    if resume:
        doc = json.loads(state.read_text())
        if (doc.get("schema") != 1 or doc.get("fingerprint") != stamp or
                doc.get("commands") != commands or not isinstance(doc.get("attempts"), list)):
            raise ValueError("Incompatible or damaged record. Use a fresh run directory.")
    else:
        if state.exists():
            raise FileExistsError("Existing run. Use --resume or choose another directory.")
        doc = dict(schema=1, fingerprint=stamp, commands=commands, attempts=[])
    for index, cmd in enumerate(commands, 1):
        previous = [a for a in doc["attempts"] if a["step"] == index]
        if previous and previous[-1].get("status") == "passed":
            old = previous[-1]
            if (old.get("returnCode") != 0 or old.get("command") != cmd or
                    hashlib.sha256((out / old["log"]).read_bytes()).hexdigest() != old["logDigest"]):
                raise ValueError("Invalid completed step")
            continue
        name = "step-%02d-%s.log" % (index, uuid.uuid4().hex[:10])
        row = dict(step=index, command=cmd, started=time.time(), status="running", log=name)
        doc["attempts"].append(row)
        persist(state, doc)
        print(index, " ".join(cmd), flush=True)
        start = time.monotonic()
        code = -1
        with tempfile.TemporaryFile() as log:
            try:
                proc = subprocess.Popen(cmd, cwd=root, start_new_session=True, stdout=log, stderr=subprocess.STDOUT)
                try:
                    code = proc.wait(timeout=timeout)
                    row["status"] = "passed" if code == 0 else "failed"
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(proc.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    code = proc.wait()
                    row["status"] = "timeout"
            except OSError as error:
                row.update(status="failed", errno=error.errno)
            data = tail(log).encode()
        (out / name).write_bytes(data)
        row.update(returnCode=code, seconds=round(time.monotonic()-start, 3),
                   logDigest=hashlib.sha256(data).hexdigest())
        persist(state, doc)
        if row["status"] != "passed":
            return 1
    return 0


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument("out", type=Path)
    parser.add_argument("--resume", action="store_true")
    args = parser.parse_args()
    project = Path(__file__).resolve().parents[1]
    sys.exit(run(project, args.out.resolve(), fingerprint(project), resume=args.resume))
