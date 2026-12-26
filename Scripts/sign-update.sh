#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# != 4 ]]; then
    echo 'Usage: Scripts/sign-update.sh ARCHIVE HTTPS_RELEASE_DIRECTORY KEYCHAIN_ACCOUNT OUTPUT_DIRECTORY' >&2
    exit 2
fi

archive="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
base_url="${2%/}"
key_account="$3"
output="$4"
tool="$PWD/build/sparkle-2.11.1/bin/sign_update"
[[ -x "$tool" && -f "$archive" ]]
case "$base_url" in
    https://*) ;;
    http://localhost:*) [[ "${PAKFLIX_LOCAL_UPDATE_TEST:-0}" == 1 ]] || exit 2 ;;
    *) echo 'Updates require an HTTPS release URL.' >&2; exit 2 ;;
esac

stage="$(mktemp -d /tmp/pakflix-appcast.XXXXXXXX)"
trap 'rm -rf "$stage"' EXIT
ditto -x -k "$archive" "$stage"
if [[ "${PAKFLIX_LOCAL_UPDATE_TEST:-0}" == 1 ]]; then
    app="$stage/PAKFLIX Update QA.app"
    expected_id=com.pakflix.mac.updateqa
else
    app="$stage/PAKFLIX.app"
    expected_id=com.pakflix.mac
fi
plist="$app/Contents/Info.plist"
version="$(plutil -extract CFBundleShortVersionString raw "$plist")"
build_number="$(plutil -extract CFBundleVersion raw "$plist")"
bundle_id="$(plutil -extract CFBundleIdentifier raw "$plist")"
embedded_key="$(plutil -extract SUPublicEDKey raw "$plist")"
signing_args=(--account "$key_account")
if [[ "${PAKFLIX_LOCAL_UPDATE_TEST:-0}" == 1 && -n "${PAKFLIX_LOCAL_SIGNING_KEY_FILE:-}" ]]; then
    signing_args=(--ed-key-file "$PAKFLIX_LOCAL_SIGNING_KEY_FILE")
    actual_key="${PAKFLIX_UPDATE_PUBLIC_KEY:?Set the matching local test public key}"
else
    actual_key="$("$(dirname "$tool")/generate_keys" --account "$key_account" -p)"
fi
if [[ "$bundle_id" != "$expected_id" || "$embedded_key" != "$actual_key" ]]; then
    echo 'The package identity or public update key does not match.' >&2
    exit 1
fi
codesign --verify --deep --strict "$app"
signature="$("$tool" "${signing_args[@]}" -p "$archive")"
"$tool" "${signing_args[@]}" --verify "$archive" "$signature" >&2
length="$(stat -f %z "$archive")"
release_notes="${PAKFLIX_RELEASE_NOTES:-Maintenance and playback improvements.}"
python3 - "$stage/appcast.xml" "$base_url/$(basename "$archive")" "$version" "$build_number" "$signature" "$length" "$release_notes" <<'PY'
from pathlib import Path
from xml.sax.saxutils import escape, quoteattr
import sys

path, url, version, build, signature, length, notes = sys.argv[1:]
Path(path).write_text(f'''<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>PAKFLIX for Mac</title>
    <item>
      <title>PAKFLIX {escape(version)}</title>
      <sparkle:version>{escape(build)}</sparkle:version>
      <sparkle:shortVersionString>{escape(version)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
      <description>{escape(notes)}</description>
      <enclosure url={quoteattr(url)} sparkle:edSignature={quoteattr(signature)}
                 length={quoteattr(length)} type="application/octet-stream" />
    </item>
  </channel>
</rss>
''', encoding="utf-8")
PY
"$tool" "${signing_args[@]}" "$stage/appcast.xml" >&2
"$tool" "${signing_args[@]}" --verify "$stage/appcast.xml" >&2
mkdir -p "$output"
install -m 644 "$stage/appcast.xml" "$output/appcast.xml"
printf '%s\n' "$output/appcast.xml"
