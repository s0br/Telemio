#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
cargo build --manifest-path engine/Cargo.toml --release --offline
build_release() {
    swift build --disable-sandbox --cache-path "$PWD/.build/cache" --manifest-cache local \
        -debug-info-format none -c release -Xswiftc -file-prefix-map -Xswiftc "$PWD=." "$@"
}
build_release
binary="$(build_release --show-bin-path)/LieToMe"
app="$PWD/dist/LieToMe.app"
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
codesign --force --sign - --identifier dev.lietome.app "$app"
codesign --verify --strict "$app"
echo "Built $app"
