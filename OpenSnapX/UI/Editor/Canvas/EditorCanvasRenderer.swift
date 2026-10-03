import AppKit
import CoreImage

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
    private let effectStrength: AnnotationEffects.Strength
    private let effectContext = CIContext(options: [.cacheIntermediates: false])
    private let effectPreviewCache = NSCache<NSString, CGImage>()

    /// - Parameter displayScale: the capture's `manifest.displayScale`. `image`
    ///   is the untouched capture, so blur/pixelate strength is the points-based
    ///   strength times this scale; the exporter derives the same strength and
    ///   additionally scales it by the non-destructive resize ratio, which the
    ///   canvas applies visually when it stretches `image` to the output size.
    init(image: CGImage, displayScale: Double = 1) {
        self.image = image
        effectStrength = AnnotationEffects.strength(displayScale: displayScale)
        // Only blur + pixelate previews are cached (2 entries max). Without a
        // limit, stale full-res previews survive editor resizes.
        effectPreviewCache.countLimit = 2
        effectPreviewCache.totalCostLimit = 64 * 1024 * 1024
    }

    /// Draws into the current graphics context, which must be flipped
    /// (top-left origin) with one unit per canvas pixel.
    func draw(in bounds: CGRect, state: EditorCanvasRenderState) {
        drawCanvasImage(image, in: bounds)
        let visibleAnnotations = state.annotations + (state.draft.map { [$0] } ?? [])
        // Effects sample the untouched capture, so they always sit underneath
        // vector annotations; the crop is an overlay drawn last.
        for annotation in visibleAnnotations where AnnotationEffects.supports(annotation.kind) {
            drawEffect(annotation, in: bounds, magnification: state.magnification)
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

    private func drawEffect(_ annotation: Annotation, in bounds: CGRect, magnification: CGFloat) {
        let frame = annotation.frame.cgRect
        if let preview = effectPreviewImage(kind: annotation.kind) {
            drawCanvasImage(preview, in: bounds, clippedTo: frame)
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

    private func drawCanvasImage(_ canvasImage: CGImage, in bounds: CGRect, clippedTo clipRect: CGRect? = nil) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        if let clipRect { context.clip(to: clipRect) }
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(canvasImage, in: bounds)
        context.restoreGState()
    }

    private func effectPreviewImage(kind: AnnotationKind) -> CGImage? {
        let key = kind.rawValue as NSString
        if let cached = effectPreviewCache.object(forKey: key) { return cached }
        guard let preview = makeEffectPreview(kind: kind) else { return nil }
        effectPreviewCache.setObject(preview, forKey: key, cost: preview.bytesPerRow * preview.height)
        return preview
    }

    private func makeEffectPreview(kind: AnnotationKind) -> CGImage? {
        AnnotationEffects.render(
            kind: kind,
            from: image,
            region: CGRect(x: 0, y: 0, width: image.width, height: image.height),
            strength: effectStrength,
            context: effectContext
        )?.image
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
