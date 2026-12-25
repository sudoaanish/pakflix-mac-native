#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "$(uname -m)" != arm64 || ! -f /opt/homebrew/opt/mpv/lib/libmpv.2.dylib ]]; then
    echo 'Build on an Apple Silicon Mac with Homebrew mpv installed (brew install mpv).' >&2
    exit 1
fi

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
build_args=(--configuration release --arch arm64 --scratch-path .build/release-package)
xcrun swift build "${build_args[@]}"
built="$(xcrun swift build "${build_args[@]}" --show-bin-path)"
mkdir -p build
stage="$(mktemp -d "$PWD/build/release.XXXXXXXX")"
app="$stage/PAKFLIX.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$built/PAKFLIX" "$app/Contents/MacOS/PAKFLIX"
cp "$built/PAKFLIX_PAKFLIX.bundle/"*.png "$built/PAKFLIX_PAKFLIX.bundle/"*.icns "$app/Contents/Resources/"
cp LICENSE "$app/Contents/Resources/LICENSE"
cp THIRD_PARTY.md "$app/Contents/Resources/THIRD_PARTY.md"
cp Scripts/Release-Info.plist "$app/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"
/usr/bin/ditto -c -k --keepParent "$app" "$stage/PAKFLIX-for-Mac-1.0.0-arm64.zip"
printf '%s\n' "$stage/PAKFLIX-for-Mac-1.0.0-arm64.zip"
