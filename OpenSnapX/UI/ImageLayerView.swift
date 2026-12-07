import AppKit
import IOSurface

/// Shows an image as layer contents. The compositor scrolls and zooms it, so
/// nothing is rasterized or re-uploaded when views above it redraw.
/// Never takes mouse events.
@MainActor
final class ImageLayerView: NSView {
    private var image: CGImage?
    private let magnificationFilter: CALayerContentsFilter
    private let isImageOpaque: Bool

    /// Size of the layer contents; nil for the image's own pixels.
    private var contentsSize: PixelSize?
    private var resampleTask: Task<Void, Never>?
    private var lastSizeChange = -TimeInterval.infinity
    private static let zoomPause: TimeInterval = 0.12

    override var wantsUpdateLayer: Bool { true }
    override var isOpaque: Bool { isImageOpaque }

    init(image: CGImage, magnificationFilter: CALayerContentsFilter = .linear, frame: CGRect = .zero) {
        self.image = image
        self.magnificationFilter = magnificationFilter
        isImageOpaque = switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: true
        default: false
        }
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Call when the view's size on screen changes. An image shown smaller than
    /// it is gets resampled to exactly that size: the compositor only blends
    /// neighboring pixels, which softens text and skips detail when zoomed far out.
    func setDisplaySize(_ displaySize: PixelSize) {
        guard let image, isLoaded else { return }
        let size = Self.contentsSize(for: PixelSize(width: image.width, height: image.height), displayedAt: displaySize)
        guard size != contentsSize else { return }
        contentsSize = size
        resampleTask?.cancel()
        let now = ProcessInfo.processInfo.systemUptime
        let isZooming = now - lastSizeChange < Self.zoomPause
        lastSizeChange = now
        guard let size else {
            // Only a copy, so full detail appears with the zoom step that needs it.
            needsDisplay = true
            return
        }
        // Until this is done the compositor scales what is already there.
        let payload = ImagePayload(image: image)
        resampleTask = Task { [weak self] in
            if isZooming { try? await Task.sleep(for: .seconds(Self.zoomPause)) }
            guard !Task.isCancelled else { return }
            let resampled = await Task.detached(priority: .userInitiated) {
                Contents(surface: IOSurface.displaying(payload.image, size: size))
            }.value
            guard !Task.isCancelled, let self, self.image != nil, self.isLoaded, let surface = resampled.surface else { return }
            self.show(surface)
        }
    }

    static func contentsSize(for image: PixelSize, displayedAt display: PixelSize) -> PixelSize? {
        guard display.width > 0, display.height > 0,
              display.width < image.width, display.height < image.height else { return nil }
        return display
    }

    private struct Contents: @unchecked Sendable {
        let surface: IOSurface?
    }

    override func updateLayer() {
        // A pending resample replaces whatever is showing; until then any size will do.
        guard let image, isLoaded, contentsSize == nil || layer?.contents == nil else { return }
        show(IOSurface.displaying(image) ?? image)
    }

    private func show(_ contents: Any) {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = contents
        layer.contentsGravity = .resize
        layer.magnificationFilter = magnificationFilter
        layer.minificationFilter = .linear
        layer.isOpaque = isImageOpaque
        CATransaction.commit()
    }

    /// Whether the pixels are loaded. Off-screen parts of a long capture are not.
    var isLoaded = true {
        didSet {
            guard isLoaded != oldValue else { return }
            if isLoaded {
                needsDisplay = true
            } else {
                resampleTask?.cancel()
                // Forgotten too, so that the next display resamples again.
                contentsSize = nil
                layer?.contents = nil
            }
        }
    }

    /// Captures are tens of megabytes: drop the pixels with the window that showed them.
    func releaseImage() {
        resampleTask?.cancel()
        image = nil
        layer?.contents = nil
    }
}

/// Shows an image of any size. Long scrolling captures exceed what one GPU
/// texture can hold, so they are split into tiles that are only loaded near the
/// visible area. Anything up to a 6K display is a single tile.
@MainActor
final class TiledImageView: NSView {
    static let tileLength = 6_144

    private struct Tile {
        let view: ImageLayerView
        /// Top-left origin, in image pixels.
        let pixels: CGRect
    }

    private let imageSize: CGSize
    private var tiles: [Tile] = []

    override var isFlipped: Bool { true }

    init(image: CGImage, frame: CGRect) {
        imageSize = CGSize(width: image.width, height: image.height)
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
        let pixelRects = Self.tileRects(width: image.width, height: image.height)
        for pixels in pixelRects {
            guard let part = pixelRects.count == 1 ? image : image.cropping(to: pixels) else { continue }
            let view = ImageLayerView(image: part)
            view.isLoaded = pixelRects.count == 1
            tiles.append(Tile(view: view, pixels: pixels))
            addSubview(view)
        }
        layoutTiles(visible: bounds, displaySize: PixelSize(width: image.width, height: image.height))
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func tileRects(width: Int, height: Int) -> [CGRect] {
        stride(from: 0, to: height, by: tileLength).flatMap { y in
            stride(from: 0, to: width, by: tileLength).map { x in
                CGRect(x: x, y: y, width: min(tileLength, width - x), height: min(tileLength, height - y))
            }
        }
    }

    /// - Parameters:
    ///   - visible: the part on screen, in this view's coordinates.
    ///   - displaySize: the whole image's size on screen.
    func layoutTiles(visible: CGRect, displaySize: PixelSize) {
        guard displaySize.width > 0, displaySize.height > 0 else { return }
        let nearby = visible.insetBy(dx: -visible.width / 2, dy: -visible.height / 2)
        // Edges fall on whole screen pixels, so tiles neither overlap nor leave gaps.
        func screenX(_ x: CGFloat) -> CGFloat { (x * CGFloat(displaySize.width) / imageSize.width).rounded() }
        func screenY(_ y: CGFloat) -> CGFloat { (y * CGFloat(displaySize.height) / imageSize.height).rounded() }
        let unitsPerPixelX = bounds.width / CGFloat(displaySize.width)
        let unitsPerPixelY = bounds.height / CGFloat(displaySize.height)
        for tile in tiles {
            let left = screenX(tile.pixels.minX), right = screenX(tile.pixels.maxX)
            let top = screenY(tile.pixels.minY), bottom = screenY(tile.pixels.maxY)
            let frame = CGRect(
                x: left * unitsPerPixelX, y: top * unitsPerPixelY,
                width: (right - left) * unitsPerPixelX, height: (bottom - top) * unitsPerPixelY
            )
            if tile.view.frame != frame { tile.view.frame = frame }
            if tiles.count > 1 { tile.view.isLoaded = frame.intersects(nearby) }
            tile.view.setDisplaySize(PixelSize(width: Int(right - left), height: Int(bottom - top)))
        }
    }

    func releaseImage() {
        tiles.forEach { $0.view.releaseImage() }
    }
}
