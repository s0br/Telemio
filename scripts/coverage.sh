#!/bin/sh
# Build and measure the Swift tests in isolation from the installed app.
set -eu
cd "$(dirname "$0")/.."
umask 077
out="$PWD/.build/coverage"
mkdir -p "$out/swift-runs"
work="$(mktemp -d "$out/run.XXXXXXXX")"
run="${work##*/}"
status=blocked
reason=missingToolchain
finish() {
    code=$?
    trap - EXIT
    if [ "$code" -ne 0 ] && [ "$status" != normalized ]; then
        printf '{"schemaVersion":2,"kind":"swiftCoverage","runID":"%s","status":"%s","reason":"%s"}\n' \
            "$run" "$status" "$reason" > "$work/swift.json"
        if [ "$status" = blocked ]; then code=2; fi
    fi
    cp "$work/swift.json" "$out/swift-runs/$run.json"
    mv -f "$work/swift.json" "$out/swift.json"
    rm -rf "$work"
    exit "$code"
}
trap finish EXIT
. ./scripts/toolchain.sh
command -v cargo >/dev/null
for tool in swift python3 llvm-cov llvm-profdata; do
    /usr/bin/xcrun --find "$tool" >/dev/null
done
fingerprint() {
    /usr/bin/xcrun python3 -B -c 'import sys;sys.path.insert(0,"scripts"); from changed_coverage import fingerprint,Path;print(fingerprint(Path("."),"swift")["sha256"])'
}
before="$(fingerprint)"
export CLANG_MODULE_CACHE_PATH="$work/module-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
status=fail
reason=buildOrTestsFailed
# Package.swift links this exact archive. Never use an instrumented Cargo target.
cargo build --manifest-path engine/Cargo.toml --target-dir engine/target --locked --offline --release
run_tests() {
    /usr/bin/xcrun python3 -B scripts/deadline.py "${TELEMIO_TEST_TIMEOUT:-1200}" /usr/bin/xcrun swift test --disable-sandbox --scratch-path "$work/build" \
        --cache-path "$out/cache" --manifest-cache local --enable-code-coverage "$@"
}
run_tests
reason=incompleteCoverage
export_path="$(run_tests --show-codecov-path)"
[ -s "$export_path" ] || exit 1
profile="$(dirname "$export_path")/default.profdata"
test_binary=""
binary_count=0
for candidate in "$(dirname "$export_path")"/../*.xctest/Contents/MacOS/*; do
    if [ -f "$candidate" ] && [ ! -L "$candidate" ] && [ -x "$candidate" ]; then
        test_binary="$candidate"
        binary_count=$((binary_count + 1))
    fi
done
if [ "$binary_count" -ne 1 ] || [ ! -s "$profile" ]; then
    echo "Expected one freshly built test binary and a merged coverage profile." >&2
    exit 1
fi
/usr/bin/xcrun llvm-cov export -format=lcov -instr-profile="$profile" "$test_binary" > "$work/lines.info"
/usr/bin/xcrun python3 -B scripts/coverage_report.py "$export_path" "$work/lines.info" "$work/swift.json"
reason=sourcesChangedDuringCoverage
[ "$(fingerprint)" = "$before" ] || exit 1
/usr/bin/xcrun python3 -B - "$work/swift.json" "$run" "$before" <<'PY'
import json, sys
from pathlib import Path
path = Path(sys.argv[1])
data = json.loads(path.read_bytes())
data.update(schemaVersion=2, kind="swiftCoverage", runID=sys.argv[2],
            sourceSHA256=sys.argv[3], status="pass" if not data["unmappedFiles"] else "blocked")
if data["unmappedFiles"]:
    data["reason"] = "unmappedFiles"
path.write_text(json.dumps(data, sort_keys=True, indent=2) + "\n")
PY
status=normalized
/usr/bin/xcrun python3 -B -c 'import sys,json; sys.exit(0 if json.load(open(sys.argv[1]))["status"]=="pass" else 2)' "$work/swift.json"
echo "Swift coverage report written to .build/coverage/swift.json"
