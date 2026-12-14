#!/bin/sh
# Deterministic black frames and a tone test data flow, never face accuracy.
set -eu
cd "$(dirname "$0")/.."
bin="$PWD/dist/Telemio.app/Contents/MacOS/Telemio"
test -x "$bin" || { echo "Run ./scripts/build.sh first." >&2; exit 1; }
mkdir -p .build
work="$(mktemp -d "$PWD/.build/metrics.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
ffmpeg -nostdin -hide_banner -loglevel error \
  -f lavfi -i "color=c=black:size=160x120:rate=10:duration=2" \
  -f lavfi -i "sine=frequency=200:sample_rate=16000:duration=2" \
  -map 0:v -map 1:a -c:v mjpeg -c:a pcm_s16le "$work/PrivateMovie.mov"
ffmpeg -nostdin -hide_banner -loglevel error -i "$work/PrivateMovie.mov" -c:v copy -an "$work/silent.mov"
printf '1\n00:00:00,000 --> 00:00:01,000\nPrivateCue\n\n' > "$work/PrivateCaption.srt"
"$bin" --metrics "$work/PrivateMovie.mov" --captions "$work/PrivateCaption.srt" \
    --require-audio --seek 1.4,0.7 --timeout 60 > "$work/ok.json"
status=0
"$bin" --metrics "$work/silent.mov" --require-landmarks --require-audio --timeout 60 \
    > "$work/expected.json" || status=$?
test "$status" = 3 || { echo "Expected two unavailable signals, got exit $status" >&2; exit 1; }
status=0
"$bin" --metrics "$work/PrivateMovie.mov" --seek nan > "$work/invalid.json" || status=$?
test "$status" = 2 || exit 1
/usr/bin/xcrun python3 - "$work" <<'PY'
import json, pathlib, sys
folder = pathlib.Path(sys.argv[1])
def read(name):
    text = (folder / name).read_text()
    if "Private" in text or str(folder) in text:
        raise SystemExit("Metrics exposed source metadata")
    report = json.loads(text)
    if report["schemaVersion"] != 1 or report["kind"] != "recording":
        raise SystemExit("Unexpected metrics version")
    return report

r = read("ok.json")
v, a = r["video"], r["audio"]
if (r["failedChecks"] or r["captions"] != 1 or v["state"] != "complete" or
    v["frames"] != 20 or v["framesWithLandmarks"] or v["movements"] or
    v.get("firstLandmarkBatchMS") is not None or abs(v["lastPTS"] - 1.9) > 0.001 or
    a["state"] != "complete" or a["windows"] != 20 or a["pitchedWindows"] < 19 or
    abs(a["firstWindowEnd"] - 0.1) > 0.001):
    raise SystemExit("Unexpected recording/voice measurements")
if len(r["seeks"]) != 2 or any(abs(probe["framePTS"] - t) > 0.002 or
        abs(probe["comparisonPTS"][0] - max(0, t-1)) > 0.002
        for probe, t in zip(r["seeks"], [1.4, 0.7])):
    raise SystemExit("Incorrect frame returned after seek")
for key in ["analysisMS", "detectorMS", "batchDeliveryMS"]:
    t = v[key]
    if t["count"] < 1 or (key != "batchDeliveryMS" and t["count"] != 20) or not 0 <= t["p50"] <= t["p95"] <= t["max"]:
        raise SystemExit("Invalid timing distribution for " + key)
r = read("expected.json")
if sorted(r["failedChecks"]) != ["audio", "landmarks"] or r["audio"]["state"] != "noTrack":
    raise SystemExit("Missing measurements must fail requested checks")
if read("invalid.json").get("error") != "arguments":
    raise SystemExit("Malformed requests must fail without opening media")
print("Recording metrics JSON, timing, missing signals, redaction and input checks passed.")
PY
