#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "$(uname -m)" != arm64 || ! -f /opt/homebrew/opt/mpv/lib/libmpv.2.dylib ]]; then
    echo 'Build on an Apple Silicon Mac with Homebrew mpv installed (brew install mpv).' >&2
    exit 1
fi

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
version="${PAKFLIX_VERSION:-2.0.0}"
build_number="${PAKFLIX_BUILD_NUMBER:-20000}"
variant="${PAKFLIX_BUILD_VARIANT:-release}"
build_configuration="${PAKFLIX_BUILD_CONFIGURATION:-release}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$build_number" =~ ^[1-9][0-9]*$ ]]; then
    echo 'Set a three-part version and a positive integer build number.' >&2
    exit 1
fi
case "$variant" in
    release)
        feed='https://github.com/sudoaanish/pakflix-mac-native/releases/latest/download/appcast.xml'
        executable=PAKFLIX
        app_name=PAKFLIX
        ;;
    qa)
        feed="${PAKFLIX_QA_FEED_URL:?Set the isolated QA appcast URL}"
        if [[ ! "$feed" =~ ^http://localhost:[0-9]+/appcast\.xml$ && ! "$feed" =~ ^https:// ]]; then
            echo 'QA requires a localhost appcast or HTTPS staging feed.' >&2
            exit 1
        fi
        executable=PAKFLIXQA
        app_name='PAKFLIX Update QA'
        ;;
    *) echo 'Unknown build variant.' >&2; exit 1 ;;
esac

sparkle_version=2.11.1
sparkle_checksum=d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98
sparkle_root="$PWD/build/sparkle-$sparkle_version"
mkdir -p "$sparkle_root"
archive="$sparkle_root/distribution.tar.xz"
if [[ ! -f "$archive" ]]; then
    download="$(mktemp "$sparkle_root/download.XXXXXXXX")"
    trap 'rm -f "$download"' EXIT
    curl --fail --silent --show-error --location --retry 2 \
        "https://github.com/sparkle-project/Sparkle/releases/download/$sparkle_version/Sparkle-$sparkle_version.tar.xz" \
        --output "$download"
    printf '%s  %s\n' "$sparkle_checksum" "$download" | shasum -a 256 -c >&2
    mv "$download" "$archive"
fi
printf '%s  %s\n' "$sparkle_checksum" "$archive" | shasum -a 256 -c >&2
tar -xf "$archive" -C "$sparkle_root"
public_key="${PAKFLIX_UPDATE_PUBLIC_KEY:?Set the Sparkle public update key}"
if [[ ! "$public_key" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
    echo 'Set PAKFLIX_UPDATE_PUBLIC_KEY to the base64 Sparkle public key.' >&2
    exit 1
fi

build_args=(--configuration "$build_configuration" --arch arm64 --scratch-path ".build/update-$variant"
            -Xswiftc -F -Xswiftc "$sparkle_root" -Xlinker -rpath -Xlinker @executable_path/../Frameworks)
if [[ "$variant" == qa ]]; then
    build_args+=(-Xswiftc -DPAKFLIX_QA -Xswiftc -DPAKFLIX_UPDATE_QA)
fi
if [[ "${PAKFLIX_LOCAL_COVER_OVERRIDE:-0}" == 1 ]]; then
    build_args+=(-Xswiftc -DPAKFLIX_LOCAL_COVER_OVERRIDE)
fi
xcrun swift build --jobs 4 "${build_args[@]}" >&2
built="$(xcrun swift build "${build_args[@]}" --show-bin-path)"

# Stage outside synced folders to keep Finder metadata out of code signatures.
stage="$(mktemp -d /tmp/pakflix-release.XXXXXXXX)"
trap 'rm -rf "$stage"' EXIT
app="$stage/$app_name.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
install -m 755 "$built/PAKFLIX" "$app/Contents/MacOS/$executable"
cp "$built/PAKFLIX_PAKFLIX.bundle/"*.png "$built/PAKFLIX_PAKFLIX.bundle/"*.icns "$app/Contents/Resources/"
cp LICENSE THIRD_PARTY.md "$app/Contents/Resources/"
cp "$sparkle_root/LICENSE" "$app/Contents/Resources/Sparkle-LICENSE.txt"
ditto --noextattr --norsrc "$sparkle_root/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
plist="$app/Contents/Info.plist"
cp Scripts/Release-Info.plist "$plist"
/usr/bin/plutil -replace CFBundleVersion -string "$build_number" "$plist"
/usr/bin/plutil -replace CFBundleShortVersionString -string "$version" "$plist"
/usr/bin/plutil -insert SUFeedURL -string "$feed" "$plist"
/usr/bin/plutil -insert SUPublicEDKey -string "$public_key" "$plist"
if [[ "$variant" == qa ]]; then
    /usr/bin/plutil -replace CFBundleIdentifier -string com.pakflix.mac.updateqa "$plist"
    /usr/bin/plutil -replace CFBundleExecutable -string "$executable" "$plist"
    /usr/bin/plutil -replace CFBundleName -string "$app_name" "$plist"
    /usr/bin/plutil -replace CFBundleDisplayName -string "$app_name" "$plist"
    /usr/bin/plutil -insert PAKFLIXVariant -string qa "$plist"
    if [[ "$feed" == http://localhost:* ]]; then
        /usr/bin/plutil -insert NSAppTransportSecurity -json '{"NSAllowsLocalNetworking":true}' "$plist"
    fi
fi
/usr/bin/xattr -cr "$app"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --deep --strict "$app"
output="$(mktemp -d "$PWD/build/release.XXXXXXXX")"
zip="$output/PAKFLIX-for-Mac-$version-arm64.zip"
/usr/bin/ditto -c -k --keepParent "$app" "$zip"
(cd "$output" && shasum -a 256 "$(basename "$zip")" > "$(basename "$zip").sha256")
printf '%s\n' "$zip"
