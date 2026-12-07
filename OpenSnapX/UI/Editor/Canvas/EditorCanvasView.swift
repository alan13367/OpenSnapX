import AppKit

/// How an annotation edit should appear in Undo.
struct AnnotationChange: Equatable {
    var actionName: String
    /// Consecutive changes with the same key (slider drags, nudges) collapse
    /// into one undo step.
    var coalescingKey: String? = nil
}

/// Canvas keyboard requests the window-level editor handles.
enum EditorCanvasRequest: Equatable {
    case selectTool(EditorTool)
    /// `[` / `]`: thinner/thicker or smaller/larger.
    case adjustSize(Int)
    /// `1`…`9`: pick a palette color.
    case paletteColor(Int)
    case showShortcuts
    /// Finish inline editing or return to Select while keeping the annotation selected.
    case escape
    /// ⌘C with nothing selected copies the rendered image.
    case copyImage
}

@MainActor
final class EditorCanvasView: NSView, NSTextViewDelegate, EditorTextFormattingTarget, NSMenuItemValidation {
    static let annotationPasteboardType = NSPasteboard.PasteboardType("io.github.alan13367.OpenSnapX.annotations")

    var tool: EditorTool = .select {
        didSet {
            // Assigning a tool is an explicit mode change, even when Select is
            // clicked while already active. End inline editing so the text can
            // receive canvas drag events again.
            if textEditor != nil { commitTextEditing() }
            if tool != .select { setSelection([]) }
            hoveredID = nil
            window?.invalidateCursorRects(for: self)
            setNeedsAnnotationDisplay()
        }
    }
    /// Style for new annotations, in canvas pixels.
    var style = AnnotationStyle()
    /// Style new text starts with, in canvas pixels.
    var textStyle = RichTextStyle()
    /// Canvas pixels per point, used to show and accept sizes in points.
    var styleScale: CGFloat = 1
    /// Locked crop aspect ratio (width / height), or nil for freeform.
    var cropAspect: CGFloat?
    var annotations: [Annotation] {
        didSet {
            let existing = Set(annotations.map(\.id))
            if !selectedIDs.isSubset(of: existing) {
                setSelection(selectedIDs.intersection(existing))
            }
            if let hoveredID, !existing.contains(hoveredID) { self.hoveredID = nil }
            setNeedsAnnotationDisplay()
        }
    }
    var ocrResults: [OCRResult] {
        didSet {
            selectedOCRIDs.removeAll()
            setNeedsAnnotationDisplay()
        }
    }
    var isOCRSelectionActive = false {
        didSet {
            selectedOCRIDs.removeAll()
            ocrSelectionRect = nil
            if isOCRSelectionActive { setSelection([]) }
            setNeedsAnnotationDisplay()
            onOverlayLayoutChanged?()
        }
    }
    var onAnnotationsChanged: (([Annotation], AnnotationChange) -> Void)?
    var onSelectionChanged: (([Annotation]) -> Void)?
    /// Text formatting at the caret (sizes in points), or nil when no text is targeted.
    var onTextFormattingChanged: ((RichTextStyle?) -> Void)?
    /// The selection moved, an interaction started/ended, or editing began/ended.
    var onOverlayLayoutChanged: (() -> Void)?
    var onOCRSelection: (([OCRResult]) -> Void)?
    var onRequest: ((EditorCanvasRequest) -> Void)?

    /// True while the pointer is drawing, moving or resizing.
    private(set) var isInteracting = false
    private(set) var selectedIDs = Set<UUID>()

    private let renderer: EditorCanvasRenderer
    private let imageView: TiledImageView
    private let annotationOverlay = EditorAnnotationOverlayView()
    private var draft: Annotation?
    private var interaction: Interaction = .none
    private var hoveredID: UUID? {
        didSet { if oldValue != hoveredID { setNeedsAnnotationDisplay() } }
    }
    private var marquee: CGRect?
    private var ocrDragStart: CGPoint?
    private var ocrSelectionRect: CGRect?
    private var selectedOCRIDs = Set<UUID>()
    private var copiedStyle: AnnotationStyle?
    private var lastPasteChangeCount = -1
    private var pasteOffsetSteps = 0
    private var textEditor: InlineTextView?
    private var editingTextID: UUID?
    private var textMinimumHeight: CGFloat = 0
    private var textEditingOriginalAnnotation: Annotation?
    private var isEditingNewText = false
    private var textUndoManager: UndoManager?
    /// The current Option-drag created copies (named "Duplicate" in Undo).
    private var optionDragDuplicated = false

    private enum Interaction {
        case none
        case drawing(start: CGPoint)
        case transforming(
            operation: AnnotationDragOperation,
            start: CGPoint,
            originals: [UUID: Annotation],
            didChange: Bool,
            selectOnlyOnClick: UUID?,
            duplicatesOnDrag: Bool
        )
        case marquee(start: CGPoint, base: Set<UUID>)
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(
        image: CGImage,
        canvasSize: CGSize,
        annotations: [Annotation],
        ocrResults: [OCRResult],
        displayScale: Double = 1
    ) {
        renderer = EditorCanvasRenderer(image: image, displayScale: displayScale)
        imageView = TiledImageView(image: image, frame: CGRect(origin: .zero, size: canvasSize))
        self.annotations = annotations
        self.ocrResults = ocrResults
        super.init(frame: CGRect(origin: .zero, size: canvasSize))
        wantsLayer = true
        addSubview(imageView)
        annotationOverlay.drawContent = { [weak self] in self?.drawAnnotationOverlay() }
        addSubview(annotationOverlay)
        updateVisibleRegion()
        renderer.onPreviewReady = { [weak self] in self?.setNeedsAnnotationDisplay() }
        setAccessibilityRole(.image)
        setAccessibilityLabel("Screenshot annotation canvas")
        setAccessibilityHelp("Draw with the selected tool. Press V for Select, A for Arrow, R for Rectangle, T for Text.")
    }

    required init?(coder: NSCoder) { nil }

    // MARK: Public state

    var selectedAnnotations: [Annotation] {
        annotations.filter { selectedIDs.contains($0.id) }
    }

    var isEditingText: Bool { textEditor != nil }

    /// Union of the selection's frames (or the text being edited), in canvas
    /// coordinates; nil when nothing is selected.
    var selectionBounds: CGRect? {
        let selected = selectedAnnotations
        guard !selected.isEmpty else { return nil }
        return selected
            .map { AnnotationCanvasGeometry.selectionFrame(for: $0, overlayPadding: overlayMetric(5)) }
            .reduce(CGRect.null) { $0.union($1) }
    }

    func resize(to canvasSize: CGSize, annotations: [Annotation]) {
        discardTextEditingOverlay()
        draft = nil
        interaction = .none
        isInteracting = false
        copiedStyle = nil
        self.annotations = annotations
        setFrameSize(canvasSize)
        setBoundsSize(canvasSize)
        updateVisibleRegion()
        onSelectionChanged?(selectedAnnotations)
        setNeedsAnnotationDisplay()
    }

    func replaceEdits(annotations: [Annotation], ocrResults: [OCRResult], isOCRSelectionActive: Bool) {
        discardTextEditingOverlay()
        draft = nil
        interaction = .none
        isInteracting = false
        setSelection([])
        self.annotations = annotations
        self.ocrResults = ocrResults
        self.isOCRSelectionActive = isOCRSelectionActive && !ocrResults.isEmpty
    }

    func setSelection(_ ids: Set<UUID>) {
        guard ids != selectedIDs else { return }
        selectedIDs = ids
        setNeedsAnnotationDisplay()
        onSelectionChanged?(selectedAnnotations)
        notifyTextFormatting()
        onOverlayLayoutChanged?()
    }

    // MARK: Drawing

