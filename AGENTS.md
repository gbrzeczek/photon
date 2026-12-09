# AGENTS.md

Guidance for AI agents and contributors working on Photon, a native macOS browser for local photos and videos.

[docs/PLAN.md](docs/PLAN.md) holds the architecture, milestones and decisions. Read it before making design changes, and update it when a decision changes.

## Toolchain

- Full Xcode is required for app builds and Instruments. Command Line Tools alone aren't enough.
- Swift 6 with strict concurrency.
- Minimum deployment target: macOS 26.

Most logic belongs in `Packages/PhotonKit`, so it can be tested without launching the app:

```bash
swift test --package-path Packages/PhotonKit
```

Build the app, the same way CI does:

```bash
xcodebuild build -project Photon.xcodeproj -scheme Photon -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO
```

The video fallback for MKV, WebM, AVI and the rest uses Photon's own LGPL build of libmpv and FFmpeg, which stays out of git. Build it once, into `Vendor/mpv`, after `brew install meson ninja pkgconf nasm`. Without it the app and the tests still build, the app has no fallback, and the fallback's tests are skipped:

```bash
scripts/mpv/build.sh
```

`ARCHS="arm64 x86_64"` builds it universal, as releases need. `PHOTON_MPV_LOG=v` prints mpv's log.

`photon-index` is a development tool for measuring indexing outside the app. It prints counts, never file names:

```bash
swift run --package-path Packages/PhotonKit -c release photon-index scan <folder> --database <file>
```

`photon-index thumbnails <folder> --database <file>` makes thumbnails for a scanned folder, `photon-index videos <folder>` writes the video format test set, and `photon-index seed --database <file> --count 100000` writes a library with no real files, for measuring the grid. Point the app at one with `PHOTON_LIBRARY=<file>`, so that nothing touches the real library. `PHOTON_PERF_OUT=<file>` runs the scripted scenarios and writes their timings. `PHOTON_WINDOW=main` or `builtin` fills that display first, because a small window hides most of the cost. If the timings show a real problem, look closer with `xcrun xctrace record --template 'Animation Hitches'`, since in-app timers can't see the render server.

The UI tests need an unlocked screen, so they aren't in CI:

```bash
TEST_RUNNER_PHOTON_UITEST_LIBRARY=<file> xcodebuild test -project Photon.xcodeproj -scheme Photon -destination 'platform=macOS'
```

`PHOTON_NO_VIEWER_RESTORE=1` starts from the grid even if the last run ended in the viewer, and `PHOTON_PERF_OUT` does the same.

Start measurements from a shell, not with `open`: an unsigned build started by Launch Services can't read a removable drive, and it fails quietly. Check `backingScale` in the output, which says which display a run really used.

`RemovableMediaUITests` needs `TEST_RUNNER_PHOTON_UITEST_REMOVABLE_LIBRARY`, a library made from an exFAT disk image, and `UITests/removable-media-helper.sh <image>` running in another terminal. Its header explains them.

`photon-index showcase <folder>` writes drawn landscapes for screenshots, and `scripts/screenshots/make.sh` makes the README's screenshots from them in both appearances. `PHOTON_OPEN_WINDOW=settings`, `storage`, `keyboard-shortcuts` or `acknowledgements` opens that window at launch, for `PHOTON_SNAPSHOT`. Any `PHOTON_` variable gives the app a settings domain of its own, so tests never change the user's settings, and `PHOTON_RESET_SETTINGS=1` starts it empty.

`PHOTON_VIEWER_ROW=<n>` opens the viewer on a row, for looking at it with `PHOTON_SNAPSHOT=<file>`, and `PHOTON_HOVER_ROW=<n>` rests the pointer on a tile, so a video's preview plays in it. `PHOTON_INSPECTOR=<n>` selects a row and shows the inspector, the same way. `OrganizationUITests` changes favorites in its library, so give it a seeded copy. With the screen locked, `PHOTON_RENDER_LIBRARY` and `PHOTON_RENDER_OUT` render the grid, sidebar and inspector offscreen in both appearances. `FileTransferUITests` also needs `TEST_RUNNER_PHOTON_UITEST_FILES_LIBRARY` and `TEST_RUNNER_PHOTON_UITEST_DROP_FOLDER`, and its header explains them.

`photon-index scan` refuses an external volume unless it's mounted read-only, though the app reads one that is writable, and `generate` only writes to the internal disk or a disk image. Keep libraries built from a real drive out of this repository, because they contain real file names.

The tests create and mount exFAT disk images with `hdiutil`, which works without a real drive.

Pushing a version tag, such as `v0.2`, on a commit of main that passed CI releases a signed DMG through `.github/workflows/release.yml`. The tag must match `MARKETING_VERSION`. The same build runs on a Mac with `scripts/release/build-dmg.sh`, given a certificate's SHA-1. Never commit the signing certificate, its `.p12` or its password, and never replace the certificate: users would lose their permissions. See [Distribution](docs/PLAN.md#distribution).

## Rules that must not be broken

### Disk access

- Never touch the filesystem on the main thread. A sleeping drive would freeze the UI.
- Send all reads of user media through the per-volume I/O scheduler. Reads must be cancellable.
- Never memory-map files on removable media. This includes `.mappedIfSafe` and passing a URL to `CGImageSource`. Read the bytes normally, then create the source from them.
- Never give AVFoundation a file URL. It opens files itself, past the scheduler. Use `ScheduledResourceLoader`, which serves its reads through the scheduler.
- Never give mpv a path. It gets a `photon://` URL, and `stream_cb.h` serves its reads through the scheduler. Keep FFmpeg built with no protocols, and keep `MpvCore.isolation` covering every way mpv opens files beside the one it's given.
- On `willUnmount`, cancel all work and close every file handle for that volume.

