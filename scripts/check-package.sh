#!/bin/sh
# Exercise exactly the shipped source, independently of local caches and old binaries.
set -eu
cd "$(dirname "$0")/.."
root="$PWD"
scratch="$(mktemp -d /tmp/telemio-release.XXXXXXXX)"
trap 'rm -rf "$scratch"' EXIT
unzip -q "$root/dist/Telemio-Source.zip" -d "$scratch/source"
unzip -q "$root/dist/Telemio-Mac.zip" -d "$scratch/binary"
codesign --verify --strict "$scratch/binary/Telemio.app"
cmp "$scratch/binary/Telemio.app/Contents/MacOS/Telemio" "$root/dist/Telemio.app/Contents/MacOS/Telemio"
cd "$scratch/source"
./scripts/check.sh
./scripts/build.sh
./scripts/check-timing.sh
dist/Telemio.app/Contents/MacOS/Telemio --preview "$scratch/preview.png"
test -s "$scratch/preview.png"
echo "Packaged binary verified. Clean build, tests, timing checks and source chooser render passed."
