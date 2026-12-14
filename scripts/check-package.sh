#!/bin/sh
# Exercise exactly the shipped source, independently of local caches and old binaries.
set -eu
cd "$(dirname "$0")/.."
. ./scripts/toolchain.sh
# A verification rebuild must never sign with a real identity or submit a second copy.
unset TELEMIO_DEVELOPER_ID TELEMIO_NOTARY_PROFILE
export TELEMIO_OFFLINE=1 CARGO_NET_OFFLINE=true PYTHONDONTWRITEBYTECODE=1
/usr/bin/xcrun python3 -B scripts/release.py verify dist
root="$PWD"
mkdir -p .build
scratch="$(mktemp -d "$PWD/.build/telemio-release.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
mkdir "$scratch/repacked"
/usr/bin/xcrun python3 -B scripts/release.py package "$scratch/repacked"
for archive in Telemio-Source.zip Telemio-Mac.zip; do
    cmp "$root/dist/$archive" "$scratch/repacked/$archive"
    cmp "$root/dist/$archive.sha256" "$scratch/repacked/$archive.sha256"
done
unzip -q "$root/dist/Telemio-Source.zip" -d "$scratch/source"
/usr/bin/xcrun python3 -B scripts/release.py clean-source "$scratch/source"
unzip -q "$root/dist/Telemio-Mac.zip" -d "$scratch/binary"
/usr/bin/xcrun python3 -B scripts/release.py app "$scratch/binary/Telemio.app"
cmp "$scratch/binary/Telemio.app/Contents/MacOS/Telemio" "$root/dist/Telemio.app/Contents/MacOS/Telemio"
cd "$scratch/source"
./scripts/check.sh
./scripts/build.sh
./scripts/check-timing.sh
./scripts/check-metrics.sh
./scripts/check-transcripts.sh
./scripts/run-scenarios
./scripts/ui-journey.sh --model
./scripts/ui-journey.sh --scenario
if command -v espeak-ng >/dev/null 2>&1 && ffmpeg -hide_banner -filters 2>/dev/null | grep -q 'drawtext'; then
    /usr/bin/xcrun python3 -B Tools/replay_demo.py --app .build/debug/Telemio --output "$scratch/dialogue.mp4"
    /usr/bin/xcrun python3 -B Tools/replay_demo.py --verify --output "$scratch/dialogue.mp4"
else
    echo "Native dialogue render skipped. Install espeak-ng and FFmpeg with drawtext to verify it."
fi
dist/Telemio.app/Contents/MacOS/Telemio --preview "$scratch/preview.png"
test -s "$scratch/preview.png"
echo "Deterministic packages, clean build, offline tests, timing, review scenarios and chooser render passed."
