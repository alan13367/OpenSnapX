import AppKit

enum CropAspectOption: String, CaseIterable, Sendable {
    case free
    case original
    case square
    case fourByThree
    case sixteenByNine

    var title: String {
        switch self {
        case .free: "Free"
        case .original: "Original"
        case .square: "1:1"
        case .fourByThree: "4:3"
        case .sixteenByNine: "16:9"
        }
    }

    /// Width / height, or nil for freeform.
    func ratio(imageSize: CGSize) -> CGFloat? {
        switch self {
        case .free: nil
        case .original: imageSize.height > 0 ? imageSize.width / imageSize.height : nil
        case .square: 1
        case .fourByThree: 4.0 / 3.0
        case .sixteenByNine: 16.0 / 9.0
        }
    }
}

/// What the bar is styling and the values to show. Sizes are in points.
struct StyleBarContext: Equatable {
    enum Subject: Equatable {
        /// A drawing tool with nothing selected: edits set what the next
        /// annotation looks like.
        case tool(EditorTool)
        case selection(count: Int)
    }

    var subject: Subject
    var kinds: Set<AnnotationKind>
    var color: RGBAColor?
    var lineWidth: Double?
    var strokePattern: StrokePattern?
    var arrowHead: ArrowHeadStyle?
    var fill: ShapeFill?
    var roundedCorners: Bool?
    var counterSize: Double?
    var counterNumber: Int?
    var textEffect: TextEffect?
    var effectKind: AnnotationKind?
    var cropAspect: CropAspectOption = .free
    var hasCrop = false

    var isSelection: Bool {
        if case .selection = subject { return true }
        return false
    }

    func shows(_ edit: (AnnotationKind) -> Bool) -> Bool { kinds.contains(where: edit) }
}

/// Value-typed commands from the style bar.
enum StyleBarCommand: Equatable {
    case color(RGBAColor)
    /// `isFinal` is true on the last event of a slider drag.
    case lineWidth(Double, isFinal: Bool)
    case strokePattern(StrokePattern)
    case arrowHead(ArrowHeadStyle)
    case fill(ShapeFill)
    case roundedCorners(Bool)
    case counterSize(Double, isFinal: Bool)
    case counterNumber(Int)
    case renumberCounters
    case textEffect(TextEffect)
    case effectKind(AnnotationKind)
    case cropAspect(CropAspectOption)
    case removeCrop
    case delete
}

@MainActor
protocol AnnotationStyleBarDelegate: AnyObject {
    func styleBar(_ bar: AnnotationStyleBarController, perform command: StyleBarCommand)
}

/// The floating, context-sensitive style bar shown next to the selection
/// (or docked at the top while a drawing tool is active).
@MainActor
final class AnnotationStyleBarController: NSViewController {
    /// Quick colors; `1`…`6` pick them from the keyboard.
    static let quickColors: [(name: String, color: RGBAColor)] = [
        ("Red", RGBAColor(red: 0.96, green: 0.19, blue: 0.22, alpha: 1)),
        ("Yellow", RGBAColor(red: 1, green: 0.8, blue: 0.0, alpha: 1)),
        ("Green", RGBAColor(red: 0.2, green: 0.78, blue: 0.35, alpha: 1)),
        ("Blue", RGBAColor(red: 0.0, green: 0.48, blue: 1, alpha: 1)),
        ("Black", RGBAColor(red: 0.03, green: 0.03, blue: 0.04, alpha: 1)),
        ("White", RGBAColor(red: 1, green: 1, blue: 1, alpha: 1))
    ]

    weak var delegate: (any AnnotationStyleBarDelegate)?
    let textSection: TextFormattingToolbarController

    private(set) var context: StyleBarContext?
    private var isUpdating = false

