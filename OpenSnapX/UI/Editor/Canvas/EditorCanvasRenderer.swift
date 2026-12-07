import AppKit

/// Everything the canvas preview needs for one frame.
struct EditorCanvasRenderState {
    var annotations: [Annotation]
    var draft: Annotation? = nil
    var selectedIDs: Set<UUID> = []
    var hoveredID: UUID? = nil
    var editingTextID: UUID? = nil
    var marquee: CGRect? = nil
    var magnification: CGFloat = 1
    var ocrResults: [OCRResult] = []
    var isOCRSelectionActive = false
    var selectedOCRIDs: Set<UUID> = []
    var ocrSelectionRect: CGRect? = nil
    /// Draw rule-of-thirds guides inside the crop (while it is being adjusted).
    var showsCropGuides = false
}

@MainActor
final class EditorCanvasRenderer {
    private let image: CGImage
    private let effectPreviews: AnnotationEffectPreviewStore
    var onPreviewReady: (() -> Void)? {
        didSet { effectPreviews.onChange = onPreviewReady }
    }

    /// - Parameter displayScale: the capture's `manifest.displayScale`. `image`
    ///   is the untouched capture, so blur/pixelate strength is the points-based
    ///   strength times this scale; the exporter derives the same strength and
    ///   additionally scales it by the non-destructive resize ratio, which the
    ///   canvas applies visually when it stretches `image` to the output size.
    init(image: CGImage, displayScale: Double = 1) {
        self.image = image
        effectPreviews = AnnotationEffectPreviewStore(image: image, displayScale: displayScale)
    }

    /// Draws into the current graphics context, which must be flipped
    /// (top-left origin) with one unit per canvas pixel.
    /// - Parameter includesImage: false when the capture is already on screen
    ///   beneath this context (the editor shows it in its own layer).
    func draw(in bounds: CGRect, visibleRect: CGRect, state: EditorCanvasRenderState, includesImage: Bool = true) {
        if includesImage { drawCanvasImage(image, in: bounds) }
        let visibleAnnotations = state.annotations + (state.draft.map { [$0] } ?? [])
        // Effects sample the untouched capture, so they always sit underneath
        // vector annotations; the crop is an overlay drawn last.
        let effects = visibleAnnotations.filter { AnnotationEffects.supports($0.kind) && $0.frame.cgRect.intersects(visibleRect) }
        effectPreviews.retainRequests(effects.map { ($0.kind, sourceRegion(for: $0, bounds: bounds, visibleRect: visibleRect)) })
        for annotation in effects {
            drawEffect(annotation, in: bounds, visibleRect: visibleRect, magnification: state.magnification)
        }
        for annotation in visibleAnnotations
        where !AnnotationEffects.supports(annotation.kind) && annotation.kind != .crop {
            drawAnnotation(annotation, editingTextID: state.editingTextID)
        }
        if let crop = visibleAnnotations.last(where: { $0.kind == .crop }) {
            drawCropOverlay(crop, in: bounds, showsGuides: state.showsCropGuides, magnification: state.magnification)
        }
        if let hoveredID = state.hoveredID,
           !state.selectedIDs.contains(hoveredID),
           let hovered = visibleAnnotations.first(where: { $0.id == hoveredID }) {
            drawHover(for: hovered, magnification: state.magnification)
        }
        let selected = visibleAnnotations.filter { state.selectedIDs.contains($0.id) }
        if selected.count == 1, let annotation = selected.first {
            drawSelection(for: annotation, magnification: state.magnification)
        } else {
            for annotation in selected {
                drawSelectionOutline(
                    in: AnnotationCanvasGeometry.selectionFrame(
                        for: annotation,
                        overlayPadding: overlayMetric(5, magnification: state.magnification)
                    ),
                    magnification: state.magnification
                )
            }
        }
        if let marquee = state.marquee, marquee.width > 0 || marquee.height > 0 {
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            NSColor.controlAccentColor.setStroke()
            let path = NSBezierPath(rect: marquee)
            path.lineWidth = overlayMetric(1, magnification: state.magnification)
            path.fill()
            path.stroke()
        }
        drawOCR(
            results: state.ocrResults,
            in: bounds,
            isActive: state.isOCRSelectionActive,
            selectedIDs: state.selectedOCRIDs,
            selectionRect: state.ocrSelectionRect
        )
    }

