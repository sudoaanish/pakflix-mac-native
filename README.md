<div align="center">

# PAKFLIX for Mac

**A native Jellyfin client for macOS.**

Direct Play movies and TV with multichannel audio, revisit home videos and photos, and keep listening to audiobooks while you browse your Jellyfin library.

<a href="https://github.com/sudoaanish/pakflix-mac-native/releases/latest"><img src="https://img.shields.io/github/v/release/sudoaanish/pakflix-mac-native?style=for-the-badge&amp;label=Download&amp;color=287C12&amp;logo=github" alt="Download the latest release" /></a>
<a href="#install"><img src="https://img.shields.io/badge/macOS-26%2B-30343B?style=for-the-badge&amp;logo=apple&amp;logoColor=white" alt="macOS 26 or later" /></a>
<a href="#install"><img src="https://img.shields.io/badge/Apple_Silicon-arm64-30343B?style=for-the-badge" alt="Apple Silicon" /></a>
<a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL--3.0-30343B?style=for-the-badge" alt="GPL-3.0 license" /></a>

[Features](#features) · [Install](#install) · [Connect to Jellyfin](#connect-to-jellyfin) · [Build from source](#build-from-source)

<img src="docs/images/home.jpg" alt="PAKFLIX Home showing the featured carousel and Continue Watching with progress bars and episode numbers" width="960" />

</div>

## Features

### Playback built for Mac

Direct Play compatible files and use VideoToolbox hardware decoding. AVFoundation supports multichannel output, including 5.1 on tested material. Choose audio and subtitle tracks, change streaming quality, and jump to a chapter or preview a scene from the timeline when Jellyfin provides preview images.

Open **Playback Diagnostics** to see Direct Play or transcoding, the active decoder, audio layout, and subtitle selection. Timeline previews use the available Trickplay or chapter artwork and show hours on longer titles.

While playing video or an audiobook, press **↑** or **↓** to change PAKFLIX volume and **M** to mute or restore it. The **Player Volume** waveform shows the new level. Your Mac’s output volume still controls the overall listening level. In the video player, **F** toggles fullscreen and **I** opens diagnostics.

![PAKFLIX playing a TV episode with Direct Play and multichannel audio diagnostics](docs/images/playback-diagnostics.jpg)

### An audiobook player that keeps your place

Find books by author or series, browse square covers, and start from **Continue Listening**. See the current chapter and time left at your chosen speed. Use smart rewind after a long pause, save bookmarks with notes, or stop at the end of a chapter with the sleep timer.

Go back to browsing while the book keeps playing. The listening strip, menu bar player, and floating mini-player keep controls within reach. For compatible audiobooks, turn on **Sound-Reactive Lighting** or **Narration Leveling** in Listening Settings.

![The audiobook player with a square cover, ambient lighting, and named chapters](docs/images/audiobook-player.jpg)

### Home videos, photos, and your library tabs

Open a Jellyfin Home Videos & Photos library to browse folders, play videos, or step through photos with the arrow keys.

Home gives you shortcuts to the supported libraries available to your Jellyfin account. Open a movie or TV library to browse by genre, or open a collection to see its titles in release order.

Choose **View → Customize Navigation Bar…** to reorder or hide tabs or merge your personal media libraries into one entry on Home and in the tab bar. Home stays first, and Originals is an optional tab. PAKFLIX remembers these choices for each Jellyfin account on this Mac.

### See where media is stored

Choose **View → Media Storage…** to label server drives, folders, or entire libraries as **Server** or **Cloud**. For a mixed library, map the paths Jellyfin sees, such as `D:` for local storage and `R:` for an rclone mount. Matching media shows its storage label in the details. PAKFLIX saves these settings on this Mac for each Jellyfin account.

### Find your next watch

Search by genre or tag as well as title or person. Open a matching genre or tag to browse titles across libraries, or narrow the results to one library. You can also open genres and tags from a title’s details.

Play local trailers from Jellyfin or open its supported remote trailer links in your browser. **Because you watched** suggests unwatched titles on Home when Jellyfin has a recent completed movie and matching recommendations.

**Continue Watching** and **Next Up** put your library progress on Home. Hover over a title for a synopsis and quick actions. During TV playback, the header shows the show name, season, and episode.

![A library hover preview with a synopsis and quick actions](docs/images/library-preview.jpg)

### Browse by cast, crew, and audiobook credits

Search by name from **Search**, or select someone from a title’s credits. Open a person to see their portrait and biography when Jellyfin provides them, along with their movies, shows, episodes, and audiobooks in your available libraries. Switch between available credit categories and open IMDb, TMDB, or TheTVDB profiles when Jellyfin provides those links.

### Play bonus features in one click

Browse deleted scenes, behind-the-scenes clips, interviews, and other extras in their own rows with clip artwork and runtime. Click to play and spot finished clips by the green checkmark. Open **See All** for longer rows.

## Install

You’ll need an **Apple Silicon Mac running macOS 26 or later**, [Homebrew](https://brew.sh/), and access to a Jellyfin server.

1. Install the playback library in Terminal.

   ```sh
   brew install mpv
   ```

2. Download the Apple Silicon ZIP from [GitHub Releases](https://github.com/sudoaanish/pakflix-mac-native/releases/latest).
3. Unzip it, drag **PAKFLIX.app** into Applications, and open it.

The app is ad hoc signed. If macOS blocks the first launch, verify that you downloaded it from the official Releases page, then follow [Apple’s Open Anyway steps](https://support.apple.com/en-us/102445). A SHA‑256 checksum is available alongside the ZIP.

### Update PAKFLIX

Starting with 2.0.0, choose **PAKFLIX → Check for Updates…** to see release notes and install a signed update. If you have 1.0.0, install 2.0.0 from Releases once to get the updater. macOS may ask you to approve access to your saved Jellyfin sign-in after an update.

## Connect to Jellyfin

Enter your server address, including the port or path if your server uses one, then sign in with your Jellyfin account. PAKFLIX stores your saved credentials in the macOS Keychain.

Use HTTPS over shared networks or the internet. Plain HTTP leaves Jellyfin traffic unencrypted and is best reserved for a trusted home network.

## Build from source

On an Apple Silicon Mac running macOS 26 or later, install Xcode and Homebrew mpv, then run from the repository root.

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift test
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift run PAKFLIX
```

Set `DEVELOPER_DIR` if your Xcode is installed elsewhere. See [release packaging](docs/release-updater.md) for building and signing update archives.

## License

PAKFLIX is licensed under [GPL-3.0](LICENSE). See [third-party dependencies](THIRD_PARTY.md) for playback library sources and licenses.
