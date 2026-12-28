# Build and sign a PAKFLIX update

PAKFLIX uses Sparkle to present and install signed application archives. The app checks only when the user chooses **Check for Updates…**. The release build points to the Mac repository's latest GitHub release asset named `appcast.xml`. Archive signing and macOS code signing are separate steps.

## Build the release

1. On Apple Silicon with Xcode and Homebrew mpv installed, run `Scripts/build-release.sh` with `PAKFLIX_UPDATE_PUBLIC_KEY`, `PAKFLIX_VERSION`, and an increasing `PAKFLIX_BUILD_NUMBER`. The script downloads and verifies the pinned Sparkle distribution and writes a ZIP and its SHA-256 checksum to `build/`.
2. Use Sparkle's `generate_keys --account ACCOUNT` for an approved production signing identity. Keep the private key in the Keychain and keep a secure backup outside the repository. Use a separate identity for tests.
3. Run `Scripts/sign-update.sh ZIP HTTPS_RELEASE_ASSET_DIRECTORY ACCOUNT OUTPUT_DIRECTORY`. Set `PAKFLIX_RELEASE_NOTES` to the update summary. The script checks the bundle, verifies the archive signature, and writes a signed appcast that points to the tagged release ZIP.
4. After approval, attach the ZIP, checksum, and signed appcast to the GitHub release. Preserve each ZIP filename referenced by a feed. Treat the signed appcast as generated output. Changing the feed or ZIP requires re-signing it.

The first release with the updater requires a manual install from earlier versions. A development build from `swift run` uses the same app code without the packaged updater.

## Rehearse the upgrade

Build two packages with `PAKFLIX_BUILD_VARIANT=qa`, a QA public key, and `PAKFLIX_QA_FEED_URL`. The QA variant has a separate bundle identifier, Keychain service, preferences, and data folders. It accepts a staging HTTPS feed or a localhost feed for local testing. Use the release candidate’s version and build number for the newer package.

Install the older QA ZIP, serve the signed appcast and newer ZIP, then choose **Check for Updates…**. Verify the path stays the same, the version increments, and the app relaunches. Check version equality, invalid signatures, a missing archive, and recovery after the feed comes back. Use a test Jellyfin account to check playback progress, sign-in, artwork, and preferences before and after the update. Repeat with official release assets after publication is approved.

A Keychain prompt may appear across independently signed builds. Keep the app bundle identifier and data locations stable and verify the actual macOS behavior on a clean profile before promising seamless sign-in.
