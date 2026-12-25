# Photon plan

Photon is a native macOS browser for photos and videos in local folders and on removable media. This document holds the scope, architecture, decisions that still constrain the code, and what's left.

**Status:** Milestones 0–8 are done. Next is Milestone 9, cloud backup. Open gaps are under [Known gaps](#known-gaps).

## Product scope

### Priorities

1. Browse a folder recursively, including its subfolders.
2. View a photo in full without losing your place.
3. Copy with Cmd-C or the context menu, in tile, list and full view.
4. List and tile views, with fluid tile sizing.
5. Favorites, albums and tags.
6. Sort by date, name, size, type and duration.
7. Keep favorites and sessions across removable media disconnects.
8. Play a wide range of video formats.
9. Stay smooth on large libraries, including on an external drive.
10. Work well from the keyboard when browsing, viewing, selecting and copying.

### Target

- **Primary library:** a 2 TB Samsung T7 Touch, exFAT, over USB.
- **Development machine:** Apple silicon, M4 Max.
- **Minimum OS:** macOS 26.
- Network storage isn't a target: remote changes may not produce file events.

### Out of scope for now

- Permanent deletion and destructive rotation. Keep the design open to them.
- Larger offline previews or offline originals.
- Anything that writes Photon's own files to a user's drive.

## Decisions

| Area | Decision | Why |
|---|---|---|
| UI stack | SwiftUI for the shell, AppKit for grid, list and viewer | Large grids need AppKit-level control |
| Grid | Recycled `CALayer` grid in a viewport-fixed host view, inside `NSScrollView` | Held 120 fps through continuous zoom. `NSCollectionView` fell to 27–94 fps with no decoding at all |
| Database | SQLite through GRDB, WAL mode, a single writer | Control over queries, indexes and migrations |
| Asset identity | Content hash, not path | Organization survives renames, moves, remounts and new drives |
| Library location | Internal disk, Application Support | Offline drives stay browsable, and nothing is written to them |
| Originals | Read-only. Rotation is non-destructive, in the database | Keeps content hashes stable |
| Thumbnail sizes | 320 and 800 px long edge, JPEG at 0.75 | 320 px covers the default tile at 2x, 800 px the largest |
| Browse rows | One row per asset. Exact duplicates show as one tile | The current item and selection are assets |
| Similar scenes | Vision feature prints of the 320 px thumbnail, grouped by distance and capture time into stacks | Reads no originals, so it works offline, and runs once per photo |
| Sorting | In process on integers or byte keys, not `ORDER BY` | A natural name sort in SQL costs seconds at 100k rows |
| Video | AVFoundation first, libmpv fallback, behind `VideoEngine`. libmpv draws through its render API into a `CAOpenGLLayer` | Needs no patched mpv, and resizes correctly |
| Eject | Disk images only, unless the app is on its real library with no development setting | The real drive is out of reach of every test and tool by construction |
| Writable external drives | Read by the app, refused by `photon-index` | Indexing changes no byte of a writable exFAT volume. Tools stay strict |
| Updates | Sparkle, linked by the app target alone, behind `AppUpdater`. Feed and DMG on GitHub Releases, signed with Photon's own Ed25519 key | Needs no Developer ID, and package tests stay free of it |
| Distribution | No sandbox, no App Store. Self-signed DMGs from GitHub Actions | No paid program needed |

## Architecture

### Data model

Organization data attaches to content. Files are only locations of that content.

| Table | Purpose |
|---|---|
| `volumes` | Photon's volume ID, volume UUID, name, capacity, last seen |
| `library_roots` | Folders chosen for indexing: volume ID, relative path, last completed scan |
| `assets` | One piece of content: hash, kind, dimensions, capture date, duration, dominant color, favorite, rotation |
| `file_instances` | One copy on disk: asset, volume, relative path, size, modified time |
| `stacks`, `stack_members` | RAW+JPEG pairs, Live Photos, similar scenes and near-duplicates |
| `scene_prints` | Each photo's feature print, sketch, aesthetics score and utility flag, from Vision |
| `albums`, `album_assets` | Manual albums. Smart albums are saved queries in `albums.smart_query` |
| `tags`, `asset_tags` | Tags |
| `sessions` | Per-source view state: sort, zoom, view mode, anchor asset and offset, current item, viewer open |
| `expanded_folders` | Which sidebar folders are open |
| `hidden_folders` | Folders the user hid, each with everything below it |
| `thumbnail_packs`, `thumbnails` | Pack files on the internal disk, and each asset's offsets in them |

Exact duplicates are several `file_instances` on one asset.

### Asset identity

- The hash is SHA-256 over the file size and sampled head, middle and tail chunks.
- New files get a provisional asset with no hash, so they show before hashing. A matching hash merges the provisional row into the existing asset in one transaction, keeping organization data from both.
- A file changed in place, with the same capture date and dimensions (width and height may swap), stays the same asset and takes the new hash. A missing date or dimension never counts as a match. If other copies still hold the old content, the edited file gets a new asset with a copy of the organization data.
- An asset with no files survives if it has organization data, so it can reattach by hash.
- A sampled hash is not proof of identical files. Any destructive action must compare full contents first.

### Volumes and removable media

On mount:

1. Read the volume UUID from DiskArbitration and look for a matching `volumes` row.
2. Check a sample of 64 indexed files by relative path, size and modified time.
3. If at least half match, bring the volume online and restore its sessions. Otherwise treat it as a new volume, and assets reattach as files are hashed.
4. Rescan incrementally in the background, skipping unchanged files. An unchanged rescan lists directories and opens no files.

Rules:

- Paths are relative to the volume root, because mount paths change.
- No bookmarks or file IDs for identity. exFAT and FAT file IDs are reused for unrelated files after a delete.
- Don't use `URLResourceKey.volumeUUIDStringKey`, which changed across mounts of a FAT32 clone. Don't use `isRemovable` or `isEjectable`: the T7 reports both as false.
- Two mounted volumes with one UUID are clones. The second isn't indexed for that session, and the status bar says so. exFAT takes its serial from the clock, so two images made in the same second share a UUID.
- On `willUnmount`, cancel all work and close every handle, or the unmount fails. `willUnmount` also fires before an unmount that then fails, so if no `didUnmount` follows within 5 seconds, resume work.
- A job that finds the mount gone takes the volume offline itself, because a real failure may send no notification.
- `didRenameVolume` moves the mount point with no unmount: end the session and reconnect.
- `EIO` and its relatives are device failures. A batch where every file fails asks the drive to list its root, and if it can't, the run stops as `volumeFailing` with no file blamed.
- A gone mount makes every path look deleted. Check any error or empty listing against the mount before believing it, and forget a folder only when the volume is mounted and the scan confirmed it's gone.
- `getmntinfo` shares one buffer across threads and corrupted the heap. Use `getmntinfo_r_np`.
- Never memory-map files on removable media: pulling the drive during a mapped read is a SIGBUS. Ordinary reads return `EIO`.
- A volume's block count can overflow `Int64` while it's going away. Treat that as unknown.
- A sleeping drive can take a moment to wake. Nothing waits for it, and the viewer says "Waiting for Name…" after a second.

**Offline** is a normal state. The status bar names the volume, and everything that needs only the library works:

| Feature | Offline |
|---|---|
| Browsing, sorting, selection, views, keyboard | As usual |
| Tiles | Stored thumbnails, then dominant color, then a neutral fill |
| Viewer | Stored thumbnail and anything in memory. A refused read retries when the volume returns |
| Copy | Up to 16 photos paste as their stored thumbnail. The status bar says what was left out |
| Drag | Nothing to drag. The status bar says why, once per selection |
| Show in Finder, Eject | Disabled |
| Thumbnails and indexing | Stop with nothing marked failed, and resume after a reconnect |
| Rename, Move to Trash | Disabled, as on read-only volumes. See [File operations](#file-operations) |
| Hide, Remove from Library, Remove Thumbnails | As usual. Only the library changes. Removed thumbnails wait for the drive to be made again |

**Read-only volumes** behave as online, with Read Only in the status bar.

**Reconnecting** changes no rows unless the rescan found changes, so place, selection and viewer stay put.

**Eject** (Command-E, the sidebar, the context menu) ejects the whole disk holding the folder showing. It stops Photon's work there first and waits up to 2 seconds for handles to close. If macOS refuses, nothing changes and the status bar says so.

**Sessions** store the anchor asset and its offset as a fraction of the viewport, and the current item separately. Launch reopens the viewer if it was open. A session for a folder that left the library falls back to the first folder. An offline folder stays.

**Refused access.** When macOS won't let Photon list a library root (`EPERM`, `EACCES`), the scan keeps every file and the status bar offers Open Privacy Settings…. Disk images aren't gated by TCC, so this is tested with injected `EPERM`.

### Indexing

Stages, each resumable from pending rows:

1. **Enumerate** with `getattrlistbulk`, writing rows only for what differs. Tiles appear at once.
2. **Metadata and hash** in one job and one read: the first 256 KB gives both. Other photos try 256 KB, then 4 MB, then the whole file up to 512 MB. HEIC and AVIF need a full read, because ImageIO can't read their metadata from a prefix.
3. **Thumbnails**, after hashing, so a duplicate is never decoded twice. Embedded previews first for every photo, then full reads. A visible tile runs both at once for its own asset.
4. **Pairing** into stacks, from the database alone, at the end of every run.
5. **Scenes**, after thumbnails, from the small thumbnails alone. See [Similar scenes](#similar-scenes).

Video metadata comes from a small parser of QuickTime and MP4 boxes, through the scheduler. Other containers use FFmpeg's demuxers through libmpv, stopping in mpv's `on_preloaded` hook so nothing decodes.

Each volume has its own I/O scheduler, at a concurrency of 4, with priorities: visible, ahead of scrolling, user-requested hashes, background metadata, background thumbnails and hashing. Read order doesn't matter on the SSD. First-time indexing is about 30 minutes per 100k photos, and the app must stay usable throughout.

### Thumbnails and memory

- 320 and 800 px in append-only pack files on the internal disk. Bytes are written before their rows, so a crash only leaves unused bytes.
- An embedded preview is a temporary tier, deleted once the full sizes exist.
- Every tile shows the nearest available size at once, then upgrades. During fast scrolling, tiles show the dominant color and skip decoding.
- Decoded thumbnails are IOSurfaces assigned to `CALayer.contents`. Assigning a `CGImage` cost the main thread up to 0.7 ms each. The main thread takes a bounded batch per frame.
- The cache limit is set in Settings, 5–100 GB, 20 GB by default. Large packs are evicted whole, least recently used first, favorites last. Small thumbnails are kept for every asset, unless the user removes them.
- An asset whose thumbnails were evicted or removed stays finished, so the background stage doesn't fill the space again. A tile that needs one makes it, if the original is large enough and online.
- **Compaction.** Packs mix drives, so removing thumbnails frees nothing by itself. Packs with at least an eighth of their bytes unused have the rest copied to new packs, then are deleted. Copies and their rows are synced to disk first, because a disconnected drive's thumbnails can't be made again. It runs after the user removes something, and shortly after launch for what an earlier run didn't finish.
- Video tiles show a frame from about a second in, at the nearest keyframe. A format no engine decodes is marked failed without a read.

### Grid and list

- One data source and selection model. A result is a compact array of row IDs, and rows load in pages.
- Square tiles always fill the width at rest. The size chosen sets the column count. A pinch follows the fingers exactly and eases to fill when it ends. Command or Option with a scroll zooms around the pointer. Reduce Motion turns easing off.
- The tile under the cursor stays anchored when the column count changes. Rows break so the anchor keeps its column, adding blank cells before the first item, which clear once the top is on screen.
- Aspect-ratio layouts are built outward from the anchor during a zoom, then fully off the main thread, breaking rows at the same place.
- Tile layers use coordinates relative to a coarsely moving base, never document coordinates.
- Accessibility, hit testing, selection, drag, context menus and focus rings are hand-built.
- While indexing, the query runs at most every 2 seconds, and the query, layout and row map all run off the main thread.
- **Order while files are read.** Sorting waits, because dates and sizes are still arriving and tiles would jump. Tiles showing keep their order and new ones go last, as they load. When reading ends, the chosen sort applies once: a view at the top stays there, and any other keeps its anchor. Opening a source, or changing the sort, search, filter or stacks, during that time sorts by what's known then.
- **Reloads don't show.** Tiles follow their assets to their new rows, keeping their pictures and requests, and the grid changes in one Core Animation transaction. List rows keep their text until their page is read again, and a reload's own scrolling doesn't bring up the jump buttons. The sidebar is read at most twice a second while indexing, and an older read never replaces a newer one.
- Selection is ranges of rows, carried across reorders by the row map.
- **Rubber band.** A plain drag on a tile drags the file. A drag from a gap, or with Shift or Command anywhere, draws a band. The rows are worked out off the main thread when the button comes up.
- **Hover previews.** A video plays muted and looping in its tile after the pointer rests 0.6 seconds. Its layer appears only once a frame has moved past the seek, so nothing flashes black. Scrolling, zooming, a press, a key or the viewer stops it, and a reload moves it to the video's new tile. Reduce Motion and Settings turn it off.
- **Scroll to top and bottom.** In a view three screens tall or more, glass buttons at the bottom trailing corner appear while scrolling and jump to either end, keeping the selection. Afterward a Back pill returns once to where you were, for 6 seconds.
- **The list stays idle while hidden.** A hidden `NSTableView` still lays out rows, which cost the grid 46 ms hitches.

### Viewer

- An overlay in the same window, covering the detail column. The grid is never torn down.
- A Core Animation flight runs from the tile to full view and back. Reduce Motion fades instead. If you moved, closing selects the photo you ended on.
- **Loading:** the stored thumbnail at once, then a preview sized to fill the viewer, then full resolution after 300 ms or when a zoom needs it. One read serves both decodes.
- **Preloading:** two ahead and one behind get previews. Seven photos stay decoded, only the current at full resolution. Originals stay in memory up to 300 MB.
- **A held key touches no disk.** Repeats show only what's in memory. Reads, the status bar and the title wait until the key rests for 120 ms.
- The grid and list aren't told about moves until the viewer closes.
- **Zoom** is a multiple of fit, up to 8× actual size, centered on a point of the photo. It resets on moving on. A mouse wheel zooms around the pointer, eased over about 180 ms.
- **Limits:** decoding stops at 16,384 px long edge and 120 MP.
- **HDR** decodes with `kCGImageSourceDecodeToHDR` to half-float extended linear P3, tagged with `kIOSurfaceContentHeadroom`, on a layer with `preferredDynamicRange = .high`. Thumbnails stay SDR.
- **Videos** open a player once the viewer settles, so a held key passes them. Zoom is off for videos.
- Release large surfaces off the main thread. Freeing one cost up to 10 ms.

### Rotation

Non-destructive quarter turns, stored as `assets.rotation` (0–3, clockwise) on top of EXIF orientation. Command-R and Command-Option-R act on the viewer's photo, else the selection, else the current item. Each photo turns from where it was, and videos are skipped. A layer applies the turn, so it costs no decoding. Copied files stay untouched, and generated image data is turned to match. Rotating videos isn't built.

### Copy and drag

- One command for grid, list and viewer, through a responder behind the window. It acts on the viewer's photo, else the selection, else the current item.
- Command-C clears the pasteboard at once, then queries and writes off the main thread. A copy of 2,000 or more reports its progress.
- The pasteboard carries file URLs, and PNG and TIFF made only on request, for up to 16 photos, upright, SDR, at most 4096 px. AppKit asks for promised data on the main thread, so the read and encoding run elsewhere and the main thread waits at most 4 seconds.
- AppKit fills every promise at quit, on the main thread. Photon drops them instead.
- **Drag** offers copy only. File URLs are fetched when the button goes down. At most 16 dragging items, and the rest go onto the pasteboard off the main thread. AppKit walks dragging items on worker threads, so `isFlipped` on a drag source must stay `nonisolated`.

### Organization

All of it attaches to assets and lives in the library, so it works the same offline and on read-only volumes.

- **Sources:** a folder, All Items, Favorites, an album, a smart album or a tag, each a query giving the same `BrowseResult`. A source spanning volumes prefers a file on an online volume.
- **Sidebar:** Library (All Items, Favorites), Albums, Tags, Folders.
- **Favorites:** Period toggles. If any isn't a favorite, all become favorites. Period and Delete are handled by the views, not menu shortcuts, so they still type in the search field.
- **Albums** hold assets. No manual order yet.
- **Tags** are unique ignoring case. The inspector adds them with completion.
- **Smart albums** are "match all" or "match any" of rules on favorite, kind, tag, album, file name or folder, file type, capture date and duration. Rules compile to SQL in `PhotonCore`. A rule this version doesn't know makes the album show nothing and uneditable, so an older Photon never rewrites a newer query.
- **Show** (the toolbar's filter, and View › Show) keeps photos only or videos only, in every source, on top of search. It's kept from one launch to the next, so the status bar says when it's on, and the toolbar's symbol fills. A Live Photo counts as a photo: its movie isn't among the videos unless stacks are expanded.
- **Search** (Command-F) filters what's showing. Every word must match the path, the start of a tag or album name, a kind, a year or a month name. It runs in the library and isn't saved.
- **Stacks** come from pairing by name in the same folder: RAW with JPEG or HEIC (cover: the JPEG or HEIC), and a photo with a MOV or MP4 of at most 4 seconds (Live Photo, cover: the photo), and from [similar scenes](#similar-scenes). A stack shows as its cover with a badge. Command-Right opens the current item's stack in place, Command-Left closes it from any member, and View → Expand Stacks shows every member. In the viewer the same keys work, and a strip along the bottom shows the stack's photos in capture order, with the cover marked and the one showing outlined: its similar scene when scenes stack, or else its pair. Clicking one opens the stack and shows it. The strip's thumbnails come from memory, like the grid's. Opened stacks close when the source changes. Copy and drag act on the cover.
- **Inspector** (Command-I, or More Info in the context menu, both toggles) describes the viewer's photo or the current item: format, dimensions, size, date, duration, rotation, favorite, tags, albums, stack, and every file holding the content, with Offline or Read Only.
- **Sessions** are saved for every source.

### File operations

Rename and Move to Trash are the only changes Photon makes to users' files, both through `FileOperations` in `PhotonIndex`, and both only on the user's command.

- **Where they work.** Each file's volume must be writable (`VolumeAccess.canModifyFiles`). The menus enable them when the folder's volume is writable, or for a source spanning volumes, when any volume is. A file on a volume that isn't is refused, and the status bar says why.
- **Through the scheduler.** Each change is one job on the volume's I/O scheduler, off the main thread, and cancelled on `willUnmount` like a read. Injected `modify` faults test failures.
- **Only what the library recorded.** A file whose size or modified time differs from its row isn't touched, because it may not be what the user saw.
- **Rename** (Cmd-Shift-R, one item: the viewer's photo, or the current item) uses `renamex_np` with `RENAME_EXCL`, so it never replaces a file, and allows a change of case alone. A name can't hold `/` or `:`, start with a period, or change to an extension of another kind. The row keeps its asset, so nothing attached is lost, and a rescan sees nothing new. The other files of a RAW+JPEG or Live Photo pair that share the name take the new one with their own extensions, so they stay paired. Either every file is renamed, or none is.
- **Move to Trash** (Cmd-Delete) uses `FileManager.trashItem`, so files can be put back from Finder. A file that can't go stays where it is. Nothing is ever deleted outright. It asks first, until "Don't ask again". A collapsed RAW+JPEG or Live Photo goes with the rest of its pair, because its tile is one picture. A collapsed similar scene is only its cover. A trashed file's asset survives if anything refers to it, so a file put back finds its favorite, albums and tags again once it's hashed.
- Pairing runs again after either, since pairs are found by name. Cmd-Delete in the search field still deletes text.

### Hidden folders

Hide Folder, in a sidebar folder's context menu, takes the folder and everything below it out of every source: the tree, All Items, Favorites, albums, tags, smart albums and search. A library root can be hidden too, and at the top of a volume the command is Hide Drive. Adding a hidden folder again shows it. Only the library changes, so it works offline and on read-only volumes, and the files stay indexed, so showing them again is instant. View › Show Hidden Folders (Cmd-Shift-Period, kept in Settings) shows them, dimmed in the tree with a crossed-out eye. Hiding the folder showing goes up to the nearest folder that shows, or to All Items if there is none.

### Removing from the library

Remove Drive from Library and Remove Folder from Library, in an added folder's context menu and in Settings → Storage, work connected or not, and ask first. No file changes.

- An empty path is the whole drive. Removing the last added folder on a drive removes the drive too. Only added folders can be removed, because a rescan would find any other again. Those can be hidden.
- Files that another added folder covers stay.
- Assets with a favorite, album, tag or rotation stay without files or thumbnails, and reattach by hash if the drive is added again. View state and pairs go.
- The volume's work stops first, and no volume connects meanwhile, or a connection under way could add the drive again.
- Then packs are compacted, and the database is vacuumed if a fifth of it is unused. Removing 100k files takes about 2.5 seconds, off the main thread.

### Storage

Settings → Storage shows what thumbnails take in all, by drive and by folder, largest first, and the database's size. Large or all thumbnails can be removed for everything, a drive or a folder.

A folder's size is what removing its thumbnails would free. A photo with copies in several places counts at the nearest folder holding them all, or under "On more than one drive", and its thumbnails go only when every copy is included.

### Live Photos

A Live Photo is a pair stack whose member is its MOV, found by name. Its motion plays through the volume's scheduler, like any video.

- **Grid:** resting on the tile plays the motion once from the start, muted, through `TileVideoPreview`, then fades back to the still. It plays again only once the pointer has left the tile. Same delay, stops and Reduce Motion rule as video previews, and the same Settings switch.
- **Viewer:** the still shows as a photo with zoom. When the viewer settles, the motion plays once with sound, following the video mute, in a layer above the picture that's there only while it plays. A LIVE badge on the photo's corner and the L key play it again, from fit. Zooming in or moving on stops it. Reduce Motion stops it playing by itself.
- Offline, nothing plays. Expanded stacks show the MOV as its own tile.

### Similar scenes

Near-duplicates and similar scenes are stacks too, kinds 3 and 4, a layer above pairs. An asset is in at most one stack of each layer, and a scene holds a pair's cover but never its RAW or movie, so a RAW+JPEG burst is one tile. Exact duplicates are already one asset.

- **Analysis.** `SceneAnalyzer` sends each photo's 320 px thumbnail through Vision once: `GenerateImageFeaturePrintRequest`, pinned to revision 2, and `CalculateImageAestheticsScoresRequest`. It reads only the thumbnail packs, so it never touches a user's drive and works with every volume offline. About 200 photos a second on the M4 Max. It runs after a volume's thumbnails finish, and 3 seconds after launch, unless Settings turns it off. `BrowserLibrary` leaves it off unless asked, so package tests' synthetic noise photos, which Vision puts about 0.11 apart, don't stack.
- **Storage.** `scene_prints` keeps the print as a unit vector in 16-bit floats, a 64-float random projection of it (the sketch), the aesthetics score and Vision's utility flag. A new content hash deletes the row, a merge moves it, and a print of a thumbnail replaced meanwhile is dropped. A new revision analyzes everything again.
- **Rules.** Distances are Euclidean between unit prints, 0 to 2:

  | Stack | Distance | Also |
  |---|---|---|
  | Near-duplicate | 0.40 or less | Same shape (long edge over short, within 3%), and captured within 2 seconds when both have dates. Anywhere in the library |
  | Similar scene | 0.40 or less | Both dated, at most 60 seconds apart, and neither a screenshot or document |

  Links join stacks closest first. A stack holding a scene must stay one shot: no two of its photos more than 0.45 apart, and all taken within 2 minutes, so a slow drift of poses, or a group changing places, doesn't chain into one stack. Copies alone join through any link. A stack with any scene link is a similar scene. The cover is a favorite, then for near-duplicates the most pixels, then the best aesthetics score, then the oldest asset.
- **Calibration.** On macOS's own landscape wallpapers at 320 px: resized, brightened, darkened and lightly cropped copies were 0.09–0.39 from their original, and different photos of one place at another time 0.50 and up. Unrelated landscapes had a median of 0.95. On a real library of 23,000 photos, retakes with a slightly different pose or angle were under 0.40, while from 0.40 people had moved, left or come in, or the framing had changed. The rules above stack 39% of that library, in stacks of at most 16, where the first rules (0.60, 2 minutes, chained) stacked 68% in stacks of up to 51.
- **Grouping** reads the sketches, finds candidates, loads full prints only for those, and writes only stacks that differ. Candidates are pairs within 60 seconds (at most 256 neighbors each) whose sketches are close, and pairs of the same shape and moment found by block matrix products over all sketches. At 100k photos the candidate search takes about 1 second in release.
- **Offline and read-only volumes** change nothing: everything comes from the library. A scene isn't organization data, so it keeps no asset without files alive.

### Keyboard navigation

- Grid, list and viewer share one current item, held as an asset.
- Left and Right follow reading order and wrap. Up and Down keep the column, or the closest tile horizontally in aspect-ratio layouts.
- The current item always stays on screen with a focus indicator.
- A held arrow key must stay smooth: repeats are coalesced and skipped items cancel their decoding.
- Tab moves focus between sidebar, content and inspector.
- Help → Keyboard Shortcuts lists the table below. `PolishTests` checks that window against this table row for row, so keep them in step.

**Shortcuts.** The checks against Photos and Finder, and on non-US layouts, haven't been done.

| Context | Key | Action |
|---|---|---|
| Grid and list | Arrow keys | Move the current item |
| Grid and list | Shift-arrow keys | Extend the selection |
| Grid and list | Home, End | Go to the first or last item |
| Grid and list | Page Up, Page Down | Move by one screen |
| Grid and list | Cmd-A, Cmd-Shift-A | Select all, select none |
| Grid and list | Space, Return, Cmd-Down | Open in the viewer |
| Grid and list | Cmd-Up | Go to the parent folder |
| Grid, list and viewer | Cmd-Right, Cmd-Left | Open or close the current item's stack, as Finder's list does with folders. Not menu shortcuts, so they still move in the search field |
| Grid and list | Type a name | Jump to a matching filename, in list view |
| Grid | Cmd-Equals, Cmd-Minus | Change tile size |
| Everywhere | Cmd-1, Cmd-2 | Tile view, list view |
| Everywhere | Cmd-C | Copy |
| Everywhere | Cmd-E | Eject the volume holding this folder |
| Grid, list and viewer | Period | Toggle favorite. Not a menu shortcut, so that a period in the search field stays text |
| Grid and list | Delete | Remove from album, in a manual album only. Not a menu shortcut, for the same reason |
| Everywhere | Cmd-I | Show or hide the inspector |
| Everywhere | Cmd-F | Search |
| Everywhere | Cmd-N, Cmd-Option-N | New album, new smart album |
| Everywhere | Cmd-R, Cmd-Option-R | Rotate right, rotate left (non-destructive, photos only) |
| Everywhere | Cmd-Shift-R | Rename |
| Everywhere | Cmd-Delete | Move to Trash |
| Everywhere | Cmd-Shift-Period | Show or hide hidden folders |
| Everywhere | Ctrl-Cmd-S | Show or hide the sidebar |
| Everywhere | Ctrl-Cmd-F | Enter or leave full screen |
| Viewer | Left, Right | Previous or next item, or pan when zoomed in |
| Viewer | Up, Down | Pan when zoomed in |
| Viewer | Home, End | Go to the first or last item |
| Viewer | Escape, Space, Cmd-Up | Close the viewer |
| Viewer | Cmd-Equals, Cmd-Minus, Cmd-0 | Zoom in, zoom out, fit to window |
| Viewer | L | Play a Live Photo's motion again |
| Video | Space | Play or pause |
| Video | J, K, L | Reverse, pause, play forward |
| Video | Shift-Left, Shift-Right | Seek 5 seconds, as the skip buttons do |
| Video | Option-Left, Option-Right | Step one frame |
| Video | M | Mute |
| Video | `[`, `]`, `=` | Slower, faster, normal speed |

The Video menu has play and pause, skips, mute and speeds with these keys in their titles, because as menu shortcuts they'd be taken from the search field.

Space closes a photo but plays and pauses a video. J and L double the speed in their direction up to 8×, and J only plays backward on AVFoundation. A click on a video plays or pauses at once, and a double click toggles full screen, restoring the first click's state and frame. Letters are matched by character, so they work on other layouts.

Mouse and trackpad add: pinch, wheel or Command-scroll to zoom, double click to toggle actual size, drag to pan, two-finger swipe to the next photo, and double click on a tile to open. Everything they do has a key.

### Settings, welcome and help

| Settings pane | Setting | Default |
|---|---|---|
| General | New sources open as tiles or list | Tiles |
| General | Keep aspect ratio in tiles, shared with the View menu | Off |
| General | Reopen the viewer at launch | On |
| General | Hover previews. Reduce Motion overrides | On |
| General | Stack similar photos. Off, nothing is analyzed and scene stacks show every photo. Pairs still collapse | On |
| General | Check for updates automatically. Only in a build that can update | Asked at first launch |
| Storage | Thumbnail cache limit: 5, 10, 20, 50 or 100 GB | 20 GB |

Storage also has the sizes and actions in [Storage](#storage).

Settings live in user defaults. A launch with any `PHOTON_` variable uses the `app.photon.Photon.development` domain, so tests and measurements never touch the user's settings, and `PHOTON_RESET_SETTINGS` empties it. Package tests keep settings in memory.

An empty library shows a welcome with Add Folder… as the default button, which also takes a dropped folder. It waits until the library's folders have been read, so it never flashes at launch.

Help has Keyboard Shortcuts, Acknowledgements (GRDB and Sparkle, then the licenses and manifest the libmpv build wrote) and a link to the repository.

`scripts/screenshots/make.sh` draws a showcase library with `photon-index showcase` and captures the README's screenshots in both appearances. Never use real photos.

### Video

`VideoEngine` hides two engines. `VideoEngines.candidates` lists the engine for a format and those worth trying after it, and the viewer and hover previews move on at `unsupported`.

- **AVFoundation:** MOV and MP4 with H.264, HEVC, ProRes, and AV1 where the Mac decodes it.
- **libmpv:** MKV, WebM, AVI, WMV, FLV, MPEG-PS and TS, Ogg, DV, MXF, RealMedia, and any MOV or MP4 AVFoundation couldn't decode. Thumbnails and metadata for these come from the same build.

**Reads.** AVFoundation never gets a file URL. `ScheduledResourceLoader` answers each loading request with one I/O job that opens the file, checks size and modified time, reads up to 4 MB in 1 MB pieces, checks again and closes. mpv gets a `photon://` URL, and `stream_cb.h` sends every read to `ScheduledByteProvider` the same way, with `cancel_fn` cancelling the job. No handle stays open between reads, so `willUnmount` has nothing to close. A drive failure makes a playback `unavailable`, which retries when the volume returns. FFmpeg is built with no protocols, and `MpvCore.isolation` keeps mpv from opening subtitles, audio, cover art, playlist and EDL references, ordered chapters, config and scripts. A test checks the build knows every one of those options.

**Controls.** A Liquid Glass transport bar: skip back, play, skip forward, times, scrubber, speed and volume (each a vertical slider above its button on hover), and full screen. It hides 2.5 seconds after the last pointer movement while playing. None of its controls take focus. Mute, volume and speed carry to the next video. Speed snaps to 0.25×–2×, keeps pitch, and is what Space plays at. Skips are 5 seconds.

**Scrub previews** come from the playback's own asset at the nearest keyframe, one decode at a time with only the latest request queued. The fallback's come from a second mpv core with the software renderer.

**mpv rules:**

- Report a file as failed when `video-codec` is empty, or mpv plays its audio silently as video.
- Use `ao=avfoundation`. CoreAudio output failed on planar audio.
- Keep every mpv call off the main thread, and never wait on a draw: Core Animation stops drawing while the display sleeps.
- Free the GL context in the layer's `deinit`, after `mpv_render_context_free` and `mpv_terminate_destroy`.
- `mpv_wait_event` with no timeout didn't always wake, so the event thread waits a quarter second at a time.
- Metadata comes from the `on_preloaded` hook. Only properties are read there, because a command would deadlock.
- A paused load shows its first frame after the following seek, so the poster grabber waits for the load's own frame.
- The FRAME update flag can miss a frame, so a playback restart also counts as a new frame.
- A `CAOpenGLLayer` draws only in a window, so tests host it in one that isn't shown. Set its colorspace to sRGB.
- CI has no GPU OpenGL. The layer falls back to Apple's software renderer, and `PHOTON_MPV_SOFTWARE_GL=1` forces it.
- MPEG-TS seeks land late, so `hr-seek-demuxer-offset` starts half a second early.

**Photon's libmpv build.** `scripts/mpv/build.sh` builds pinned versions into `Vendor/mpv`, which git ignores:

| | |
|---|---|
| What | mpv 0.41.0 (libmpv only), FFmpeg 8.1.3, libplacebo, libass, dav1d, FreeType, HarfBuzz, FriBidi, each by tag and checked against a pinned commit |
| License | LGPL 2.1+: FFmpeg without GPL or nonfree, mpv with `-Dgpl=false`. Licenses and a manifest ship in `Contents/Resources/Licenses/libmpv` |
| Form | 13 dylibs with `@rpath` install names in `Contents/Frameworks`, so each is replaceable. `ARCHS="arm64 x86_64"` builds universal |
| FFmpeg | No protocols, network, encoders, muxers or devices. Every decoder and demuxer, VideoToolbox and dav1d |
| mpv | No Lua, JavaScript, Cocoa or Swift. Two `meson.build` changes: VideoToolbox's OpenGL interop without Cocoa, and two C helpers the AVFoundation audio output needs |
| Checked | The script loads the finished libmpv as the app does and starts a core |

PhotonVideo never links libmpv. `MpvLibrary` loads it with `dlopen` from the app's Frameworks, or from `Vendor/mpv` or `PHOTON_MPV_LIBRARY` for tests and tools, and needs client API 2.5. Only libmpv's ISC headers are in the repository, in `CMpv`. The fallback's 15 test clips are committed in `PhotonTestSupport`, because CI has no FFmpeg. `scripts/mpv/make-test-clips.sh` remakes them.

### Repository layout

```text
App/                 Thin macOS app target, and Sparkle behind AppUpdater
Config/Info.plist    Sparkle's keys, merged with the Info.plist Xcode generates
Packages/PhotonKit/
  PhotonCore         Schema, models, database, migrations
  PhotonIndex        Scanning, hashing, volumes, I/O scheduling
  PhotonMedia        Metadata, decoding, thumbnails, scene analysis, pasteboard
  PhotonVideo        VideoEngine and its implementations
  CMpv               libmpv's public headers. Nothing links libmpv
  PhotonUI           Grid, list, viewer, sidebar
  PhotonTestSupport  Synthetic media and disk images, for tests and tools only
  photon-index       Development tool for measuring indexing
UITests/             XCUITests, which need an unlocked screen
scripts/mpv/         libmpv build, embed phase, test clips
scripts/release/     Signing, DMG and update feed
scripts/screenshots/ README screenshots
Vendor/mpv/          libmpv build output, ignored by git
```

## Performance budgets

Targets for an M4 Max, on a release build with a seeded 100k library, at 120 Hz, the window filling the display.

| Measure | Target | Last measured |
|---|---|---|
| Launch to usable window with last session | About 350 ms | 410–440 ms to the result since Milestone 6, on main too. Not investigated |
| Open an indexed 100k folder | Under 200 ms | 60–85 ms |
| Scrolling and zooming | Steady 120 fps | 119.6–120 fps |
| Main thread per frame | Under 8 ms | Grid worst about 4 ms. The list's 12.1 ms worst frame was accepted |
| Render server per frame | Under 8 ms | p99 3.6–5.9 ms |
| Holding an arrow key | Keeps up, no dropped frames | Keeps up at 30 and 240 events/s |
| Memory in normal use | Under 1.5 GB | 460–655 MB |
| Open or close the viewer | No dropped frames | One frame lost as each begins |
| Next photo sharp in the viewer | At once when preloaded | Under 0.3 ms preloaded, 95–250 ms from the T7 when not |

In-app timers can miss hitches that Instruments sees, so use `xcrun xctrace record --template 'Animation Hitches'` when the numbers suggest a real problem.

### How milestones are measured

- The budgets are targets. Only a repeatable regression, over budget again on a second run, needs a fix or a decision.
- A milestone that touches the grid, list, viewer or launch gets one `PHOTON_PERF_OUT` run on the seeded 100k library. Others need none.
- Instruments only for a real problem. The T7 library is optional, and read-only as always.
- Start runs from a shell and check `backingScale`. The first launch of a new binary is about 1 second, so ignore it.

## Milestones

| # | Milestone | Done when | State |
|---|---|---|---|
| 0 | Spikes, since removed from the repository | Grid approach and video engine chosen on measured results | Done |
| 1 | Foundation: packages, CI, schema, scanner, metadata | A real drive indexes in the background, and rescans touch only changed files | Done |
| 2 | Grid: thumbnails, fluid tile size, list, sorting, selection, keyboard | Budgets met on 100k, and keyboard navigation works in grid and list | Done |
| 3 | Viewer: progressive loading, zoom, HDR, transitions, copy and drag | Place kept, copy works everywhere, keyboard navigation | Done |
| 4 | Removable media: mount handling, offline, session restore, eject | Passes the [removable media checks](#removable-media-checks) on disk images | Done |
| 5 | Organization: favorites, albums, tags, smart albums, search, stacks | Favorites survive moving a library to a new drive | Done |
| 6 | Video: AVFoundation, libmpv fallback, thumbnails, scrub previews | A format test set plays and shows thumbnails | Done |
| 6a | Rotation | A photo turns from the keyboard, shows turned everywhere, and its file is untouched | Done |
| 7a | Release pipeline | A version tag on main that passed CI becomes a signed release | Done |
| 7b | Polish: Settings, welcome, help, screenshots, playback controls, scroll to top | Ready for daily use | Done |
| 8 | Duplicates: near-duplicate detection, similar-scene stacks | Similar scenes collapse into one browsable tile | Done |
| 9 | Cloud backup: JSON export keyed by hash, then encrypted originals | Favorites can be restored after losing a drive | |
| 10 | Faces: detection, bundled embedding model, clustering, correction UI | People can be browsed and corrected | |

### Removable media checks

**The user's decision:** no physical pull, to protect the real drive. The T7 is never pulled, unmounted, ejected, remounted, written to or power-cycled, by any means. It stays mounted read-only, and reading from it is fine.

| Check | How |
|---|---|
| Drive removed | `hdiutil detach -force` on an exFAT image, which uses the same FSKit driver |
| Reconnect | Detaching and reattaching the same image |
| Eject | The app's Eject command, on disk images only |
| What an image can't produce | Injected failures and stalls in `VolumeIOScheduler` |

This can't show a real USB failure's timing, the drive's own behavior when power goes, TCC for removable volumes, or a real failure's order of events.

### Known gaps

**Not built:**

- Undo for Rename and Move to Trash. Trashed files go back from Finder.
- Renaming folders, and renaming several files at once.
- Accessibility pass and VoiceOver checks.
- Favoriting an unhashed file doesn't hash it at once. A provisional asset whose only file goes before hashing loses its favorite.
- Album manual order, and dragging items onto an album.
- Rotating videos. Playing backward in the fallback.
- Choosing which near-duplicate to keep, and removing the rest. It must compare full contents first, through `FileOperations`.
- Face quality for choosing a scene's cover. Only aesthetics scores are used.
- Correcting a scene by hand: splitting a stack, or keeping two photos apart.

**Not verified on a real screen or real files:**

- Rename and Move to Trash on a real exFAT drive, and Move to Trash on a volume with no Trash. Tests use a folder on the internal disk, with a Trash of their own.
- Live Photo motion from a real iPhone's HEIC and MOV, its sound, and the hover and viewer playback by a real pointer.
- The fallback engine on screen: an MKV in the viewer, its controls, hover previews, full screen, resizing during playback. And its `PHOTON_PERF_OUT` pass.
- Transport bar autohide, scrubber, scrub and hover previews by a real pointer.
- Sound from either engine. Every test mutes.
- Real camera files: phone HDR video, Dolby Vision, GoPro files on the T7, long files, MKVs with many tracks, subtitles and chapters. RAW stacks from real cameras. HDR photos in PQ and HLG.
- The x86_64 slices.
- Scene thresholds on a real library. They come from wallpapers and synthetic images, and a real burst, a document series or a run of near-identical shots may need them moved.
- Scene analysis throughput and grouping time on the T7 library.
- The shortcut table against Photos and Finder, and on non-US layouts.
- A real refusal of removable-volume access, and a real `didRenameVolume`.
- Updating from one release to the next with Sparkle: the installer, whether macOS asks to let Photon modify apps or warns again, and the relaunch.
- Whether a removable-volume grant survives two releases.

## Distribution

Push a version tag on main to release:

```bash
git tag v0.2 && git push origin v0.2
```

`.github/workflows/release.yml` refuses a tag that isn't on main or whose commit has no successful CI run on main, and waits up to an hour for one in progress. The tag must be `v<MARKETING_VERSION>` or start with `v<MARKETING_VERSION>.`.

1. `scripts/release/make-signing-certificate.sh <dir>` made the self-signed certificate, once. Never replace it: a removable-volume grant is tied to the bundle identifier plus the certificate, so a new one makes every user grant it again.
2. It's stored as the secrets `PHOTON_SIGNING_CERTIFICATE_P12` (base64) and `PHOTON_SIGNING_CERTIFICATE_PASSWORD`. Without them the job fails rather than signing ad hoc. Ad-hoc signing loses permissions on every build.
3. `scripts/release/import-signing-certificate.sh` puts it in a job keychain, which must be in the search list for `codesign` to find it.
4. `scripts/release/build-dmg.sh` builds universal, signs nested code inside out and then the app with the certificate's SHA-1, checks the designated requirement names the certificate rather than a `cdhash`, and packs it in a DMG. The DMG stays unsigned, because Gatekeeper refuses to open a signed disk image that isn't notarized. It runs the same on a Mac.
5. `scripts/release/make-appcast.sh` signs the DMG with the update key and writes `appcast.xml`, the update feed.
6. The workflow publishes a GitHub Release with the DMG, its SHA-256 and the feed.

`.github/workflows/release-check.yml` runs the same build with a throwaway certificate and update key on PRs that touch it.

**Updates.** Sparkle reads `appcast.xml` from the latest GitHub release, so each release must carry one, and a release marked as a pre-release isn't offered. An update installs only if its signature matches the `SUPublicEDKey` of the installed copy. `scripts/release/make-update-key.sh <dir>` makes the key once: the public half goes in `Config/Info.plist`, the private half in the secret `PHOTON_UPDATE_KEY`. The release fails without them, or if they don't match. Never replace the key: installed copies would refuse every later update. Sparkle orders versions by `CFBundleVersion`. `UpdatePolicy` keeps updates out of development launches and of builds not made by `build-dmg.sh`. Photon must have been moved to Applications by the user, because Sparkle can't replace an app that macOS runs from a read-only copy.

**Versions:** `CFBundleShortVersionString` is `MARKETING_VERSION`, changed by hand. `CFBundleVersion` is the commit count on main, so never rewrite main's history.

Builds aren't notarized, so users approve them under Privacy & Security → Open Anyway. The hardened runtime is off. Developer ID ($99/year) would need it, with the dylibs signed by the same team.

**libmpv in CI.** `.github/actions/libmpv` restores the build from a cache keyed on `scripts/mpv/build.sh`, or builds it (about 15 minutes) and saves it. GitHub drops a cache after 7 days unused, and a PR's cache serves only that PR. The LGPL asks for source availability: the script names each upstream tag and commit.

## Future features

### Cloud backup

Start with a JSON export of favorites, albums and tags keyed by hash, then back up originals to a folder or S3-compatible storage, with client-side encryption.

### Face recognition

Vision has detection and landmarks but no public embedding API, so a model must be bundled. Check model licenses first: InsightFace's pretrained models are non-commercial only, and AdaFace's MIT weights may have stricter training-data terms. A good correction UI closes much of the gap to Apple.

## Risks

| Risk | Mitigation |
|---|---|
| OpenGL is removed from macOS | Vulkan through MoltenVK works with a patched mpv, which our own build allows. It cropped on resize in the spike |
| Our mpv and FFmpeg build breaks on a new version | Pinned commits, build changes that fail loudly, and a load test at the end of the build |
| A new mpv option opens files past the scheduler | Add it to `MpvCore.isolation`, whose test checks every option exists |
| Volume UUIDs change or collide | File sampling on mount, hash reattachment, clones kept apart |
| A slower USB link caps throughput | The T7 once linked at USB 2. Worth surfacing if indexing is slow |
| Drive removed during a read | No mapped reads, cancellation, and failures handled by design, since real USB delays are unmeasured |
