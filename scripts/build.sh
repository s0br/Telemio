#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
identity="${LIETOME_DEVELOPER_ID:-}"
profile="${LIETOME_NOTARY_PROFILE:-}"
case "$identity" in
    "")
        if [ -n "$profile" ]; then
            echo "Notarization requires LIETOME_DEVELOPER_ID." >&2
            exit 1
        fi ;;
    "Developer ID Application: "?*) ;;
    *) echo "LIETOME_DEVELOPER_ID must name a Developer ID Application signing identity." >&2; exit 1 ;;
esac
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
cargo build --manifest-path engine/Cargo.toml --release --offline
build_release() {
    swift build --disable-sandbox --cache-path "$PWD/.build/cache" --manifest-cache local \
        -debug-info-format none -c release -Xswiftc -file-prefix-map -Xswiftc "$PWD=." "$@"
}
build_release
binary="$(build_release --show-bin-path)/LieToMe"
mkdir -p dist
work="$(mktemp -d "$PWD/dist/.build.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
app="$work/LieToMe.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/LieToMe"
/usr/bin/strip -S -x "$app/Contents/MacOS/LieToMe"
if LC_ALL=C grep -aFq "$PWD/" "$app/Contents/MacOS/LieToMe"; then
    echo "The executable contains the local checkout path. Check release compiler flags." >&2
    exit 1
fi
cp Info.plist "$app/Contents/Info.plist"
cp LICENSE "$app/Contents/Resources/"
cp Assets/Cover.jpg "$app/Contents/Resources/"
if [ -e Assets/LieToMe.icns ]; then cp Assets/LieToMe.icns "$app/Contents/Resources/"; fi
if [ -z "$identity" ]; then
    codesign --force --sign - --identifier dev.lietome.app "$app"
else
    # Hardened Runtime needs explicit audio input entitlement for opt-in mic capture.
    cat > "$work/entitlements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
    <key>com.apple.security.device.audio-input</key><true/>
</dict></plist>
PLIST
    codesign --force --sign "$identity" --timestamp --options runtime \
        --entitlements "$work/entitlements.plist" --identifier dev.lietome.app "$app"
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
# Keep the previous build intact until all requested checks have succeeded.
out="$PWD/dist/LieToMe.app"
if [ -e "$out" ]; then mv "$out" "$work/previous.app"; fi
if ! mv "$app" "$out"; then
    if [ -e "$work/previous.app" ]; then mv "$work/previous.app" "$out"; fi
    exit 1
fi
echo "Built $out"
