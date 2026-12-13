#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p dist
codesign --verify --strict dist/LieToMe.app
dist/LieToMe.app/Contents/MacOS/LieToMe --preview "$PWD/dist/LieToMe-Preview.png"
release_dir="$(mktemp -d "$PWD/.build/package.XXXXXX")"
trap 'rm -rf "$release_dir"' EXIT
zip -q -X -r "$release_dir/LieToMe-Source.zip" README.md LICENSE CONTRIBUTING.md docs/guide.md docs/distribution.md docs/validation.md docs/images .github .gitignore Info.plist Package.swift Assets/LieToMe.icns Assets/Cover.jpg Sources Tests scripts engine/Cargo.toml engine/Cargo.lock engine/src -x '*/.DS_Store' '*.webm' '*.mp4' '*.mp3' '*.wav' '*.mov' '*.vtt' '*.srt'
(cd dist && zip -q -X -r "$release_dir/LieToMe-Mac.zip" LieToMe.app -x '*/.DS_Store' '*.webm' '*.mp4' '*.mp3' '*.wav' '*.mov' '*.vtt' '*.srt')
for archive in LieToMe-Mac.zip LieToMe-Source.zip; do
    unzip -tq "$release_dir/$archive"
    mv "$release_dir/$archive" "dist/$archive"
done
