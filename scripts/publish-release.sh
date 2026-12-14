#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
. ./scripts/toolchain.sh

usage() {
    echo "Usage: $0 <tag> [--prerelease] [--skip-check] [--repo owner/name] [--target ref] [--notes-file path]" >&2
    exit 2
}

[ "$#" -ge 1 ] || usage
tag="$1"
shift

prerelease=0
skip_check=0
repo="${TELEMIO_GITHUB_REPO:-s0br/Telemio}"
target="${TELEMIO_RELEASE_TARGET:-main}"
notes_file=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --prerelease) prerelease=1 ;;
        --skip-check) skip_check=1 ;;
        --repo) shift; [ "$#" -ge 1 ] || usage; repo="$1" ;;
        --target) shift; [ "$#" -ge 1 ] || usage; target="$1" ;;
        --notes-file) shift; [ "$#" -ge 1 ] || usage; notes_file="$1" ;;
        *) usage ;;
    esac
    shift
done

version="$(plutil -extract CFBundleShortVersionString raw Info.plist)"
build="$(plutil -extract CFBundleVersion raw Info.plist)"
case "$tag" in
    "v${version}"|"v${version}-alpha."*) ;;
    *)
        echo "Tag '$tag' does not match Info.plist version '$version' (expected v$version or v${version}-alpha.N)." >&2
        exit 1 ;;
esac

if [ "$skip_check" -eq 0 ]; then
    ./scripts/check.sh
fi
./scripts/build.sh
./scripts/package.sh
TELEMIO_RELEASE_TAG="$tag" TELEMIO_GITHUB_REPO="$repo" ./scripts/dmg.sh

dmg_name="Telemio-${version}-arm64.dmg"
(
    cd dist
    shasum -a 256 -c "${dmg_name}.sha256" Telemio-Mac.zip.sha256 Telemio-Source.zip.sha256
)

notes_tmp=""
if [ -z "$notes_file" ]; then
    notes_tmp="$(mktemp "$PWD/dist/.notes.XXXXXXXX")"
    trap 'rm -f "$notes_tmp"' EXIT
    sig_note="Ad-hoc signed development build. Build locally or right-click → Open if Gatekeeper warns."
    if [ -n "${TELEMIO_DEVELOPER_ID:-}" ] && [ -n "${TELEMIO_NOTARY_PROFILE:-}" ]; then
        sig_note="Signed with Developer ID and notarized by Apple."
    elif [ -n "${TELEMIO_DEVELOPER_ID:-}" ]; then
        sig_note="Signed with Developer ID (notarization pending)."
    fi
    cat > "$notes_tmp" <<EOF
Telemio ${version} (Build ${build}) for Apple Silicon macOS 14+.

- **Installer**: \`${dmg_name}\` (drag \`Telemio.app\` to \`Applications\`)
- **Direct archive** (used by in-app **Settings → This Mac → Software updates**): \`Telemio-Mac.zip\`
- **Source archive**: \`Telemio-Source.zip\`
- **Manifest**: \`release.json\` (SHA-256 digests and sizes for automated VPS mirroring and update checks)
- **Signing**: ${sig_note}
- **License**: GPL-3.0-only
EOF
    notes_file="$notes_tmp"
fi

assets="dist/${dmg_name} dist/${dmg_name}.sha256 dist/Telemio-Mac.zip dist/Telemio-Mac.zip.sha256 dist/Telemio-Source.zip dist/Telemio-Source.zip.sha256 dist/release.json"

if gh release view "$tag" -R "$repo" >/dev/null 2>&1; then
    # shellcheck disable=SC2086
    gh release upload "$tag" $assets -R "$repo" --clobber
    gh release edit "$tag" -R "$repo" --title "Telemio ${tag}" --notes-file "$notes_file"
else
    extra_flag=""
    if [ "$prerelease" -eq 1 ]; then
        extra_flag="--prerelease"
    fi
    # shellcheck disable=SC2086
    gh release create "$tag" $assets -R "$repo" \
        --target "$target" \
        --title "Telemio ${tag}" \
        --notes-file "$notes_file" \
        $extra_flag
fi

echo "Published release $tag on https://github.com/$repo/releases/tag/$tag"
