# Source after changing to the repository root. Retain an explicit Xcode selection.
: "${DEVELOPER_DIR:=$(/usr/bin/xcode-select -p)}"
export DEVELOPER_DIR
unset TOOLCHAINS SWIFT_EXEC SDKROOT
export MACOSX_DEPLOYMENT_TARGET=14.0
export CARGO_TARGET_DIR="$PWD/engine/target"
swift_version="$(/usr/bin/xcrun swift --version)"
case "$swift_version" in
    *"Apple Swift version"*"arm64-apple-macosx"*) ;;
    *) echo "Select an Apple Silicon Xcode toolchain with DEVELOPER_DIR." >&2; exit 1 ;;
esac
printf '%s\n' "$swift_version"
