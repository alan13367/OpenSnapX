import AppKit

/// Searchable font family list with a Recent section. Each family is drawn
/// in its own face when the font can render its name.
@MainActor
final class FontPickerController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private enum Row: Equatable {
        case header(String)
        case family(String)
    }

    var onPick: ((String) -> Void)?

    private let currentFamily: String
    private let recentFamilies: [String]
    private let allFamilies: [String]
    private let searchField = NSSearchField()
    private let tableView = NSTableView()
    private var rows: [Row] = []
    private var previewFonts: [String: NSFont] = [:]

    /// - Parameters:
    ///   - currentFamily: the family to check-mark (`EditorToolStyles.systemFontFamily` for the system font).
    ///   - recentFamilies: most recent first; unknown families are dropped.
    init(currentFamily: String, recentFamilies: [String]) {
        self.currentFamily = currentFamily
        let installed = NSFontManager.shared.availableFontFamilies
            .filter { !$0.hasPrefix(".") }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let installedSet = Set(installed.map { $0.lowercased() })
        self.recentFamilies = recentFamilies.filter {
            RichTextFontResolver.isSystemFamily($0) || installedSet.contains($0.lowercased())
        }
        allFamilies = [EditorToolStyles.systemFontFamily] + installed
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 260, height: 340))
        searchField.placeholderString = "Search fonts"
        searchField.delegate = self
        searchField.setAccessibilityLabel("Search fonts")
        searchField.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("family"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowSizeStyle = .custom
        tableView.style = .plain
        tableView.intercellSpacing = CGSize(width: 0, height: 0)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)
        tableView.setAccessibilityLabel("Fonts")

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(searchField)
        content.addSubview(scroll)
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            searchField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -6)
        ])
        view = content
        reloadRows()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(searchField)
        if let index = rows.firstIndex(of: .family(currentFamily)) ?? rows.firstIndex(where: {
            if case let .family(name) = $0 { return name.caseInsensitiveCompare(currentFamily) == .orderedSame }
            return false
        }) {
            tableView.selectRowIndexes([index], byExtendingSelection: false)
            tableView.scrollRowToVisible(index)
        }
    }

    private func reloadRows() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        if query.isEmpty {
            rows = []
            if !recentFamilies.isEmpty {
                rows.append(.header("Recent"))
                rows += recentFamilies.map(Row.family)
                rows.append(.header("All Fonts"))
            }
            rows += allFamilies.map(Row.family)
        } else {
            rows = allFamilies
                .filter { $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
                .map(Row.family)
        }
        tableView.reloadData()
        if let first = rows.firstIndex(where: { if case .family = $0 { true } else { false } }), !query.isEmpty {
            tableView.selectRowIndexes([first], byExtendingSelection: false)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        reloadRows()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(by: 1)
            return true
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(by: -1)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            pick(row: tableView.selectedRow)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            presentingPopover?.performClose(nil)
            return true
        default:
            return false
        }
    }

    weak var presentingPopover: NSPopover?

    private func moveSelection(by delta: Int) {
        var candidate = tableView.selectedRow + delta
        while rows.indices.contains(candidate) {
            if case .family = rows[candidate] {
                tableView.selectRowIndexes([candidate], byExtendingSelection: false)
                tableView.scrollRowToVisible(candidate)
                return
            }
            candidate += delta
        }
    }

    @objc private func rowClicked() {
        pick(row: tableView.clickedRow)
    }

    private func pick(row: Int) {
        guard rows.indices.contains(row), case let .family(name) = rows[row] else { return }
        onPick?(name)
        presentingPopover?.performClose(nil)
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .header = rows[row] { return 22 }
        return 26
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .header = rows[row] { return false }
        return true
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        let cell = NSTableCellView()
        cell.addSubview(label)
        cell.textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -24),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        switch rows[row] {
        case let .header(title):
            label.stringValue = title
            label.font = .systemFont(ofSize: 11, weight: .semibold)
            label.textColor = .secondaryLabelColor
        case let .family(name):
            label.stringValue = name
            label.font = previewFont(for: name)
            label.setAccessibilityLabel(name)
            let isCurrent = name.caseInsensitiveCompare(currentFamily) == .orderedSame
                || (RichTextFontResolver.isSystemFamily(name) && RichTextFontResolver.isSystemFamily(currentFamily))
            if isCurrent {
                let check = NSImageView(image: NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Current font") ?? NSImage())
                check.contentTintColor = .controlAccentColor
                check.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(check)
                NSLayoutConstraint.activate([
                    check.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
                    check.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
            }
        }
        return cell
    }

    /// The family's own face when it covers the letters of its name (symbol
    /// fonts such as Webdings fall back to the system font).
    private func previewFont(for family: String) -> NSFont {
        if let cached = previewFonts[family] { return cached }
        let fallback = NSFont.systemFont(ofSize: 13)
        var font = fallback
        if !RichTextFontResolver.isSystemFamily(family) {
            let candidate = RichTextFontResolver.font(family: family, size: 14, bold: false, italic: false)
            if candidate.familyName?.caseInsensitiveCompare(family) == .orderedSame,
               candidate.coveredCharacterSet.isSuperset(of: CharacterSet(charactersIn: family.filter { $0.isLetter })) {
                font = candidate
            }
        }
        previewFonts[family] = font
        return font
    }
}
