import AppKit
import CoreGraphics

/// Deterministic geometry for the selection overlay's magnifier. Kept free of
/// AppKit view state so it can be unit tested.
enum LoupeGeometry {
    /// Magnified grid is `gridSize` × `gridSize` physical pixels. Odd, so one
    /// pixel sits exactly in the centre.
    static let gridSize = 13
    /// Edge of one magnified pixel, in points.
    static let cellSize: CGFloat = 11
    static let padding: CGFloat = 6
    static let captionHeight: CGFloat = 36

    static var gridLength: CGFloat { CGFloat(gridSize) * cellSize }

    static var viewSize: CGSize {
        CGSize(
            width: gridLength + padding * 2,
            height: gridLength + captionHeight + padding * 2
        )
    }

    /// The physical pixel under `localPoint`. `localPoint` is in the overlay's
    /// flipped (top-left origin) point space; the result is clamped into the image.
    static func centerPixel(
        for localPoint: CGPoint,
        viewSize: CGSize,
        imagePixelSize: CGSize
    ) -> CGPoint {
        guard viewSize.width > 0, viewSize.height > 0,
              imagePixelSize.width >= 1, imagePixelSize.height >= 1,
              localPoint.x.isFinite, localPoint.y.isFinite else { return .zero }
        let x = (localPoint.x * imagePixelSize.width / viewSize.width).rounded(.down)
        let y = (localPoint.y * imagePixelSize.height / viewSize.height).rounded(.down)
        return CGPoint(
            x: min(max(0, x), imagePixelSize.width - 1),
            y: min(max(0, y), imagePixelSize.height - 1)
        )
    }

    /// Pixel rect (top-left origin) shown around `center`. May extend past the
    /// image near its edges; the loupe draws the overlap and leaves the rest blank.
    static func sourcePixelRect(centeredOn center: CGPoint, gridSize: Int = LoupeGeometry.gridSize) -> CGRect {
        let half = gridSize / 2
        return CGRect(
            x: center.x - CGFloat(half),
            y: center.y - CGFloat(half),
            width: CGFloat(gridSize),
            height: CGFloat(gridSize)
        )
    }

    /// Where to put the loupe: below-right of the cursor, flipping to the other
    /// side of the cursor near the right/bottom edges, then clamped to `bounds`.
    static func frame(
        near cursor: CGPoint,
        size: CGSize,
        in bounds: CGRect,
        offset: CGFloat = 26
    ) -> CGRect {
        var origin = CGPoint(x: cursor.x + offset, y: cursor.y + offset)
        if origin.x + size.width > bounds.maxX { origin.x = cursor.x - offset - size.width }
        if origin.y + size.height > bounds.maxY { origin.y = cursor.y - offset - size.height }
        origin.x = max(bounds.minX, min(origin.x, bounds.maxX - size.width))
        origin.y = max(bounds.minY, min(origin.y, bounds.maxY - size.height))
        return CGRect(origin: origin, size: size)
    }
}

/// Magnified, nearest-neighbour view of the pixels around the cursor, with a
/// pixel grid and the centre pixel highlighted. Never takes mouse events.
@MainActor
final class CaptureLoupeView: NSView {
    private var image: CGImage?
    private var centerPixel: CGPoint = .zero
    private var captionLines: [String] = []

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    init() {
        super.init(frame: CGRect(origin: .zero, size: LoupeGeometry.viewSize))
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Magnifier")
        setAccessibilityHelp("Shows the pixels around the pointer while selecting an area")
    }

    required init?(coder: NSCoder) { nil }

