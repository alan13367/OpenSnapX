import AppKit

@MainActor
final class BackdropPanelController: NSWindowController, NSWindowDelegate {
    private var configuration: BackdropConfiguration
    private let onSave: (BackdropConfiguration) -> Void
    private let preview: BackdropPreviewView
    private let controls: BackdropControlsView

    init(
        configuration: BackdropConfiguration,
        image: CGImage,
        imagePixelSize: CGSize,
        onSave: @escaping (BackdropConfiguration) -> Void
    ) {
        self.configuration = configuration
        self.onSave = onSave
        preview = BackdropPreviewView(image: image, imagePixelSize: imagePixelSize, configuration: configuration)
        controls = BackdropControlsView(configuration: configuration)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 480, height: 590),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Backdrop"
        super.init(window: window)
        window.delegate = self
        configure()
    }

    required init?(coder: NSCoder) { nil }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancel()
        return false
    }

    private func configure() {
        guard let content = window?.contentView else { return }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        let explanation = NSTextField(wrappingLabelWithString: "Backdrop adds a presentation background, padding, rounded corners, and a shadow to exported copies. Your editable screenshot stays unchanged.")
        explanation.textColor = .secondaryLabelColor
        explanation.maximumNumberOfLines = 3

        controls.onChange = { [weak self] configuration in
            self?.preview.configuration = configuration
        }

        stack.addArrangedSubview(explanation)
        stack.addArrangedSubview(preview)
        stack.addArrangedSubview(controls)

        let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancelButton.keyEquivalent = "\u{1b}"
        let applyButton = NSButton(title: "Apply", target: self, action: #selector(apply))
        applyButton.keyEquivalent = "\r"
        applyButton.bezelStyle = .rounded
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spacer, cancelButton, applyButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        stack.addArrangedSubview(buttons)

        preview.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            explanation.widthAnchor.constraint(equalTo: stack.widthAnchor),
            preview.widthAnchor.constraint(equalTo: stack.widthAnchor),
            preview.heightAnchor.constraint(equalToConstant: 170),
            controls.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    @objc private func cancel() {
        guard let window else { return }
        if let parent = window.sheetParent {
            parent.endSheet(window, returnCode: .cancel)
        } else {
            window.orderOut(nil)
        }
    }

    @objc private func apply() {
        configuration = controls.configuration
        onSave(configuration)
        guard let window else { return }
        if let parent = window.sheetParent {
            parent.endSheet(window, returnCode: .OK)
        } else {
            window.orderOut(nil)
        }
    }
}
