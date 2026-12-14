#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
. ./scripts/toolchain.sh
mkdir -p dist .build
/usr/bin/xcrun python3 -B scripts/release.py app dist/Telemio.app
dist/Telemio.app/Contents/MacOS/Telemio --preview "$PWD/dist/Telemio-Preview.png"
release_dir="$(mktemp -d "$PWD/.build/package.XXXXXX")"
trap 'rm -rf "$release_dir"' EXIT
/usr/bin/xcrun python3 -B scripts/release.py package "$release_dir"
# Check the staged bytes again before replacing either archive. A partial
# failure restores every replaced file and retains the prior pair separately.
/usr/bin/xcrun python3 -B scripts/release.py install "$release_dir"
