#!/bin/sh
# Exercise exactly the shipped source, independently of local caches and old binaries.
set -eu
cd "$(dirname "$0")/.."
root="$PWD"
scratch="$(mktemp -d /tmp/lietome-release.XXXXXXXX)"
trap 'rm -rf "$scratch"' EXIT
unzip -q "$root/dist/LieToMe-Source.zip" -d "$scratch/source"
unzip -q "$root/dist/LieToMe-Mac.zip" -d "$scratch/binary"
codesign --verify --strict "$scratch/binary/LieToMe.app"
cmp "$scratch/binary/LieToMe.app/Contents/MacOS/LieToMe" "$root/dist/LieToMe.app/Contents/MacOS/LieToMe"
cd "$scratch/source"
./scripts/check.sh
./scripts/build.sh
./scripts/check-timing.sh
dist/LieToMe.app/Contents/MacOS/LieToMe --preview "$scratch/preview.png"
test -s "$scratch/preview.png"
echo "Packaged binary verified. Clean build, tests, timing checks and source chooser render passed."
