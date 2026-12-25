# PAKFLIX for Mac

PAKFLIX is a native macOS client for your Jellyfin library. Browse movies and shows, resume playback, and play special features directly from their artwork.

## Install

1. Use an Apple Silicon Mac running macOS 26 or later.
2. Install [Homebrew](https://brew.sh/) and run `brew install mpv` in Terminal.
3. Download `PAKFLIX-for-Mac-1.0.0-arm64.zip` from [GitHub Releases](https://github.com/sudoaanish/pakflix-mac-native/releases), unzip it, and move PAKFLIX to Applications.
4. Open PAKFLIX, enter your Jellyfin server address, and sign in. If macOS blocks the first launch, follow Apple's [Open Anyway instructions](https://support.apple.com/en-us/102445) after verifying the download came from this repository.

This first release uses a local ad hoc signature and has no Apple notarization. It requires Homebrew's libmpv 2 at `/opt/homebrew/opt/mpv/lib/libmpv.2.dylib`. Intel Macs and older macOS versions are outside the v1 release scope.

## Connect to Jellyfin

For plain HTTP, use a trusted home network. HTTP sends traffic without encryption, including Jellyfin sign-in and session traffic. Use HTTPS for connections over shared networks or the internet. PAKFLIX keeps Jellyfin credentials out of the URL passed to the media player and stores saved credentials in the macOS Keychain.

## Build from source

On Apple Silicon with macOS 26 or later, install Xcode and Homebrew mpv. Then run:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift test
./Scripts/build-release.sh
```

The build script prints the path to the downloadable ZIP inside `build/`. For a different Xcode installation, set `DEVELOPER_DIR` to its developer directory.

PAKFLIX is licensed under [GPL-3.0](LICENSE). See [Third-party dependencies](THIRD_PARTY.md) for playback library sources and licenses.
