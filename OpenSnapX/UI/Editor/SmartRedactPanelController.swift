import AppKit

@MainActor
final class SmartRedactPreviewView: NSView {
    private let renderer: EditorCanvasRenderer
    private let canvasSize: CGSize
    private let existingAnnotations: [Annotation]
    private var suggestions: [SensitiveContentSuggestion] = []
    private var selectedIDs = Set<UUID>()
    private var effect: RedactionEffect = .pixelate

    var onToggleSuggestion: ((UUID) -> Void)?

    override var isFlipped: Bool { true }

    init(image: CGImage, canvasSize: CGSize, existingAnnotations: [Annotation], displayScale: Double = 1) {
        renderer = EditorCanvasRenderer(image: image, displayScale: displayScale)
        self.canvasSize = canvasSize
        self.existingAnnotations = existingAnnotations
        super.init(frame: .zero)
        renderer.onPreviewReady = { [weak self] in self?.needsDisplay = true }
        wantsLayer = true
        layer?.cornerRadius = 8
        setAccessibilityRole(.image)
        setAccessibilityLabel("Smart Redact review preview")
        setAccessibilityHelp("Click a detected region to include or exclude it")
    }

    required init?(coder: NSCoder) { nil }

    func update(
        suggestions: [SensitiveContentSuggestion],
        selectedIDs: Set<UUID>,
        effect: RedactionEffect
    ) {
        self.suggestions = suggestions
        self.selectedIDs = selectedIDs
        self.effect = effect
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.quaternaryLabelColor.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        let fitted = fittedRect()
        guard fitted.width > 0, fitted.height > 0 else { return }
        let scale = fitted.width / canvasSize.width
        NSGraphicsContext.saveGraphicsState()
        let transform = NSAffineTransform()
        transform.translateX(by: fitted.minX, yBy: fitted.minY)
        transform.scale(by: scale)
        transform.concat()

        let proposed = suggestions.filter { selectedIDs.contains($0.id) }.map { suggestion in
            Annotation(
                kind: effect.annotationKind,
                frame: suggestion.frame,
                style: AnnotationStyle(strokeColor: .black, fillColor: effect == .solid ? .black : nil)
            )
        }
        renderer.draw(
            in: CGRect(origin: .zero, size: canvasSize),
            visibleRect: CGRect(origin: .zero, size: canvasSize),
            state: EditorCanvasRenderState(annotations: existingAnnotations + proposed, magnification: scale)
        )
        for suggestion in suggestions {
            let selected = selectedIDs.contains(suggestion.id)
            let path = NSBezierPath(roundedRect: suggestion.frame.cgRect, xRadius: 3, yRadius: 3)
            path.lineWidth = max(1.5, 2 / scale)
            let dash: [CGFloat] = [max(4, 6 / scale), max(2, 3 / scale)]
            if !selected { path.setLineDash(dash, count: dash.count, phase: 0) }
            (selected ? NSColor.systemRed : NSColor.systemOrange).setStroke()
            path.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let fitted = fittedRect()
        guard fitted.contains(point), fitted.width > 0 else { return }
        let scale = fitted.width / canvasSize.width
        let canvasPoint = CGPoint(x: (point.x - fitted.minX) / scale, y: (point.y - fitted.minY) / scale)
        guard let suggestion = suggestions.reversed().first(where: {
            $0.frame.cgRect.insetBy(dx: -4 / scale, dy: -4 / scale).contains(canvasPoint)
        }) else { return }
        onToggleSuggestion?(suggestion.id)
    }

    private func fittedRect() -> CGRect {
        guard canvasSize.width > 0, canvasSize.height > 0 else { return .zero }
        let available = bounds.insetBy(dx: 10, dy: 10)
        let aspect = canvasSize.width / canvasSize.height
        if available.width / available.height > aspect {
            let width = available.height * aspect
            return CGRect(x: available.midX - width / 2, y: available.minY, width: width, height: available.height)
        }
        let height = available.width / aspect
        return CGRect(x: available.minX, y: available.midY - height / 2, width: available.width, height: height)
    }
}

@MainActor
final class SmartRedactPanelController: NSWindowController, NSWindowDelegate {
    private let service: any SensitiveContentDetectionService
    private let image: ImagePayload
    private let canvasSize: CGSize
    private let existingAnnotations: [Annotation]
    private let allowsAppleIntelligence: Bool
    private let onApply: ([SensitiveContentSuggestion], RedactionEffect) -> Void
    private let preview: SmartRedactPreviewView
    private let statusLabel = NSTextField(labelWithString: "Scanning on this Mac…")
    private let progress = NSProgressIndicator()
    private let findingsStack = NSStackView()
    private let effectPopup = NSPopUpButton()
    private let applyButton = NSButton(title: "Apply Selected", target: nil, action: nil)
    private var suggestions: [SensitiveContentSuggestion] = []
    private var selectedIDs = Set<UUID>()
    private var itemButtons: [UUID: NSButton] = [:]
    private var categoryButtons: [SensitiveContentCategory: NSButton] = [:]
    private var scanTask: Task<Void, Never>?

