<div align="center">

# PAKFLIX for Mac

**A native Jellyfin client for macOS.**

Browse your movies and shows, pick up where you left off, and play bonus clips straight from your library.

<a href="https://github.com/sudoaanish/pakflix-mac-native/releases/latest"><img src="https://img.shields.io/github/v/release/sudoaanish/pakflix-mac-native?style=for-the-badge&amp;label=Download&amp;color=287C12&amp;logo=github" alt="Download the latest release" /></a>
<a href="#install"><img src="https://img.shields.io/badge/macOS-26%2B-30343B?style=for-the-badge&amp;logo=apple&amp;logoColor=white" alt="macOS 26 or later" /></a>
<a href="#install"><img src="https://img.shields.io/badge/Apple_Silicon-arm64-30343B?style=for-the-badge" alt="Apple Silicon" /></a>
<a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL--3.0-30343B?style=for-the-badge" alt="GPL-3.0 license" /></a>

[Features](#features) · [Install](#install) · [Connect to Jellyfin](#connect-to-jellyfin) · [Build from source](#build-from-source)

<img src="docs/images/home.jpg" alt="PAKFLIX Home showing the featured carousel and Continue Watching with progress bars and episode numbers" width="960" />

</div>

## Features

### Browse and pick up where you left off

Home brings together featured titles, Continue Watching, Next Up, recent additions, and collections. Search for a title or hover over a card to see its artwork, synopsis, and quick actions.

![A hover preview for The Office with a synopsis, Play, and More Info](docs/images/library-preview.jpg)

### Control playback

Pick audio and subtitle tracks, change quality, or jump through chapters. Hover over the timeline for a preview when Jellyfin has preview images. For TV episodes, the player shows the series name alongside the season and episode number.

Open **Playback Diagnostics** to check whether Jellyfin is direct playing or transcoding and see the active decoder, audio layout, and subtitle track.

![PAKFLIX playing an episode of Lost with the playback controls and Direct Play diagnostics visible](docs/images/playback-diagnostics.jpg)

### Find the bonus clips

Special Features are grouped by type, such as Behind the Scenes, Deleted Scenes, and Featurettes. Click a clip to play it. Watched clips show a green checkmark, and **See All** opens the full category when a row has more clips.

## Install

You’ll need an **Apple Silicon Mac running macOS 26 or later**, [Homebrew](https://brew.sh/), and access to a Jellyfin server.

1. Install the playback library in Terminal.

   ```sh
   brew install mpv
   ```

2. Download the Apple Silicon ZIP from [GitHub Releases](https://github.com/sudoaanish/pakflix-mac-native/releases/latest).
3. Unzip it, drag **PAKFLIX.app** into Applications, and open it.

The app is ad hoc signed. If macOS blocks the first launch, verify that you downloaded it from the official Releases page, then follow [Apple’s Open Anyway steps](https://support.apple.com/en-us/102445). A SHA‑256 checksum is available alongside the ZIP.

## Connect to Jellyfin

Enter your server address, including the port or path if your server uses one, then sign in with your Jellyfin account. PAKFLIX stores your saved credentials in the macOS Keychain.

Use HTTPS over shared networks or the internet. Plain HTTP leaves Jellyfin traffic unencrypted and is best reserved for a trusted home network.

## Build from source

On an Apple Silicon Mac running macOS 26 or later, install Xcode and Homebrew mpv, then run from the repository root.

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift test
./Scripts/build-release.sh
```

The build script writes the app and ZIP to `build/`. Set `DEVELOPER_DIR` if your Xcode is installed elsewhere.

## License

PAKFLIX is licensed under [GPL-3.0](LICENSE). See [third-party dependencies](THIRD_PARTY.md) for playback library sources and licenses.
