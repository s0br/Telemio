#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
. ./scripts/toolchain.sh
cargo build --manifest-path engine/Cargo.toml --release --offline
mkdir -p .build
work="$(mktemp -d "$PWD/.build/abi.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
/usr/bin/xcrun clang -std=c11 -Wall -Wextra -Werror -I Sources/CMotion \
    scripts/check-abi.c engine/target/release/libmotion.a -o "$work/check"
"$work/check"
