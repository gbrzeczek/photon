# AGENTS.md

Guidance for AI agents and contributors working on Photon, a native macOS browser for local photos and videos.

[docs/PLAN.md](docs/PLAN.md) holds the architecture, decisions, milestones and known gaps. Read it before design changes, and update it when a decision changes. Keep it about the design as it is, not a log of how it got there.

## Toolchain

- Full Xcode, Swift 6 with strict concurrency, macOS 26 minimum.
- Most logic belongs in `Packages/PhotonKit`, so it's testable without the app.

```bash
swift test --package-path Packages/PhotonKit
```

```bash
xcodebuild build -project Photon.xcodeproj -scheme Photon -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO
```

The video fallback needs Photon's own LGPL build of libmpv and FFmpeg in `Vendor/mpv`, which git ignores. Without it everything builds, the app has no fallback, and its tests are skipped. `ARCHS="arm64 x86_64"` builds it universal, as releases need.

```bash
brew install meson ninja pkgconf nasm && scripts/mpv/build.sh
```

`photon-index` measures indexing outside the app and prints counts, never file names. Its other commands are `thumbnails`, `scenes` (Vision analysis and grouping, from stored thumbnails), `videos` (the format test set), `seed --count 100000` (a library with no files, for measuring the grid) and `showcase`.

```bash
swift run --package-path Packages/PhotonKit -c release photon-index scan <folder> --database <file>
```

`photon-index scan` refuses an external volume unless it's mounted read-only. Keep libraries built from a real drive out of the repository, because they hold real file names.

### Development settings

| Variable | Effect |
|---|---|
| `PHOTON_LIBRARY=<file>` | Use this library instead of the real one |
| `PHOTON_PERF_OUT=<file>` | Run the scripted scenarios and write timings. Starts from the grid |
| `PHOTON_WINDOW=main` or `builtin` | Fill that display first |
| `PHOTON_NO_VIEWER_RESTORE=1` | Start from the grid |
| `PHOTON_VIEWER_ROW`, `PHOTON_HOVER_ROW`, `PHOTON_INSPECTOR=<n>` | Open the viewer, rest the pointer, or show the inspector on a row |
| `PHOTON_SNAPSHOT=<file>`, `PHOTON_APPEARANCE` | Capture the window, in light or dark |
| `PHOTON_RENDER_LIBRARY`, `PHOTON_RENDER_OUT` | Render grid, sidebar and inspector offscreen in both appearances, with the screen locked |
| `PHOTON_MPV_LOG=v` | Print mpv's log |
| `PHOTON_MPV_SOFTWARE_GL=1` | Use the software OpenGL renderer, as CI does |
| `PHOTON_DISK_IMAGE_TESTS=<n>` | How many disk image tests run at once. Default 2 |
| `PHOTON_RESET_SETTINGS=1` | Empty the development settings domain |

Any `PHOTON_` variable puts the app in its own settings domain and limits Eject to disk images. The rest, such as opening a given window or panel, are documented in `DevelopmentHooks.swift` and `PerformanceHarness.swift`.

Start measurements from a shell, not `open`: an unsigned build started by Launch Services can't read a removable drive, and fails quietly. Check `backingScale` in the output to see which display a run used.

### UI tests

They need an unlocked screen, so they aren't in CI. Each test file's header says which `TEST_RUNNER_PHOTON_UITEST_*` variables and helper scripts it needs. Give `OrganizationUITests` a seeded copy, because it changes favorites.

```bash
TEST_RUNNER_PHOTON_UITEST_LIBRARY=<file> xcodebuild test -project Photon.xcodeproj -scheme Photon -destination 'platform=macOS'
```

### Releases

