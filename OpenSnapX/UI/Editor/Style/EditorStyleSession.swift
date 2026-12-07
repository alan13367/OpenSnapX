import AppKit

/// Where remembered annotation styles live (`SettingsStore` in the app).
@MainActor
protocol EditorStylePreferenceStore: AnyObject {
    var editorToolStyles: EditorToolStyles { get set }
}

extension SettingsStore: EditorStylePreferenceStore {}

/// Owns the editor's style state: the per-tool styles new annotations start
/// with, the floating style bar, and routing of style edits to the canvas.
/// Selection edits are also remembered for the next annotation of that kind.
@MainActor
final class EditorStyleSession: NSObject, AnnotationStyleBarDelegate, EditorTextFormattingTarget {
    private let canvas: EditorCanvasView
    private let store: any EditorStylePreferenceStore
    /// Built when a tool or selection first needs it: constructing its controls
    /// is a fifth of the time it takes to open an editor.
    private var loadedBar: AnnotationStyleBarController?
    private let barContainer = StyleBarContainerView()
    private weak var hostView: NSView?
    private weak var scrollView: NSScrollView?
    private var styles: EditorToolStyles
    private var styleScale: Double
    private var imageSize: CGSize
    /// Live caret formatting (points); never cached, so Undo cannot leave it stale.
    private var textFormatting: RichTextStyle? { canvas.currentTextFormatting }
    private var cropAspect: CropAspectOption = .free
    private var gestureID = 0
    private var isSuppressed = false

    /// Called when the bar asks for another tool (blur ↔ pixelate ↔ redact).
    var onSelectTool: ((EditorTool) -> Void)?
    /// Called whenever the current color changes, for the title-bar readout.
    var onColorChanged: ((RGBAColor) -> Void)?

    init(
        canvas: EditorCanvasView,
        hostView: NSView,
        scrollView: NSScrollView,
        styleScale: Double,
        imageSize: CGSize,
        store: any EditorStylePreferenceStore
    ) {
        self.canvas = canvas
        self.store = store
        self.hostView = hostView
        self.scrollView = scrollView
        self.styleScale = max(styleScale, 0.01)
        self.imageSize = imageSize
        styles = store.editorToolStyles
        super.init()
        barContainer.isHidden = true
        hostView.addSubview(barContainer)
        canvas.styleScale = CGFloat(self.styleScale)
        applyToolStyleToCanvas()
    }

    private var bar: AnnotationStyleBarController {
        if let loadedBar { return loadedBar }
        let bar = AnnotationStyleBarController(recentFontFamilies: { [weak store] in
            store?.editorToolStyles.recentFontFamilies ?? []
        })
        bar.textSection.target = self
        bar.delegate = self
        bar.loadViewIfNeeded()
        barContainer.embed(bar.view)
        loadedBar = bar
        return bar
    }

    // MARK: Inputs from the editor

    var currentColor: RGBAColor {
        if let selected = canvas.selectedAnnotations.first(where: { AnnotationStyleEdit.color(.red).applies(to: $0.kind) }) {
            return color(of: selected)
        }
        return styles.color(for: colorTool)
    }

    /// The tool whose remembered color the title-bar readout and color edits
    /// use. Tools without a color (Select, blur, pixelate, crop) share the
    /// drawing tools' color.
    private var colorTool: EditorTool {
        guard let kind = canvas.tool.annotationKind,
              AnnotationStyleEdit.color(.red).applies(to: kind) else { return .arrow }
        return canvas.tool
    }

    func toolChanged() {
        applyToolStyleToCanvas()
        refresh()
    }

    func selectionChanged() { refresh() }

    func textFormattingChanged(_ style: RichTextStyle?) {
        if let style { loadedBar?.textSection.update(style: style) }
    }

    /// The image was resized: canvas pixels per point changed.
    func styleScaleChanged(_ scale: Double, imageSize: CGSize) {
        styleScale = max(scale, 0.01)
        self.imageSize = imageSize
        canvas.styleScale = CGFloat(styleScale)
        applyToolStyleToCanvas()
        refresh()
    }

    /// Another editor window may have changed the remembered styles.
    func reloadPreferences() {
        styles = store.editorToolStyles
        applyToolStyleToCanvas()
        refresh()
    }

