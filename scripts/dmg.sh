#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
. ./scripts/toolchain.sh

if [ "${TELEMIO_OFFLINE:-0}" = 1 ]; then
    unset TELEMIO_DEVELOPER_ID TELEMIO_NOTARY_PROFILE
fi
identity="${TELEMIO_DEVELOPER_ID:-}"
profile="${TELEMIO_NOTARY_PROFILE:-}"
app="${1:-$PWD/dist/Telemio.app}"

/usr/bin/xcrun python3 -B scripts/release.py app "$app"

version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
build="$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")"
tag="${TELEMIO_RELEASE_TAG:-v$version}"
repo="${TELEMIO_GITHUB_REPO:-s0br/Telemio}"
download_base="${TELEMIO_DOWNLOAD_BASE_URL:-https://github.com/$repo/releases/download/$tag}"
dmg_name="Telemio-${version}-arm64.dmg"
dmg_out="$PWD/dist/$dmg_name"

work="$(mktemp -d "$PWD/dist/.dmg.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
stage="$work/stage"
mkdir -p "$stage"

# ditto preserves code signatures, extended attributes, and executable permissions.
/usr/bin/ditto "$app" "$stage/Telemio.app"
ln -s /Applications "$stage/Applications"
cp LICENSE "$stage/LICENSE"

staged_dmg="$work/$dmg_name"
/usr/bin/hdiutil create \
    -volname "Telemio $version" \
    -srcfolder "$stage" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$staged_dmg"

if [ -n "$identity" ]; then
    /usr/bin/codesign --force --sign "$identity" --timestamp "$staged_dmg"
    /usr/bin/codesign --verify --verbose=2 "$staged_dmg"
fi

if [ -n "$profile" ]; then
    if [ -z "$identity" ]; then
        echo "Notarization requires TELEMIO_DEVELOPER_ID." >&2
        exit 1
    fi
    /usr/bin/xcrun notarytool submit "$staged_dmg" --keychain-profile "$profile" \
        --wait --output-format plist > "$work/notary.plist"
    if [ "$(plutil -extract status raw "$work/notary.plist")" != "Accepted" ]; then
        echo "Apple did not accept the DMG submission." >&2
        plutil -extract id raw "$work/notary.plist" >&2
        exit 1
    fi
    /usr/bin/xcrun stapler staple "$staged_dmg"
    /usr/bin/xcrun stapler validate "$staged_dmg"
fi

/usr/bin/hdiutil verify "$staged_dmg"
mv "$staged_dmg" "$dmg_out"
(cd "$PWD/dist" && shasum -a 256 "$dmg_name" > "${dmg_name}.sha256")
(cd "$PWD/dist" && shasum -a 256 -c "${dmg_name}.sha256")

# Emit machine-readable release.json consumed by Telemio's in-app UpdateChecker and VPS mirrors.
TELEMIO_DMG_NAME="$dmg_name" \
TELEMIO_VERSION="$version" \
TELEMIO_BUILD="$build" \
TELEMIO_TAG="$tag" \
TELEMIO_REPO="$repo" \
TELEMIO_DOWNLOAD_BASE="$download_base" \
TELEMIO_RELEASE_NOTES="${TELEMIO_RELEASE_NOTES:-}" \
/usr/bin/xcrun python3 -B - <<'PY'
import datetime, hashlib, json, os
from pathlib import Path

dist = Path("dist")
version = os.environ["TELEMIO_VERSION"]
build = int(os.environ["TELEMIO_BUILD"])
tag = os.environ["TELEMIO_TAG"]
repo = os.environ["TELEMIO_REPO"]
base = os.environ["TELEMIO_DOWNLOAD_BASE"].rstrip("/")
dmg_name = os.environ["TELEMIO_DMG_NAME"]
notes = os.environ.get("TELEMIO_RELEASE_NOTES", "").strip()

def entry(filename):
    path = dist / filename
    if not path.is_file():
        return None
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    return {
        "filename": filename,
        "url": f"{base}/{filename}",
        "sha256": digest,
        "bytes": path.stat().st_size,
    }

manifest = {
    "schemaVersion": 1,
    "version": version,
    "build": build,
    "tag": tag,
    "title": f"Telemio {version} (build {build})",
    "minimumOS": "14.0",
    "arch": "arm64",
    "license": "GPL-3.0-only",
    "publishedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "releaseURL": f"https://github.com/{repo}/releases/tag/{tag}",
    "notes": notes or f"Telemio {version} (build {build}) for Apple Silicon macOS 14+.",
    "dmg": entry(dmg_name),
}
zip_entry = entry("Telemio-Mac.zip")
if zip_entry:
    manifest["zip"] = zip_entry
src_entry = entry("Telemio-Source.zip")
if src_entry:
    manifest["sourceZip"] = src_entry

out = dist / "release.json"
out.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print(f"Built {dist / dmg_name} and wrote {out}")
PY
