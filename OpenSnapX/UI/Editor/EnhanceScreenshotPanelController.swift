import AppKit

@MainActor
final class EnhanceScreenshotPanelController: NSWindowController, NSWindowDelegate {
    private let suggestion: ScreenshotEnhancementSuggestion
    private let onApply: (ScreenshotEnhancementSuggestion) -> Void
    private let currentContentImage: CGImage
    private let proposedContentImage: CGImage
    private let currentPixelSize: CGSize
    private let proposedPixelSize: CGSize
    private let controls: BackdropControlsView
    private let afterPreview: BackdropPreviewView
    private let trimBorders: NSButton

    init(
        beforeImage: CGImage,
        currentContentImage: CGImage,
        proposedContentImage: CGImage,
        currentContentPixelSize: CGSize? = nil,
        proposedContentPixelSize: CGSize? = nil,
        suggestion: ScreenshotEnhancementSuggestion,
        onApply: @escaping (ScreenshotEnhancementSuggestion) -> Void
    ) {
        self.suggestion = suggestion
        self.onApply = onApply
        self.currentContentImage = currentContentImage
        self.proposedContentImage = proposedContentImage
        let currentSize = currentContentPixelSize ?? CGSize(width: currentContentImage.width, height: currentContentImage.height)
        let proposedSize = proposedContentPixelSize ?? CGSize(width: proposedContentImage.width, height: proposedContentImage.height)
        currentPixelSize = currentSize
        proposedPixelSize = proposedSize
        let initialBackdrop = suggestion.backdrop(trimBorders: suggestion.cropFrame != nil)
        controls = BackdropControlsView(configuration: initialBackdrop)
        afterPreview = BackdropPreviewView(
            image: suggestion.cropFrame == nil ? currentContentImage : proposedContentImage,
            imagePixelSize: suggestion.cropFrame == nil ? currentSize : proposedSize,
            configuration: initialBackdrop
        )
        trimBorders = NSButton(
            checkboxWithTitle: suggestion.cropFrame == nil
                ? "No removable uniform borders found"
                : "Trim uniform outer borders",
            target: nil,
            action: nil
        )
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 760, height: 650),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Enhance Screenshot"
        super.init(window: window)
        window.delegate = self
        configure(beforeImage: beforeImage)
    }

    required init?(coder: NSCoder) { nil }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancel()
        return false
    }

    private func configure(beforeImage: CGImage) {
        guard let content = window?.contentView else { return }
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 14
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        let explanation = NSTextField(wrappingLabelWithString: "OpenSnapX found a presentation treatment using local image analysis. Review the crop and backdrop before applying; the source image remains editable.")
        explanation.textColor = .secondaryLabelColor
        explanation.maximumNumberOfLines = 2

        let before = NSImageView()
        before.image = NSImage(cgImage: beforeImage, size: CGSize(width: beforeImage.width, height: beforeImage.height))
        before.imageScaling = .scaleProportionallyUpOrDown
        before.imageFrameStyle = .grayBezel
        before.setAccessibilityLabel("Screenshot before enhancement")
        before.translatesAutoresizingMaskIntoConstraints = false
        afterPreview.setAccessibilityLabel("Screenshot after enhancement")

        let previewRow = NSStackView(views: [labeledPreview("Before", before), labeledPreview("After", afterPreview)])
        previewRow.orientation = .horizontal
        previewRow.alignment = .top
        previewRow.distribution = .fillEqually
        previewRow.spacing = 16

        trimBorders.state = suggestion.cropFrame == nil ? .off : .on
        trimBorders.isEnabled = suggestion.cropFrame != nil
        trimBorders.target = self
        trimBorders.action = #selector(trimChanged)
        trimBorders.toolTip = suggestion.cropFrame == nil
            ? "Existing crops are preserved and meaningful edges are never trimmed"
            : "Trim only outer rows and columns that match a uniform border"

        controls.onChange = { [weak self] configuration in
            self?.afterPreview.configuration = configuration
        }

        root.addArrangedSubview(explanation)
        root.addArrangedSubview(previewRow)
        root.addArrangedSubview(trimBorders)
        root.addArrangedSubview(controls)

        let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancelButton.keyEquivalent = "\u{1b}"
        let applyButton = NSButton(title: "Apply Enhancement", target: self, action: #selector(apply))
        applyButton.keyEquivalent = "\r"
        applyButton.bezelStyle = .rounded
        applyButton.setAccessibilityHelp("Apply the proposed crop and backdrop as one undoable edit")
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spacer, cancelButton, applyButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        root.addArrangedSubview(buttons)

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            explanation.widthAnchor.constraint(equalTo: root.widthAnchor),
            previewRow.widthAnchor.constraint(equalTo: root.widthAnchor),
            before.heightAnchor.constraint(equalToConstant: 180),
            afterPreview.heightAnchor.constraint(equalToConstant: 180),
            controls.widthAnchor.constraint(equalTo: root.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: root.widthAnchor)
        ])
    }

    private func labeledPreview(_ title: String, _ preview: NSView) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        label.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [label, preview])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        preview.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    @objc private func trimChanged() {
        let trimEnabled = trimBorders.state == .on
        let image = trimEnabled ? proposedContentImage : currentContentImage
        afterPreview.updateImage(image, pixelSize: trimEnabled ? proposedPixelSize : currentPixelSize)
        let sizedBackdrop = suggestion.backdrop(trimBorders: trimEnabled)
        var configuration = controls.configuration
        configuration.padding = sizedBackdrop.padding
        configuration.cornerRadius = sizedBackdrop.cornerRadius
        configuration.shadowRadius = sizedBackdrop.shadowRadius
        controls.setConfiguration(configuration)
        afterPreview.configuration = configuration
    }

    @objc private func cancel() {
        guard let window else { return }
        window.sheetParent?.endSheet(window, returnCode: .cancel)
    }

    @objc private func apply() {
        let trimEnabled = trimBorders.state == .on
        let configuration = controls.configuration
        onApply(ScreenshotEnhancementSuggestion(
            cropFrame: trimEnabled ? suggestion.cropFrame : nil,
            backdrop: configuration,
            uncroppedBackdrop: configuration
        ))
        guard let window else { return }
        window.sheetParent?.endSheet(window, returnCode: .OK)
    }
}