    /// Vertical stack of rows; groups wrap onto a new row when the bar would
    /// be wider than `maximumWidth`.
    private let rows = NSStackView()
    private var groups: [NSView] = []
    private static let groupSpacing: CGFloat = 6
    private var swatches: [StyleSwatchButton] = []
    private let moreColorsButton = MoreColorsButton()
    private var customColor = RGBAColor.red
    private let colorGroup = NSStackView()
    private let widthPresets = NSSegmentedControl()
    private let widthSlider = NSSlider(value: 4, minValue: 1, maxValue: 40, target: nil, action: nil)
    private let widthLabel = NSTextField(labelWithString: "4 pt")
    private let widthGroup = NSStackView()
    private let patternControl = NSSegmentedControl()
    private let arrowControl = NSSegmentedControl()
    private let fillControl = NSSegmentedControl()
    private let cornerControl = NSSegmentedControl()
    private let counterSlider = NSSlider(value: 16, minValue: 8, maxValue: 96, target: nil, action: nil)
    private let counterSizeLabel = NSTextField(labelWithString: "16 pt")
    private let counterNumberLabel = NSTextField(labelWithString: "#1")
    private let counterStepper = NSStepper()
    private let counterGroup = NSStackView()
    private let renumberButton = NSButton()
    private let textEffectPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let effectControl = NSSegmentedControl(labels: ["Blur", "Pixelate", "Redact"], trackingMode: .selectOne, target: nil, action: nil)
    private let cropControl = NSSegmentedControl(
        labels: CropAspectOption.allCases.map(\.title),
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let removeCropButton = NSButton(title: "Remove Crop", target: nil, action: nil)
    private let deleteButton = NSButton()
    /// Widest the bar may be (the visible canvas width); `.greatestFiniteMagnitude` for one row.
    var maximumWidth: CGFloat = .greatestFiniteMagnitude {
        didSet {
            if abs(oldValue - maximumWidth) > 0.5 { arrangeRows() }
        }
    }

    init(recentFontFamilies: @escaping () -> [String]) {
        textSection = TextFormattingToolbarController(recentFontFamilies: recentFontFamilies)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let background = NSVisualEffectView()
        background.material = .popover
        background.blendingMode = .withinWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 10
        background.layer?.masksToBounds = true
        background.layer?.borderWidth = 0.5
        background.layer?.borderColor = NSColor.separatorColor.cgColor
        background.setAccessibilityElement(true)
        background.setAccessibilityRole(.toolbar)
        background.setAccessibilityLabel("Annotation style")

        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 4
        rows.edgeInsets = Self.insets
        rows.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(rows)
        // The host frame is set from `fittingSize`; below-required edges keep a
        // momentarily zero-sized host (before the first layout) from conflicting.
        let edges = [
            rows.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            rows.topAnchor.constraint(equalTo: background.topAnchor),
            rows.bottomAnchor.constraint(equalTo: background.bottomAnchor)
        ]
        edges.forEach { $0.priority = .defaultHigh }
        NSLayoutConstraint.activate(edges)
        view = background

        buildColorGroup()
        buildWidthGroup()
        configureSegmented(patternControl, images: StrokePattern.allCases.map {
            StyleBarIcons.pattern($0, label: $0.rawValue.capitalized)
        }, tooltips: ["Solid", "Dashed", "Dotted"], label: "Line style", action: #selector(patternChanged))
        configureSegmented(arrowControl, images: [ArrowHeadStyle.none, .end, .both].map {
            StyleBarIcons.arrowHead($0, label: $0 == .none ? "No arrowheads" : ($0 == .end ? "Arrowhead at end" : "Arrowheads at both ends"))
        }, tooltips: ["No arrowheads", "Arrowhead at end", "Arrowheads at both ends"], label: "Arrowheads", action: #selector(arrowChanged))
        configureSegmented(fillControl, images: ShapeFill.allCases.map {
            StyleBarIcons.fill($0, label: $0.rawValue.capitalized)
        }, tooltips: ["No fill", "Translucent fill", "Solid fill"], label: "Fill", action: #selector(fillChanged))
        configureSegmented(cornerControl, images: [false, true].map {
            StyleBarIcons.corners(rounded: $0, label: $0 ? "Rounded corners" : "Square corners")
        }, tooltips: ["Square corners", "Rounded corners"], label: "Corners", action: #selector(cornersChanged))
        buildCounterGroup()

        textEffectPopup.addItems(withTitles: ["Plain", "Outline", "Shadow", "Pill"])
        textEffectPopup.controlSize = .small
        textEffectPopup.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        textEffectPopup.target = self
        textEffectPopup.action = #selector(textEffectChanged)
        textEffectPopup.toolTip = "Text style: outline, shadow or pill keep text readable on busy backgrounds"
        textEffectPopup.setAccessibilityLabel("Text style")

        effectControl.controlSize = .small
        effectControl.target = self
        effectControl.action = #selector(effectChanged)
        effectControl.setAccessibilityLabel("Effect")
        effectControl.toolTip = "Switch between blur, pixelate and solid redaction"

        cropControl.controlSize = .small
        cropControl.target = self
        cropControl.action = #selector(cropAspectChanged)
        cropControl.setAccessibilityLabel("Crop aspect ratio")
        cropControl.toolTip = "Lock the crop to an aspect ratio"
        removeCropButton.bezelStyle = .rounded
        removeCropButton.controlSize = .small
        removeCropButton.target = self
        removeCropButton.action = #selector(removeCrop)
        removeCropButton.toolTip = "Remove the crop and keep the whole image"

        deleteButton.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "Delete")
        deleteButton.bezelStyle = .texturedRounded
        deleteButton.isBordered = false
        deleteButton.imagePosition = .imageOnly
        deleteButton.contentTintColor = .secondaryLabelColor
        deleteButton.target = self
        deleteButton.action = #selector(deleteSelection)
        deleteButton.toolTip = "Delete (⌫)"
        deleteButton.setAccessibilityLabel("Delete selection")
        deleteButton.widthAnchor.constraint(equalToConstant: 24).isActive = true

        textSection.loadViewIfNeeded()
        groups = [
            colorGroup, widthGroup, patternControl, arrowControl, fillControl, cornerControl,
            counterGroup, textSection.view, textEffectPopup, effectControl, cropControl, removeCropButton, deleteButton
        ]
        // `update(_:)` arranges the groups its context needs. Laying out all of
        // them first would cost several times as much as the bar ever shows.
    }

    private static let insets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 8)

    private struct RowSignature: Equatable {
        var visible: [Int]
        var maximumWidth: CGFloat
    }

    private var rowSignature: RowSignature?

    /// Shows `context`, hiding sections that do not apply.
    func update(_ context: StyleBarContext) {
        loadViewIfNeeded()
        self.context = context
        isUpdating = true
        defer { isUpdating = false }

        let colorKinds = context.kinds.filter { AnnotationStyleEdit.color(.red).applies(to: $0) }
        colorGroup.isHidden = colorKinds.isEmpty
        if let color = context.color {
            customColor = color
            var matchesQuickColor = false
            for (index, swatch) in swatches.enumerated() {
                swatch.isSelected = Self.quickColors[index].color.hexString == color.hexString
                matchesQuickColor = matchesQuickColor || swatch.isSelected
            }
            moreColorsButton.customColor = matchesQuickColor ? nil : color
            if NSColorPanel.sharedColorPanelExists, NSColorPanel.shared.isVisible {
                NSColorPanel.shared.color = color.nsColor
            }
        }

        widthGroup.isHidden = context.lineWidth == nil
        if let width = context.lineWidth {
            widthSlider.doubleValue = width
            widthLabel.stringValue = "\(Int(width.rounded())) pt"
            let preset = EditorToolStyles.lineWidthPresets.firstIndex { abs($0 - width) < 0.5 }
            widthPresets.selectedSegment = preset ?? -1
        }
        patternControl.isHidden = context.strokePattern == nil
        if let pattern = context.strokePattern {
            patternControl.selectedSegment = StrokePattern.allCases.firstIndex(of: pattern) ?? 0
        }
        arrowControl.isHidden = context.arrowHead == nil
        if let head = context.arrowHead {
            arrowControl.selectedSegment = [ArrowHeadStyle.none, .end, .both].firstIndex(of: head) ?? 1
        }
        fillControl.isHidden = context.fill == nil
        if let fill = context.fill {
            fillControl.selectedSegment = ShapeFill.allCases.firstIndex(of: fill) ?? 0
        }
        cornerControl.isHidden = context.roundedCorners == nil
        if let rounded = context.roundedCorners {
            cornerControl.selectedSegment = rounded ? 1 : 0
        }

        counterGroup.isHidden = context.counterSize == nil
        if let size = context.counterSize {
            counterSlider.doubleValue = size
            counterSizeLabel.stringValue = "\(Int(size.rounded())) pt"
        }
        let showsNumber = context.counterNumber != nil
        counterNumberLabel.isHidden = !showsNumber
        counterStepper.isHidden = !showsNumber
        renumberButton.isHidden = !context.isSelection
        if let number = context.counterNumber {
            counterStepper.integerValue = number
            counterNumberLabel.stringValue = "#\(number)"
        }

        let showsText = context.kinds.contains(.text)
        textSection.view.isHidden = !showsText
        textEffectPopup.isHidden = context.textEffect == nil
        if let effect = context.textEffect {
            textEffectPopup.selectItem(at: TextEffect.allCases.firstIndex(of: effect) ?? 0)
        }

        effectControl.isHidden = context.effectKind == nil
        if let kind = context.effectKind {
            effectControl.selectedSegment = AnnotationStyleEdit.effectKinds.firstIndex(of: kind) ?? 0
        }

        let showsCrop = context.kinds == [.crop]
        cropControl.isHidden = !showsCrop
        cropControl.selectedSegment = CropAspectOption.allCases.firstIndex(of: context.cropAspect) ?? 0
        removeCropButton.isHidden = !(showsCrop && context.hasCrop)

        deleteButton.isHidden = !context.isSelection || showsCrop
        arrangeRows()
    }

    /// Lays the visible groups out left to right with separators between
    /// them, starting a new row whenever the next group would overflow.
    private func arrangeRows() {
        guard isViewLoaded, context != nil else { return }
        // Rebuild only when the layout can change; re-parenting a slider
        // mid-drag would end the drag.
        let signature = RowSignature(
            visible: groups.indices.filter { !groups[$0].isHidden },
            maximumWidth: maximumWidth.rounded()
        )
        guard signature != rowSignature else { return }
        rowSignature = signature
        for row in rows.arrangedSubviews {
            rows.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        let visible = groups.filter { !$0.isHidden }
        let available = maximumWidth - Self.insets.left - Self.insets.right
        let separatorWidth = 1 + Self.groupSpacing * 2
        var current: [NSView] = []
        var currentWidth: CGFloat = 0
        var lines: [[NSView]] = []
        for group in visible {
            let width = group.fittingSize.width
            let needed = current.isEmpty ? width : currentWidth + separatorWidth + width
            if !current.isEmpty, needed > available {
                lines.append(current)
                current = [group]
                currentWidth = width
            } else {
                current.append(group)
                currentWidth = needed
            }
        }
        if !current.isEmpty { lines.append(current) }
        for line in lines {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = Self.groupSpacing
            for (index, group) in line.enumerated() {
                if index > 0 { row.addArrangedSubview(makeSeparator()) }
                row.addArrangedSubview(group)
            }
            rows.addArrangedSubview(row)
        }
    }

    var hasVisibleControls: Bool {
        groups.contains { !$0.isHidden }
    }

    var fittingSize: CGSize {
        view.layoutSubtreeIfNeeded()
        return rows.fittingSize
    }

    // MARK: Building

    private func buildColorGroup() {
        colorGroup.orientation = .horizontal
        colorGroup.spacing = 3
        colorGroup.setAccessibilityLabel("Color")
        for (index, entry) in Self.quickColors.enumerated() {
            let swatch = StyleSwatchButton(color: entry.color)
            swatch.tag = index
            swatch.target = self
            swatch.action = #selector(swatchPicked(_:))
            swatch.toolTip = "\(entry.name) (\(index + 1))"
            swatch.setAccessibilityLabel(entry.name)
            swatches.append(swatch)
            colorGroup.addArrangedSubview(swatch)
        }
        moreColorsButton.target = self
        moreColorsButton.action = #selector(showColorPanel)
        moreColorsButton.toolTip = "More colors…"
        moreColorsButton.setAccessibilityLabel("More colors")
        colorGroup.addArrangedSubview(moreColorsButton)
    }

    private func buildWidthGroup() {
        widthGroup.orientation = .horizontal
        widthGroup.spacing = 4
        widthGroup.setAccessibilityLabel("Stroke width")
        let presets = EditorToolStyles.lineWidthPresets
        widthPresets.segmentCount = presets.count
        widthPresets.trackingMode = .selectOne
        widthPresets.segmentStyle = .separated
        widthPresets.controlSize = .small
        for (index, width) in presets.enumerated() {
            let name = ["Thin", "Medium", "Thick"][index]
            widthPresets.setImage(StyleBarIcons.lineWeight(CGFloat(width) * 0.6, label: name), forSegment: index)
            widthPresets.setToolTip("\(name) (\(Int(width)) pt)", forSegment: index)
            widthPresets.setWidth(26, forSegment: index)
        }
        widthPresets.target = self
        widthPresets.action = #selector(widthPresetChanged)
        widthPresets.setAccessibilityLabel("Stroke width presets")

        widthSlider.controlSize = .small
        widthSlider.isContinuous = true
        widthSlider.target = self
        widthSlider.action = #selector(widthSliderChanged)
        widthSlider.toolTip = "Stroke width ([ and ] to step)"
        widthSlider.setAccessibilityLabel("Stroke width in points")
        widthSlider.widthAnchor.constraint(equalToConstant: 72).isActive = true
        configureValueLabel(widthLabel)
        widthGroup.addArrangedSubview(widthPresets)
        widthGroup.addArrangedSubview(widthSlider)
        widthGroup.addArrangedSubview(widthLabel)
    }

    private func buildCounterGroup() {
        counterGroup.orientation = .horizontal
        counterGroup.spacing = 4
        counterGroup.setAccessibilityLabel("Step number")
        let sizeIcon = NSImageView(image: NSImage(systemSymbolName: "textformat.size", accessibilityDescription: "Number size") ?? NSImage())
        sizeIcon.contentTintColor = .secondaryLabelColor
        counterSlider.controlSize = .small
        counterSlider.isContinuous = true
        counterSlider.target = self
        counterSlider.action = #selector(counterSizeChanged)
        counterSlider.toolTip = "Number size ([ and ] to step)"
        counterSlider.setAccessibilityLabel("Step number size in points")
        counterSlider.widthAnchor.constraint(equalToConstant: 72).isActive = true
        configureValueLabel(counterSizeLabel)
        configureValueLabel(counterNumberLabel)
        counterStepper.minValue = 0
        counterStepper.maxValue = 999
        counterStepper.increment = 1
        counterStepper.valueWraps = false
        counterStepper.controlSize = .small
        counterStepper.target = self
        counterStepper.action = #selector(counterNumberChanged)
        counterStepper.toolTip = "Change this step's number"
        counterStepper.setAccessibilityLabel("Step number")
        renumberButton.image = NSImage(systemSymbolName: "list.number", accessibilityDescription: "Renumber steps")
        renumberButton.bezelStyle = .texturedRounded
        renumberButton.isBordered = false
        renumberButton.imagePosition = .imageOnly
        renumberButton.target = self
        renumberButton.action = #selector(renumber)
        renumberButton.toolTip = "Renumber all steps 1, 2, 3… in the order they were added"
        renumberButton.setAccessibilityLabel("Renumber steps")
        for view in [sizeIcon, counterSlider, counterSizeLabel, counterNumberLabel, counterStepper, renumberButton] {
            counterGroup.addArrangedSubview(view)
        }
    }

    private func configureSegmented(
        _ control: NSSegmentedControl,
        images: [NSImage],
        tooltips: [String],
        label: String,
        action: Selector
    ) {
        control.segmentCount = images.count
        control.trackingMode = .selectOne
        control.segmentStyle = .separated
        control.controlSize = .small
        for (index, image) in images.enumerated() {
            control.setImage(image, forSegment: index)
            control.setToolTip(tooltips[index], forSegment: index)
            control.setWidth(26, forSegment: index)
        }
        control.target = self
        control.action = action
        control.setAccessibilityLabel(label)
    }

    private func configureValueLabel(_ label: NSTextField) {
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.alignment = .right
        label.widthAnchor.constraint(equalToConstant: 36).isActive = true
    }

    private func makeSeparator() -> NSView {
        let box = NSBox()
        box.boxType = .separator
        box.widthAnchor.constraint(equalToConstant: 1).isActive = true
        box.heightAnchor.constraint(equalToConstant: 20).isActive = true
        return box
    }

    // MARK: Actions

    private func emit(_ command: StyleBarCommand) {
        guard !isUpdating else { return }
        delegate?.styleBar(self, perform: command)
    }

    /// True when the control's current event ends a drag (mouse up), so the
    /// edits since the drag began become one undo step.
    private var isFinalSliderEvent: Bool {
        guard let event = NSApp.currentEvent else { return true }
        return event.type != .leftMouseDragged && event.type != .leftMouseDown
    }

    @objc private func swatchPicked(_ sender: StyleSwatchButton) {
        emit(.color(Self.quickColors[sender.tag].color))
    }

    @objc private func showColorPanel() {
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        panel.isContinuous = true
        panel.setTarget(self)
        panel.setAction(#selector(colorPanelChanged(_:)))
        panel.color = customColor.nsColor
        panel.orderFront(nil)
    }

    @objc private func colorPanelChanged(_ sender: NSColorPanel) {
        guard context != nil else { return }
        emit(.color(RGBAColor(sender.color)))
    }

    @objc private func widthPresetChanged() {
        let presets = EditorToolStyles.lineWidthPresets
        guard presets.indices.contains(widthPresets.selectedSegment) else { return }
        emit(.lineWidth(presets[widthPresets.selectedSegment], isFinal: true))
    }

    @objc private func widthSliderChanged() {
        let width = widthSlider.doubleValue.rounded()
        widthLabel.stringValue = "\(Int(width)) pt"
        emit(.lineWidth(width, isFinal: isFinalSliderEvent))
    }

    @objc private func patternChanged() {
        let patterns = StrokePattern.allCases
        guard patterns.indices.contains(patternControl.selectedSegment) else { return }
        emit(.strokePattern(patterns[patternControl.selectedSegment]))
    }

    @objc private func arrowChanged() {
        let heads: [ArrowHeadStyle] = [.none, .end, .both]
        guard heads.indices.contains(arrowControl.selectedSegment) else { return }
        emit(.arrowHead(heads[arrowControl.selectedSegment]))
    }

    @objc private func fillChanged() {
        let fills = ShapeFill.allCases
        guard fills.indices.contains(fillControl.selectedSegment) else { return }
        emit(.fill(fills[fillControl.selectedSegment]))
    }

    @objc private func cornersChanged() {
        emit(.roundedCorners(cornerControl.selectedSegment == 1))
    }

    @objc private func counterSizeChanged() {
        let size = counterSlider.doubleValue.rounded()
        counterSizeLabel.stringValue = "\(Int(size)) pt"
        emit(.counterSize(size, isFinal: isFinalSliderEvent))
    }

    @objc private func counterNumberChanged() {
        counterNumberLabel.stringValue = "#\(counterStepper.integerValue)"
        emit(.counterNumber(counterStepper.integerValue))
    }

    @objc private func renumber() { emit(.renumberCounters) }

    @objc private func textEffectChanged() {
        let effects = TextEffect.allCases
        guard effects.indices.contains(textEffectPopup.indexOfSelectedItem) else { return }
        emit(.textEffect(effects[textEffectPopup.indexOfSelectedItem]))
    }

    @objc private func effectChanged() {
        let kinds = AnnotationStyleEdit.effectKinds
        guard kinds.indices.contains(effectControl.selectedSegment) else { return }
        emit(.effectKind(kinds[effectControl.selectedSegment]))
    }

    @objc private func cropAspectChanged() {
        let options = CropAspectOption.allCases
        guard options.indices.contains(cropControl.selectedSegment) else { return }
        emit(.cropAspect(options[cropControl.selectedSegment]))
    }

    @objc private func removeCrop() { emit(.removeCrop) }
    @objc private func deleteSelection() { emit(.delete) }
}

/// Round color swatch with a selection ring.
@MainActor
final class StyleSwatchButton: NSButton {
    let color: RGBAColor
    var isSelected = false {
        didSet {
            needsDisplay = true
            setAccessibilityValue(isSelected ? "Selected" : nil)
        }
    }

    init(color: RGBAColor) {
        self.color = color
        super.init(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        isBordered = false
        title = ""
        imagePosition = .noImage
        setButtonType(.momentaryChange)
        widthAnchor.constraint(equalToConstant: 20).isActive = true
        heightAnchor.constraint(equalToConstant: 20).isActive = true
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 3, dy: 3))
        color.nsColor.setFill()
        circle.fill()
        NSColor.separatorColor.setStroke()
        circle.lineWidth = 1
        circle.stroke()
        if isSelected {
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
            ring.lineWidth = 2
            NSColor.controlAccentColor.setStroke()
            ring.stroke()
        }
    }
}

/// Rainbow ring that opens the system color panel; shows the current
/// custom color in its center when it is not one of the quick colors.
@MainActor
final class MoreColorsButton: NSButton {
    var customColor: RGBAColor? {
        didSet { needsDisplay = true }
    }

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        isBordered = false
        title = ""
        imagePosition = .noImage
        widthAnchor.constraint(equalToConstant: 20).isActive = true
        heightAnchor.constraint(equalToConstant: 20).isActive = true
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let ring = bounds.insetBy(dx: 2, dy: 2)
        let center = CGPoint(x: ring.midX, y: ring.midY)
        let segments = 24
        for index in 0..<segments {
            let start = CGFloat(index) / CGFloat(segments) * 360
            let path = NSBezierPath()
            path.move(to: center)
            path.appendArc(withCenter: center, radius: ring.width / 2, startAngle: start, endAngle: start + 360 / CGFloat(segments) + 0.5)
            path.close()
            NSColor(calibratedHue: CGFloat(index) / CGFloat(segments), saturation: 0.85, brightness: 0.95, alpha: 1).setFill()
            path.fill()
        }
        let inner = NSBezierPath(ovalIn: ring.insetBy(dx: 3.5, dy: 3.5))
        (customColor?.nsColor ?? NSColor.windowBackgroundColor).setFill()
        inner.fill()
        if customColor == nil {
            let plus = NSBezierPath()
            plus.move(to: CGPoint(x: center.x - 2.5, y: center.y))
            plus.line(to: CGPoint(x: center.x + 2.5, y: center.y))
            plus.move(to: CGPoint(x: center.x, y: center.y - 2.5))
            plus.line(to: CGPoint(x: center.x, y: center.y + 2.5))
            plus.lineWidth = 1.4
            NSColor.labelColor.setStroke()
            plus.stroke()
        }
    }
}