    /// Hide the bar while OCR text selection or a sheet is active.
    func setSuppressed(_ suppressed: Bool) {
        isSuppressed = suppressed
        layout()
    }

    // MARK: Style changes from the toolbar and keyboard

    func setColor(_ color: RGBAColor) {
        perform(.color(color))
    }

    func pickQuickColor(_ index: Int) {
        let colors = AnnotationStyleBarController.quickColors
        guard colors.indices.contains(index) else { return }
        setColor(colors[index].color)
    }

    /// `[` / `]`: step the stroke width, number size or font size.
    func adjustSize(_ direction: Int) {
        guard let context = makeContext() else { return }
        if context.kinds.contains(.text), canvas.isEditingText || context.kinds == [.text] {
            let current = textFormatting?.fontSize ?? styles.text.fontSize
            setTextFontSize(CGFloat(EditorToolStyles.steppedFontSize(current, direction: direction)))
        } else if let width = context.lineWidth {
            perform(.lineWidth(EditorToolStyles.steppedLineWidth(width, direction: direction), isFinal: false), coalescingKey: "size-step")
        } else if let size = context.counterSize {
            let next = EditorToolStyles.clampedCounterSize(size + Double(direction * 2))
            perform(.counterSize(next, isFinal: false), coalescingKey: "size-step")
        }
    }

    // MARK: AnnotationStyleBarDelegate

    func styleBar(_ bar: AnnotationStyleBarController, perform command: StyleBarCommand) {
        perform(command)
    }

    private func perform(_ command: StyleBarCommand, coalescingKey explicitKey: String? = nil) {
        let selection = canvas.selectedAnnotations
        let targetsSelection = !selection.isEmpty
        switch command {
        case let .color(color):
            if targetsSelection {
                // The color panel streams changes; quick successive picks are one undo step.
                canvas.applyStyleEdit(.color(color), coalescingKey: "color")
                rememberSelection()
            }
            if !targetsSelection || canvas.isEditingText {
                styles.setColor(color, for: colorTool)
            }
        case let .lineWidth(width, isFinal):
            let clamped = EditorToolStyles.clampedLineWidth(width)
            if targetsSelection {
                canvas.applyStyleEdit(.lineWidth(clamped * styleScale), coalescingKey: explicitKey ?? gestureKey("width", isFinal: isFinal))
                rememberSelection()
            } else {
                styles.update(canvas.tool) { $0.lineWidth = clamped }
            }
        case let .strokePattern(pattern):
            editOrRemember(.strokePattern(pattern)) { $0.strokePattern = pattern }
        case let .arrowHead(head):
            editOrRemember(.arrowHead(head)) { $0.arrowHead = head }
        case let .fill(fill):
            editOrRemember(.fill(fill)) { $0.shapeFill = fill }
        case let .roundedCorners(rounded):
            editOrRemember(.roundedCorners(rounded)) { $0.roundedCorners = rounded }
        case let .counterSize(size, isFinal):
            let clamped = EditorToolStyles.clampedCounterSize(size)
            if targetsSelection {
                canvas.applyStyleEdit(.counterSize(clamped * styleScale), coalescingKey: explicitKey ?? gestureKey("counter", isFinal: isFinal))
                rememberSelection()
            } else {
                styles.update(.counter) { $0.fontSize = clamped }
            }
        case let .counterNumber(number):
            canvas.applyStyleEdit(.counterNumber(number), coalescingKey: "counter-number")
        case .renumberCounters:
            canvas.renumberSteps(nil)
        case let .textEffect(effect):
            if targetsSelection {
                canvas.applyStyleEdit(.textEffect(effect))
                rememberSelection()
            } else {
                styles.textEffect = effect
            }
        case let .effectKind(kind):
            if targetsSelection {
                canvas.applyStyleEdit(.effectKind(kind))
            } else if let tool = EditorTool(rawValue: kind.rawValue) {
                onSelectTool?(tool)
                return
            }
        case let .cropAspect(option):
            cropAspect = option
            canvas.setCropAspect(option.ratio(imageSize: imageSize))
        case .removeCrop:
            canvas.removeCrop()
        case .delete:
            canvas.delete(nil)
        }
        persistAndRefresh()
    }

