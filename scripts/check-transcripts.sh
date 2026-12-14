#!/bin/sh
# Fully synthetic, consent-free CLI contract check. No account or speech service.
set -eu
cd "$(dirname "$0")/.."
app="$PWD/dist/Telemio.app/Contents/MacOS/Telemio"
tmp=$(mktemp -d "$PWD/.build/transcript-check.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/source.srt" <<'SRT'
1
00:00:01,000 --> 00:00:02,000
Lee: Could you send the proposal by Monday?

2
00:00:03,000 --> 00:00:04,000
Ari: Yes, I can.

3
00:00:05,000 --> 00:00:06,000
Ari: Actually, make that Wednesday instead.
SRT
head -n 7 "$tmp/source.srt" > "$tmp/observed.srt"
cat > "$tmp/labels.json" <<'JSON'
{"schemaVersion":1,"sellers":["Lee"],"buyers":["Ari"],"checks":[
{"through":6,"preset":0,"expected":"Accepted","owner":"Ari","deadline":"Wednesday","turns":[0,1,2],"corrected":false},
{"through":2,"preset":0,"expected":"Proposed","turns":[0]}]}
JSON
"$app" --validate-captions "$tmp/source.srt" "$tmp/observed.srt" > "$tmp/errors.json"
"$app" --validate-coaching "$tmp/source.srt" "$tmp/labels.json" > "$tmp/goals.json"
/usr/bin/xcrun python3 -B - "$tmp" <<'PY'
import json
import sys
from pathlib import Path
def read(name, kind):
    data = (Path(sys.argv[1]) / name).read_text()
    result = json.loads(data)
    if result["kind"] != kind or result["schemaVersion"] != 1 or any(
            word in data for word in ["Lee", "Ari", "Wednesday", "proposal", sys.argv[1]]):
        raise SystemExit("Unexpected schema or private data")
    return result

a = read("errors.json", "captionValidation")
g = read("goals.json", "coachingValidation")["groups"][0]
if not a["missingFinalCue"] or a["missingCues"] != 1 or a["wordErrors"] != 5 or a["referenceWords"] != 15:
    raise SystemExit("Caption mismatch")
if (g["exactStage"], g["ownerExact"], g["dateExact"], g["evidenceExact"], g["matched"]) != (2,1,1,2,1):
    raise SystemExit("Goal checkpoint mismatch")
print("Caption omissions, role mapping, evidence, owner, corrected date, rewind and redaction passed.")
PY
