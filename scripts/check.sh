#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
cargo test --manifest-path engine/Cargo.toml --offline
cargo build --manifest-path engine/Cargo.toml --release --offline
swift test --disable-sandbox --cache-path "$PWD/.build/cache" --manifest-cache local