Pushing a tag such as `v0.2`, matching `MARKETING_VERSION`, on a commit of main that passed CI releases a DMG holding the signed app. See [Distribution](docs/PLAN.md#distribution). Never commit the signing certificate, its `.p12` or its password, or the private update key. Never replace either: a new certificate loses users their permissions, and a new update key leaves them to update by hand.

## Rules that must not be broken

### Disk access

- Never touch the filesystem on the main thread. A sleeping drive would freeze the UI.
- Send all reads of user media through the per-volume I/O scheduler. Reads must be cancellable.
- Never memory-map files on removable media, including `.mappedIfSafe` and passing a URL to `CGImageSource`. Read the bytes, then create the source from them.
- Never give AVFoundation a file URL. Use `ScheduledResourceLoader`.
- Never give mpv a path. It gets a `photon://` URL served by `stream_cb.h`. Keep FFmpeg built with no protocols, and keep `MpvCore.isolation` covering every way mpv opens files.
- On `willUnmount`, cancel all work and close every file handle for that volume.

### User data

- Never write Photon's own files to a user's drive: no markers, sidecars, caches or databases.
- Originals are read-only. The only changes allowed are user-initiated rename and Move to Trash, through one file operations layer.
- Never delete or modify a file based on a sampled hash. Compare full contents first.

### Identity

- Attach favorites, albums, tags and all other organization data to `Asset`, never to a path or `FileInstance`.
- Store paths as a volume ID plus a relative path, never absolute.
- Don't use bookmarks or file IDs as identity.
- Anchor sessions and scroll positions to an asset, not a pixel offset.

### Offline and read-only states

- A disconnected volume is a normal state, not an error. Every feature must define what it does offline.
- Read-only volumes are normal too. Disable actions that need writing instead of letting them fail.
- I/O errors from a removed drive must never crash the app or block the UI.

### Performance

- Decode images off the main thread. The main thread only assigns decoded images.
- Grid and list code must not do work proportional to the library's size on any frame.
- Tiles must show something immediately: the nearest thumbnail, or the stored dominant color.
- The database has a single writer. No unbounded queries on the main thread.
- Release large surfaces and buffers off the main thread.
- Don't read often-changing values in `BrowserShell`'s body, which rebuilds the toolbar. Give them a small view, as `StatusBar` and `SizeControl` do.
- The [budgets](docs/PLAN.md#performance-budgets) are targets. Only a repeatable regression needs a fix or a decision. A milestone touching grid, list, viewer or launch gets one `PHOTON_PERF_OUT` run on the seeded 100k library. See [How milestones are measured](docs/PLAN.md#how-milestones-are-measured).

## Architecture boundaries

Dependencies point downward. `PhotonUI` must not reach around the layers to files or SQL.

| Layer | Responsibility |
|---|---|
| `App` | Thin app target: entry point, scenes, wiring |
| `PhotonUI` | SwiftUI shell, and AppKit grid, list and viewer |
| `PhotonVideo` | `VideoEngine`, AVFoundation and libmpv |
| `PhotonMedia` | Decoding, thumbnails, scene analysis, pasteboard |
| `PhotonIndex` | Scanning, hashing, volumes, I/O scheduling |
| `PhotonCore` | Schema, models, database, migrations |

Use SwiftUI for the shell and AppKit where performance or precise control matters. Don't replace the grid with `LazyVGrid`.

## Conventions

- Follow Apple's Human Interface Guidelines. Prefer system controls, materials, colors and SF Symbols.
- Support light and dark mode, VoiceOver and Reduce Motion.
- Browsing, viewing, selecting and copying should work well from the keyboard.
- Keep one current item across grid, list and viewer, held as an asset.
- Holding an arrow key must stay smooth: never block on decoding or disk access for a skipped item.
- Check new shortcuts against the [table](docs/PLAN.md#keyboard-navigation) and keep it current. A test compares it with Help → Keyboard Shortcuts.
- Every schema change needs a migration.
- Features work the same in grid, list and viewer. Copy, for example, is one shared command.
- Wrap third-party libraries behind Photon's own interfaces.
- A view that starts a drag must keep `isFlipped` `nonisolated`. AppKit calls it on worker threads, and a main-actor getter crashes.

## Testing

- Swift Testing for logic. Cover identity, merging, volume matching and migrations thoroughly.
- Use synthetic media from `PhotonTestSupport`. Never commit personal photos or videos.
- Check removable media on exFAT disk images, with `hdiutil detach -force` for a removed drive and injected I/O failures for what an image can't produce. See [Removable media checks](docs/PLAN.md#removable-media-checks).
- Never pull, unmount, eject, remount, write to or power-cycle the real drive, by any means, and never ask the user to. It stays mounted read-only, and reading it for measurements is fine.
- Test Eject only on disk images. Only detach images the current run created, found by image path in `hdiutil info`, never by a guessed disk number.
- Disk image tests run at most two at a time, so each adds much of its run time to CI. Add one only for what a folder on the internal disk or an injected fault can't show, and not for what another already covers.
- Never block the cooperative pool from a test. Run `hdiutil`, other processes, long file writes and clock waits through `DiskImage`'s async methods or `offThePool`. A runner's pool has about three threads, and blocking them once hung CI.
- For UI changes, run the app and check both light and dark mode.
- Automate UI tests for keyboard navigation in grid, list and viewer.

## Licensing

- Use LGPL builds of FFmpeg and mpv unless the project adopts a GPL-compatible license.
- Check the license of model weights and their training data before bundling them.