    init(
        image: CGImage,
        canvasSize: CGSize,
        existingAnnotations: [Annotation],
        service: any SensitiveContentDetectionService,
        allowsAppleIntelligence: Bool = true,
        displayScale: Double = 1,
        onApply: @escaping ([SensitiveContentSuggestion], RedactionEffect) -> Void
    ) {
        self.image = ImagePayload(image: image)
        self.canvasSize = canvasSize
        self.existingAnnotations = existingAnnotations
        self.service = service
        self.allowsAppleIntelligence = allowsAppleIntelligence
        self.onApply = onApply
        preview = SmartRedactPreviewView(
            image: image,
            canvasSize: canvasSize,
            existingAnnotations: existingAnnotations,
            displayScale: displayScale
        )
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 820, height: 620),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Smart Redact"
        super.init(window: window)
        window.delegate = self
        configure()
        beginScan()
    }

    required init?(coder: NSCoder) { nil }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancel()
        return false
    }

    private func configure() {
        guard let content = window?.contentView else { return }
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 14
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        let explanation = NSTextField(wrappingLabelWithString: allowsAppleIntelligence
            ? "Find faces, personal information, payment details, network addresses, and credentials using on-device Vision analysis. On supported Macs this review may also use Apple's on-device Apple Intelligence model before suggestions appear. Nothing leaves this Mac—review every suggestion before applying it."
            : "Find faces, personal information, payment details, network addresses, and credentials using on-device Vision analysis only. Review every suggestion before applying it.")
        explanation.textColor = .secondaryLabelColor
        explanation.maximumNumberOfLines = 3
        progress.style = .spinning
        progress.controlSize = .small
        progress.startAnimation(nil)
        let statusRow = NSStackView(views: [progress, statusLabel])
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 8

        findingsStack.orientation = .vertical
        findingsStack.alignment = .leading
        findingsStack.spacing = 7
        findingsStack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = findingsStack
        findingsStack.translatesAutoresizingMaskIntoConstraints = false
        findingsStack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true

        let review = NSStackView(views: [preview, scroll])
        review.orientation = .horizontal
        review.alignment = .top
        review.spacing = 16
        review.distribution = .fill
        preview.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        preview.widthAnchor.constraint(equalTo: review.widthAnchor, multiplier: 0.62).isActive = true
        scroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 250).isActive = true

        effectPopup.addItems(withTitles: RedactionEffect.allCases.map(\.displayName))
        effectPopup.selectItem(at: RedactionEffect.allCases.firstIndex(of: .pixelate) ?? 0)
        effectPopup.target = self
        effectPopup.action = #selector(effectChanged)
        effectPopup.setAccessibilityLabel("Redaction effect")
        let effectRow = NSStackView(views: [NSTextField(labelWithString: "Effect"), effectPopup])
        effectRow.orientation = .horizontal
        effectRow.alignment = .centerY
        effectRow.spacing = 12

        let retention = NSTextField(wrappingLabelWithString: "Redacted exports are flattened, but History retains the editable original until the capture is deleted or expires.")
        retention.textColor = .secondaryLabelColor
        retention.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        retention.maximumNumberOfLines = 2

        let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancelButton.keyEquivalent = "\u{1b}"
        applyButton.target = self
        applyButton.action = #selector(apply)
        applyButton.keyEquivalent = "\r"
        applyButton.bezelStyle = .rounded
        applyButton.isEnabled = false
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [effectRow, spacer, cancelButton, applyButton])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 8

        preview.onToggleSuggestion = { [weak self] id in self?.toggle(id) }
        root.addArrangedSubview(explanation)
        root.addArrangedSubview(statusRow)
        root.addArrangedSubview(review)
        root.addArrangedSubview(retention)
        root.addArrangedSubview(buttons)

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            explanation.widthAnchor.constraint(equalTo: root.widthAnchor),
            review.widthAnchor.constraint(equalTo: root.widthAnchor),
            review.heightAnchor.constraint(greaterThanOrEqualToConstant: 390),
            retention.widthAnchor.constraint(equalTo: root.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: root.widthAnchor)
        ])
    }

    private func beginScan() {
        scanTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await service.detect(
                    in: image,
                    canvasSize: canvasSize,
                    existingAnnotations: existingAnnotations,
                    allowsAppleIntelligence: allowsAppleIntelligence
                )
                guard !Task.isCancelled else { return }
                show(result)
            } catch is CancellationError {
                return
            } catch {
                progress.stopAnimation(nil)
                progress.isHidden = true
                statusLabel.stringValue = "Smart Redact could not scan this screenshot."
                statusLabel.textColor = .systemRed
            }
        }
    }

    private func show(_ result: SensitiveContentDetectionResult) {
        suggestions = result.suggestions
        selectedIDs = Set(suggestions.filter { $0.confidence == .high }.map(\.id))
        progress.stopAnimation(nil)
        progress.isHidden = true
        let method = result.usedAppleIntelligence
            ? "Enhanced with Apple Intelligence — on device"
            : "Standard on-device detection"
        if suggestions.isEmpty {
            statusLabel.stringValue = "No sensitive content found • \(method)"
        } else {
            statusLabel.stringValue = "\(suggestions.count) suggestion\(suggestions.count == 1 ? "" : "s") • \(method)"
        }
        rebuildFindings()
        refreshSelection()
    }

    private func rebuildFindings() {
        findingsStack.arrangedSubviews.forEach {
            findingsStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        itemButtons.removeAll()
        categoryButtons.removeAll()
        guard !suggestions.isEmpty else {
            let empty = NSTextField(wrappingLabelWithString: "Nothing was selected automatically. You can close this review without changing the screenshot.")
            empty.textColor = .secondaryLabelColor
            findingsStack.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: findingsStack.widthAnchor, constant: -16).isActive = true
            return
        }

        let categories = SensitiveContentCategory.allCases.filter { category in
            suggestions.contains { $0.category == category }
        }
        for category in categories {
            let categorySuggestions = suggestions.filter { $0.category == category }
            let header = NSButton(checkboxWithTitle: "\(category.displayName) (\(categorySuggestions.count))", target: self, action: #selector(toggleCategory(_:)))
            header.identifier = NSUserInterfaceItemIdentifier(category.rawValue)
            header.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
            categoryButtons[category] = header
            findingsStack.addArrangedSubview(header)
            for suggestion in categorySuggestions {
                let marker = suggestion.confidence == .possible ? "Possible: " : ""
                let button = NSButton(checkboxWithTitle: marker + suggestion.maskedLabel, target: self, action: #selector(toggleItem(_:)))
                button.identifier = NSUserInterfaceItemIdentifier(suggestion.id.uuidString)
                button.toolTip = suggestion.source == .appleIntelligence
                    ? "Possible sensitive content identified by Apple Intelligence"
                    : "Sensitive content identified on this Mac"
                button.setAccessibilityHelp(button.toolTip)
                itemButtons[suggestion.id] = button
                findingsStack.addArrangedSubview(indented(button))
            }
        }
    }

    private func indented(_ view: NSView) -> NSView {
        let spacer = NSView()
        spacer.widthAnchor.constraint(equalToConstant: 14).isActive = true
        let row = NSStackView(views: [spacer, view])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 0
        return row
    }

    private func refreshSelection() {
        for (id, button) in itemButtons {
            button.state = selectedIDs.contains(id) ? .on : .off
        }
        for (category, button) in categoryButtons {
            let ids = suggestions.filter { $0.category == category }.map(\.id)
            let selectedCount = ids.filter { selectedIDs.contains($0) }.count
            button.state = selectedCount == 0 ? .off : (selectedCount == ids.count ? .on : .mixed)
            button.allowsMixedState = true
        }
        applyButton.isEnabled = !selectedIDs.isEmpty
        preview.update(suggestions: suggestions, selectedIDs: selectedIDs, effect: selectedEffect)
    }

    private var selectedEffect: RedactionEffect {
        let index = max(0, effectPopup.indexOfSelectedItem)
        return RedactionEffect.allCases[min(index, RedactionEffect.allCases.count - 1)]
    }

    private func toggle(_ id: UUID) {
        if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
        refreshSelection()
    }

    @objc private func toggleItem(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let id = UUID(uuidString: raw) else { return }
        toggle(id)
    }

    @objc private func toggleCategory(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              let category = SensitiveContentCategory(rawValue: raw) else { return }
        let ids = Set(suggestions.filter { $0.category == category }.map(\.id))
        if ids.isSubset(of: selectedIDs) {
            selectedIDs.subtract(ids)
        } else {
            selectedIDs.formUnion(ids)
        }
        refreshSelection()
    }

    @objc private func effectChanged() { refreshSelection() }

    @objc private func cancel() {
        scanTask?.cancel()
        guard let window else { return }
        window.sheetParent?.endSheet(window, returnCode: .cancel)
    }

    @objc private func apply() {
        let selected = suggestions.filter { selectedIDs.contains($0.id) }
        guard !selected.isEmpty else { return }
        onApply(selected, selectedEffect)
        guard let window else { return }
        window.sheetParent?.endSheet(window, returnCode: .OK)
    }
}