    /// Redraws annotations and selection chrome. The capture underneath lives
    /// in its own layer and is not touched.
    private func setNeedsAnnotationDisplay() {
        let hasContent = !annotations.isEmpty || draft != nil || marquee != nil || isOCRSelectionActive
        // Hidden views own no bitmap, so an unedited capture costs only its image.
        annotationOverlay.isHidden = !hasContent
        if hasContent { annotationOverlay.needsDisplay = true }
    }

    private func drawAnnotationOverlay() {
        let showsCropGuides: Bool
        if case .transforming = interaction, selectedAnnotations.contains(where: { $0.kind == .crop }) {
            showsCropGuides = true
        } else {
            showsCropGuides = draft?.kind == .crop
        }
        renderer.draw(in: bounds, visibleRect: visibleRect, state: EditorCanvasRenderState(
            annotations: annotations,
            draft: draft,
            selectedIDs: selectedIDs,
            hoveredID: isInteracting ? nil : hoveredID,
            editingTextID: editingTextID,
            marquee: marquee,
            magnification: magnification,
            ocrResults: ocrResults,
            isOCRSelectionActive: isOCRSelectionActive,
            selectedOCRIDs: selectedOCRIDs,
            ocrSelectionRect: ocrSelectionRect,
            showsCropGuides: showsCropGuides
        ), includesImage: false)
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        center.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
        if let clipView = superview as? NSClipView {
            clipView.postsBoundsChangedNotifications = true
            clipView.postsFrameChangedNotifications = true
            for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
                center.addObserver(self, selector: #selector(updateVisibleRegion), name: name, object: clipView)
            }
        }
        updateVisibleRegion()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateVisibleRegion()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateVisibleRegion()
    }

    /// Keeps the overlay exactly over the visible part of the canvas, so its
    /// bitmap is bounded by the window instead of growing with the zoom level.
    @objc private func updateVisibleRegion() {
        // Unclipped or detached views report a visible rect far beyond their bounds.
        guard superview != nil else { return }
        let currentMagnification = magnification
        let pixelsPerUnit = currentMagnification * (window?.backingScaleFactor ?? 2)
        let visible = visibleRect.intersection(bounds)
        // On whole screen pixels like the image below, so the overlay's bitmap
        // is never stretched by a fraction of a pixel.
        let region = Self.snapped(visible.isEmpty ? bounds : visible, pixelsPerUnit: pixelsPerUnit)
        let isResized = annotationOverlay.frame != region
        if isResized {
            annotationOverlay.frame = region
            // Overlay coordinates are canvas coordinates.
            annotationOverlay.bounds = region
        }
        if isResized || currentMagnification != displayedMagnification {
            displayedMagnification = currentMagnification
            setNeedsAnnotationDisplay()
        }
        // A whole number of screen pixels, so contents of that size map one to
        // one. Moves the far edges by at most half a screen pixel.
        let displaySize = PixelSize(
            width: max(1, Int((bounds.width * pixelsPerUnit).rounded())),
            height: max(1, Int((bounds.height * pixelsPerUnit).rounded()))
        )
        let frame = CGRect(
            x: 0, y: 0,
            width: CGFloat(displaySize.width) / pixelsPerUnit,
            height: CGFloat(displaySize.height) / pixelsPerUnit
        )
        if imageView.frame != frame { imageView.frame = frame }
        imageView.layoutTiles(visible: region, displaySize: displaySize)
    }

    private static func snapped(_ rect: CGRect, pixelsPerUnit: CGFloat) -> CGRect {
        func snap(_ value: CGFloat) -> CGFloat { (value * pixelsPerUnit).rounded() / pixelsPerUnit }
        let origin = CGPoint(x: snap(rect.minX), y: snap(rect.minY))
        return CGRect(
            origin: origin,
            size: CGSize(width: snap(rect.maxX) - origin.x, height: snap(rect.maxY) - origin.y)
        )
    }

    /// Detaches the capture from the compositor. Called when the editor closes.
    func releaseContent() {
        imageView.releaseImage()
        imageView.removeFromSuperview()
        annotationOverlay.drawContent = nil
        annotationOverlay.releaseSurfaces()
        annotationOverlay.removeFromSuperview()
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = AnnotationCanvasGeometry.clamped(convert(event.locationInWindow, from: nil), to: bounds)
        if isOCRSelectionActive {
            ocrDragStart = point
            ocrSelectionRect = CGRect(origin: point, size: .zero)
            selectedOCRIDs = Set(AnnotationCanvasGeometry.ocrResult(
                at: point,
                in: ocrResults,
                bounds: bounds
            ).map { [$0.id] } ?? [])
            setNeedsAnnotationDisplay()
            return
        }

        if textEditor != nil { commitTextEditing() }
        hoveredID = nil
        let flags = event.modifierFlags
        let tolerance = overlayMetric(5)

        if event.clickCount >= 2, tool == .select || tool == .text,
           let textAnnotation = AnnotationCanvasGeometry.annotation(at: point, in: annotations, tolerance: tolerance),
           textAnnotation.kind == .text {
            setSelection([textAnnotation.id])
            beginTextEditing(annotationID: textAnnotation.id, selectAll: false)
            return
        }

        // Handles of a single selection work with any tool, so a shape can be
        // adjusted right after it is drawn without switching to Select.
        if selectedIDs.count == 1,
           let selected = selectedAnnotations.first,
           let operation = AnnotationCanvasGeometry.dragOperation(
               for: selected,
               at: point,
               selectionPadding: overlayMetric(5),
               handleSize: overlayMetric(20)
           ),
           operation != .move || (tool == .select && !flags.contains(.shift) && !flags.contains(.option)) {
            beginTransform(operation, at: point, ids: [selected.id], selectOnlyOnClick: nil, duplicatesOnDrag: false)
            return
        }

        if tool == .select {
            guard let hit = AnnotationCanvasGeometry.annotation(
                at: point,
                in: annotations,
                tolerance: tolerance,
                selectedIDs: selectedIDs
            ) else {
                let base = flags.contains(.shift) ? selectedIDs : []
                if !flags.contains(.shift) { setSelection([]) }
                interaction = .marquee(start: point, base: base)
                marquee = CGRect(origin: point, size: .zero)
                return
            }
            var selectOnlyOnClick: UUID?
            if flags.contains(.shift) {
                if selectedIDs.contains(hit.id) {
                    setSelection(selectedIDs.subtracting([hit.id]))
                    return
                }
                setSelection(selectedIDs.union([hit.id]))
            } else if !selectedIDs.contains(hit.id) {
                setSelection([hit.id])
            } else if selectedIDs.count > 1 {
                // Clicking (not dragging) one member of a group selects just it.
                selectOnlyOnClick = hit.id
            }
            beginTransform(
                .move,
                at: point,
                ids: selectedIDs,
                selectOnlyOnClick: selectOnlyOnClick,
                duplicatesOnDrag: flags.contains(.option)
            )
            return
        }

        if tool == .text,
           let textAnnotation = AnnotationCanvasGeometry.annotation(at: point, in: annotations, tolerance: tolerance),
           textAnnotation.kind == .text {
            setSelection([textAnnotation.id])
            beginTextEditing(annotationID: textAnnotation.id, selectAll: false)
            return
        }

        guard let kind = tool.annotationKind else { return }
        setSelection([])
        var newDraft = Annotation(
            kind: kind,
            frame: CanvasRect(CGRect(origin: point, size: .zero)),
            points: [CanvasPoint(point)],
            style: style
        )
        switch kind {
        case .counter: newDraft.counter = AnnotationArrangement.nextCounterNumber(in: annotations)
        case .text: newDraft.text = ""
        default: break
        }
        draft = newDraft
        interaction = .drawing(start: point)
        beginInteraction()
        setNeedsAnnotationDisplay()
    }