    /// The loupe is purely visual; clicks and drags go to the selection view below.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(image: CGImage, centerPixel: CGPoint, captionLines: [String]) {
        self.image = image
        self.centerPixel = centerPixel
        self.captionLines = captionLines
        setAccessibilityValue(captionLines.joined(separator: ", "))
        needsDisplay = true
    }

    func releaseImage() {
        image = nil
        isHidden = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let outer = bounds.insetBy(dx: 0.5, dy: 0.5)
        let panel = NSBezierPath(roundedRect: outer, xRadius: 10, yRadius: 10)
        NSColor.windowBackgroundColor.withAlphaComponent(0.96).setFill()
        panel.fill()

        let grid = CGRect(
            x: LoupeGeometry.padding,
            y: LoupeGeometry.padding,
            width: LoupeGeometry.gridLength,
            height: LoupeGeometry.gridLength
        )
        drawPixels(in: grid, context: context)
        drawGridLines(in: grid)
        drawCenterHighlight(in: grid)

        NSColor.separatorColor.setStroke()
        panel.lineWidth = 1
        panel.stroke()
        drawCaption(below: grid)
    }

    private func drawPixels(in grid: CGRect, context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        let clip = NSBezierPath(roundedRect: grid, xRadius: 6, yRadius: 6)
        clip.addClip()
        // Pixels outside the image (cursor at a screen edge) stay this colour.
        NSColor(white: 0.12, alpha: 1).setFill()
        grid.fill()
        guard let image else { return }

        let wanted = LoupeGeometry.sourcePixelRect(centeredOn: centerPixel)
        let imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let visible = wanted.intersection(imageBounds)
        guard !visible.isNull, !visible.isEmpty, let crop = image.cropping(to: visible) else { return }

        let cell = LoupeGeometry.cellSize
        // Destination of the visible pixels inside the grid, in flipped view space.
        let destination = CGRect(
            x: grid.minX + (visible.minX - wanted.minX) * cell,
            y: grid.minY + (visible.minY - wanted.minY) * cell,
            width: visible.width * cell,
            height: visible.height * cell
        )
        context.interpolationQuality = .none
        context.setShouldAntialias(false)
        // The view is flipped, so flip back to draw the (top-left origin) image upright.
        context.translateBy(x: destination.minX, y: destination.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(crop, in: CGRect(origin: .zero, size: destination.size))
    }

    private func drawGridLines(in grid: CGRect) {
        let path = NSBezierPath()
        let cell = LoupeGeometry.cellSize
        for index in 1..<LoupeGeometry.gridSize {
            let offset = CGFloat(index) * cell
            path.move(to: CGPoint(x: grid.minX + offset, y: grid.minY))
            path.line(to: CGPoint(x: grid.minX + offset, y: grid.maxY))
            path.move(to: CGPoint(x: grid.minX, y: grid.minY + offset))
            path.line(to: CGPoint(x: grid.maxX, y: grid.minY + offset))
        }
        path.lineWidth = 0.5
        NSColor(white: 0.5, alpha: 0.38).setStroke()
        path.stroke()
    }

    private func drawCenterHighlight(in grid: CGRect) {
        let cell = LoupeGeometry.cellSize
        let half = CGFloat(LoupeGeometry.gridSize / 2)
        let center = CGRect(
            x: grid.minX + half * cell,
            y: grid.minY + half * cell,
            width: cell,
            height: cell
        )
        let outer = NSBezierPath(rect: center)
        outer.lineWidth = 3
        NSColor.black.withAlphaComponent(0.85).setStroke()
        outer.stroke()
        let inner = NSBezierPath(rect: center)
        inner.lineWidth = 1.5
        NSColor.white.setStroke()
        inner.stroke()
    }

    private func drawCaption(below grid: CGRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.labelColor
        ]
        var y = grid.maxY + 5
        for line in captionLines.prefix(2) {
            let size = line.size(withAttributes: attributes)
            line.draw(at: CGPoint(x: bounds.midX - size.width / 2, y: y), withAttributes: attributes)
            y += size.height + 1
        }
    }
}

/// The frozen desktop, shown behind the selection overlay. A layer holds the
/// image so mouse-driven redraws of the overlay never re-upload it.
@MainActor
final class FrozenScreenView: NSView {
    private var image: CGImage?
    private let pixelScale: CGFloat

    override var wantsUpdateLayer: Bool { true }
    override var isOpaque: Bool { true }

    init(image: CGImage, pixelScale: CGFloat, frame: CGRect) {
        self.image = image
        self.pixelScale = max(1, pixelScale)
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
        setAccessibilityLabel("Frozen screenshot of the display")
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        guard let layer else { return }
        layer.contents = image
        // One layer pixel per image pixel on this display: no resampling blur.
        layer.contentsScale = pixelScale
        layer.contentsGravity = .resize
        layer.magnificationFilter = .nearest
        layer.minificationFilter = .linear
        layer.isOpaque = true
    }

    func releaseImage() {
        image = nil
        layer?.contents = nil
    }
}
