import AppKit

@MainActor
final class HistoryWindowController: NSWindowController, NSCollectionViewDataSource, NSCollectionViewDelegate {
    var onOpen: ((UUID) -> Void)?
    var onCopy: ((UUID) -> Void)?
    var onPin: ((UUID) -> Void)?
    var onDelete: (([UUID]) -> Void)?

    private var sessions: [HistorySummary] = []
    private let historyStore: any HistoryStore
    private let thumbnails = NSCache<NSString, CGImage>()
    private let thumbnailLimiter = AsyncWorkLimiter(limit: 3)
    private var requests: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    private let collectionView = NSCollectionView()
    private let emptyLabel = NSTextField(labelWithString: "No recent captures")
    private var toolbarItems: [NSToolbarItem.Identifier: NSToolbarItem] = [:]

    init(historyStore: any HistoryStore = LocalHistoryStore()) {
        self.historyStore = historyStore
        thumbnails.totalCostLimit = 16 * 1024 * 1024
        thumbnails.countLimit = 96
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 860, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "OpenSnapX History"
        window.minSize = CGSize(width: 560, height: 360)
        super.init(window: window)
        configure()
    }

    required init?(coder: NSCoder) { nil }

    deinit { for request in requests.values { request.task.cancel() } }

    func update(_ sessions: [HistorySummary]) {
        let selected = Set(selectedIDs())
        let old = self.sessions
        self.sessions = sessions
        let changedIDs = old.map(\.id) != sessions.map(\.id)
        for (id, request) in Array(requests) {
            let previous = old.first { $0.id == id }?.thumbnailKey
            let current = sessions.first { $0.id == id }?.thumbnailKey
            if current == nil || current != previous {
                request.task.cancel()
                requests[id] = nil
            }
        }
        if changedIDs {
            collectionView.reloadData()
        } else {
            let changed = Set(sessions.indices.filter { old[$0].thumbnailKey != sessions[$0].thumbnailKey }.map { IndexPath(item: $0, section: 0) })
            if !changed.isEmpty { collectionView.reloadItems(at: changed) }
        }
        collectionView.selectionIndexPaths = Set(sessions.indices.filter { selected.contains(sessions[$0].id) }.map { IndexPath(item: $0, section: 0) })
        emptyLabel.isHidden = !sessions.isEmpty
        updateSelectionActions()
    }

    @discardableResult
    func update(session: HistorySummary, thumbnail: CGImage) -> Bool {
        guard let index = sessions.firstIndex(where: { $0.id == session.id }) else { return false }
        sessions[index] = session
        thumbnails.setObject(thumbnail, forKey: session.thumbnailKey as NSString, cost: thumbnail.bytesPerRow * thumbnail.height)
        collectionView.reloadItems(at: [IndexPath(item: index, section: 0)])
        return true
    }

    private func requestThumbnail(_ session: HistorySummary) {
        guard requests[session.id] == nil else { return }
        let token = UUID()
        let store = historyStore
        let limiter = thumbnailLimiter
        let task = Task { [weak self] in
            do {
                let loaded = try await limiter.run {
                    for _ in 0..<3 {
                        try Task.checkCancellation()
                        let before = try await store.summary(id: session.id)
                        let image = try await store.thumbnail(id: session.id)
                        let after = try await store.summary(id: session.id)
                        if before.thumbnailKey == after.thumbnailKey { return (after, image) }
                    }
                    throw CancellationError()
                }
                guard !Task.isCancelled, let self, self.requests[session.id]?.token == token else { return }
                self.requests[session.id] = nil
                self.update(session: loaded.0, thumbnail: loaded.1.image)
            } catch {
                if let self, self.requests[session.id]?.token == token { self.requests[session.id] = nil }
            }
        }
        requests[session.id] = (token, task)
    }