    override func mouseDragged(with event: NSEvent) {
        let point = AnnotationCanvasGeometry.clamped(convert(event.locationInWindow, from: nil), to: bounds)
        if isOCRSelectionActive, let start = ocrDragStart {
            let selection = AnnotationCanvasGeometry.rect(from: start, to: point)
            ocrSelectionRect = selection
            selectedOCRIDs = Set(ocrResults.filter { AnnotationCanvasGeometry.ocrFrame(for: $0, in: bounds).intersects(selection) }.map(\.id))
            setNeedsAnnotationDisplay()
            return
        }
        let flags = event.modifierFlags
        switch interaction {
        case .none:
            return
        case let .drawing(start):
            guard var draft else { return }
            updateDraft(&draft, from: start, to: point, flags: flags)
            self.draft = draft
        case let .transforming(operation, start, originals, _, selectOnlyOnClick, duplicatesOnDrag):
            var originals = originals
            if duplicatesOnDrag {
                originals = duplicateForOptionDrag(originals)
            }
            applyTransform(operation, from: start, to: point, originals: originals, flags: flags)
            interaction = .transforming(
                operation: operation,
                start: start,
                originals: originals,
                didChange: true,
                selectOnlyOnClick: selectOnlyOnClick,
                duplicatesOnDrag: false
            )
            if !isInteracting { beginInteraction() }
        case let .marquee(start, base):
            let rect = AnnotationCanvasGeometry.rect(from: start, to: point)
            marquee = rect
            let touched = AnnotationCanvasGeometry.annotations(intersecting: rect, in: annotations).map(\.id)
            // Update the highlight live; listeners hear about it on mouse-up.
            selectedIDs = base.union(touched)
        }
        setNeedsAnnotationDisplay()
    }

    override func mouseUp(with event: NSEvent) {
        if isOCRSelectionActive {
            if let start = ocrDragStart {
                let point = AnnotationCanvasGeometry.clamped(convert(event.locationInWindow, from: nil), to: bounds)
                if hypot(point.x - start.x, point.y - start.y) < 3,
                   let result = AnnotationCanvasGeometry.ocrResult(at: point, in: ocrResults, bounds: bounds) {
                    selectedOCRIDs = [result.id]
                }
                let selected = ocrResults.filter { selectedOCRIDs.contains($0.id) }
                onOCRSelection?(selected)
            }
            ocrDragStart = nil
            ocrSelectionRect = nil
            setNeedsAnnotationDisplay()
            return
        }

        let finished = interaction
        interaction = .none
        switch finished {
        case .none:
            break
        case .drawing:
            finishDraft()
        case let .transforming(operation, _, _, didChange, selectOnlyOnClick, _):
            if didChange {
                let name = optionDragDuplicated ? "Duplicate" : (operation == .move ? "Move" : "Resize")
                onAnnotationsChanged?(annotations, AnnotationChange(actionName: name))
                onSelectionChanged?(selectedAnnotations)
            } else if let selectOnlyOnClick {
                setSelection([selectOnlyOnClick])
            }
        case .marquee:
            marquee = nil
            let ids = selectedIDs
            selectedIDs = []
            setSelection(ids)
        }
        optionDragDuplicated = false
        endInteraction()
        setNeedsAnnotationDisplay()
    }

    private func beginInteraction() {
        isInteracting = true
        onOverlayLayoutChanged?()
    }

    private func endInteraction() {
        guard isInteracting else { return }
        isInteracting = false
        onOverlayLayoutChanged?()
    }

    private func beginTransform(
        _ operation: AnnotationDragOperation,
        at point: CGPoint,
        ids: Set<UUID>,
        selectOnlyOnClick: UUID?,
        duplicatesOnDrag: Bool
    ) {
        let originals = Dictionary(uniqueKeysWithValues: annotations.filter { ids.contains($0.id) }.map { ($0.id, $0) })
        interaction = .transforming(
            operation: operation,
            start: point,
            originals: originals,
            didChange: false,
            selectOnlyOnClick: selectOnlyOnClick,
            duplicatesOnDrag: duplicatesOnDrag
        )
        setNeedsAnnotationDisplay()
    }

    /// Option-drag: leave the originals where they are and move fresh copies.
    private func duplicateForOptionDrag(_ originals: [UUID: Annotation]) -> [UUID: Annotation] {
        var copies: [UUID: Annotation] = [:]
        for annotation in annotations where originals[annotation.id] != nil {
            var copy = originals[annotation.id] ?? annotation
            copy.id = UUID()
            copies[copy.id] = copy
            annotations.append(copy)
        }
        selectedIDs = Set(copies.keys)
        optionDragDuplicated = true
        onSelectionChanged?(selectedAnnotations)
        return copies
    }

    private func updateDraft(_ draft: inout Annotation, from start: CGPoint, to point: CGPoint, flags: NSEvent.ModifierFlags) {
        let shift = flags.contains(.shift)
        switch draft.kind {
        case .pen, .highlighter:
            if shift {
                // Shift draws a straight stroke from where the drag began.
                draft.points = [CanvasPoint(start), CanvasPoint(AnnotationCanvasGeometry.snapped45(point, from: start))]
            } else {
                draft.points.append(CanvasPoint(point))
            }
            draft.frame = CanvasRect(AnnotationCanvasGeometry.frame(containing: draft.points, fallback: draft.frame.cgRect))
        case .arrow, .line:
            let end = shift ? AnnotationCanvasGeometry.snapped45(point, from: start) : point
            draft.points = [CanvasPoint(start), CanvasPoint(end)]
            draft.frame = CanvasRect(AnnotationCanvasGeometry.rect(from: start, to: end))
        default:
            let aspect = draft.kind == .crop ? cropAspect : nil
            var rect = AnnotationCanvasGeometry.constrainedRect(
                from: start,
                to: point,
                square: shift || draft.kind == .counter,
                fromCenter: flags.contains(.option),
                aspect: aspect
            )
            if draft.kind == .crop {
                // A ratio-locked crop shrinks toward where the drag began
                // instead of being cut by the canvas edge.
                rect = aspect != nil || shift
                    ? AnnotationCanvasGeometry.scaledToFit(rect, about: start, in: bounds)
                    : rect.intersection(bounds)
            }
            if rect.isNull { rect = CGRect(origin: start, size: .zero) }
            draft.frame = CanvasRect(rect)
            draft.points = [CanvasPoint(start), CanvasPoint(point)]
        }
    }

    private func applyTransform(
        _ operation: AnnotationDragOperation,
        from start: CGPoint,
        to point: CGPoint,
        originals: [UUID: Annotation],
        flags: NSEvent.ModifierFlags
    ) {
        let shift = flags.contains(.shift)
        var delta = CGPoint(x: point.x - start.x, y: point.y - start.y)
        switch operation {
        case .move:
            if shift { delta = AnnotationCanvasGeometry.axisLocked(delta) }
            for index in annotations.indices {
                guard let original = originals[annotations[index].id] else { continue }
                var moved = AnnotationCanvasGeometry.translated(original, by: delta)
                if moved.kind == .crop { moved = clampedCrop(moved, keepingSize: true) }
                annotations[index] = moved
            }
        case .startPoint, .endPoint:
            guard let (id, original) = originals.first,
                  let index = annotations.firstIndex(where: { $0.id == id }) else { return }
            var points = original.points
            guard !points.isEmpty else { return }
            let isStart = operation == .startPoint
            let moving = isStart ? points.startIndex : points.index(before: points.endIndex)
            let anchor = (isStart ? points.last : points.first)?.cgPoint ?? point
            points[moving] = CanvasPoint(shift ? AnnotationCanvasGeometry.snapped45(point, from: anchor) : point)
            annotations[index].points = points
            annotations[index].frame = CanvasRect(AnnotationCanvasGeometry.frame(containing: points, fallback: original.frame.cgRect))
        default:
            guard let (id, original) = originals.first,
                  let index = annotations.firstIndex(where: { $0.id == id }) else { return }
            annotations[index] = resized(original, operation: operation, delta: delta, keepAspect: shift)
        }
    }

