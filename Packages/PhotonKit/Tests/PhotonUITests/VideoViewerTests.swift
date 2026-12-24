import AppKit
import Foundation
import PhotonCore
import PhotonIndex
import PhotonMedia
import PhotonTestSupport
import PhotonVideo
import Testing

@testable import PhotonUI

/// Videos in the browser and viewer, over real files on the internal disk, through real key events in a
/// window that isn't shown. Playback is muted and doesn't start by itself, so nothing depends on sound.
@Suite("Videos in the browser", .serialized)
@MainActor
struct VideoViewerTests {
    /// Waits for something that will happen, so the limit only has to outlast a busy CI machine.
    private func until(_ seconds: Double = 90, _ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @MainActor
    private final class Browser {
        let directory: URL
        let library: BrowserLibrary
        let model: BrowserModel
        let view: BrowserContainerView
        let window: NSWindow

        init(directory: URL, library: BrowserLibrary, model: BrowserModel, view: BrowserContainerView, window: NSWindow) {
            self.directory = directory
            self.library = library
            self.model = model
            self.view = view
            self.window = window
        }

        var viewer: ViewerView { view.viewer }
        var video: ViewerVideo { view.viewer.video }

        func press(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: isRepeat, keyCode: code)!
            window.firstResponder?.keyDown(with: event)
        }

        func pressRight(modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) {
            press(String(UnicodeScalar(NSRightArrowFunctionKey)!), code: 124, modifiers: modifiers.union(.function), isRepeat: isRepeat)
        }

        func pressLeft(modifiers: NSEvent.ModifierFlags = []) {
            press(String(UnicodeScalar(NSLeftArrowFunctionKey)!), code: 123, modifiers: modifiers.union(.function))
        }

        /// The pointer moving onto the middle of a tile, the way the tracking area reports it.
        func hover(row: Int) {
            let grid = view.grid
            let frame = grid.tileLayout.frame(of: row)
            let point = grid.document.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
            let event = NSEvent.mouseEvent(
                with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
            grid.handleMouseMoved(event)
        }

        var preview: TileVideoPreview { view.grid.videoPreview }

        /// Rests the pointer on a tile until its preview plays. The grid ignores the pointer while its size eases or it
        /// scrolls, and a reload can stop a preview that is starting, so one move isn't enough: move again each time.
        func restUntilPlaying(row: Int) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                _ = view.grid.tick()
                hover(row: row)
                if preview.isPlaying { return true }
                try await Task.sleep(for: .milliseconds(20))
            }
            return false
        }

        func pressSpace() { press(" ", code: 49) }
        func pressEscape() { press("\u{1B}", code: 53) }

