import AppKit

/// Receives text formatting from the style bar. Sizes are in points.
@MainActor
protocol EditorTextFormattingTarget: AnyObject {
    func setTextFontFamily(_ family: String)
    func setTextFontSize(_ size: CGFloat)
    func toggleTextBold()
    func toggleTextItalic()
    func toggleTextUnderline()
    func toggleTextStrikethrough()
    func setTextForegroundColor(_ color: NSColor)
    /// nil removes the highlight.
    func setTextBackgroundColor(_ color: NSColor?)
    func setTextAlignment(_ alignment: RichTextAlignment)
}

/// The text section of the floating style bar: font, size, emphasis,
/// highlight and alignment. Text color uses the bar's shared color row.
@MainActor
final class TextFormattingToolbarController: NSViewController, NSComboBoxDelegate, NSPopoverDelegate {
    static let highlightColors: [(name: String, color: RGBAColor)] = [
        ("Yellow", RGBAColor(red: 1, green: 0.86, blue: 0.2, alpha: 0.65)),
        ("Green", RGBAColor(red: 0.35, green: 0.85, blue: 0.4, alpha: 0.55)),
        ("Blue", RGBAColor(red: 0.35, green: 0.7, blue: 1, alpha: 0.5)),
        ("Pink", RGBAColor(red: 1, green: 0.45, blue: 0.75, alpha: 0.5)),
        ("Orange", RGBAColor(red: 1, green: 0.6, blue: 0.2, alpha: 0.55))
    ]

