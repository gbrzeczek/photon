import AppKit
import PhotonCore
import PhotonVideo
import QuartzCore

/// A Live Photo's motion in the viewer. The still shows as a photo, with zoom. Its motion plays once with
/// sound when the viewer settles on it, and again from the Live badge or the L key, in a layer over the
/// picture that's there only while it plays. Zooming in or moving on stops it.
///
/// Reads go through the volume's scheduler, like a video's. Offline, nothing plays, and the badge says so.
@MainActor
final class ViewerLivePhoto {
    private let engines: VideoEngines
    private let lookup: ViewerVideo.SourceLookup
    private weak var below: CALayer?
    let badge = NSButton()
    /// The badge's glass, at the photo's top leading corner, as Photos places it.
    let badgeGlass = NSGlassEffectView()

    private(set) var asset: AssetID?
    private var instance: FileInstanceID?
    private(set) var playback: (any VideoPlayback)?
    private var startTask: Task<Void, Never>?
    private var fallbacks: [any VideoEngine] = []
    private var source: VideoSource?
    private var startedAt: Double?
    private var frame: CGRect = .zero
    private var quarterTurns = 0
    /// Follows the viewer's video mute.
    var isMuted: () -> Bool = { false }
    var onChange: (() -> Void)?

    init(engines: VideoEngines, lookup: @escaping ViewerVideo.SourceLookup, in view: NSView, above picture: CALayer) {
        self.engines = engines
        self.lookup = lookup
        below = picture
        badge.isBordered = false
        badge.bezelStyle = .regularSquare
        badge.contentTintColor = .labelColor
        badge.title = "LIVE"
        badge.image = NSImage(systemSymbolName: "livephoto", accessibilityDescription: nil)
        badge.imagePosition = .imageLeading
        badge.imageHugsTitle = true
        badge.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        badge.refusesFirstResponder = true
        badge.toolTip = "Play the Live Photo (L)"
        badge.setAccessibilityLabel("Play Live Photo")
        badge.setAccessibilityIdentifier("photon.viewer.live")
        badge.target = self
        badge.action = #selector(badgeClicked)
        badgeGlass.contentView = badge
        badgeGlass.isHidden = true
        view.addSubview(badgeGlass)
    }

    var isPlaying: Bool { playback != nil || startTask != nil }

    /// The viewer settled on a Live Photo's still. Shows the badge, and plays if asked.
    func show(asset: AssetID, still: FileInstanceID, autoplay: Bool) {
        if self.asset != asset { stop() }
        self.asset = asset
        instance = still
        badgeGlass.isHidden = false
        if autoplay { play() }
    }

    /// The viewer left the Live Photo.
    func stop() {
        stopPlaying()
        asset = nil
        instance = nil
        badgeGlass.isHidden = true
    }

    @objc private func badgeClicked() { play() }

    /// Plays the motion from the start, with sound.
    func play() {
        guard let asset, let instance else { return }
        stopPlaying()
        let lookup = lookup
        startTask = Task { [weak self] in
            let source = await lookup(instance)
            guard !Task.isCancelled, let self, self.asset == asset else { return }
            self.startTask = nil
            guard let source else {
                self.badge.toolTip = "The Live Photo's movie is offline"
                return
            }
            let candidates = self.engines.candidates(for: source.fileExtension)
            guard let engine = candidates.first else { return }
            self.badge.toolTip = "Play the Live Photo (L)"
            self.source = source
            self.fallbacks = Array(candidates.dropFirst())
            self.attach(engine.makePlayback(for: source))
        }
    }

    /// Ends the motion, leaving the still, the badge and what it is.
    func stopPlaying() {
        startTask?.cancel()
        startTask = nil
        if let playback {
            playback.onChange = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playback.layer.removeFromSuperlayer()
            CATransaction.commit()
            playback.close()
        }
        playback = nil
        source = nil
        fallbacks = []
        startedAt = nil
        badge.state = .off
        onChange?()
    }

    /// Where the picture is, turned as it shows.
    func place(frame: CGRect, quarterTurns: Int) {
        self.frame = frame
        self.quarterTurns = quarterTurns
        if let parent = badgeGlass.superview { layoutBadge(in: parent.bounds) }
        guard let layer = playback?.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        QuarterTurns.place(layer, in: frame, turns: quarterTurns)
        CATransaction.commit()
    }

    /// On the photo's top leading corner, kept inside the viewer when the photo is wider than it.
    func layoutBadge(in bounds: CGRect) {
        badge.sizeToFit()
        let size = CGSize(width: badge.frame.width + 20, height: 26)
        badgeGlass.cornerRadius = size.height / 2
        let photo = frame.isEmpty ? bounds : frame.intersection(bounds)
        badgeGlass.frame = CGRect(
            origin: CGPoint(x: max(photo.minX, bounds.minX) + 12, y: max(photo.minY, bounds.minY) + 12), size: size)
    }

    private func attach(_ playback: any VideoPlayback) {
        self.playback = playback
        playback.isMuted = isMuted()
        playback.loops = false
        let layer = playback.layer
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = true
        layer.opacity = 1
        QuarterTurns.place(layer, in: frame, turns: quarterTurns)
        if let below, let parent = below.superlayer { parent.insertSublayer(layer, above: below) }
        CATransaction.commit()
        badge.state = .on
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
                playback.layer.removeFromSuperlayer()
                playback.close()
                self.playback = nil
                attach(next.makePlayback(for: source))
                return
            }
            stopPlaying()
        case .unavailable:
            stopPlaying()
        case .ready:
            if startedAt == nil {
                startedAt = -1
                playback.seek(to: 0, exact: true) { [weak self] finished in
                    guard finished, let self, let playback = self.playback else { return }
                    self.startedAt = playback.currentTime
                    playback.play(rate: 1)
                }
                return
            }
            guard let startedAt, startedAt >= 0 else { return }
            // Shown once a frame past the start is ready, so the still never flashes black.
            if playback.layer.isHidden, playback.isShowingFrame, playback.rate != 0, playback.currentTime != startedAt {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                playback.layer.isHidden = false
                CATransaction.commit()
            } else if !playback.layer.isHidden, playback.rate == 0 {
                finish()
            }
        }
    }

    /// The motion reached its end, and fades back to the still underneath.
    private func finish() {
        guard let playback else { return }
        playback.onChange = nil
        self.playback = nil
        source = nil
        startedAt = nil
        badge.state = .off
        let layer = playback.layer
        CATransaction.begin()
        CATransaction.setCompletionBlock {
            MainActor.assumeIsolated {
                layer.removeFromSuperlayer()
                playback.close()
            }
        }
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = 0.3
            layer.add(fade, forKey: "fade")
        }
        layer.opacity = 0
        CATransaction.commit()
        onChange?()
    }
}