    func show() {
        ApplicationPresentation.activateRegularApplication()
        showWindow(nil)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { sessions.count }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: HistoryItem.identifier, for: indexPath) as! HistoryItem
        let session = sessions[indexPath.item]
        let image = thumbnails.object(forKey: session.thumbnailKey as NSString)
        item.configure(session: session, image: image)
        if image == nil { requestThumbnail(session) }
        return item
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
        guard let summary = item.representedObject as? HistorySummary else { return }
        let id = summary.id
        requests.removeValue(forKey: id)?.task.cancel()
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        updateSelectionActions()
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        updateSelectionActions()
    }

    private func configure() {
        guard let content = window?.contentView else { return }
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = CGSize(width: 190, height: 156)
        layout.sectionInset = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        layout.minimumInteritemSpacing = 14
        layout.minimumLineSpacing = 14
        collectionView.collectionViewLayout = layout
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(openDoubleClickedItem(_:)))
        doubleClick.numberOfClicksRequired = 2
        doubleClick.delaysPrimaryMouseButtonEvents = false
        collectionView.addGestureRecognizer(doubleClick)
        collectionView.register(HistoryItem.self, forItemWithIdentifier: HistoryItem.identifier)
        collectionView.backgroundColors = [.windowBackgroundColor]

        let scroll = NSScrollView()
        scroll.documentView = collectionView
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scroll)
        emptyLabel.font = .systemFont(ofSize: 18, weight: .medium)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: content.topAnchor), scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor), emptyLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        ])

        let toolbar = NSToolbar(identifier: "HistoryToolbar")
        toolbar.delegate = self
        window?.toolbar = toolbar
    }

    private func selectedIDs() -> [UUID] {
        collectionView.selectionIndexPaths
            .map(\.item)
            .filter { sessions.indices.contains($0) }
            .sorted()
            .map { sessions[$0].id }
    }

    private func updateSelectionActions() {
        let hasSelection = !collectionView.selectionIndexPaths.isEmpty
        toolbarItems.values.forEach { $0.isEnabled = hasSelection }
    }

    @objc private func openDoubleClickedItem(_ gesture: NSClickGestureRecognizer) {
        guard gesture.state == .ended,
              let indexPath = collectionView.indexPathForItem(at: gesture.location(in: collectionView)),
              sessions.indices.contains(indexPath.item) else { return }
        onOpen?(sessions[indexPath.item].id)
    }

    @objc private func openSelected() { if let id = selectedIDs().first { onOpen?(id) } }
    @objc private func copySelected() { if let id = selectedIDs().first { onCopy?(id) } }
    @objc private func pinSelected() { if let id = selectedIDs().first { onPin?(id) } }
    @objc private func deleteSelected() {
        let ids = selectedIDs()
        guard !ids.isEmpty, let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = ids.count == 1 ? "Delete Capture?" : "Delete \(ids.count) Captures?"
        alert.informativeText = ids.count == 1
            ? "This permanently removes the capture from history."
            : "This permanently removes the selected captures from history."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.onDelete?(ids)
        }
    }
}

extension HistoryWindowController: NSToolbarDelegate {
    nonisolated func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.open, .copy, .pin, .delete, .flexibleSpace]
    }

    nonisolated func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.open, .copy, .pin, .flexibleSpace, .delete]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        switch identifier {
        case .open: item.label = "Open"; item.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "Open"); item.action = #selector(openSelected)
        case .copy: item.label = "Copy"; item.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy"); item.action = #selector(copySelected)
        case .pin: item.label = "Pin"; item.image = NSImage(systemSymbolName: "pin", accessibilityDescription: "Pin"); item.action = #selector(pinSelected)
        case .delete: item.label = "Delete"; item.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "Delete"); item.action = #selector(deleteSelected)
        default: return nil
        }
        item.target = self
        item.isEnabled = !collectionView.selectionIndexPaths.isEmpty
        toolbarItems[identifier] = item
        return item
    }
}

private extension NSToolbarItem.Identifier {
    static let open = NSToolbarItem.Identifier("Open")
    static let copy = NSToolbarItem.Identifier("Copy")
    static let pin = NSToolbarItem.Identifier("Pin")
    static let delete = NSToolbarItem.Identifier("Delete")
}

@MainActor
private final class HistoryItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("HistoryItem")
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let thumbnailView = NSImageView()

    override func loadView() {
        view = NSVisualEffectView()
        (view as? NSVisualEffectView)?.material = .contentBackground
        view.wantsLayer = true
        view.layer?.cornerRadius = 12
        view.layer?.borderColor = NSColor.separatorColor.cgColor
        view.layer?.borderWidth = 1
        thumbnailView.imageScaling = .scaleProportionallyUpOrDown
        thumbnailView.wantsLayer = true
        thumbnailView.layer?.cornerRadius = 7
        thumbnailView.layer?.masksToBounds = true
        thumbnailView.heightAnchor.constraint(equalToConstant: 92).isActive = true
        thumbnailView.widthAnchor.constraint(equalToConstant: 168).isActive = true
        let stack = NSStackView(views: [thumbnailView, titleLabel, detailLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor), stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -8)
        ])
    }

    override var isSelected: Bool {
        didSet { view.layer?.borderColor = isSelected ? NSColor.controlAccentColor.cgColor : NSColor.separatorColor.cgColor; view.layer?.borderWidth = isSelected ? 2 : 1 }
    }

    func configure(session: HistorySummary, image: CGImage?) {
        representedObject = session
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        titleLabel.stringValue = formatter.localizedString(for: session.manifest.createdAt, relativeTo: Date())
        detailLabel.stringValue = "\(session.manifest.outputPixelWidth) × \(session.manifest.outputPixelHeight)"
        detailLabel.textColor = .secondaryLabelColor
        if let image {
            thumbnailView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        } else {
            thumbnailView.image = NSImage(systemSymbolName: "photo", accessibilityDescription: "Screenshot")
        }
        view.setAccessibilityLabel("Screenshot from \(titleLabel.stringValue), \(detailLabel.stringValue)")
    }
}