    private func resized(_ original: Annotation, operation: AnnotationDragOperation, delta: CGPoint, keepAspect: Bool) -> Annotation {
        let originalFrame = AnnotationCanvasGeometry.geometryFrame(for: original)
        let isCorner = [.resizeTopLeft, .resizeTopRight, .resizeBottomLeft, .resizeBottomRight].contains(operation)
        var result = original
        switch original.kind {
        case .text:
            if isCorner {
                // Corners scale the text; sides rewrap it.
                let frame = AnnotationCanvasGeometry.aspectResizedFrame(originalFrame, for: operation, by: delta)
                result = AnnotationCanvasGeometry.scaledText(original, from: originalFrame, to: frame)
                result.frame = CanvasRect(fittedTextFrame(for: result))
            } else {
                let frame = AnnotationCanvasGeometry.resizedFrame(originalFrame, for: operation, by: delta, minimumSize: overlayMetric(24))
                result.frame = CanvasRect(frame)
                result.textSizing = .fixedWidth
                result.frame = CanvasRect(fittedTextFrame(for: result))
            }
            return result
        case .counter:
            let frame = AnnotationCanvasGeometry.aspectResizedFrame(originalFrame, for: operation, by: delta, aspect: 1)
            result.frame = CanvasRect(frame)
            result.style.fontSize = AnnotationCanvasGeometry.resizedFontSize(original.style.fontSize, from: originalFrame, to: frame)
            return result
        case .crop:
            if cropAspect != nil || (keepAspect && isCorner) {
                let frame = AnnotationCanvasGeometry.aspectResizedFrame(originalFrame, for: operation, by: delta, aspect: cropAspect)
                let anchor = AnnotationCanvasGeometry.resizeAnchor(for: operation, in: originalFrame)
                result.frame = CanvasRect(AnnotationCanvasGeometry.scaledToFit(frame, about: anchor, in: bounds))
                return result
            }
            result.frame = CanvasRect(AnnotationCanvasGeometry.resizedFrame(originalFrame, for: operation, by: delta))
            return clampedCrop(result, keepingSize: false)
        default:
            let frame = keepAspect && isCorner
                ? AnnotationCanvasGeometry.aspectResizedFrame(originalFrame, for: operation, by: delta)
                : AnnotationCanvasGeometry.resizedFrame(originalFrame, for: operation, by: delta)
            result.frame = CanvasRect(frame)
            result.points = AnnotationCanvasGeometry.resizedPoints(original.points, from: originalFrame, to: frame)
            return result
        }
    }

    private func clampedCrop(_ crop: Annotation, keepingSize: Bool) -> Annotation {
        var result = crop
        var frame = crop.frame.cgRect.standardized
        if keepingSize {
            frame.origin.x = min(max(bounds.minX, frame.minX), max(bounds.minX, bounds.maxX - frame.width))
            frame.origin.y = min(max(bounds.minY, frame.minY), max(bounds.minY, bounds.maxY - frame.height))
        } else {
            frame = frame.intersection(bounds)
        }
        if !frame.isNull { result.frame = CanvasRect(frame) }
        return result
    }

    private func finishDraft() {
        guard var draft else { return }
        self.draft = nil
        let frame = draft.frame.cgRect
        let isClick = max(frame.width, frame.height) < overlayMetric(4)
        switch draft.kind {
        case .text:
            commitNewText(draft, isClick: isClick)
            return
        case .counter:
            if isClick {
                draft.frame = CanvasRect(AnnotationCanvasGeometry.defaultCounterFrame(centeredAt: frame.origin, annotation: draft))
            }
            draft.frame = CanvasRect(AnnotationCanvasGeometry.counterFrameEnsuringTextFits(draft))
        case .pen, .highlighter:
            break
        default:
            // A click without a drag does not leave a stray tiny shape behind.
            guard !isClick else { return }
        }
        if draft.kind == .crop {
            annotations.removeAll { $0.kind == .crop }
        }
        annotations.append(draft)
        setSelection([draft.id])
        onAnnotationsChanged?(annotations, AnnotationChange(actionName: "Add \(Self.displayName(for: draft.kind))"))
    }

    private func commitNewText(_ draft: Annotation, isClick: Bool) {
        var text = draft
        let lineHeight = CGFloat(textStyle.fontSize) * 1.3 + 4
        var frame = draft.frame.cgRect
        if isClick {
            // Click-to-type grows with the text instead of wrapping.
            text.textSizing = .autoWidth
            frame = CGRect(x: frame.minX, y: frame.minY, width: max(overlayMetric(12), 8), height: lineHeight)
        } else {
            text.textSizing = .fixedWidth
            frame.size.width = max(overlayMetric(40), frame.width)
            frame.size.height = max(lineHeight, frame.height)
        }
        frame.size.width = min(frame.width, max(8, bounds.maxX - frame.minX))
        frame.size.height = min(frame.height, max(8, bounds.maxY - frame.minY))
        text.frame = CanvasRect(frame)
        text.richText = RichTextDocument(string: "", runs: [])
        text.style.fontSize = textStyle.fontSize
        text.style.strokeColor = textStyle.foregroundColor
        annotations.append(text)
        setSelection([text.id])
        beginTextEditing(annotationID: text.id, selectAll: false, isNew: true)
    }

    static func displayName(for kind: AnnotationKind) -> String {
        switch kind {
        case .arrow: "Arrow"
        case .line: "Line"
        case .rectangle: "Rectangle"
        case .ellipse: "Ellipse"
        case .text: "Text"
        case .pen: "Drawing"
        case .highlighter: "Highlight"
        case .counter: "Step Number"
        case .blur: "Blur"
        case .pixelate: "Pixelate"
        case .redact: "Redaction"
        case .crop: "Crop"
        }
    }