### User data

- Never write Photon's own files to a user's drive: no markers, sidecars, caches or databases.
- Originals are read-only. The only changes allowed are user-initiated rename and Move to Trash, and they all go through one file operations layer.
- Never delete or modify a file based on a sampled hash. Compare full contents first.

### Identity

- Attach favorites, albums, tags and all other organization data to `Asset`, never to a path or `FileInstance`.
- Store paths as a volume ID plus a relative path, never as absolute paths.
- Don't use bookmarks or file IDs as identity.
- Anchor sessions and scroll positions to an asset, not a pixel offset.

### Offline and read-only states

- A disconnected volume is a normal state, not an error. Every feature must define what it does offline.
- Read-only volumes are also normal. Disable actions that need writing instead of letting them fail.
- I/O errors from a removed drive must never crash the app or block the UI.

### Performance

- Decode images off the main thread. The main thread only assigns decoded images.
- Grid and list code must not do work proportional to the size of the library on any frame.
- Tiles must show something immediately: the nearest thumbnail, or the stored dominant color.
- The database has a single writer. Don't run unbounded queries on the main thread.
- Treat the budgets in [docs/PLAN.md](docs/PLAN.md#performance-budgets) as targets. Only a repeatable regression needs a fix or an explicit decision. An occasional single frame over 8 ms, or one launch a little over target, doesn't.
- A milestone that touches the grid, list, viewer or launch gets one quick pass with `PHOTON_PERF_OUT` on the seeded 100k library. See [How milestones are measured](docs/PLAN.md#how-milestones-are-measured).
- Release large surfaces and buffers off the main thread. Freeing one can take milliseconds.
- Don't read values that change often in `BrowserShell`'s body. That rebuilds the toolbar, so give them a small view of their own, as `StatusBar` and `SizeControl` do.

## Architecture boundaries

Dependencies point downward. `PhotonUI` must not reach around these layers to access files or SQL.

| Layer | Responsibility |
|---|---|
| `App` | Thin app target: entry point, scenes, wiring |
| `PhotonUI` | SwiftUI shell, and AppKit grid, list and viewer |
| `PhotonVideo` | `VideoEngine`, AVFoundation and fallback implementations |
| `PhotonMedia` | Decoding, thumbnails, pasteboard |
| `PhotonIndex` | Scanning, hashing, volumes, I/O scheduling |
| `PhotonCore` | Schema, models, database, migrations |

Use SwiftUI for the app shell and AppKit where large-scale performance or precise control matters. Don't replace the grid with `LazyVGrid`.

## Conventions

- Follow Apple's Human Interface Guidelines. Prefer system controls, materials, colors and SF Symbols over custom ones.
- Support light and dark mode, VoiceOver and Reduce Motion.
- Browsing, viewing, selecting and copying should work well from the keyboard. Other tasks may need the mouse.
- Keep one current item across grid, list and viewer, held as an asset rather than an index.
- Holding an arrow key must stay smooth, so never block on decoding or disk access for a skipped item.
- Check new shortcuts against the table in [docs/PLAN.md](docs/PLAN.md#keyboard-navigation) and keep it up to date.
- Every schema change needs a migration, because user libraries must survive upgrades.
- Features should work the same way in grid, list and viewer. Copy, for example, is one shared command.
- Wrap third-party libraries behind Photon's own interfaces.
- A view that starts a drag must keep `isFlipped` `nonisolated`. AppKit calls it on worker threads for large drags, and a main-actor getter crashes.

## Testing

- Use Swift Testing for logic, and cover identity, merging, volume matching and migrations thoroughly.
- Use a synthetic library generator for performance tests, so that they don't depend on personal photos.
- Never commit personal photos or videos as fixtures.
- Check removable media behavior on disk images, with `hdiutil detach -force` for a removed drive, and with injected I/O failures for what a disk image can't produce. Disk images use the same FSKit exFAT driver as the real drive. This is the user's decision, to protect the data on their drive, so no physical pull is required. See [Removable media checks](docs/PLAN.md#removable-media-checks) for what this can't show.
- Never pull, unmount, eject, remount, write to or power-cycle the real drive, by any means, and never ask the user to. It stays mounted read-only, and reading from it for measurements is fine.
- Disk image tests run two at a time at most, through `DiskImageGate`, so each one adds much of its run time to CI's. Add one only for what a folder on the internal disk or an injected I/O fault can't show, and not for what another disk image test already covers. `PHOTON_DISK_IMAGE_TESTS=<n>` changes the limit, for measuring.
- Never block the cooperative pool from a test: run `hdiutil`, other processes, long file writes and clock waits through `DiskImage`'s async methods or `offThePool`. A hosted runner's pool has about three threads, and blocking them hung CI once.
- Test Eject only on disk images. Only an app using its real library can eject anything else, so a run with `PHOTON_LIBRARY`, a test or a tool can't reach a real drive.
- Only detach disk images that the current run created, and find them by image path with `hdiutil info`. Never detach by a guessed disk number.
- For UI changes, run the app and check them in both light and dark mode.
- Automate UI tests for keyboard navigation in grid, list and viewer.

## Licensing

- Use LGPL builds of FFmpeg and mpv unless the project adopts a GPL-compatible license.
- Check the license of model weights and their training data before bundling them. InsightFace's pretrained models are non-commercial research only.
