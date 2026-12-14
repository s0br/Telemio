#!/bin/sh
# Launch only the dedicated debug package. Never mutate an installed app.
set -eu
case "${1:-}" in
    --model|--desktop|--prepare-desktop|--scenario) mode="$1" ;;
    *) echo 'Usage: scripts/ui-journey.sh --model | --desktop | --prepare-desktop | --scenario' >&2; exit 2 ;;
esac
[ "$#" = 1 ] || exit 2
cd "$(dirname "$0")/.."
umask 077
# AppKit may abort inside NSApplication.init without a WindowServer session.
# Use a distinct non-success status before touching test data or preferences.
if [ "$mode" = "--desktop" ]; then
    /usr/bin/xcrun python3 -B - <<'PYDESKTOP'
import ctypes
import json
import sys
graphics = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
graphics.CGSessionCopyCurrentDictionary.restype = ctypes.c_void_p
count = ctypes.c_uint32()
if (not graphics.CGSessionCopyCurrentDictionary() or
        graphics.CGGetActiveDisplayList(0, None, ctypes.byref(count)) != 0 or count.value == 0):
    print(json.dumps(dict(kind="desktopJourney", status="blocked", reason="noWindowServerSession")))
    sys.exit(77)
PYDESKTOP
fi
. ./scripts/toolchain.sh >&2
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
cargo build --manifest-path engine/Cargo.toml --target-dir engine/target --release --locked --offline >&2
build_qa() {
    /usr/bin/xcrun swift build --jobs 2 --disable-sandbox --cache-path "$PWD/.build/cache" --manifest-cache local -c debug "$@"
}
build_qa >&2
binary="$(build_qa --show-bin-path)/Telemio"
work="$(mktemp -d "$PWD/.build/ui-journey.XXXXXXXX")"
app="$work/Telemio.app"
trap 'rm -rf "$app"' EXIT
mkdir -p "$app/Contents/MacOS"
cp "$binary" "$app/Contents/MacOS/Telemio"
cp Info.plist "$app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string dev.telemio.journey "$app/Contents/Info.plist"
plutil -remove CFBundleDocumentTypes "$app/Contents/Info.plist"
if [ "$mode" = "--prepare-desktop" ]; then
    mkdir -p "$app/Contents/Resources"
    touch "$app/Contents/Resources/fixture-desktop.flag"
fi
codesign --force --sign - --identifier dev.telemio.journey "$app" >&2
codesign --verify --strict "$app"
if [ "$mode" = "--prepare-desktop" ]; then
    trap - EXIT
    printf '%s\n' "$app"
    exit 0
fi
if [ "$mode" = "--scenario" ]; then
    /usr/bin/xcrun python3 -B Tools/scenario_client.py "$app/Contents/MacOS/Telemio" scripts/review-scenarios.json
    exit $?
fi
deadline="$PWD/scripts/deadline.py"
cd "$work"
echo "Journey artifacts in $work" >&2
result=0
/usr/bin/xcrun python3 -B "$deadline" 150 "$app/Contents/MacOS/Telemio" "$mode" >report.json || result=$?
cat report.json
[ "$result" -eq 0 ] || exit "$result"
/usr/bin/xcrun python3 -B - "$mode" <<'PY'
import json
import sys
from pathlib import Path

desktop = sys.argv[1] == "--desktop"
report = json.loads(Path("report.json").read_bytes())
expected = "desktopJourney" if desktop else "modelJourney"
required = {"pairedDrop", "media", "preview", "restored", "cancelled", "noClobber", "stopInSheet"}
required.update({"batch", "batchUndo", "transcriptPreview", "reactionEvidence", "reactionAccepted",
                 "reactionDismissed", "reactionUndo", "reactionRestored", "reviewerMark", "anchorCleared",
                 "persist", "goalEvidence"})
if desktop:
    required.update({"singleTranscript", "transcriptClosed", "commitSpeaker", "consentCleared",
                     "noDirectSend", "unapproved", "sendAvailable", "previewClosed",
                     "query", "stopKey", "hidden", "compact", "detailed", "detailDisabled",
                     "reviewEdited", "markCancelled", "topicRejected", "reaction.loop.range",
                     "reaction.replay.range", "historyVisible", "saveClosed", "inspectorHidden"})
    for name in ("sources", "recording", "transcript", "reactions"):
        required.add(name + ".snapshot")
        if not Path(name + ".png").read_bytes().startswith(b"\x89PNG\r\n\x1a\n"):
            sys.exit("Missing journey screenshot: " + name)
else:
    required.update({"badBatch", "staleBatch", "staleExport", "badInterval", "comparisonTiming"})
if report["kind"] != expected or report["failed"] is not None or required.difference(report["passed"]):
    sys.exit("Incomplete journey")
if report["count"] != len(report["passed"]) or report["desktopControls"] is not desktop:
    sys.exit("Journey mismatch")
if any(report[k] is not False for k in ("hardwareCapture", "physicalDrop", "assistantSent")):
    sys.exit("Fixture crossed the test boundary")
if not {"physicalVoiceOver", "physicalGestures"} <= set(report["unverified"]):
    sys.exit("Missing physical verification status")
PY
