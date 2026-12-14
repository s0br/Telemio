#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
. ./scripts/toolchain.sh
# Offline verification never inherits credentials from a developer's shell.
if [ "${TELEMIO_OFFLINE:-0}" = 1 ]; then
    unset TELEMIO_DEVELOPER_ID TELEMIO_NOTARY_PROFILE
fi
export CARGO_NET_OFFLINE=true
identity="${TELEMIO_DEVELOPER_ID:-}"
profile="${TELEMIO_NOTARY_PROFILE:-}"
case "$identity" in
    "")
        if [ -n "$profile" ]; then
            echo "Notarization requires TELEMIO_DEVELOPER_ID." >&2
            exit 1
        fi ;;
    "Developer ID Application: "?*) ;;
    *) echo "TELEMIO_DEVELOPER_ID must name a Developer ID Application signing identity." >&2; exit 1 ;;
esac
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
./scripts/check-abi.sh
build_release() {
    /usr/bin/xcrun swift build --disable-sandbox --cache-path "$PWD/.build/cache" --manifest-cache local \
        -debug-info-format none -c release -Xswiftc -file-prefix-map -Xswiftc "$PWD=." "$@"
}
build_release
binary="$(build_release --show-bin-path)/Telemio"
mkdir -p dist
work="$(mktemp -d "$PWD/dist/.build.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
app="$work/Telemio.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/Telemio"
/usr/bin/strip -S -x "$app/Contents/MacOS/Telemio"
if LC_ALL=C grep -aFq "$PWD/" "$app/Contents/MacOS/Telemio"; then
    echo "The executable contains the local checkout path. Check release compiler flags." >&2
    exit 1
fi
cp Info.plist "$app/Contents/Info.plist"
bundle_id="$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")"
cp LICENSE "$app/Contents/Resources/"
cp Assets/Telemio.icns Assets/DeviceCheck.png "$app/Contents/Resources/"
cp -R Assets/Models/TelemioFaceDetector.mlmodelc Assets/Models/TelemioFaceLandmarks.mlmodelc \
    Assets/Models/THIRD_PARTY_LICENSES.txt "$app/Contents/Resources/"
if [ -z "$identity" ]; then
    codesign --force --sign - --identifier "$bundle_id" "$app"
else
    # Hardened Runtime needs explicit audio input entitlement for opt-in mic capture.
    cat > "$work/entitlements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
    <key>com.apple.security.device.audio-input</key><true/>
</dict></plist>
PLIST
    codesign --force --sign "$identity" --timestamp --options runtime \
        --entitlements "$work/entitlements.plist" --identifier "$bundle_id" "$app"
fi
codesign --verify --strict "$app"
if [ -n "$profile" ]; then
    ditto -c -k --keepParent "$app" "$work/submission.zip"
    xcrun notarytool submit "$work/submission.zip" --keychain-profile "$profile" \
        --wait --output-format plist > "$work/result.plist"
    if [ "$(plutil -extract status raw "$work/result.plist")" != "Accepted" ]; then
        echo "Apple did not accept this submission. Check the notarytool log for the following ID." >&2
        plutil -extract id raw "$work/result.plist" >&2
        exit 1
    fi
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
    codesign --verify --strict "$app"
fi
/usr/bin/xcrun python3 -B scripts/release.py app "$app"
# Keep the previous build intact until all requested checks have succeeded.
out="$PWD/dist/Telemio.app"
if [ -e "$out" ]; then mv "$out" "$work/previous.app"; fi
if ! mv "$app" "$out"; then
    if [ -e "$work/previous.app" ]; then mv "$work/previous.app" "$out"; fi
    exit 1
fi
echo "Built $out"
