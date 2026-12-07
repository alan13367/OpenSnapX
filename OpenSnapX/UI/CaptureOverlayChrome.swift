import AppKit

/// The dimming, outline and handles of the capture overlay, built from plain
/// layers. Moving a selection only changes layer frames, so the compositor does
/// the work and no screen-sized bitmap is ever drawn or stored.
/// Uses bottom-left coordinates, the same as the overlay window's.
@MainActor
final class CaptureSelectionChromeView: NSView {
    enum Content: Equatable {
        /// Dims everything outside the selection; nil dims the whole display.
        case region(CGRect?)
        /// Tints one window; nil when the pointer is over none.
        case window(CGRect?)
    }

    private let root = CALayer()
    private let dimLayers = (0..<4).map { _ in CALayer() }
    private let outline = CALayer()
    private let handles = (0..<8).map { _ in CALayer() }
    private let windowFill = CALayer()
    private let windowBorder = CALayer()
    private var content: Content = .region(nil)

    override init(frame: CGRect) {
        super.init(frame: frame)
        // Assigning the layer before wantsLayer makes this view host its own tree.
        layer = root
        wantsLayer = true
        for layer in dimLayers + [windowFill, windowBorder, outline] + handles { root.addSublayer(layer) }
        outline.borderWidth = 2
        windowFill.cornerRadius = 10
        windowBorder.cornerRadius = 11
        windowBorder.borderWidth = 2
        for handle in handles {
            handle.bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
            handle.cornerRadius = 4
            handle.backgroundColor = .white
        }
        applyColors()
        update(content)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        update(content)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func update(_ content: Content) {
        self.content = content
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        var hole: CGRect?
        var highlighted: CGRect?
        let dimColor: CGColor
        switch content {
        case let .region(selection):
            hole = selection
            dimColor = CGColor(gray: 0, alpha: 0.36)
        case let .window(frame):
            highlighted = frame
            dimColor = CGColor(gray: 0, alpha: 0.16)
        }

        let scale = window?.backingScaleFactor ?? 2
        let dimRects = Self.dimRects(around: hole, in: bounds, scale: scale)
        for (index, layer) in dimLayers.enumerated() {
            layer.backgroundColor = dimColor
            layer.isHidden = index >= dimRects.count
            if index < dimRects.count { layer.frame = dimRects[index] }
        }

        outline.isHidden = hole == nil
        for handle in handles { handle.isHidden = hole == nil }
        if let hole {
            outline.frame = hole.insetBy(dx: -1.5, dy: -1.5)
            for (handle, center) in zip(handles, Self.handleCenters(of: hole)) { handle.position = center }
        }

        windowFill.isHidden = highlighted == nil
        windowBorder.isHidden = highlighted == nil
        if let highlighted {
            windowFill.frame = highlighted
            windowBorder.frame = highlighted.insetBy(dx: -1, dy: -1)
        }
    }

    /// Up to four rects that cover `bounds` except `hole`, without overlapping.
    /// Edges sit on device pixels: shared fractional edges would show as seams.
    /// The outline hides the sub-pixel difference from the real selection.
    static func dimRects(around hole: CGRect?, in bounds: CGRect, scale: CGFloat) -> [CGRect] {
        guard let hole else { return [bounds] }
        func snapped(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let minX = min(max(snapped(hole.minX), bounds.minX), bounds.maxX)
        let maxX = min(max(snapped(hole.maxX), bounds.minX), bounds.maxX)
        let minY = min(max(snapped(hole.minY), bounds.minY), bounds.maxY)
        let maxY = min(max(snapped(hole.maxY), bounds.minY), bounds.maxY)
        guard minX < maxX, minY < maxY else { return [bounds] }
        return [
            CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: minY - bounds.minY),
            CGRect(x: bounds.minX, y: maxY, width: bounds.width, height: bounds.maxY - maxY),
            CGRect(x: bounds.minX, y: minY, width: minX - bounds.minX, height: maxY - minY),
            CGRect(x: maxX, y: minY, width: bounds.maxX - maxX, height: maxY - minY)
        ].filter { !$0.isEmpty }
    }

    private static func handleCenters(of rect: CGRect) -> [CGPoint] {
        [
            CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.midX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.midY), CGPoint(x: rect.maxX, y: rect.midY),
            CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.midX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)
        ]
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            outline.borderColor = NSColor.controlAccentColor.cgColor
            windowFill.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.42).cgColor
            windowBorder.borderColor = NSColor.systemBlue.withAlphaComponent(0.95).cgColor
            CATransaction.commit()
        }
    }
}

/// A one-line hint in a rounded pill. Redraws only when its text changes;
/// moving it is free.
@MainActor
final class CaptureHintView: NSView {
    private static let padding = CGSize(width: 10, height: 5)
    private var text = ""
    private var textSize = CGSize.zero

    override var isFlipped: Bool { true }

    private var attributes: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor]
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ newText: String, centeredAt point: CGPoint) {
        guard CaptureOverlayGeometry.isValidHintPoint(point) else {
            isHidden = true
            return
        }
        if newText != text {
            text = newText
            textSize = newText.size(withAttributes: attributes)
            setAccessibilityValue(newText)
            needsDisplay = true
        }
        let size = CGSize(
            width: ceil(textSize.width) + Self.padding.width * 2,
            height: ceil(textSize.height) + Self.padding.height * 2
        )
        // On whole points, so the text stays sharp without being redrawn.
        frame = CGRect(
            origin: CGPoint(x: (point.x - size.width / 2).rounded(), y: (point.y - size.height / 2).rounded()),
            size: size
        )
        isHidden = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.withAlphaComponent(0.94).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        text.draw(at: CGPoint(x: Self.padding.width, y: Self.padding.height), withAttributes: attributes)
    }
}