        func tearDown() {
            viewer.video.stop()
            library.loader.stop()
            window.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// In name order: a photo, two videos, a photo, a file no engine plays, then the fallback's MKV and a
    /// VP9 MP4, which AVFoundation opens and can't decode.
    private func makeBrowser() async throws -> Browser {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "photon-video-ui-\(UUID().uuidString)").resolvingSymlinksInPath()
        let media = directory.appending(path: "media", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        for (name, seed) in [("a-photo.jpg", UInt64(1)), ("d-photo.jpg", 2)] {
            var options = SyntheticMedia.ImageOptions()
            options.seed = seed
            try #require(SyntheticMedia.jpeg(options)).write(to: media.appending(path: name))
        }
        var options = SyntheticVideo.Options()
        options.seconds = 3
        try await SyntheticVideo.write(to: media.appending(path: "b-clip.mp4"), format: .h264MP4, options: options)
        try await SyntheticVideo.write(to: media.appending(path: "c-clip.mov"), format: .proRes422MOV, options: options)
        try Data(repeating: 1, count: 2048).write(to: media.appending(path: "e-other.mkv"))
        try FallbackClip.h264MKV.copy(to: media, as: "f-fallback.mkv")
        try FallbackClip.vp9MP4.copy(to: media, as: "g-vp9.mp4")

        let url = directory.appending(path: "library/Library.sqlite")
        let handle = try await Task.detached { try BrowserLibrary.open(url: url) }.value
        let library = BrowserLibrary(handle)
        await library.start()
        // Its own settings, because a test turns previews off.
        let model = BrowserModel(library: library, settings: AppSettings(defaults: nil))
        let view = BrowserContainerView(model: model)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.frame = CGRect(x: 0, y: 0, width: 900, height: 600)
        view.layoutSubtreeIfNeeded()
        view.grid.needsLayout = true
        view.grid.layoutSubtreeIfNeeded()
        view.viewer.autoplaysVideos = false
        view.grid.videoPreview.delay = .milliseconds(100)
        view.grid.videoPreview.reducesMotionForTesting = false
        view.viewer.reducesMotionForTesting = true
        let browser = Browser(directory: directory, library: library, model: model, view: view, window: window)

        library.addFolder(media)
        let indexed = try await until { !library.isIndexing && model.itemCount == 7 }
        if !indexed { browser.tearDown() }
        try #require(indexed)
        let volume = try #require(library.onlineVolumes.first)
        #expect(try await until { try await library.store.thumbnailBacklog(volume: volume) == 0 })
        model.setSort(BrowseSort(key: .name, ascending: true))
        let names = [
            "a-photo.jpg", "b-clip.mp4", "c-clip.mov", "d-photo.jpg", "e-other.mkv", "f-fallback.mkv", "g-vp9.mp4",
        ]
        let sorted = try await until {
            let rows = try await library.store.browseRows(instances: model.result.instanceIDs)
            let byInstance = Dictionary(uniqueKeysWithValues: rows.map { ($0.instanceID.rawValue, $0.path.name) })
            return model.result.instanceIDs.map { byInstance[$0] } == names
        }
        if !sorted { browser.tearDown() }
        try #require(sorted)
        view.grid.focus()
        return browser
    }

    @Test("Video tiles show a frame from the file, and a format no engine plays keeps the film symbol")
    func tiles() async throws {
        let browser = try await makeBrowser()
        defer { browser.tearDown() }
        let shown = try await until {
            _ = browser.view.grid.tick()
            // The fallback's two have frames only when this checkout has libmpv.
            return browser.view.grid.visibleThumbnailCount == (MpvEngine.isAvailable ? 6 : 4)
        }
        #expect(shown)
    }

    @Test("Space plays and pauses a video, J, K, L and M work, and Escape closes it")
    func keys() async throws {
        let browser = try await makeBrowser()
        defer { browser.tearDown() }
        browser.pressRight()
        browser.pressRight()
        #expect(browser.model.selection.currentRow == 1)
        browser.pressSpace()
        #expect(browser.model.isViewerOpen)
        #expect(try await until { browser.video.status == .ready })
        let video = browser.video
        browser.press("m", code: 46)
        #expect(video.isMuted)
        // Edges the video's own aspect leaves inside the frame are the backdrop, not the thumbnail.
        #expect(video.playback?.layer.backgroundColor != nil)
        #expect(video.playback?.layer.backgroundColor == video.backdropColor)

        browser.pressSpace()
        #expect(browser.model.isViewerOpen)
        #expect(video.isPlaying)
        browser.press("k", code: 40)
        #expect(!video.isPlaying)
        browser.press("l", code: 37)
        #expect(video.playback?.rate == 1)
        browser.press("l", code: 37)
        #expect(video.playback?.rate == 2)
        browser.press("k", code: 40)

        browser.pressRight(modifiers: .shift)
        #expect(try await until { (video.playback?.currentTime ?? 0) > 2.5 })
        browser.pressLeft(modifiers: .shift)
        #expect(try await until { (video.playback?.currentTime ?? 9) < 0.5 })
        browser.pressRight(modifiers: .option)
        #expect(try await until { (video.playback?.currentTime ?? 0) > 0 })
        #expect(browser.model.selection.currentRow == 1)

        // Plain arrows still move between items, and the next video gets a player of its own.
        browser.pressRight()
        #expect(browser.model.selection.currentRow == 2)
        #expect(try await until { browser.video.status == .ready })
        #expect(video.isMuted)

        browser.pressEscape()
        browser.viewer.finishTransitionForTesting()
        #expect(!browser.model.isViewerOpen)
        #expect(browser.video.playback == nil)
    }

    @Test(
        "The fallback plays an MKV in the viewer from the keyboard, and the Video menu follows it",
        .enabled(if: MpvEngine.isAvailable, "No libmpv. Run scripts/mpv/build.sh"))
    func fallback() async throws {
        let browser = try await makeBrowser()
        defer { browser.tearDown() }
        browser.model.select(row: 5)
        browser.model.openViewer()
        #expect(try await until { browser.video.status == .ready })
        let video = browser.video
        #expect(try await until { video.playback?.isShowingFrame == true })
        #expect(browser.model.videoMenu.isReady)
        #expect(!browser.model.videoMenu.isPlaying)

        browser.press("m", code: 46)
        #expect(video.isMuted)
        #expect(try await until { browser.model.videoMenu.isMuted })
        browser.pressSpace()
        #expect(browser.model.isViewerOpen)
        #expect(video.isPlaying)
        #expect(try await until { browser.model.videoMenu.isPlaying })
        // The menu's Play and Pause is the same command as Space.
        browser.model.togglePlayback()
        #expect(!video.isPlaying)
        #expect(try await until { !browser.model.videoMenu.isPlaying })
        browser.model.skipVideo(forward: true)
        #expect(try await until { (video.playback?.currentTime ?? 0) > 1.9 })
        browser.model.skipVideo(forward: false)
        #expect(try await until { (video.playback?.currentTime ?? 9) < 0.1 })

        browser.pressEscape()
        browser.viewer.finishTransitionForTesting()
        #expect(browser.video.playback == nil)
        #expect(try await until { !browser.model.videoMenu.isReady })
    }

    @Test(
        "A video AVFoundation opens and can't decode moves to mpv in the viewer",
        .enabled(if: MpvEngine.isAvailable, "No libmpv. Run scripts/mpv/build.sh"))
    func handover() async throws {
        let browser = try await makeBrowser()
        defer { browser.tearDown() }
        browser.model.select(row: 6)
        browser.model.openViewer()
        #expect(try await until { browser.video.status == .ready })
        #expect(browser.video.problem == nil)
        // Some Macs decode VP9 in AVFoundation, CI's virtual ones among them, so it plays with no handover.
        // Where AVFoundation can't, a broken handover leaves it unsupported, never ready.
        let engine = String(describing: type(of: try #require(browser.video.playback)))
        #expect(engine.contains("Mpv") || engine.contains("AVFoundation"), "\(engine)")
    }

    @Test("Speed keys and the menu set what Space plays at, volume carries, and skipping seeks")
    func speedVolumeSkip() async throws {
        let browser = try await makeBrowser()
        defer { browser.tearDown() }
        browser.model.select(row: 1)
        browser.model.openViewer()
        #expect(try await until { browser.video.status == .ready })
        let video = browser.video
        browser.press("m", code: 46)

        browser.press("]", code: 30)
        #expect(video.speed == 1.25)
        browser.press("[", code: 33)
        browser.press("[", code: 33)
        #expect(video.speed == 0.75)
        browser.pressSpace()
        #expect(video.playback?.rate == 0.75)
        // A speed chosen while playing applies at once.
        video.setSpeed(2)
        #expect(video.playback?.rate == 2)
        browser.press("=", code: 24)
        #expect(video.speed == 1)
        #expect(video.playback?.rate == 1)
        // J and L shuttle apart from it, and Space comes back to it.
        browser.press("l", code: 37)
        #expect(video.playback?.rate == 2)
        browser.press("k", code: 40)
        browser.pressSpace()
        #expect(video.playback?.rate == 1)
        browser.press("k", code: 40)
        #expect(VideoControlsView.format(rate: 0.75) == "0.75×")
        #expect(VideoControlsView.format(rate: -2) == "−2×")

        // A volume dragged to nothing mutes, up from there unmutes, and unmuting at nothing restores it.
        video.setVolume(0.4)
        #expect(!video.isMuted)
        #expect(video.playback?.volume == 0.4)
        video.setVolume(0)
        #expect(video.isMuted)
        video.toggleMute()
        #expect(!video.isMuted)
        #expect(video.volume == 1)
        video.setVolume(0.3)
        video.toggleMute()

        // The skip buttons go as far as Shift-arrows.
        video.seek(by: VideoControlsView.skipSeconds)
        #expect(try await until { (video.playback?.currentTime ?? 0) > 2.5 })
        video.seek(by: -VideoControlsView.skipSeconds)
        #expect(try await until { (video.playback?.currentTime ?? 9) < 0.5 })

        // Speed, volume and mute carry to the next video.
        video.setSpeed(1.5)
        browser.pressRight()
        #expect(try await until { browser.video.status == .ready })
        #expect(video.speed == 1.5)
        #expect(video.isMuted)
        #expect(video.playback?.volume == 0.3)
        #expect(video.playback?.isMuted == true)
    }

    @Test("A click plays at once, and a double click's second click puts back the state and the frame")
    func doubleClick() async throws {
        let browser = try await makeBrowser()
        defer { browser.tearDown() }
        browser.model.select(row: 1)
        browser.model.openViewer()
        #expect(try await until { browser.video.status == .ready })
        let video = browser.video
        browser.press("m", code: 46)
        video.seek(by: 1)
        #expect(try await until { abs((video.playback?.currentTime ?? 0) - 1) < 0.05 })

        // Paused: the first click plays, and the second pauses again at the frame it started from.
        video.click()
        #expect(video.isPlaying)
        try await Task.sleep(for: .milliseconds(300))
        video.undoClick()
        #expect(!video.isPlaying)
        #expect(try await until { abs((video.playback?.currentTime ?? 0) - 1) < 0.01 })

        // Playing: the first click pauses, and the second plays on.
        video.togglePlay()
        video.click()
        #expect(!video.isPlaying)
        video.undoClick()
        #expect(video.isPlaying)
        // Only once.
        video.undoClick()
        #expect(video.isPlaying)
        video.pause()
    }

    @Test("Volume and speed open as vertical panels above the bar, which doesn't move, and the speed snaps")
    func panels() async throws {
        let browser = try await makeBrowser()
        defer { browser.tearDown() }
        browser.model.select(row: 1)
        browser.model.openViewer()
        #expect(try await until { browser.video.status == .ready })
        let video = browser.video
        // 1× sits in the middle of the speed slider.
        #expect(ViewerVideo.speeds.count % 2 == 1)
        #expect(ViewerVideo.speeds[ViewerVideo.speeds.count / 2] == 1)
        browser.press("m", code: 46)
        video.pointerMoved()
        #expect(try await until { video.areControlsVisibleForTesting })
        let bar = video.controls.frame

        video.controls.muteButton.onHover?(true)
        #expect(video.volumePopup.isOpen)
        #expect(video.volumePopup.frame.maxY < bar.minY)
        #expect(video.controls.frame == bar)
        video.volumePanel.slider.doubleValue = 0.5
        video.volumePanel.onChange?(0.5)
        #expect(video.volume == 0.5 && !video.isMuted)

        // Opening one closes the other.
        video.controls.speedButton.onHover?(true)
        #expect(video.speedPopup.isOpen)
        #expect(!video.volumePopup.isOpen)
        #expect(video.controls.frame == bar)
        video.speedPanel.setForTesting(index: 4)
        #expect(video.speed == ViewerVideo.speeds[4])
        // A key moves the slider too.
        browser.press("=", code: 24)
        #expect(video.speedPanel.slider.doubleValue == Double(ViewerVideo.speeds.firstIndex(of: 1)!))

        video.pause()
        video.stop()
        #expect(!video.speedPopup.isOpen)
    }

    @Test("A held arrow key opens no player for the videos it passes")
    func heldKey() async throws {
        let browser = try await makeBrowser()
        defer { browser.tearDown() }
        browser.pressRight()
        browser.pressSpace()
        #expect(browser.model.isViewerOpen)
        browser.pressRight(isRepeat: true)
        #expect(browser.model.selection.currentRow == 1)
        #expect(browser.video.playback == nil)
        browser.pressRight(isRepeat: true)
        #expect(browser.video.playback == nil)
        // Once the key rests, the video it stopped on opens.
        #expect(try await until { browser.video.status == .ready })
        #expect(browser.model.selection.currentRow == 2)
    }

    @Test("A file no engine can play says so, and Space still doesn't close it")
    func unsupported() async throws {
        let browser = try await makeBrowser()
        defer { browser.tearDown() }
        browser.model.select(row: 4)
        browser.model.openViewer()
        #expect(try await until { browser.video.problem != nil })
        // With libmpv, the file reaches mpv, which can't decode it. Without, nothing takes the format.
        let problem = MpvEngine.isAvailable ? "Can't play this video" : "Can't play this format"
        #expect(browser.model.viewerStatus.contains(problem))
        browser.pressSpace()
        #expect(browser.model.isViewerOpen)
    }

    @Test("Resting on a video's tile plays it there, muted and looping, and moving off stops it")
    func hoverPreview() async throws {
        let browser = try await makeBrowser()
        defer { browser.tearDown() }
        _ = browser.view.grid.tick()
        browser.hover(row: 1)
        #expect(browser.preview.playback == nil)
        #expect(try await browser.restUntilPlaying(row: 1))
        let playback = try #require(browser.preview.playback)
        // Shown only with a frame, never as an empty layer, which draws black.
        #expect(playback.isShowingFrame)
        #expect(playback.isMuted)
        #expect(playback.loops)
        #expect(playback.layer.superlayer != nil)

        // Still on the same tile: nothing restarts.
        browser.hover(row: 1)
        #expect(browser.preview.playback === playback)

        // A reload, as indexing makes every couple of seconds, keeps it playing.
        var reloaded = false
        browser.model.onResult = { _ in reloaded = true }
        browser.model.reload(keepPosition: true)
        #expect(try await until { reloaded })
        browser.model.onResult = nil
        #expect(browser.preview.playback === playback)
        #expect(playback.layer.superlayer != nil)

        browser.hover(row: 0)
        #expect(browser.preview.playback == nil)
        #expect(playback.layer.superlayer == nil)
    }

    @Test("Passing over tiles opens nothing, and a key, the viewer or a scroll stops a preview")
    func hoverStops() async throws {
        let browser = try await makeBrowser()
        defer { browser.tearDown() }
        _ = browser.view.grid.tick()
        browser.hover(row: 1)
        browser.hover(row: 2)
        #expect(browser.preview.asset?.rawValue == browser.model.result.assetIDs[2])
        #expect(try await browser.restUntilPlaying(row: 2))

        browser.pressRight()
        #expect(browser.preview.playback == nil)

        // Tiles large enough that five of them scroll.
        browser.model.setTileSize(TileMetrics.maximumTile)
        // Nothing starts while the size eases, so the pointer keeps resting until it has.
        #expect(try await browser.restUntilPlaying(row: 1))
        browser.view.grid.document.scroll(CGPoint(x: 0, y: 120))
        #expect(browser.preview.playback == nil)
        browser.view.grid.document.scroll(.zero)

        #expect(try await browser.restUntilPlaying(row: 1))
        browser.model.openViewer()
        browser.viewer.finishTransitionForTesting()
        #expect(browser.preview.playback == nil)
        browser.hover(row: 1)
        try await Task.sleep(for: .milliseconds(400))
        #expect(browser.preview.playback == nil)
    }

    @Test("Reduce Motion, a photo and a format no engine plays never get a preview")
    func hoverNever() async throws {
        let browser = try await makeBrowser()
        defer { browser.tearDown() }
        _ = browser.view.grid.tick()
        browser.hover(row: 4)
        try await Task.sleep(for: .milliseconds(500))
        #expect(browser.preview.playback == nil)
        browser.hover(row: 3)
        #expect(browser.preview.asset == nil)

        browser.preview.reducesMotionForTesting = true
        browser.hover(row: 1)
        try await Task.sleep(for: .milliseconds(500))
        #expect(browser.preview.playback == nil)
    }

    @Test("Settings' switch turns previews off, and a pointer moving over a playing one stops it")
    func hoverSwitch() async throws {
        let browser = try await makeBrowser()
        defer { browser.tearDown() }
        _ = browser.view.grid.tick()
        browser.hover(row: 1)
        #expect(try await browser.restUntilPlaying(row: 1))

        browser.model.settings.playsVideoPreviews = false
        browser.hover(row: 1)
        #expect(browser.preview.playback == nil)
        browser.hover(row: 2)
        try await Task.sleep(for: .milliseconds(500))
        #expect(browser.preview.playback == nil)

        browser.model.settings.playsVideoPreviews = true
        browser.hover(row: 2)
        #expect(try await browser.restUntilPlaying(row: 2))
    }
}