    weak var target: (any EditorTextFormattingTarget)?
    private let recentFontFamilies: () -> [String]
    private let fontButton = NSButton(title: "System", target: nil, action: nil)
    private let sizeCombo = NSComboBox()
    /// Bold, italic, underline, strikethrough (multi-select).
    private let emphasis = NSSegmentedControl(
        images: ["bold", "italic", "underline", "strikethrough"]
            .compactMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) },
        trackingMode: .selectAny,
        target: nil,
        action: nil
    )
    private var emphasisState = [false, false, false, false]
    private let highlightButton = NSButton()
    private let alignment = NSSegmentedControl(
        images: ["text.alignleft", "text.aligncenter", "text.alignright", "text.justify"]
            .compactMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) },
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private var isUpdating = false
    private var lastActionFontSize: Double?
    private var currentFamily = EditorToolStyles.systemFontFamily
    private var currentHighlight: RGBAColor?
    private var fontPopover: NSPopover?

    init(target: (any EditorTextFormattingTarget)? = nil, recentFontFamilies: @escaping () -> [String] = { [] }) {
        self.target = target
        self.recentFontFamilies = recentFontFamilies
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        fontButton.bezelStyle = .rounded
        fontButton.controlSize = .small
        fontButton.imagePosition = .imageTrailing
        fontButton.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        fontButton.target = self
        fontButton.action = #selector(showFontPicker(_:))
        fontButton.toolTip = "Font"
        fontButton.setAccessibilityLabel("Font")
        fontButton.lineBreakMode = .byTruncatingTail
        fontButton.widthAnchor.constraint(equalToConstant: 128).isActive = true

        sizeCombo.addItems(withObjectValues: [10, 12, 14, 16, 18, 20, 24, 28, 32, 36, 48, 64, 72, 96])
        sizeCombo.isEditable = true
        sizeCombo.controlSize = .small
        sizeCombo.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        sizeCombo.numberOfVisibleItems = 10
        sizeCombo.delegate = self
        sizeCombo.target = self
        sizeCombo.action = #selector(sizeChanged)
        sizeCombo.toolTip = "Font size in points ([ and ] to step)"
        sizeCombo.setAccessibilityLabel("Font size")
        sizeCombo.widthAnchor.constraint(equalToConstant: 52).isActive = true

        emphasis.segmentStyle = .separated
        emphasis.controlSize = .small
        emphasis.target = self
        emphasis.action = #selector(emphasisChanged)
        emphasis.setAccessibilityLabel("Text emphasis")
        for (index, label) in ["Bold", "Italic", "Underline", "Strikethrough"].enumerated() {
            emphasis.setToolTip(label, forSegment: index)
            emphasis.setWidth(24, forSegment: index)
            emphasis.image(forSegment: index)?.accessibilityDescription = label
        }

        highlightButton.bezelStyle = .texturedRounded
        highlightButton.isBordered = false
        highlightButton.image = NSImage(systemSymbolName: "highlighter", accessibilityDescription: "Highlight")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        highlightButton.imagePosition = .imageOnly
        highlightButton.target = self
        highlightButton.action = #selector(showHighlightMenu(_:))
        highlightButton.toolTip = "Highlight behind text"
        highlightButton.setAccessibilityLabel("Highlight")
        highlightButton.widthAnchor.constraint(equalToConstant: 26).isActive = true

        alignment.target = self
        alignment.action = #selector(alignmentChanged)
        alignment.segmentStyle = .separated
        alignment.controlSize = .small
        alignment.toolTip = "Alignment"
        alignment.setAccessibilityLabel("Text alignment")
        for (index, label) in ["Align left", "Center", "Align right", "Justify"].enumerated() {
            alignment.setToolTip(label, forSegment: index)
        }

        let stack = NSStackView(views: [
            fontButton, sizeCombo, emphasis, highlightButton, alignment
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 3
        stack.setCustomSpacing(6, after: sizeCombo)
        stack.setCustomSpacing(2, after: emphasis)
        stack.setCustomSpacing(6, after: highlightButton)
        stack.setAccessibilityLabel("Text formatting")
        view = stack
    }

    /// - Parameter style: formatting at the caret, font size in points.
    func update(style: RichTextStyle?) {
        guard isViewLoaded, let style else { return }
        isUpdating = true
        currentFamily = style.fontFamily
        let display = RichTextFontResolver.isSystemFamily(style.fontFamily)
            ? EditorToolStyles.systemFontFamily
            : style.fontFamily
        let preview = RichTextFontResolver.font(family: style.fontFamily, size: NSFont.smallSystemFontSize, bold: false, italic: false)
        fontButton.attributedTitle = NSAttributedString(string: display, attributes: [
            .font: preview.coveredCharacterSet.isSuperset(of: CharacterSet(charactersIn: display.filter { $0.isLetter }))
                ? preview
                : NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        ])
        fontButton.setAccessibilityValue(display)
        if sizeCombo.currentEditor() == nil {
            sizeCombo.stringValue = String(format: "%g", (style.fontSize * 2).rounded() / 2)
        }
        emphasisState = [style.isBold, style.isItalic, style.isUnderlined, style.isStruckThrough]
        for (index, isOn) in emphasisState.enumerated() {
            emphasis.setSelected(isOn, forSegment: index)
        }
        currentHighlight = style.backgroundColor
        highlightButton.contentTintColor = style.backgroundColor.map { $0.withAlpha(1).nsColor } ?? .secondaryLabelColor
        highlightButton.setAccessibilityValue(style.backgroundColor == nil ? "None" : "On")
        switch style.alignment {
        case .left: alignment.selectedSegment = 0
        case .center: alignment.selectedSegment = 1
        case .right: alignment.selectedSegment = 2
        case .justified: alignment.selectedSegment = 3
        }
        isUpdating = false
    }

    @objc private func showFontPicker(_ sender: NSButton) {
        fontPopover?.close()
        let picker = FontPickerController(currentFamily: currentFamily, recentFamilies: recentFontFamilies())
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = picker
        popover.contentSize = CGSize(width: 260, height: 340)
        popover.delegate = self
        picker.presentingPopover = popover
        picker.onPick = { [weak self] family in
            self?.target?.setTextFontFamily(family)
        }
        fontPopover = popover
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    func popoverDidClose(_ notification: Notification) {
        if notification.object as? NSPopover === fontPopover { fontPopover = nil }
    }

    @objc private func showHighlightMenu(_ sender: NSButton) {
        let menu = NSMenu(title: "Highlight")
        let none = NSMenuItem(title: "No Highlight", action: #selector(pickHighlight(_:)), keyEquivalent: "")
        none.target = self
        none.state = currentHighlight == nil ? .on : .off
        menu.addItem(none)
        menu.addItem(.separator())
        for (index, entry) in Self.highlightColors.enumerated() {
            let item = NSMenuItem(title: entry.name, action: #selector(pickHighlight(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index + 1
            item.image = swatch(entry.color)
            item.state = currentHighlight == entry.color ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    @objc private func pickHighlight(_ sender: NSMenuItem) {
        let color = sender.tag > 0 ? Self.highlightColors[sender.tag - 1].color.nsColor : nil
        target?.setTextBackgroundColor(color)
    }

    private func swatch(_ color: RGBAColor) -> NSImage {
        NSImage(size: CGSize(width: 14, height: 14), flipped: false) { rect in
            color.withAlpha(1).nsColor.setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3).fill()
            return true
        }
    }

    @objc private func sizeChanged() {
        guard let size = fontSizeValue(), size != lastActionFontSize else { return }
        lastActionFontSize = size
        target?.setTextFontSize(size)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard notification.object as? NSComboBox === sizeCombo else { return }
        defer { lastActionFontSize = nil }
        guard let size = fontSizeValue(), size != lastActionFontSize else { return }
        target?.setTextFontSize(size)
    }

    private func fontSizeValue() -> Double? {
        guard !isUpdating, let size = Double(sizeCombo.stringValue), size > 0 else { return nil }
        return min(max(size, EditorToolStyles.fontSizeRange.lowerBound), EditorToolStyles.fontSizeRange.upperBound)
    }

    @objc private func emphasisChanged() {
        guard !isUpdating else { return }
        // Find the one segment the click flipped.
        guard let index = (0..<emphasisState.count).first(where: { emphasis.isSelected(forSegment: $0) != emphasisState[$0] }) else { return }
        emphasisState[index].toggle()
        switch index {
        case 0: target?.toggleTextBold()
        case 1: target?.toggleTextItalic()
        case 2: target?.toggleTextUnderline()
        default: target?.toggleTextStrikethrough()
        }
    }

    @objc private func alignmentChanged() {
        guard !isUpdating else { return }
        let value: RichTextAlignment
        switch alignment.selectedSegment {
        case 1: value = .center
        case 2: value = .right
        case 3: value = .justified
        default: value = .left
        }
        target?.setTextAlignment(value)
    }
}
