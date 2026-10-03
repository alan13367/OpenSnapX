import AppKit

/// Cancellable progress sheet for the Enhance Screenshot preparation flow.
///
/// Extracted from `EditorWindowController` so the window controller stays
/// focused on session/undo orchestration instead of sheet construction.
@MainActor
final class EnhancementProgressSheet: NSPanel {
    private static let contentSize = CGSize(width: 340, height: 140)

    static func make(
        title: String = "Enhance Screenshot",
        message: String = "Analyzing screenshot on this Mac…",
        target: AnyObject?,
        cancelAction: Selector
    ) -> EnhancementProgressSheet {
        let sheet = EnhancementProgressSheet(
            contentRect: CGRect(origin: .zero, size: contentSize),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        sheet.title = title

        let label = NSTextField(labelWithString: message)
        label.alignment = .center
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.setAccessibilityLabel(message)

        let progress = NSProgressIndicator()
        progress.style = .spinning
        progress.controlSize = .regular
        progress.startAnimation(nil)
        progress.setAccessibilityLabel("Analyzing screenshot")

        let cancelButton = NSButton(title: "Cancel", target: target, action: cancelAction)
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.bezelStyle = .rounded

        let stack = NSStackView(views: [progress, label, cancelButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        sheet.contentView?.addSubview(stack)
        if let content = sheet.contentView {
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
                stack.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 24),
                stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),
            ])
        }
        return sheet
    }
}
