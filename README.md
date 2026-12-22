# Photon

A fast, native macOS browser for photos and videos in your own folders and on removable drives.

> **Status: early development.** Builds are on [GitHub Releases](https://github.com/gbrzeczek/photon/releases). See the [plan](docs/PLAN.md) for what's next.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/grid-dark.png">
  <img alt="Photon's grid of photos, with the sidebar of library, albums and folders" src="docs/screenshots/grid-light.png">
</picture>

The photos in these screenshots are drawn by `scripts/screenshots/make.sh`, so the repository holds no real ones.

## Why Photon

Apple's Photos app is polished, but it wants to own your library. Finder sees your folders, but it isn't built for browsing thousands of photos. Photon aims for the look and feel of Photos, working directly on the files you already have, wherever they are.

Your files stay where they are. Photon doesn't import them, and it doesn't write its own files to your drives.

## Features

- **Recursive browsing:** a folder's photos together with everything in its subfolders.
- **Full view that keeps your place:** open a photo, arrow through more, and return to the same spot.
- **Easy copying:** Cmd-C or the context menu, everywhere. Paste into Finder or straight into other apps.
- **List and tile views,** with smooth tile resizing.
- **Keyboard navigation** through grid, list and full view.
- **Organization:** favorites, albums, smart albums, tags and search.
- **Similar photos stack up:** bursts, retakes and resized copies collapse into one tile, with the best shot on top. Cmd-Right opens a stack in place.
- **Removable drives:** unplug a drive and still browse its thumbnails, favorites and albums. Reconnect it and carry on where you left off.
- **Wide video support:** common formats through AVFoundation, and MKV, WebM, AVI and more through a bundled player.
- **Fast on large libraries,** including on an external drive.

**Later:** cloud backup of favorites, and on-device face recognition.

## How it works

Favorites, albums and tags are attached to a file's content rather than its path. They survive renames, moves, and even copying a library to a new drive.

The library database and thumbnails live on your Mac, which is why a disconnected drive stays browsable. See the [architecture notes](docs/PLAN.md#architecture) for details.

**Built with:** Swift 6, SwiftUI, AppKit, AVFoundation, Vision, SQLite through GRDB, and Sparkle for updates.

## Installation

Download the DMG from the [latest release](https://github.com/gbrzeczek/photon/releases/latest), for macOS 26 or later.

These builds are self-signed, not notarized by Apple, so macOS blocks the first launch. To open one, try launching Photon, then go to **System Settings → Privacy & Security** and click **Open Anyway**.

Drag Photon to Applications before opening it, so that it can update itself. It asks at the first launch whether to check for updates automatically, and **Photon → Check for Updates…** checks at any time. Version 0.1.78 and earlier don't have this, so update those by hand once.

## Getting started

Click **Add Folder…**, or drag a folder onto the window. When the folder is on an external drive, macOS asks whether Photon may read removable volumes: click **Allow**. If it was refused, the status bar says so and opens the right page of System Settings, under **Privacy & Security → Files & Folders**.

<p>
  <img alt="The welcome window, with Add Folder" src="docs/screenshots/welcome-light.png" width="49%">
  <img alt="A photo in the viewer" src="docs/screenshots/viewer-dark.png" width="49%">
</p>

**Help → Keyboard Shortcuts** lists every shortcut. **Photon → Settings** (Command-Comma) chooses how new folders open, whether tiles keep each photo's shape, whether videos play when the pointer rests on them, and how much space thumbnails may take. The library and its thumbnails stay on your Mac, and Photon never writes its own files to your drives.

<p>
  <img alt="Settings" src="docs/screenshots/settings-light.png" width="40%">
  <img alt="The Keyboard Shortcuts window" src="docs/screenshots/shortcuts-light.png" width="58%">
</p>

## Contributing

[AGENTS.md](AGENTS.md) describes the project's rules and conventions, for both people and AI agents.

## License

To be decided. Photon includes GRDB and Sparkle under the MIT license, and its video fallback includes mpv, FFmpeg and their libraries under the LGPL and other open-source licenses. **Help → Acknowledgements** in the app shows each license.