    // MARK: Context menu

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !isOCRSelectionActive else { return nil }
        if textEditor != nil { commitTextEditing() }
        let point = AnnotationCanvasGeometry.clamped(convert(event.locationInWindow, from: nil), to: bounds)
        if let hit = AnnotationCanvasGeometry.annotation(
            at: point,
            in: annotations,
            tolerance: overlayMetric(5),
            selectedIDs: selectedIDs
        ), !selectedIDs.contains(hit.id) {
            setSelection([hit.id])
        }
        let menu = NSMenu(title: "Annotation")
        let hasSelection = !selectedIDs.isEmpty
        if hasSelection {
            if selectedIDs.count == 1, selectedAnnotations.first?.kind == .text {
                menu.addItem(menuItem("Edit Text", action: #selector(editSelectedText(_:))))
                menu.addItem(.separator())
            }
            menu.addItem(menuItem("Cut", action: #selector(cut(_:))))
            menu.addItem(menuItem("Copy", action: #selector(copy(_:))))
        }
        menu.addItem(menuItem("Paste", action: #selector(paste(_:))))
        if hasSelection {
            menu.addItem(menuItem("Duplicate", action: #selector(duplicate(_:))))
            menu.addItem(menuItem("Delete", action: #selector(delete(_:))))
            menu.addItem(.separator())
            menu.addItem(menuItem("Copy Style", action: #selector(copyStyle(_:))))
            menu.addItem(menuItem("Paste Style", action: #selector(pasteStyle(_:))))
            menu.addItem(.separator())
            menu.addItem(menuItem("Bring to Front", action: #selector(bringToFront(_:))))
            menu.addItem(menuItem("Bring Forward", action: #selector(bringForward(_:))))
            menu.addItem(menuItem("Send Backward", action: #selector(sendBackward(_:))))
            menu.addItem(menuItem("Send to Back", action: #selector(sendToBack(_:))))
            if selectedAnnotations.contains(where: { $0.kind == .counter }) {
                menu.addItem(.separator())
                menu.addItem(menuItem("Renumber Steps", action: #selector(renumberSteps(_:))))
            }
        } else {
            menu.addItem(menuItem("Select All", action: #selector(selectAll(_:))))
        }
        return menu
    }

    private func menuItem(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let hasSelection = !selectedIDs.isEmpty
        switch menuItem.action {
        case #selector(cut(_:)), #selector(delete(_:)), #selector(duplicate(_:)), #selector(copyStyle(_:)),
             #selector(bringToFront(_:)), #selector(bringForward(_:)), #selector(sendBackward(_:)), #selector(sendToBack(_:)):
            return hasSelection && !isEditingText
        case #selector(paste(_:)):
            return NSPasteboard.general.availableType(from: [Self.annotationPasteboardType]) != nil
        case #selector(pasteStyle(_:)):
            return hasSelection && copiedStyle != nil
        case #selector(selectAll(_:)):
            return !annotations.isEmpty
        case #selector(renumberSteps(_:)):
            return annotations.contains { $0.kind == .counter }
        default:
            return true
        }
    }

    // MARK: Edit commands

    @objc func copy(_ sender: Any?) {
        let selected = selectedAnnotations
        guard !selected.isEmpty else {
            onRequest?(.copyImage)
            return
        }
        guard let data = try? JSONEncoder().encode(selected) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setData(data, forType: Self.annotationPasteboardType)
        lastPasteChangeCount = pasteboard.changeCount
        pasteOffsetSteps = 0
    }

    @objc func cut(_ sender: Any?) {
        guard !selectedIDs.isEmpty else { return }
        copy(sender)
        removeSelection(actionName: "Cut")
    }

    @objc func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        guard let data = pasteboard.data(forType: Self.annotationPasteboardType),
              let copied = try? JSONDecoder().decode([Annotation].self, from: data),
              !copied.isEmpty else { return }
        if pasteboard.changeCount != lastPasteChangeCount {
            lastPasteChangeCount = pasteboard.changeCount
            pasteOffsetSteps = 0
        }
        pasteOffsetSteps += 1
        let offset = overlayMetric(12) * CGFloat(pasteOffsetSteps)
        insertCopies(of: copied, offset: offset, actionName: "Paste")
    }

    @objc func duplicate(_ sender: Any?) {
        let selected = selectedAnnotations
        guard !selected.isEmpty else { return }
        insertCopies(of: selected, offset: overlayMetric(12), actionName: "Duplicate")
    }

    @objc func delete(_ sender: Any?) {
        removeSelection(actionName: "Delete")
    }

    override func selectAll(_ sender: Any?) {
        guard !annotations.isEmpty else { return }
        if tool != .select { onRequest?(.selectTool(.select)) }
        setSelection(Set(annotations.map(\.id)))
    }

    @objc func copyStyle(_ sender: Any?) {
        guard let first = selectedAnnotations.first else { return }
        var copied = first.style
        if first.kind == .text {
            copied.strokeColor = AnnotationPainter.primaryTextColor(of: first)
        }
        copiedStyle = copied
    }

    @objc func pasteStyle(_ sender: Any?) {
        guard let copiedStyle else { return }
        applyStyleEdit(.paste(copiedStyle))
    }

    @objc func bringToFront(_ sender: Any?) { arrange(.front, actionName: "Bring to Front") }
    @objc func bringForward(_ sender: Any?) { arrange(.forward, actionName: "Bring Forward") }
    @objc func sendBackward(_ sender: Any?) { arrange(.backward, actionName: "Send Backward") }
    @objc func sendToBack(_ sender: Any?) { arrange(.back, actionName: "Send to Back") }

    @objc func renumberSteps(_ sender: Any?) {
        let renumbered = AnnotationArrangement.renumberedCounters(annotations).map { annotation in
            guard annotation.kind == .counter else { return annotation }
            var fitted = annotation
            fitted.frame = CanvasRect(AnnotationCanvasGeometry.counterFrameEnsuringTextFits(annotation))
            return fitted
        }
        guard renumbered != annotations else { return }
        annotations = renumbered
        onAnnotationsChanged?(annotations, AnnotationChange(actionName: "Renumber Steps"))
        onSelectionChanged?(selectedAnnotations)
    }

    @objc private func editSelectedText(_ sender: Any?) {
        guard selectedIDs.count == 1, let text = selectedAnnotations.first, text.kind == .text else { return }
        beginTextEditing(annotationID: text.id, selectAll: false)
    }

    func arrange(_ move: AnnotationArrangement.LayerMove, actionName: String) {
        let arranged = AnnotationArrangement.move(selectedIDs, move, in: annotations)
        guard arranged != annotations else { return }
        annotations = arranged
        onAnnotationsChanged?(annotations, AnnotationChange(actionName: actionName))
    }

    private func insertCopies(of source: [Annotation], offset: CGFloat, actionName: String) {
        if textEditor != nil { commitTextEditing() }
        var copies: [Annotation] = []
        for annotation in source {
            var copy = AnnotationCanvasGeometry.translatedClamped(annotation, by: CGPoint(x: offset, y: offset), in: bounds)
            copy.id = UUID()
            copies.append(copy)
        }
        if copies.contains(where: { $0.kind == .crop }) {
            // Only one crop can exist; the pasted one replaces it.
            annotations.removeAll { $0.kind == .crop }
            copies = copies.filter { $0.kind != .crop } + copies.filter { $0.kind == .crop }.suffix(1)
        }
        if tool != .select { onRequest?(.selectTool(.select)) }
        annotations.append(contentsOf: copies)
        setSelection(Set(copies.map(\.id)))
        onAnnotationsChanged?(annotations, AnnotationChange(actionName: actionName))
    }

    private func removeSelection(actionName: String) {
        guard !selectedIDs.isEmpty else { return }
        let ids = selectedIDs
        annotations.removeAll { ids.contains($0.id) }
        setSelection([])
        onAnnotationsChanged?(annotations, AnnotationChange(actionName: actionName))
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let characters = event.charactersIgnoringModifiers ?? ""
        switch event.keyCode {
        case 51, 117:
            removeSelection(actionName: "Delete")
            return
        case 123, 124, 125, 126:
            if !selectedIDs.isEmpty, !flags.contains(.command) {
                nudgeSelection(keyCode: event.keyCode, large: flags.contains(.shift))
                return
            }
        case 53:
            handleEscape()
            return
        case 36, 76:
            if selectedIDs.count == 1, let text = selectedAnnotations.first, text.kind == .text {
                beginTextEditing(annotationID: text.id, selectAll: false)
                return
            }
        default:
            break
        }

        if flags.contains(.command) {
            if flags.contains(.option), characters == "c" { copyStyle(nil); return }
            if flags.contains(.option), characters == "v" { pasteStyle(nil); return }
            if characters == "]" { flags.contains(.option) ? bringToFront(nil) : bringForward(nil); return }
            if characters == "[" { flags.contains(.option) ? sendToBack(nil) : sendBackward(nil); return }
            super.keyDown(with: event)
            return
        }
        guard flags.subtracting([.shift, .numericPad, .function, .capsLock]).isEmpty,
              let request = Self.request(forKey: characters, shift: flags.contains(.shift)) else {
            super.keyDown(with: event)
            return
        }
        onRequest?(request)
    }

    private func handleEscape() {
        let wasEditingText = textEditor != nil
        if wasEditingText { commitTextEditing() }
        if tool != .select || wasEditingText || selectedIDs.isEmpty {
            onRequest?(.escape)
        } else {
            setSelection([])
        }
    }

    /// Single-key shortcuts (no ⌘/⌥/⌃).
    static func request(forKey characters: String, shift: Bool) -> EditorCanvasRequest? {
        if characters == "?" || (shift && characters == "/") { return .showShortcuts }
        if characters == "[" { return .adjustSize(-1) }
        if characters == "]" { return .adjustSize(1) }
        if let digit = Int(characters), (1...9).contains(digit) { return .paletteColor(digit - 1) }
        if !shift, let tool = EditorTool.allCases.first(where: { $0.shortcutKey == characters.lowercased() }) {
            return .selectTool(tool)
        }
        return nil
    }

    private func nudgeSelection(keyCode: UInt16, large: Bool) {
        let amount: CGFloat = large ? 10 : 1
        let delta: CGPoint
        switch keyCode {
        case 123: delta = CGPoint(x: -amount, y: 0)
        case 124: delta = CGPoint(x: amount, y: 0)
        case 125: delta = CGPoint(x: 0, y: amount)
        default: delta = CGPoint(x: 0, y: -amount)
        }
        for index in annotations.indices where selectedIDs.contains(annotations[index].id) {
            var moved = AnnotationCanvasGeometry.translated(annotations[index], by: delta)
            if moved.kind == .crop { moved = clampedCrop(moved, keepingSize: true) }
            annotations[index] = moved
        }
        onAnnotationsChanged?(annotations, AnnotationChange(actionName: "Move", coalescingKey: "nudge"))
        onOverlayLayoutChanged?()
    }

    // MARK: Style

    /// Applies a style edit to every selected annotation it fits. Returns
    /// whether anything changed. While text is being edited, color goes to
    /// the selected characters; other edits update the annotation and are
    /// recorded for Undo when editing ends.
    @discardableResult
    func applyStyleEdit(_ edit: AnnotationStyleEdit, coalescingKey: String? = nil) -> Bool {
        if textEditor != nil, case let .color(color) = edit {
            setTextForegroundColor(color.nsColor)
            return true
        }
        var changed = false
        for index in annotations.indices where selectedIDs.contains(annotations[index].id) {
            var annotation = annotations[index]
            guard edit.apply(to: &annotation) else { continue }
            switch edit {
            case .counterSize:
                annotation.frame = CanvasRect(AnnotationCanvasGeometry.defaultCounterFrame(
                    centeredAt: CGPoint(x: annotation.frame.cgRect.midX, y: annotation.frame.cgRect.midY),
                    annotation: annotation
                ))
            case .counterNumber, .paste:
                if annotation.kind == .counter {
                    annotation.frame = CanvasRect(AnnotationCanvasGeometry.counterFrameEnsuringTextFits(annotation))
                }
            default:
                break
            }
            annotations[index] = annotation
            changed = true
        }
        guard changed else { return false }
        if let editingTextID, selectedIDs.contains(editingTextID) {
            // Recorded together with the typing when editing ends.
            setNeedsAnnotationDisplay()
        } else {
            onAnnotationsChanged?(annotations, AnnotationChange(actionName: edit.actionName, coalescingKey: coalescingKey))
        }
        onSelectionChanged?(selectedAnnotations)
        onOverlayLayoutChanged?()
        return true
    }

    /// Locks (or frees) the crop aspect and fits the current crop to it.
    func setCropAspect(_ aspect: CGFloat?) {
        cropAspect = aspect
        guard let aspect,
              let index = annotations.lastIndex(where: { $0.kind == .crop }) else { return }
        let fitted = AnnotationCanvasGeometry.fitted(aspect: aspect, in: annotations[index].frame.cgRect.standardized)
        guard fitted != annotations[index].frame.cgRect else { return }
        annotations[index].frame = CanvasRect(fitted)
        onAnnotationsChanged?(annotations, AnnotationChange(actionName: "Change Crop"))
        onOverlayLayoutChanged?()
    }

    var hasCrop: Bool { annotations.contains { $0.kind == .crop } }

    func removeCrop() {
        guard hasCrop else { return }
        annotations.removeAll { $0.kind == .crop }
        onAnnotationsChanged?(annotations, AnnotationChange(actionName: "Remove Crop"))
    }

    // MARK: Text editing

    /// Ends text editing for clicks on the canvas area outside the text box.
    /// Clicks on the style bar or toolbar keep editing alive so formatting
    /// can be applied to the text being typed.
    func commitTextEditingIfClickIsOutside(_ event: NSEvent) {
        guard let editor = textEditor,
              event.window === window,
              let content = window?.contentView,
              let scrollView = enclosingScrollView else { return }
        let location = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        guard let hit = content.hitTest(location),
              hit.isDescendant(of: scrollView),
              !hit.isDescendant(of: editor) else { return }
        commitTextEditing()
    }

    func commitTextEditing() {
        guard let editingTextID,
              let index = annotations.firstIndex(where: { $0.id == editingTextID }) else {
            discardTextEditingOverlay()
            return
        }
        syncTextAnnotation(resizeToFit: true)
        let original = textEditingOriginalAnnotation
        let wasNew = isEditingNewText
        let isEmpty = annotations[index].text?.isEmpty != false

        discardTextEditingOverlay()
        if isEmpty {
            annotations.remove(at: index)
            setSelection([])
            if !wasNew { onAnnotationsChanged?(annotations, AnnotationChange(actionName: "Delete Text")) }
        } else {
            if wasNew || original != annotations[index] {
                onAnnotationsChanged?(annotations, AnnotationChange(actionName: wasNew ? "Add Text" : "Edit Text"))
            }
            setSelection([editingTextID])
            onSelectionChanged?(selectedAnnotations)
        }
        if window?.firstResponder is NSTextView { window?.makeFirstResponder(self) }
        notifyTextFormatting()
        onOverlayLayoutChanged?()
        setNeedsAnnotationDisplay()
    }

    private func beginTextEditing(annotationID: UUID, selectAll: Bool, isNew: Bool = false) {
        if editingTextID == annotationID, let textEditor {
            window?.makeFirstResponder(textEditor)
            if selectAll { textEditor.selectAll(nil) }
            return
        }
        if textEditor != nil { commitTextEditing() }
        guard let annotation = annotations.first(where: { $0.id == annotationID }),
              annotation.kind == .text else { return }

        let editor = InlineTextView(frame: annotation.frame.cgRect)
        editor.drawsBackground = false
        editor.isRichText = true
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.usesFindBar = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isVerticallyResizable = true
        editor.textContainerInset = CGSize(width: 2, height: 2)
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.heightTracksTextView = false
        if annotation.textSizing == .autoWidth {
            // Grows with the text up to the canvas edge, then wraps there —
            // the same width `fittedTextFrame` stores, so layout survives commit.
            let available = autoWidthLimit(forOriginX: annotation.frame.x)
            editor.isHorizontallyResizable = true
            editor.textContainer?.widthTracksTextView = false
            editor.textContainer?.containerSize = CGSize(width: available - editor.textContainerInset.width * 2, height: .greatestFiniteMagnitude)
            editor.minSize = CGSize(width: 8, height: annotation.frame.height)
            editor.maxSize = CGSize(width: available, height: .greatestFiniteMagnitude)
        } else {
            editor.isHorizontallyResizable = false
            editor.textContainer?.widthTracksTextView = true
            editor.minSize = CGSize(width: annotation.frame.width, height: annotation.frame.height)
            editor.maxSize = CGSize(width: annotation.frame.width, height: .greatestFiniteMagnitude)
        }
        let attributedText = RichTextBridge.attributedString(for: annotation)
        editor.textStorage?.setAttributedString(attributedText)
        if attributedText.length == 0 {
            editor.typingAttributes = RichTextBridge.attributes(for: isNew ? textStyle : RichTextBridge.defaultStyle(for: annotation))
        }
        editor.insertionPointColor = AnnotationPainter.primaryTextColor(of: annotation).nsColor
        editor.delegate = self
        editor.onEscape = { [weak self] in self?.handleEscape() }
        editor.setAccessibilityLabel("Text annotation editor")

        textUndoManager = UndoManager()
        textEditor = editor
        editingTextID = annotationID
        textMinimumHeight = isNew ? annotation.frame.height : 8
        textEditingOriginalAnnotation = annotation
        isEditingNewText = isNew
        setSelection([annotationID])
        addSubview(editor)
        window?.makeFirstResponder(editor)
        if selectAll {
            editor.selectAll(nil)
        } else {
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        }
        resizeTextEditorToFit()
        notifyTextFormatting()
        onOverlayLayoutChanged?()
        setNeedsAnnotationDisplay()
    }

    /// After a style-bar control is used mid-typing, put the caret back.
    func refocusTextEditor() {
        guard let textEditor, window?.firstResponder !== textEditor else { return }
        window?.makeFirstResponder(textEditor)
    }

    private func discardTextEditingOverlay() {
        textEditor?.delegate = nil
        textEditor?.removeFromSuperview()
        textEditor = nil
        editingTextID = nil
        textMinimumHeight = 0
        textEditingOriginalAnnotation = nil
        isEditingNewText = false
        textUndoManager = nil
    }

    /// Typing gets its own undo stack, so ⌘Z while editing undoes keystrokes
    /// and nothing from a finished editing session lingers in the window's stack.
    func undoManager(for view: NSTextView) -> UndoManager? {
        textUndoManager
    }

    func textDidChange(_ notification: Notification) {
        syncTextAnnotation(resizeToFit: true)
        notifyTextFormatting()
        onOverlayLayoutChanged?()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        notifyTextFormatting()
    }

    private func syncTextAnnotation(resizeToFit: Bool) {
        guard let editor = textEditor,
              let editingTextID,
              let index = annotations.firstIndex(where: { $0.id == editingTextID }) else { return }
        if resizeToFit { resizeTextEditorToFit() }
        let fallback = RichTextBridge.defaultStyle(for: annotations[index])
        let document = RichTextBridge.document(from: editor.attributedString(), fallback: fallback)
        annotations[index].text = document.string
        annotations[index].richText = document
        annotations[index].frame = CanvasRect(editor.frame)
        if let first = document.runs.first?.style {
            editor.insertionPointColor = first.foregroundColor.nsColor
        }
        setNeedsAnnotationDisplay()
    }

    private func resizeTextEditorToFit() {
        guard let editor = textEditor,
              let layoutManager = editor.layoutManager,
              let textContainer = editor.textContainer else { return }
        var frame = editor.frame
        if editor.isHorizontallyResizable {
            let limit = autoWidthLimit(forOriginX: frame.minX)
            let inset = editor.textContainerInset.width * 2
            // Measure at the canvas limit so typing can grow the box and wrap.
            textContainer.containerSize = CGSize(width: limit - inset, height: .greatestFiniteMagnitude)
            layoutManager.ensureLayout(for: textContainer)
            let measured = layoutManager.usedRect(for: textContainer)
            // Leave room for the caret at the end of the line.
            frame.size.width = min(max(8, ceil(measured.width + inset + 2)), limit)
            // Align glyphs inside the actual box, not the wider measurement container.
            textContainer.containerSize = CGSize(width: frame.width - inset, height: .greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let typingHeight = ((editor.typingAttributes[.font] as? NSFont).map { layoutManager.defaultLineHeight(for: $0) } ?? 0)
        let usedHeight = ceil(max(used.height, typingHeight) + editor.textContainerInset.height * 2)
        frame.size.height = min(
            max(textMinimumHeight, usedHeight, 8),
            max(8, bounds.maxY - frame.minY)
        )
        editor.frame = frame
    }

    /// The frame a text annotation needs for its content: auto-width text
    /// shrinks or grows to its longest line; fixed-width text keeps its width.
    func fittedTextFrame(for annotation: Annotation) -> CGRect {
        let attributed = RichTextBridge.attributedString(for: annotation)
        var frame = annotation.frame.cgRect
        let autoWidth = annotation.textSizing == .autoWidth
        let limit = autoWidthLimit(forOriginX: frame.minX)
        // Auto-width text wraps at the canvas edge, exactly like the editor,
        // and is measured at that width so the height includes every line.
        let layoutWidth = autoWidth ? max(1, limit - 4) : max(1, frame.width - 4)
        let measured = attributed.boundingRect(
            with: CGSize(width: layoutWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        if autoWidth {
            frame.size.width = min(max(8, ceil(measured.width + 6)), limit)
        }
        frame.size.height = min(max(8, ceil(measured.height + 4)), max(8, bounds.maxY - frame.minY))
        return frame
    }

    /// Widest an auto-width text box starting at `x` may grow before wrapping.
    private func autoWidthLimit(forOriginX x: Double) -> CGFloat {
        max(8, bounds.maxX - CGFloat(x))
    }

    private func notifyTextFormatting() {
        onTextFormattingChanged?(currentTextFormatting)
    }

    /// Formatting at the caret, or of the first selected text, with the size
    /// in points; nil when no text is targeted. Always read live, so it is
    /// correct after Undo replaces the annotations.
    var currentTextFormatting: RichTextStyle? {
        guard var style = currentTextStyle() else { return nil }
        style.fontSize = style.fontSize / Double(max(styleScale, 0.01))
        return style
    }

    /// Formatting at the caret (canvas pixels), or of the first selected text.
    private func currentTextStyle() -> RichTextStyle? {
        if let editor = textEditor {
            let fallback: RichTextStyle
            if let editingTextID,
               let annotation = annotations.first(where: { $0.id == editingTextID }) {
                fallback = RichTextBridge.defaultStyle(for: annotation)
            } else {
                fallback = RichTextStyle()
            }
            let storage = editor.textStorage ?? NSTextStorage()
            var location = editor.selectedRange().location
            if storage.length > 0 { location = min(location, storage.length - 1) }
            guard storage.length > 0 else {
                return RichTextBridge.style(from: editor.typingAttributes, fallback: fallback)
            }
            return RichTextBridge.style(
                from: storage.attributes(at: location, effectiveRange: nil),
                fallback: fallback
            )
        }
        guard let annotation = selectedAnnotations.first(where: { $0.kind == .text }) else { return nil }
        return annotation.richText?.runs.first?.style ?? RichTextBridge.defaultStyle(for: annotation)
    }

    // MARK: EditorTextFormattingTarget (sizes in points)

    func setTextFontFamily(_ family: String) {
        mutateSelectedTextStyle(actionName: "Change Font") { $0.fontFamily = family }
    }

    func setTextFontSize(_ size: CGFloat) {
        let pixels = Double(min(max(1, size), 512) * max(styleScale, 0.01))
        mutateSelectedTextStyle(actionName: "Change Font Size") { $0.fontSize = pixels }
    }

    func toggleTextBold() {
        let value = !(currentTextStyle()?.isBold ?? false)
        mutateSelectedTextStyle(actionName: "Bold") { $0.isBold = value }
    }

    func toggleTextItalic() {
        let value = !(currentTextStyle()?.isItalic ?? false)
        mutateSelectedTextStyle(actionName: "Italic") { $0.isItalic = value }
    }

    func toggleTextUnderline() {
        let value = !(currentTextStyle()?.isUnderlined ?? false)
        mutateSelectedTextStyle(actionName: "Underline") { $0.isUnderlined = value }
    }

    func toggleTextStrikethrough() {
        let value = !(currentTextStyle()?.isStruckThrough ?? false)
        mutateSelectedTextStyle(actionName: "Strikethrough") { $0.isStruckThrough = value }
    }

    func setTextForegroundColor(_ color: NSColor) {
        mutateSelectedTextStyle(actionName: "Change Color") { $0.foregroundColor = RGBAColor(color) }
    }

    func setTextBackgroundColor(_ color: NSColor?) {
        mutateSelectedTextStyle(actionName: "Change Highlight") { $0.backgroundColor = color.map(RGBAColor.init) }
    }

    func setTextAlignment(_ alignment: RichTextAlignment) {
        mutateSelectedTextStyle(actionName: "Change Alignment", usesParagraphRange: true) { $0.alignment = alignment }
    }

    private func mutateSelectedTextStyle(
        actionName: String,
        usesParagraphRange: Bool = false,
        _ mutation: (inout RichTextStyle) -> Void
    ) {
        guard let editor = textEditor else {
            mutateSelectedTextAnnotations(actionName: actionName, mutation)
            return
        }
        guard let editingTextID,
              let annotation = annotations.first(where: { $0.id == editingTextID }) else { return }
        let fallback = RichTextBridge.defaultStyle(for: annotation)
        let selectedRange = editor.selectedRange()
        let formattingRange = usesParagraphRange
            ? (editor.string as NSString).paragraphRange(for: selectedRange)
            : selectedRange

        if formattingRange.length == 0 {
            var style = RichTextBridge.style(from: editor.typingAttributes, fallback: currentTextStyle() ?? fallback)
            mutation(&style)
            editor.typingAttributes = RichTextBridge.attributes(for: style)
        } else {
            let storage = editor.textStorage ?? NSTextStorage()
            var replacements: [(NSRange, [NSAttributedString.Key: Any])] = []
            storage.enumerateAttributes(in: formattingRange, options: []) { values, range, _ in
                var style = RichTextBridge.style(from: values, fallback: fallback)
                mutation(&style)
                replacements.append((range, RichTextBridge.attributes(for: style)))
            }
            storage.beginEditing()
            for (range, attributes) in replacements {
                storage.setAttributes(attributes, range: range)
            }
            storage.endEditing()
            editor.setSelectedRange(selectedRange)
        }
        syncTextAnnotation(resizeToFit: true)
        notifyTextFormatting()
        onOverlayLayoutChanged?()
    }

    /// Restyles every run of every selected text annotation (not editing).
    private func mutateSelectedTextAnnotations(actionName: String, _ mutation: (inout RichTextStyle) -> Void) {
        var changed = false
        for index in annotations.indices where selectedIDs.contains(annotations[index].id) && annotations[index].kind == .text {
            var annotation = annotations[index]
            let fallback = RichTextBridge.defaultStyle(for: annotation)
            let attributed = RichTextBridge.attributedString(for: annotation)
            let fullRange = NSRange(location: 0, length: attributed.length)
            guard fullRange.length > 0 else { continue }

            var replacements: [(NSRange, [NSAttributedString.Key: Any])] = []
            attributed.enumerateAttributes(in: fullRange, options: []) { values, range, _ in
                var style = RichTextBridge.style(from: values, fallback: fallback)
                mutation(&style)
                replacements.append((range, RichTextBridge.attributes(for: style)))
            }
            attributed.beginEditing()
            for (range, attributes) in replacements {
                attributed.setAttributes(attributes, range: range)
            }
            attributed.endEditing()

            let document = RichTextBridge.document(from: attributed, fallback: fallback)
            annotation.text = document.string
            annotation.richText = document
            if let first = document.runs.first?.style {
                annotation.style.fontSize = first.fontSize
                annotation.style.strokeColor = first.foregroundColor
            }
            annotation.frame = CanvasRect(fittedTextFrame(for: annotation))
            guard annotation != annotations[index] else { continue }
            annotations[index] = annotation
            changed = true
        }
        guard changed else { return }
        onAnnotationsChanged?(annotations, AnnotationChange(actionName: actionName))
        onSelectionChanged?(selectedAnnotations)
        notifyTextFormatting()
        onOverlayLayoutChanged?()
    }

    // MARK: Cursor and hover

    private var magnification: CGFloat { enclosingScrollView?.magnification ?? 1 }

    private func overlayMetric(_ screenPoints: CGFloat) -> CGFloat {
        screenPoints / max(magnification, 0.01)
    }

    private var displayedMagnification: CGFloat = 1
    private var hoverTrackingArea: NSTrackingArea?
    private var currentCursor = NSCursor.arrow

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard !isInteracting else { return }
        let point = AnnotationCanvasGeometry.clamped(convert(event.locationInWindow, from: nil), to: bounds)
        if tool == .select, !isOCRSelectionActive, textEditor == nil {
            hoveredID = AnnotationCanvasGeometry.annotation(
                at: point,
                in: annotations,
                tolerance: overlayMetric(5),
                selectedIDs: selectedIDs
            )?.id
        } else {
            hoveredID = nil
        }
        setCursor(for: point)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hoveredID = nil
        NSCursor.arrow.set()
        currentCursor = .arrow
    }

    private func setCursor(for point: CGPoint) {
        let cursor = cursorForPoint(point)
        guard cursor != currentCursor else { return }
        cursor.set()
        currentCursor = cursor
    }

    private func cursorForPoint(_ point: CGPoint) -> NSCursor {
        if isOCRSelectionActive { return .iBeam }
        if selectedIDs.count == 1,
           let annotation = selectedAnnotations.first,
           let handle = AnnotationCanvasGeometry.handles(
               for: annotation,
               selectionPadding: overlayMetric(5),
               handleSize: overlayMetric(20)
           ).first(where: { $0.rect.contains(point) }) {
            switch handle.operation {
            case .startPoint, .endPoint: return .pointingHand
            case .resizeTopLeft, .resizeBottomRight: return cachedMainDiagonalCursor
            case .resizeTopRight, .resizeBottomLeft: return cachedAntiDiagonalCursor
            case .resizeTop, .resizeBottom: return .resizeUpDown
            case .resizeLeft, .resizeRight: return .resizeLeftRight
            case .move: return .openHand
            }
        }
        switch tool {
        case .select:
            return hoveredID == nil ? .arrow : .openHand
        case .text:
            return .iBeam
        default:
            return .crosshair
        }
    }

    private lazy var cachedMainDiagonalCursor = Self.makeDiagonalResizeCursor(mainDiagonal: true)
    private lazy var cachedAntiDiagonalCursor = Self.makeDiagonalResizeCursor(mainDiagonal: false)

    private static func makeDiagonalResizeCursor(mainDiagonal: Bool) -> NSCursor {
        let image = NSImage(size: CGSize(width: 22, height: 22), flipped: false) { _ in
            NSColor.labelColor.setStroke()
            let path = NSBezierPath()
            let start = mainDiagonal ? CGPoint(x: 5, y: 17) : CGPoint(x: 5, y: 5)
            let end = mainDiagonal ? CGPoint(x: 17, y: 5) : CGPoint(x: 17, y: 17)
            path.move(to: start)
            path.line(to: end)
            path.move(to: CGPoint(x: start.x, y: start.y + (mainDiagonal ? -5 : 5)))
            path.line(to: start)
            path.line(to: CGPoint(x: start.x + 5, y: start.y))
            path.move(to: CGPoint(x: end.x - 5, y: end.y))
            path.line(to: end)
            path.line(to: CGPoint(x: end.x, y: end.y + (mainDiagonal ? 5 : -5)))
            path.lineWidth = 1.6
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: CGPoint(x: 11, y: 11))
    }
}

@MainActor
private final class InlineTextView: NSTextView {
    var onEscape: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscape?()
        } else {
            super.keyDown(with: event)
        }
    }
}
