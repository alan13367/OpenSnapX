import AppKit

/// Editor shortcuts, grouped for the guide. Tool keys come from
/// `EditorTool.shortcutKey`, the same source the canvas handles.
@MainActor
enum EditorShortcutGuide {
    struct Entry: Equatable {
        var keys: String
        var action: String
    }

    struct Section: Equatable {
        var title: String
        var entries: [Entry]
    }

    static var sections: [Section] {
        [
            Section(
                title: "Tools",
                entries: EditorTool.allCases.map { Entry(keys: $0.shortcutKey.uppercased(), action: $0.displayName) }
            ),
            Section(title: "Style", entries: [
                Entry(keys: "1 – \(AnnotationStyleBarController.quickColors.count)", action: "Quick colors"),
                Entry(keys: "[  ]", action: "Thinner / thicker, smaller / larger"),
                Entry(keys: "⌥⌘C  ⌥⌘V", action: "Copy / paste style"),
                Entry(keys: "⇥", action: "Copy color hex")
            ]),
            Section(title: "Drawing", entries: [
                Entry(keys: "⇧ drag", action: "Square, circle, 45° lines, straight pen"),
                Entry(keys: "⌥ drag", action: "Draw shapes from the center"),
                Entry(keys: "⇧ resize", action: "Keep proportions"),
                Entry(keys: "⌥ drag selection", action: "Duplicate while moving")
            ]),
            Section(title: "Selection", entries: [
                Entry(keys: "⇧ click", action: "Add to or remove from selection"),
                Entry(keys: "⌘A", action: "Select all"),
                Entry(keys: "← → ↑ ↓", action: "Nudge (⇧ for 10 px)"),
                Entry(keys: "⌘D", action: "Duplicate"),
                Entry(keys: "⌫", action: "Delete"),
                Entry(keys: "⌘]  ⌘[", action: "Bring forward / send backward"),
                Entry(keys: "⌥⌘]  ⌥⌘[", action: "Bring to front / send to back"),
                Entry(keys: "↩", action: "Edit selected text"),
                Entry(keys: "esc", action: "Finish text and switch to Select; press again to deselect")
            ]),
            Section(title: "Editor", entries: [
                Entry(keys: "⌘Z  ⇧⌘Z", action: "Undo / redo"),
                Entry(keys: "⌘C", action: "Copy selection, or the image when nothing is selected"),
                Entry(keys: "?", action: "Show this guide")
            ])
        ]
    }
}

@MainActor
final class EditorShortcutGuideController: NSViewController {
    override func loadView() {
        let columns = NSStackView()
        columns.orientation = .horizontal
        columns.alignment = .top
        columns.spacing = 28
        let sections = EditorShortcutGuide.sections
        let left = NSStackView()
        let right = NSStackView()
        for column in [left, right] {
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 14
            columns.addArrangedSubview(column)
        }
        for (index, section) in sections.enumerated() {
            (index <= 1 ? left : right).addArrangedSubview(makeSection(section))
        }
        columns.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        columns.setAccessibilityLabel("Keyboard shortcuts")
        view = columns
    }

    private func makeSection(_ section: EditorShortcutGuide.Section) -> NSView {
        let title = NSTextField(labelWithString: section.title)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        let grid = NSGridView(views: section.entries.map { entry in
            let keys = NSTextField(labelWithString: entry.keys)
            keys.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            keys.textColor = .secondaryLabelColor
            let action = NSTextField(labelWithString: entry.action)
            action.font = .systemFont(ofSize: 12)
            action.setAccessibilityLabel("\(entry.action): \(entry.keys)")
            return [keys, action]
        })
        grid.rowSpacing = 4
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        let stack = NSStackView(views: [title, grid])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        return stack
    }
}
