import AppKit
import PhotonCore
import PhotonMedia

/// The strip along the bottom of the viewer while it shows a photo in a stack: every photo in the stack,
/// in capture order, with the one showing outlined and the cover marked. Clicking one shows it. Its
/// thumbnails come from memory, as the grid's do, so it never reads a drive.
@MainActor
final class ViewerStackStrip: NSView {
    private let glass = NSGlassEffectView()
    private let content = NSView()
    private var cells: [Cell] = []
    private let thumbnails: ThumbnailLoader
    private(set) var strip: StackStrip?
    private var current: AssetID?
    /// The first member showing, when there are more than fit.
    private var first = 0

    /// A member was clicked.
    var onSelect: ((AssetID) -> Void)?

    static let height: CGFloat = 60
    private static let cellSize: CGFloat = 44
    private static let spacing: CGFloat = 4
    private static let padding: CGFloat = 10

    init(thumbnails: ThumbnailLoader) {
        self.thumbnails = thumbnails
        super.init(frame: .zero)
        glass.cornerRadius = 16
        glass.contentView = content
        addSubview(glass)
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("photon.viewer.stack")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used.") }

    nonisolated override var isFlipped: Bool { true }

    /// Clicks stay here, so they don't start a drag or a pan of the photo underneath.
    override func mouseDown(with event: NSEvent) {
        let point = content.convert(event.locationInWindow, from: nil)
        guard let cell = cells.first(where: { !$0.isHidden && $0.frame.contains(point) }) else { return }
        onSelect?(cell.asset)
    }

    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}

    /// Sideways scrolling pages through a stack too long to fit.
    override func scrollWheel(with event: NSEvent) {
        guard let strip, strip.members.count > visibleCount else { return }
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? -event.scrollingDeltaX : -event.scrollingDeltaY
        guard abs(delta) >= 1 else { return }
        let step = event.hasPreciseScrollingDeltas ? Int((delta / (Self.cellSize / 2)).rounded()) : (delta > 0 ? 1 : -1)
        guard step != 0 else { return }
        first = min(max(first + step, 0), strip.members.count - visibleCount)
        placeCells()
    }

    /// Shows `strip`, or hides when it's nil or doesn't hold `current`.
    func show(_ strip: StackStrip?, current: AssetID) {
        if strip != self.strip {
            self.strip = strip
            first = 0
            rebuildCells()
        }
        setCurrent(current)
    }

    /// The viewer moved. A photo outside the stack hides the strip until its own stack, if any, arrives.
    func setCurrent(_ asset: AssetID) {
        current = asset
        guard let strip, let index = strip.index(of: asset) else {
            isHidden = true
            return
        }
        isHidden = false
        if index < first || index >= first + visibleCount {
            first = min(max(index - visibleCount / 2, 0), max(strip.members.count - visibleCount, 0))
        }
        let kind = InspectorView.title(strip.kind)
        setAccessibilityLabel("\(kind), \(strip.members.count) items")
        for cell in cells { cell.isCurrent = cell.asset == asset }
        placeCells()
    }

    func hide() {
        strip = nil
        rebuildCells()
        isHidden = true
    }

    /// New thumbnails may have arrived.
    func refresh() {
        guard !isHidden else { return }
        for cell in cells where !cell.isHidden && !cell.hasPicture {
            if let thumbnail = thumbnails.cache.nearest(asset: cell.asset, wanted: .small) {
                cell.setPicture(thumbnail.surface)
            }
        }
    }

    /// Cells showing a thumbnail at their full size, for tests.
    var picturedCells: Int {
        cells.count { !$0.isHidden && $0.hasPicture && $0.pictureSize == CGSize(width: Self.cellSize, height: Self.cellSize) }
    }

    /// Its width for a viewer of `width`, which grows with the stack up to what fits.
    func preferredWidth(in width: CGFloat) -> CGFloat {
        let count = CGFloat(strip?.members.count ?? 0)
        let cells = count * Self.cellSize + max(count - 1, 0) * Self.spacing + 2 * Self.padding
        return min(cells, width - 40)
    }

