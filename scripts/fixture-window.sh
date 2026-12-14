#!/bin/sh
# No script argument selects a window or enables a capture device.
set -eu
umask 077
if [ "${1:-}" = --instructions ]; then
    exec python3 "$(dirname "$0")/run-hardware" --instructions
fi
case "${1:-}" in
    --flash-click) echo "A 200 Hz pulse and a brief light flash repeat once per second. Use headphones and a comfortable volume." >&2 ;;
    --mic-tone) echo "External 320 Hz tone output. Use only on a separate reference machine. No microphone is opened." >&2 ;;
esac
cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$PWD/.build/cache"
work="$(mktemp -d "$PWD/.build/fixture.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
if [ "$#" = 1 ] && { [ "$1" = --monitor ] || [ "$1" = --check-monitor ]; }; then
    cargo build --manifest-path engine/Cargo.toml --release --offline >&2
    debug_build() {
        /usr/bin/xcrun swift build -c debug --jobs 2 --disable-sandbox \
            --cache-path "$PWD/.build/cache" --manifest-cache local "$@"
    }
    debug_build >&2
    app="$work/TelemioQA.app"
    mkdir -p "$app/Contents/MacOS"
    cp "$(debug_build --show-bin-path)/Telemio" "$app/Contents/MacOS/Telemio"
    cp Info.plist "$app/Contents/Info.plist"
    /usr/bin/plutil -replace CFBundleIdentifier -string dev.telemio.fixture-monitor "$app/Contents/Info.plist"
    /usr/bin/plutil -replace CFBundleDisplayName -string "Telemio QA" "$app/Contents/Info.plist"
    /usr/bin/plutil -remove CFBundleDocumentTypes "$app/Contents/Info.plist"
    codesign --force --sign - "$app" >&2
    codesign --verify --strict "$app" >&2
    if [ "$1" = --monitor ]; then
        echo "Choose Go live and explicitly select Telemio QA Fixture. Confirm the chosen inputs. Redacted 1 Hz NDJSON goes to stdout." >&2
        "$app/Contents/MacOS/Telemio" --qa-live-metrics
    fi
    exit 0
fi

app="$work/TelemioFixture.app"
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.telemio.fixture-window</string>
<key>CFBundleName</key><string>Telemio Fixture</string>
<key>CFBundleExecutable</key><string>TelemioFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
/usr/bin/xcrun swiftc -parse-as-library Tools/FixtureWindow.swift -o "$app/Contents/MacOS/TelemioFixture"
codesign --force --sign - "$app" >&2
codesign --verify --strict "$app" >&2
"$app/Contents/MacOS/TelemioFixture" "$@"