    private func editOrRemember(_ edit: AnnotationStyleEdit, toolChange: (inout EditorToolStyle) -> Void) {
        if canvas.selectedAnnotations.isEmpty {
            styles.update(canvas.tool, toolChange)
        } else {
            canvas.applyStyleEdit(edit)
            rememberSelection()
        }
    }

    /// Slider drags coalesce into one undo step until the mouse goes up.
    private func gestureKey(_ name: String, isFinal: Bool) -> String {
        let key = "\(name)-\(gestureID)"
        if isFinal { gestureID += 1 }
        return key
    }

    private func rememberSelection() {
        for annotation in canvas.selectedAnnotations {
            styles.remember(annotation, scale: styleScale)
        }
    }

    private func persistAndRefresh() {
        store.editorToolStyles = styles
        applyToolStyleToCanvas()
        refresh()
        canvas.refocusTextEditor()
    }

    private func applyToolStyleToCanvas() {
        canvas.style = styles.annotationStyle(for: canvas.tool, scale: styleScale)
        canvas.textStyle = styles.textStyle(scale: styleScale)
    }

    // MARK: EditorTextFormattingTarget (points)

    private var targetsCanvasText: Bool {
        canvas.isEditingText || canvas.selectedAnnotations.contains { $0.kind == .text }
    }

    private var effectiveTextStyle: RichTextStyle {
        targetsCanvasText ? (textFormatting ?? styles.text) : styles.text
    }

    func setTextFontFamily(_ family: String) {
        styles.noteRecentFont(family)
        styles.text.fontFamily = family
        if targetsCanvasText { canvas.setTextFontFamily(family) }
        persistAndRefresh()
    }

    func setTextFontSize(_ size: CGFloat) {
        let clamped = EditorToolStyles.clampedFontSize(Double(size))
        styles.text.fontSize = clamped
        if targetsCanvasText { canvas.setTextFontSize(CGFloat(clamped)) }
        persistAndRefresh()
    }

    func toggleTextBold() {
        styles.text.isBold = !effectiveTextStyle.isBold
        if targetsCanvasText { canvas.toggleTextBold() }
        persistAndRefresh()
    }

    func toggleTextItalic() {
        styles.text.isItalic = !effectiveTextStyle.isItalic
        if targetsCanvasText { canvas.toggleTextItalic() }
        persistAndRefresh()
    }

    func toggleTextUnderline() {
        styles.text.isUnderlined = !effectiveTextStyle.isUnderlined
        if targetsCanvasText { canvas.toggleTextUnderline() }
        persistAndRefresh()
    }

    func toggleTextStrikethrough() {
        styles.text.isStruckThrough = !effectiveTextStyle.isStruckThrough
        if targetsCanvasText { canvas.toggleTextStrikethrough() }
        persistAndRefresh()
    }

    func setTextForegroundColor(_ color: NSColor) {
        setColor(RGBAColor(color))
    }

    func setTextBackgroundColor(_ color: NSColor?) {
        styles.text.backgroundColor = color.map(RGBAColor.init)
        if targetsCanvasText { canvas.setTextBackgroundColor(color) }
        persistAndRefresh()
    }

    func setTextAlignment(_ alignment: RichTextAlignment) {
        styles.text.alignment = alignment
        if targetsCanvasText { canvas.setTextAlignment(alignment) }
        persistAndRefresh()
    }

    // MARK: Bar contents and placement

    private func refresh() {
        let color = currentColor
        onColorChanged?(color)
        guard let context = makeContext() else {
            barContainer.isHidden = true
            return
        }
        bar.update(context)
        if context.kinds.contains(.text) {
            bar.textSection.update(style: targetsCanvasText ? (textFormatting ?? styles.text) : styles.text)
        }
        layout()
    }