    // Placed whenever the size changes, rather than in `layout()`, which AppKit needn't call for a
    // frame set by hand.
    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        glass.frame = bounds
        content.frame = glass.bounds
        placeCells()
    }

    private var visibleCount: Int {
        let width = bounds.width - 2 * Self.padding + Self.spacing
        return max(Int(width / (Self.cellSize + Self.spacing)), 1)
    }

    private func rebuildCells() {
        for cell in cells { cell.removeFromSuperview() }
        cells = (strip?.members ?? []).enumerated().map { index, member in
            let cell = Cell(asset: member.asset, quarterTurns: member.quarterTurns, isCover: member.asset == strip?.cover)
            cell.setAccessibilityLabel(
                "\(member.isVideo ? "Video" : "Photo") \(index + 1)\(member.asset == strip?.cover ? ", cover" : "")")
            cell.onPress = { [weak self] in self?.onSelect?(member.asset) }
            content.addSubview(cell)
            return cell
        }
        placeCells()
        if let strip {
            // Off the main thread, and the viewer hears when they land.
            for member in strip.members where thumbnails.cache.nearest(asset: member.asset, wanted: .small) == nil {
                thumbnails.request(
                    ThumbnailRequest(
                        asset: member.asset, instance: member.instance, wanted: .small, priority: .visible,
                        generatesMissing: false))
            }
        }
    }

    private func placeCells() {
        let count = cells.count
        let shown = min(visibleCount, count)
        first = min(max(first, 0), count - shown)
        let width = CGFloat(shown) * Self.cellSize + CGFloat(max(shown - 1, 0)) * Self.spacing
        var x = (bounds.width - width) / 2
        let y = ((bounds.height - Self.cellSize) / 2).rounded()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, cell) in cells.enumerated() {
            let isShown = index >= first && index < first + shown
            cell.isHidden = !isShown
            guard isShown else { continue }
            cell.frame = CGRect(x: x, y: y, width: Self.cellSize, height: Self.cellSize)
            x += Self.cellSize + Self.spacing
        }
        CATransaction.commit()
        refresh()
    }

    /// One thumbnail, square and filled, with the cover's mark in its corner.
    private final class Cell: NSView {
        let asset: AssetID
        private let picture = CALayer()
        private let outline = CALayer()
        private let badge = CALayer()
        private(set) var hasPicture = false
        var pictureSize: CGSize { picture.bounds.size }
        var onPress: (() -> Void)?

        var isCurrent = false {
            didSet {
                outline.isHidden = !isCurrent
                picture.opacity = isCurrent ? 1 : 0.8
            }
        }

        init(asset: AssetID, quarterTurns: Int, isCover: Bool) {
            self.asset = asset
            super.init(frame: .zero)
            wantsLayer = true
            layer?.cornerRadius = 6
            layer?.masksToBounds = true
            picture.contentsGravity = .resizeAspectFill
            picture.masksToBounds = true
            picture.opacity = 0.8
            picture.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(quarterTurns) * .pi / 2))
            picture.actions = ["contents": NSNull()]
            layer?.addSublayer(picture)
            outline.borderWidth = 2.5
            outline.cornerRadius = 6
            outline.isHidden = true
            layer?.addSublayer(outline)
            if isCover {
                let configuration = NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)
                    .applying(.init(paletteColors: [.white, .controlAccentColor]))
                badge.contents = NSImage(systemSymbolName: "star.circle.fill", accessibilityDescription: "Cover")?
                    .withSymbolConfiguration(configuration)
                badge.contentsGravity = .resizeAspect
                layer?.addSublayer(badge)
                toolTip = "Cover"
            }
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Not used.") }

        nonisolated override var isFlipped: Bool { true }

        // Clicks go to the strip, which picks the cell.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func accessibilityPerformPress() -> Bool {
            onPress?()
            return true
        }

        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // Square, so turning it keeps it in place.
            picture.bounds = bounds
            picture.position = CGPoint(x: bounds.midX, y: bounds.midY)
            outline.frame = bounds
            badge.frame = CGRect(x: bounds.maxX - 16, y: bounds.maxY - 16, width: 14, height: 14)
            CATransaction.commit()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            effectiveAppearance.performAsCurrentDrawingAppearance {
                // Until its thumbnail comes, a cell shows as a plain square.
                layer?.backgroundColor = NSColor.tertiaryLabelColor.cgColor
                outline.borderColor = NSColor.controlAccentColor.cgColor
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            viewDidChangeEffectiveAppearance()
        }

        func setPicture(_ surface: IOSurface) {
            picture.contents = surface
            hasPicture = true
        }
    }
}
