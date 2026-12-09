import AppKit
import PhotonCore
import PhotonVideo
import QuartzCore

/// Plays a video in its tile while the pointer rests on it, muted and looping, as Photos does.
///
/// Only one plays at a time, and only after the pointer has rested, so moving the mouse across the grid
/// opens nothing. It starts from the poster frame, which is what the tile already shows, and the player's
/// layer only appears once that frame is ready, so the tile never jumps or flashes. Anything that moves
/// the grid or the current item stops it. Reads go through the volume's scheduler, like the viewer's,
/// and an offline video simply doesn't play.
///
/// A Live Photo's tile plays its motion the same way, once from the start rather than looping, and then
/// fades back to the still. It doesn't play again until the pointer leaves the tile and comes back.
@MainActor
final class TileVideoPreview {
    private let engines: VideoEngines
    private let lookup: ViewerVideo.SourceLookup
    /// Finds a Live Photo's movie from its still.
    private let motionLookup: ViewerVideo.SourceLookup
    /// The tile is a Live Photo, playing its motion once.
    private(set) var isLive = false
    /// A Live Photo's motion has played, and the tile shows its still again.
    private(set) var hasFinished = false
    private var quarterTurns = 0
    private(set) var asset: AssetID?
    private weak var tile: TileLayer?
    private(set) var playback: (any VideoPlayback)?
    private var startTask: Task<Void, Never>?
    private var hasStarted = false
    private var source: VideoSource?
    private var fallbacks: [any VideoEngine] = []

    /// How long the pointer must rest before anything is read.
    var delay: Duration = .milliseconds(600)
    /// The switch in Settings. Off, nothing starts, and a pointer moving over a playing preview stops it.
    var isEnabled: @MainActor () -> Bool = { true }
    /// Reduce Motion turns previews off. Tests set this rather than rely on the machine.
    var reducesMotionForTesting: Bool?
    private var reducesMotion: Bool {
        reducesMotionForTesting ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    init(
        engines: VideoEngines, lookup: @escaping ViewerVideo.SourceLookup,
        motionLookup: @escaping ViewerVideo.SourceLookup = { _ in nil }
    ) {
        self.engines = engines
        self.lookup = lookup
        self.motionLookup = motionLookup
    }

    /// Whether a preview is showing frames in its tile.
    var isPlaying: Bool {
        guard let playback else { return false }
        return !playback.layer.isHidden && playback.rate != 0
    }

    /// The pointer is over `tile`, which shows a video. A pointer still on the same tile changes nothing.
    /// - Parameters:
    ///   - live: The tile is a Live Photo's still, and `instance` is the still's file.
    ///   - quarterTurns: The still's rotation, which its motion takes too.
    func hover(asset: AssetID, instance: FileInstanceID, tile: TileLayer, live: Bool = false, quarterTurns: Int = 0) {
        guard isEnabled() else {
            stop()
            return
        }
        guard asset != self.asset || tile !== self.tile else { return }
        stop()
        guard !reducesMotion else { return }
        self.asset = asset
        self.tile = tile
        isLive = live
        self.quarterTurns = live ? quarterTurns : 0
        let lookup = live ? motionLookup : lookup
        let delay = delay
        startTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let source = await lookup(instance)
            guard !Task.isCancelled, let self, self.asset == asset, let source else { return }
            let candidates = self.engines.candidates(for: source.fileExtension)
            guard let engine = candidates.first else { return }
            self.startTask = nil
            self.source = source
            self.fallbacks = Array(candidates.dropFirst())
            self.attach(engine.makePlayback(for: source))
        }
    }

    private func attach(_ playback: any VideoPlayback) {
        guard let tile else {
            playback.close()
            return
        }
        self.playback = playback
        playback.isMuted = true
        playback.loops = !isLive
        playback.fillsBounds = true
        let layer = playback.layer
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = true
        layer.opacity = 1
        QuarterTurns.place(layer, in: tile.bounds, turns: quarterTurns)
        layer.cornerRadius = tile.cornerRadius
        layer.masksToBounds = true
        // Under the badge and the marks, which are the tile's other sublayers.
        tile.insertSublayer(layer, at: 0)
        CATransaction.commit()
        playback.onChange = { [weak self] in self?.changed() }
    }

