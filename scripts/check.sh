#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
. ./scripts/toolchain.sh
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
/usr/bin/xcrun python3 -B -m unittest discover -s scripts -p 'test_*.py'
/usr/bin/xcrun python3 -B -m unittest discover -s Tools -p 'test_*.py'
cargo test --manifest-path engine/Cargo.toml --offline
./scripts/check-abi.sh
/usr/bin/xcrun python3 -B scripts/deadline.py "${TELEMIO_TEST_TIMEOUT:-1200}" /usr/bin/xcrun swift test --disable-sandbox --cache-path "$PWD/.build/cache" --manifest-cache local
