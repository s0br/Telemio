#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
umask 077
if [ -x /usr/bin/xcrun ] && /usr/bin/xcrun --find python3 >/dev/null 2>&1; then
    exec /usr/bin/xcrun python3 -B scripts/rust_coverage.py
elif command -v python3 >/dev/null; then
    exec python3 -B scripts/rust_coverage.py
fi
mkdir -p .build/coverage
printf '%s\n' '{"schemaVersion":2,"kind":"rustCoverage","status":"blocked","reason":"missingPython"}' > .build/coverage/rust.json
cat .build/coverage/rust.json
exit 2
