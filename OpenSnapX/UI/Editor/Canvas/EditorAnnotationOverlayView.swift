import AppKit
import IOSurface

/// Transparent bitmap above the capture that holds annotations, selection
/// handles and OCR highlights. Never takes mouse events.
///
/// Draws into its own pair of surfaces instead of using `draw(_:)`: Core
/// Animation moves a large view that redraws often onto the GPU, and the
/// shader caches that loads stay in memory for the rest of the app's life.
@MainActor
final class EditorAnnotationOverlayView: NSView {
    /// Draws into the current graphics context, in this view's coordinates.
    var drawContent: (() -> Void)?

    /// The one on screen is last; the window server may still be reading it.
    private var surfaces: [IOSurface] = []
    private var surfaceColorSpace: CGColorSpace?

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var isHidden: Bool {
        didSet { if isHidden { releaseSurfaces() } }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func updateLayer() {
        guard let layer, let drawContent else { return }
        let backing = convertToBacking(bounds).size
        let width = Int(backing.width.magnitude.rounded())
        let height = Int(backing.height.magnitude.rounded())
        guard width > 0, height > 0, let surface = nextSurface(width: width, height: height),
              let colorSpace = surfaceColorSpace else { return }

        surface.redraw(colorSpace: colorSpace) { context in
            // View coordinates: top-left origin, one unit per canvas pixel.
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: CGFloat(width) / bounds.width, y: -CGFloat(height) / bounds.height)
            context.translateBy(x: -bounds.minX, y: -bounds.minY)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            effectiveAppearance.performAsCurrentDrawingAppearance(drawContent)
            NSGraphicsContext.restoreGraphicsState()
        }
        layer.contentsGravity = .resize
        layer.contents = surface
        surfaces.removeAll { $0 === surface }
        surfaces.append(surface)
    }

    func releaseSurfaces() {
        surfaces.removeAll()
        layer?.contents = nil
    }

    private func nextSurface(width: Int, height: Int) -> IOSurface? {
        let colorSpace = window?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        if colorSpace != surfaceColorSpace || surfaces.contains(where: { $0.width != width || $0.height != height }) {
            surfaces.removeAll()
            surfaceColorSpace = colorSpace
        }
        if let idle = surfaces.dropLast().first(where: { !$0.isInUse }) { return idle }
        // Three at most: on screen, queued, and being drawn.
        if surfaces.count >= 3 { return surfaces.first }
        return IOSurface.canvas(width: width, height: height, colorSpace: colorSpace)
    }
}