    private func drawAnnotation(_ annotation: Annotation, editingTextID: UUID?) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        guard annotation.kind == .text else {
            AnnotationPainter.draw(annotation, in: context)
            return
        }
        drawText(annotation, isEditing: annotation.id == editingTextID, in: context)
    }

    /// While a text annotation is being edited the inline text view draws the
    /// glyphs; the renderer still draws the pill, outline and shadow beneath
    /// it so effects stay visible as you type.
    private func drawText(_ annotation: Annotation, isEditing: Bool, in context: CGContext) {
        AnnotationPainter.drawPill(for: annotation, in: context)
        let textRect = annotation.frame.cgRect.insetBy(dx: 2, dy: 2)
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        switch annotation.style.textEffect {
        case .outline:
            RichTextBridge.outlineString(for: annotation).draw(with: textRect, options: options)
        case .shadow:
            context.saveGState()
            AnnotationPainter.applyTextShadow(for: annotation, in: context)
            RichTextBridge.attributedString(for: annotation).draw(with: textRect, options: options)
            context.restoreGState()
            return
        case .none, .pill:
            break
        }
        guard !isEditing else { return }
        RichTextBridge.attributedString(for: annotation).draw(with: textRect, options: options)
    }

    private func drawEffect(_ annotation: Annotation, in bounds: CGRect, visibleRect: CGRect, magnification: CGFloat) {
        let frame = annotation.frame.cgRect
        let region = sourceRegion(for: annotation, bounds: bounds, visibleRect: visibleRect)
        if let preview = effectPreviews.preview(kind: annotation.kind, region: region) {
            let destination = CGRect(x: region.minX * bounds.width / CGFloat(image.width),
                                     y: region.minY * bounds.height / CGFloat(image.height),
                                     width: region.width * bounds.width / CGFloat(image.width),
                                     height: region.height * bounds.height / CGFloat(image.height))
            drawCanvasImage(preview, in: bounds, clippedTo: frame, destination: destination)
        } else {
            // Never expose unfiltered pixels while an effect preview is being prepared.
            NSColor.black.setFill()
            NSBezierPath(rect: frame).fill()
        }
        let outline = NSBezierPath(rect: frame)
        NSColor.controlAccentColor.withAlphaComponent(0.85).setStroke()
        let dash = [overlayMetric(6, magnification: magnification), overlayMetric(3, magnification: magnification)]
        outline.lineWidth = overlayMetric(1.5, magnification: magnification)
        outline.setLineDash(dash, count: dash.count, phase: 0)
        outline.stroke()
    }

    /// Dims everything outside the crop and labels its pixel size, so the
    /// non-destructive crop reads as the final image.
    private func drawCropOverlay(_ crop: Annotation, in bounds: CGRect, showsGuides: Bool, magnification: CGFloat) {
        let frame = crop.frame.cgRect.standardized.intersection(bounds)
        guard !frame.isNull, frame.width > 0, frame.height > 0 else { return }
        let dim = NSBezierPath(rect: bounds)
        dim.append(NSBezierPath(rect: frame))
        dim.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.5).setFill()
        dim.fill()

        let border = NSBezierPath(rect: frame)
        border.lineWidth = overlayMetric(1.5, magnification: magnification)
        NSColor.white.withAlphaComponent(0.95).setStroke()
        border.stroke()

        if showsGuides {
            let guides = NSBezierPath()
            for fraction in [1.0 / 3.0, 2.0 / 3.0] {
                let x = frame.minX + frame.width * fraction
                let y = frame.minY + frame.height * fraction
                guides.move(to: CGPoint(x: x, y: frame.minY))
                guides.line(to: CGPoint(x: x, y: frame.maxY))
                guides.move(to: CGPoint(x: frame.minX, y: y))
                guides.line(to: CGPoint(x: frame.maxX, y: y))
            }
            guides.lineWidth = overlayMetric(1, magnification: magnification)
            NSColor.white.withAlphaComponent(0.5).setStroke()
            guides.stroke()
        }

        let label = "\(Int(frame.width.rounded())) × \(Int(frame.height.rounded())) px" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: overlayMetric(11, magnification: magnification), weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let size = label.size(withAttributes: attributes)
        let padding = overlayMetric(6, magnification: magnification)
        var badge = CGRect(
            x: frame.minX + padding,
            y: frame.minY + padding,
            width: size.width + padding * 2,
            height: size.height + padding
        )
        if badge.width > frame.width - padding * 2 || badge.height > frame.height - padding * 2 {
            // Too small to fit inside: sit just above the crop instead.
            badge.origin.y = max(bounds.minY, frame.minY - badge.height - padding / 2)
        }
        let radius = badge.height / 2
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: badge, xRadius: radius, yRadius: radius).fill()
        label.draw(at: CGPoint(x: badge.minX + padding, y: badge.minY + padding / 2), withAttributes: attributes)
    }

    private func drawHover(for annotation: Annotation, magnification: CGFloat) {
        let frame = AnnotationCanvasGeometry.selectionFrame(
            for: annotation,
            overlayPadding: overlayMetric(5, magnification: magnification)
        )
        let path = NSBezierPath(rect: frame)
        path.lineWidth = overlayMetric(1.5, magnification: magnification)
        NSColor.controlAccentColor.withAlphaComponent(0.7).setStroke()
        path.stroke()
    }

    private func drawSelection(for annotation: Annotation, magnification: CGFloat) {
        let handles = AnnotationCanvasGeometry.handles(
            for: annotation,
            selectionPadding: overlayMetric(5, magnification: magnification),
            handleSize: overlayMetric(20, magnification: magnification)
        )
        if annotation.kind == .line || annotation.kind == .arrow {
            for handle in handles {
                drawSelectionHandle(at: CGPoint(x: handle.rect.midX, y: handle.rect.midY), magnification: magnification)
            }
            return
        }
        drawSelectionOutline(
            in: AnnotationCanvasGeometry.selectionFrame(
                for: annotation,
                overlayPadding: overlayMetric(5, magnification: magnification)
            ),
            magnification: magnification
        )
        for handle in handles {
            drawResizeHandle(in: visualResizeHandle(for: handle.rect, magnification: magnification), magnification: magnification)
        }
    }

    private func drawOCR(
        results: [OCRResult],
        in bounds: CGRect,
        isActive: Bool,
        selectedIDs: Set<UUID>,
        selectionRect: CGRect?
    ) {
        guard isActive, !results.isEmpty else { return }
        for result in results {
            let frame = AnnotationCanvasGeometry.ocrFrame(for: result, in: bounds)
            let path = NSBezierPath(roundedRect: frame, xRadius: 3, yRadius: 3)
            if selectedIDs.contains(result.id) {
                NSColor.systemCyan.withAlphaComponent(0.20).setFill()
                path.fill()
            }
            NSColor.systemCyan.withAlphaComponent(0.9).setStroke()
            path.lineWidth = selectedIDs.contains(result.id) ? 2.5 : 1.5
            path.stroke()
        }
        if let selectionRect, selectionRect.width > 1 || selectionRect.height > 1 {
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            NSColor.controlAccentColor.setStroke()
            let marquee = NSBezierPath(rect: selectionRect)
            marquee.lineWidth = 1
            marquee.fill()
            marquee.stroke()
        }
    }

    private func drawCanvasImage(_ canvasImage: CGImage, in bounds: CGRect, clippedTo clipRect: CGRect? = nil, destination: CGRect? = nil) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        if let clipRect { context.clip(to: clipRect) }
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        let rect = destination.map { CGRect(x: $0.minX, y: bounds.height - $0.maxY, width: $0.width, height: $0.height) } ?? bounds
        context.draw(canvasImage, in: rect)
        context.restoreGState()
    }

    private func sourceRegion(for annotation: Annotation, bounds: CGRect, visibleRect: CGRect) -> CGRect {
        let frame = annotation.frame.cgRect.standardized.intersection(visibleRect).intersection(bounds)
        guard !frame.isNull, bounds.width > 0, bounds.height > 0 else { return .null }
        return CGRect(x: frame.minX * CGFloat(image.width) / bounds.width,
                      y: frame.minY * CGFloat(image.height) / bounds.height,
                      width: frame.width * CGFloat(image.width) / bounds.width,
                      height: frame.height * CGFloat(image.height) / bounds.height).integral
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }

    private func drawSelectionHandle(at point: CGPoint, magnification: CGFloat) {
        let size = overlayMetric(12, magnification: magnification)
        let frame = CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size)
        drawHandlePath(NSBezierPath(ovalIn: frame), magnification: magnification)
    }

    private func drawSelectionOutline(in frame: CGRect, magnification: CGFloat) {
        let path = NSBezierPath(rect: frame)
        path.lineJoinStyle = .round
        NSColor.black.withAlphaComponent(0.72).setStroke()
        path.lineWidth = overlayMetric(5, magnification: magnification)
        path.stroke()
        NSColor.white.withAlphaComponent(0.96).setStroke()
        path.lineWidth = overlayMetric(3, magnification: magnification)
        path.stroke()
        NSColor.controlAccentColor.setStroke()
        path.lineWidth = overlayMetric(1.5, magnification: magnification)
        path.stroke()
    }

    private func drawResizeHandle(in frame: CGRect, magnification: CGFloat) {
        let radius = overlayMetric(3, magnification: magnification)
        drawHandlePath(NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius), magnification: magnification)
    }

    private func drawHandlePath(_ path: NSBezierPath, magnification: CGFloat) {
        NSColor.controlAccentColor.setFill()
        path.fill()
        NSColor.black.withAlphaComponent(0.78).setStroke()
        path.lineWidth = overlayMetric(4, magnification: magnification)
        path.stroke()
        NSColor.white.setStroke()
        path.lineWidth = overlayMetric(2, magnification: magnification)
        path.stroke()
    }

    private func visualResizeHandle(for hitArea: CGRect, magnification: CGFloat) -> CGRect {
        let size = overlayMetric(12, magnification: magnification)
        return CGRect(x: hitArea.midX - size / 2, y: hitArea.midY - size / 2, width: size, height: size)
    }

    private func overlayMetric(_ screenPoints: CGFloat, magnification: CGFloat) -> CGFloat {
        screenPoints / max(magnification, 0.01)
    }
}