    private func changed() {
        guard let playback else { return }
        switch playback.status {
        case .loading:
            return
        case .unsupported:
            if let source, !fallbacks.isEmpty {
                let next = fallbacks.removeFirst()
                playback.onChange = nil
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                playback.layer.isHidden = true
                playback.layer.removeFromSuperlayer()
                CATransaction.commit()
                playback.close()
                self.playback = nil
                attach(next.makePlayback(for: source))
                return
            }
            stop()
        case .unavailable:
            stop()
        case .ready:
            if !hasStarted {
                hasStarted = true
                // A Live Photo's motion plays from its start. A video starts from its poster frame.
                let start = isLive ? 0 : VideoPoster.time(duration: playback.duration)
                playback.seek(to: start, exact: isLive) { [weak self] finished in
                    guard finished, let self, let playback = self.playback else { return }
                    self.landedAt = playback.currentTime
                    playback.play(rate: 1)
                }
            }
            revealIfShowingNewFrame()
            if isLive, landedAt != nil, playback.rate == 0, !playback.layer.isHidden { finishMotion() }
        }
    }

    /// A Live Photo's motion reached its end. It fades back to the still, which is underneath.
    private func finishMotion() {
        guard let playback else { return }
        playback.onChange = nil
        self.playback = nil
        hasFinished = true
        let layer = playback.layer
        let reducesMotion = self.reducesMotion
        CATransaction.begin()
        CATransaction.setCompletionBlock {
            MainActor.assumeIsolated {
                layer.removeFromSuperlayer()
                playback.close()
            }
        }
        if !reducesMotion {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = 0.3
            layer.add(fade, forKey: "fade")
        }
        layer.opacity = 0
        CATransaction.commit()
    }

    /// Where the seek to the poster frame landed, once it has.
    private var landedAt: Double?

    /// A finished seek doesn't mean its frame is on screen: the layer can still be empty, which draws
    /// black, or showing the first frame, which often is black. So the layer stays hidden over the
    /// thumbnail until a frame is ready and playback has moved past where the seek landed.
    private func revealIfShowingNewFrame() {
        guard let playback, playback.layer.isHidden, let landedAt, playback.isShowingFrame,
            playback.rate != 0, playback.currentTime != landedAt
        else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playback.layer.isHidden = false
        CATransaction.commit()
    }

    /// The tile moved, so the layer follows. Tiles change size only on zoom, which stops the preview,
    /// but a window resize can still reflow them.
    func tileDidResize() {
        guard let tile, let layer = playback?.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        QuarterTurns.place(layer, in: tile.bounds, turns: quarterTurns)
        CATransaction.commit()
    }

    /// The grid reloaded, and the video is in `tile` now, or has gone.
    func reattach(to tile: TileLayer?) {
        guard asset != nil else { return }
        guard let tile else {
            stop()
            return
        }
        guard tile !== self.tile else { return }
        self.tile = tile
        guard let layer = playback?.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tile.insertSublayer(layer, at: 0)
        QuarterTurns.place(layer, in: tile.bounds, turns: quarterTurns)
        CATransaction.commit()
    }

    /// Whether this tile is the one previewing, so that recycling it stops the preview.
    func owns(_ tile: TileLayer) -> Bool { self.tile === tile }

    func stop() {
        startTask?.cancel()
        startTask = nil
        if let playback {
            // Off the tile before the player lets go of it, so an emptied layer never shows.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playback.layer.isHidden = true
            playback.layer.removeFromSuperlayer()
            CATransaction.commit()
            playback.close()
        }
        playback = nil
        asset = nil
        tile = nil
        source = nil
        fallbacks = []
        hasStarted = false
        landedAt = nil
        isLive = false
        hasFinished = false
        quarterTurns = 0
    }
}