    /// Repositions the bar; call after scrolling, zooming or selection moves.
    func layout() {
        guard let hostView, let scrollView, !isSuppressed, !canvas.isInteracting, !canvas.isOCRSelectionActive,
              let bar = loadedBar, let context = bar.context, makeContext() != nil, bar.hasVisibleControls else {
            barContainer.isHidden = true
            return
        }
        let clipView = scrollView.contentView
        let container = hostView.convert(clipView.bounds, from: clipView)
        // Wrap onto more rows rather than run past the visible canvas.
        bar.maximumWidth = max(240, container.width - 16)
        let size = bar.fittingSize
        var anchor: CGRect?
        if context.isSelection, let bounds = canvas.selectionBounds {
            anchor = hostView.convert(bounds, from: canvas)
        }
        barContainer.frame = StyleBarPlacement.frame(barSize: size, anchor: anchor, container: container)
        barContainer.isHidden = false
    }

    private func makeContext() -> StyleBarContext? {
        let selection = canvas.selectedAnnotations
        if !selection.isEmpty {
            return context(for: selection)
        }
        let tool = canvas.tool
        guard let kind = tool.annotationKind else { return nil }
        var context = StyleBarContext(subject: .tool(tool), kinds: [kind])
        let toolStyle = styles.style(for: tool)
        if AnnotationStyleEdit.color(.red).applies(to: kind) { context.color = styles.color(for: tool) }
        if AnnotationStyleEdit.lineWidth(0).applies(to: kind) { context.lineWidth = toolStyle.lineWidth }
        if AnnotationStyleEdit.strokePattern(.solid).applies(to: kind) { context.strokePattern = toolStyle.strokePattern }
        if kind == .arrow { context.arrowHead = toolStyle.arrowHead }
        if kind == .rectangle || kind == .ellipse { context.fill = toolStyle.shapeFill }
        if kind == .rectangle { context.roundedCorners = toolStyle.roundedCorners }
        if kind == .counter { context.counterSize = toolStyle.fontSize }
        if kind == .text { context.textEffect = styles.textEffect }
        if AnnotationStyleEdit.effectKinds.contains(kind) { context.effectKind = kind }
        if kind == .crop {
            context.cropAspect = cropAspect
            context.hasCrop = canvas.hasCrop
        }
        return context
    }

    private func context(for selection: [Annotation]) -> StyleBarContext {
        var context = StyleBarContext(subject: .selection(count: selection.count), kinds: Set(selection.map(\.kind)))
        func first(where edit: AnnotationStyleEdit) -> Annotation? {
            selection.first { edit.applies(to: $0.kind) }
        }
        if let colored = first(where: .color(.red)) { context.color = color(of: colored) }
        if let stroked = first(where: .lineWidth(0)) { context.lineWidth = (stroked.style.lineWidth / styleScale).rounded() }
        if let patterned = first(where: .strokePattern(.solid)) { context.strokePattern = patterned.style.strokePattern }
        if let arrow = first(where: .arrowHead(.end)) { context.arrowHead = arrow.style.arrowHead }
        if let filled = first(where: .fill(.none)) { context.fill = ShapeFill(fillColor: filled.style.fillColor) }
        if let rectangle = first(where: .roundedCorners(false)) { context.roundedCorners = rectangle.style.roundedCorners }
        if let counter = first(where: .counterSize(0)) {
            context.counterSize = (counter.style.fontSize / styleScale).rounded()
            if selection.count == 1 { context.counterNumber = counter.counter ?? 1 }
        }
        if let text = first(where: .textEffect(.none)) { context.textEffect = text.style.textEffect }
        if let effect = first(where: .effectKind(.blur)), selection.allSatisfy({ AnnotationStyleEdit.effectKinds.contains($0.kind) }) {
            context.effectKind = effect.kind
        }
        if context.kinds == [.crop] {
            context.cropAspect = cropAspect
            context.hasCrop = true
        }
        return context
    }

    private func color(of annotation: Annotation) -> RGBAColor {
        switch annotation.kind {
        case .redact: annotation.style.fillColor ?? .black
        case .text: AnnotationPainter.primaryTextColor(of: annotation)
        default: annotation.style.strokeColor
        }
    }
}

/// Rounded, shadowed host for the style bar; keeps its border in step with
/// light and dark mode.
@MainActor
final class StyleBarContainerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        shadow = NSShadow()
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.22
        layer?.shadowRadius = 8
        layer?.shadowOffset = CGSize(width: 0, height: -2)
    }

    required init?(coder: NSCoder) { nil }

    func embed(_ content: NSView) {
        content.translatesAutoresizingMaskIntoConstraints = true
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.subviews.first?.layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}
