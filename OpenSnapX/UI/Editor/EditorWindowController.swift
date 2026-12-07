import AppKit
import OSLog

private struct EditorEdits {
    var annotations: [Annotation] = []
    var ocrResults: [OCRResult] = []
    var backdrop = BackdropConfiguration()
    var isOCRSelectionActive = false
}

private struct EditorImageGeometry {
    var annotations: [Annotation]
    var resize: ImageResizeConfiguration?
}

private struct EditorPresentation {
    var annotations: [Annotation]
    var backdrop: BackdropConfiguration
}

private struct EnhancePreviewImages: @unchecked Sendable {
    var before: CGImage
    var currentContent: CGImage
    var proposedContent: CGImage
    var currentPixelSize: CGSize
    var proposedPixelSize: CGSize
}

@MainActor
final class EditorWindowController: NSWindowController, NSWindowDelegate, EditorToolbarControllerDelegate, NSMenuItemValidation {
    var isRetainedInHistory: Bool { retainsCaptureInHistory }

    private var session: CaptureSession
    private let sourceImage: CGImage
    private let historyStore: any HistoryStore
    private let renderer: any ImageRenderer
    private let ocrService: any OCRService
    private let sensitiveContentDetectionService: any SensitiveContentDetectionService
    private let screenshotEnhancementService: any ScreenshotEnhancementService
    private let exportService: ExportService
    private let exportOptionsProvider: () -> ExportOptions
    private let isSmartRedactAppleIntelligenceEnabled: () -> Bool
    private let onSessionSaved: (UUID) -> Void
    private let onDiscardCapture: (UUID) async throws -> Void
    private let retainsCaptureInHistory: Bool
    private var initialPersistence: Task<Void, Error>?
    private let canvas: EditorCanvasView
    private let toolbar: EditorToolbarController
    private let scrollView = NSScrollView()
    private var persistTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var ocrTask: Task<Void, Never>?
    private let noticePresenter = EditorNoticePresenter()
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "OpenSnapX", category: "EditorPersistence")
    private var keyMonitor: Any?
    private var mouseMonitor: Any?
    private var backdropPanelController: BackdropPanelController?
    private var smartRedactPanelController: SmartRedactPanelController?
    private var enhanceScreenshotPanelController: EnhanceScreenshotPanelController?
    private var enhancementPreparationTask: Task<Void, Never>?
    private var enhancementGeneration = UUID()
    private var enhancementProgressWindow: NSPanel?
    private var isDiscardingCapture = false
    private var isPreparingEnhancement = false
    private let stylePreferenceStore: any EditorStylePreferenceStore
    private var styleSession: EditorStyleSession?
    private var undoCoalescer = UndoCoalescer()
    private var lastSelectedIDs = Set<UUID>()
    private var shortcutPopover: NSPopover?

    init(
        session: CaptureSession,
        image: CGImage,
        historyStore: any HistoryStore,
        renderer: any ImageRenderer,
        ocrService: any OCRService,
        sensitiveContentDetectionService: any SensitiveContentDetectionService = VisionSensitiveContentDetectionService(),
        screenshotEnhancementService: any ScreenshotEnhancementService = LocalScreenshotEnhancementService(),
        exportService: ExportService,
        exportOptionsProvider: @escaping () -> ExportOptions = { ExportOptions() },
        isSmartRedactAppleIntelligenceEnabled: @escaping () -> Bool = { SettingsStore.shared.smartRedactAppleIntelligenceEnabled },
        initialPersistence: Task<Void, Error>? = nil,
        retainsCaptureInHistory: Bool = true,
        stylePreferenceStore: (any EditorStylePreferenceStore)? = nil,
        onSessionSaved: @escaping (UUID) -> Void,
        onDiscardCapture: @escaping (UUID) async throws -> Void
    ) {
        self.session = session
        sourceImage = image
        self.historyStore = historyStore
        self.renderer = renderer
        self.ocrService = ocrService
        self.sensitiveContentDetectionService = sensitiveContentDetectionService
        self.screenshotEnhancementService = screenshotEnhancementService
        self.exportService = exportService
        self.exportOptionsProvider = exportOptionsProvider
        self.isSmartRedactAppleIntelligenceEnabled = isSmartRedactAppleIntelligenceEnabled
        self.initialPersistence = initialPersistence
        self.retainsCaptureInHistory = retainsCaptureInHistory
        self.stylePreferenceStore = stylePreferenceStore ?? SettingsStore.shared
        self.onSessionSaved = onSessionSaved
        self.onDiscardCapture = onDiscardCapture
        canvas = EditorCanvasView(
            image: image,
            canvasSize: session.manifest.outputPixelSize,
            annotations: session.annotations,
            ocrResults: session.ocrResults,
            displayScale: session.manifest.displayScale
        )
        toolbar = EditorToolbarController(
            originalPixelSize: CGSize(width: image.width, height: image.height),
            currentPixelSize: session.manifest.outputPixelSize,
            displayScale: max(1, session.manifest.displayScale),
            showsLogicalImageSize: session.manifest.resize == nil
        )
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1080, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "OpenSnapX Editor"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.minSize = CGSize(width: 840, height: 520)
        super.init(window: window)
        window.delegate = self
        toolbar.delegate = self
        configureUI()
        configureStyleSession()
        for name in [NSNotification.Name.NSUndoManagerDidUndoChange, NSNotification.Name.NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(undoHistoryDidChange(_:)),
                name: name,
                object: window.undoManager
            )
        }
        canvas.onAnnotationsChanged = { [weak self] annotations, change in self?.annotationsChanged(annotations, change: change) }
        canvas.onSelectionChanged = { [weak self] selection in self?.selectionChanged(selection) }
        canvas.onTextFormattingChanged = { [weak self] style in self?.styleSession?.textFormattingChanged(style) }
        canvas.onOverlayLayoutChanged = { [weak self] in self?.styleSession?.layout() }
        canvas.onRequest = { [weak self] request in self?.handleCanvasRequest(request) }
        canvas.onOCRSelection = { [weak self] results in self?.copyOCRResults(results) }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.window?.isKeyWindow == true else { return event }
            return self.handleLocalKeyDown(event)
        }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            self.canvas.commitTextEditingIfClickIsOutside(event)
            return event
        }
    }

    required init?(coder: NSCoder) { nil }

    func show() {
        let shouldCenter = window?.isVisible != true && window?.isMiniaturized != true
        ApplicationPresentation.activateRegularApplication()
        NSApp.unhide(nil)
        showWindow(nil)
        if shouldCenter { window?.center() }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        alignWindowControls()
        DispatchQueue.main.async { [weak self] in self?.alignWindowControls() }
    }

    func windowDidResize(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.alignWindowControls()
            self?.styleSession?.layout()
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // Another editor may have changed the remembered styles meanwhile.
        styleSession?.reloadPreferences()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.alignWindowControls() }
    }

    func windowWillClose(_ notification: Notification) {
        canvas.commitTextEditing()
        shortcutPopover?.close()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        persistTask?.cancel()
        exportTask?.cancel()
        ocrTask?.cancel()
        enhancementPreparationTask?.cancel()
        finishEnhancementPreparation()
        noticePresenter.dismissImmediately()
        NotificationCenter.default.removeObserver(
            self,
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.removeObserver(self, name: NSNotification.Name.NSUndoManagerDidUndoChange, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSNotification.Name.NSUndoManagerDidRedoChange, object: nil)
        // Once the window is gone, take the capture away from the window server,
        // which otherwise keeps tens of megabytes alive per closed editor.
        let canvas = self.canvas
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            canvas.releaseContent()
            CATransaction.flush()
        }
        guard !isDiscardingCapture, retainsCaptureInHistory else { return }
        let session = self.session
        let sourceImage = self.sourceImage
        Task {
            guard (try? await waitForInitialPersistence()) != nil else { return }
            do {
                try await historyStore.save(session, source: ImagePayload(image: sourceImage))
                onSessionSaved(session.id)
            } catch {
                logger.error("Final editor save failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func configureUI() {
        guard let content = window?.contentView else { return }
        let root = NSStackView()
        root.orientation = .vertical
        root.spacing = 0
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        toolbar.loadViewIfNeeded()
        root.addArrangedSubview(toolbar.view)
        noticePresenter.attach(to: content, below: toolbar.view)
        toolbar.updateOCRState(
            hasResults: !canvas.ocrResults.isEmpty,
            isSelectionActive: canvas.isOCRSelectionActive
        )

        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.1
        scrollView.maxMagnification = 4
        let canvasBackground = NSColor.windowBackgroundColor.blended(withFraction: 0.08, of: .black) ?? .windowBackgroundColor
        let clipView = CenteredClipView()
        clipView.drawsBackground = true
        clipView.backgroundColor = canvasBackground
        scrollView.contentView = clipView
        scrollView.backgroundColor = canvasBackground
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = canvas
        root.addArrangedSubview(scrollView)

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            toolbar.view.heightAnchor.constraint(equalToConstant: 52)
        ])
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipViewBoundsChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            content.layoutSubtreeIfNeeded()
            let fit = min(
                self.scrollView.contentSize.width / self.canvas.frame.width,
                self.scrollView.contentSize.height / self.canvas.frame.height,
                1
            )
            self.scrollView.magnification = max(0.1, fit * 0.92)
            self.scrollView.contentView.scroll(to: self.scrollView.contentView.bounds.origin)
            self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
            self.updateZoom()
        }
    }

    private func configureStyleSession() {
        guard let content = window?.contentView else { return }
        let styleSession = EditorStyleSession(
            canvas: canvas,
            hostView: content,
            scrollView: scrollView,
            styleScale: currentStyleScale,
            imageSize: session.manifest.outputPixelSize,
            store: stylePreferenceStore
        )
        styleSession.onSelectTool = { [weak self] tool in self?.applyTool(tool) }
        styleSession.onColorChanged = { [weak self] color in self?.toolbar.setDisplayedColor(color) }
        self.styleSession = styleSession
        styleSession.toolChanged()
    }

    /// Canvas pixels per point: the capture's display scale times the
    /// non-destructive resize ratio, so sizes shown in points stay true.
    private var currentStyleScale: Double {
        let display = session.manifest.displayScale.isFinite ? max(1, session.manifest.displayScale) : 1
        return display * AnnotationEffects.resizeScale(
            sourcePixelSize: CGSize(width: session.manifest.pixelWidth, height: session.manifest.pixelHeight),
            outputPixelSize: session.manifest.outputPixelSize
        )
    }

    private func alignWindowControls() {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        let editorBar = toolbar.view
        editorBar.layoutSubtreeIfNeeded()
        let barCenterInWindow = editorBar.convert(
            CGPoint(x: editorBar.bounds.midX, y: editorBar.bounds.midY),
            to: nil
        ).y
        for buttonType in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(buttonType),
                  let container = button.superview else { continue }
            let centerInContainer = container.convert(CGPoint(x: 0, y: barCenterInWindow), from: nil).y
            var origin = button.frame.origin
            origin.y = (centerInContainer - button.frame.height / 2).rounded()
            button.setFrameOrigin(origin)
        }
    }

    func editorToolbar(_ toolbar: EditorToolbarController, perform command: EditorToolbarCommand) {
        switch command {
        case .copyRendered: copyRendered()
        case .saveRendered: saveRendered()
        case .shareRendered: shareRendered()
        case .undo: undo()
        case .redo: redo()
        case .clearAllEdits: clearAllEdits()
        case .discardCapture: confirmDiscardCapture()
        case let .selectTool(tool): applyTool(tool)
        case let .changeColor(color): styleSession?.setColor(color)
        case let .copyColorHex(hex):
            exportService.copyText(hex)
            noticePresenter.show("Copied \(hex)", style: .success)
        case let .resizeImage(size): applyImageResize(to: size)
        case .toggleRecognizedText: toggleRecognizedText()
        case .showBackdrop: showBackdrop()
        case .smartRedact: showSmartRedact()
        case .enhanceScreenshot: showEnhanceScreenshot()
        case .showShortcuts: showShortcutGuide()
        }
    }

    private func applyTool(_ tool: EditorTool) {
        canvas.tool = tool
        toolbar.setActiveTool(tool)
        styleSession?.toolChanged()
    }

    private func handleCanvasRequest(_ request: EditorCanvasRequest) {
        switch request {
        case let .selectTool(tool): applyTool(tool)
        case let .adjustSize(direction): styleSession?.adjustSize(direction)
        case let .paletteColor(index): styleSession?.pickQuickColor(index)
        case .showShortcuts: showShortcutGuide()
        case .escape: if canvas.tool != .select { applyTool(.select) }
        case .copyImage: copyRendered(closingWindow: false)
        }
    }

    private func showShortcutGuide() {
        if let shortcutPopover, shortcutPopover.isShown {
            shortcutPopover.close()
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = EditorShortcutGuideController()
        shortcutPopover = popover
        if let anchor = toolbar.moreToolsAnchor {
            popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        } else {
            popover.show(relativeTo: scrollView.bounds, of: scrollView, preferredEdge: .maxY)
        }
    }

    private func handleLocalKeyDown(_ event: NSEvent) -> NSEvent? {
        guard event.keyCode == 48,
              event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
              !(window?.firstResponder is NSTextView),
              !(window?.firstResponder is NSTextField) else {
            return event
        }
        let hex = (styleSession?.currentColor ?? toolbar.color).hexString
        exportService.copyText(hex)
        noticePresenter.show("Copied \(hex)", style: .success)
        return nil
    }

    @objc private func clipViewBoundsChanged() {
        updateZoom()
        styleSession?.layout()
    }

    private func updateZoom() {
        toolbar.updateZoom(scrollView.magnification)
    }

    private func applyImageResize(to requestedSize: CGSize) {
        canvas.commitTextEditing()
        let targetSize = CGSize(
            width: max(1, Int(requestedSize.width.rounded())),
            height: max(1, Int(requestedSize.height.rounded()))
        )
        let currentSize = session.manifest.outputPixelSize
        guard targetSize != currentSize else { return }

        let previous = EditorImageGeometry(
            annotations: session.annotations,
            resize: session.manifest.resize
        )
        let originalSize = CGSize(width: sourceImage.width, height: sourceImage.height)
        let resize = targetSize == originalSize
            ? nil
            : ImageResizeConfiguration(
                pixelWidth: Int(targetSize.width),
                pixelHeight: Int(targetSize.height)
            )
        let annotations = ImageResizeGeometry.scaledAnnotations(
            session.annotations,
            from: currentSize,
            to: targetSize
        )
        window?.undoManager?.registerUndo(withTarget: self) { target in
            target.replaceImageGeometry(previous)
        }
        window?.undoManager?.setActionName("Resize Image")
        applyImageGeometry(EditorImageGeometry(annotations: annotations, resize: resize))
        noticePresenter.show(
            "Resized to \(Int(targetSize.width)) × \(Int(targetSize.height)) px",
            style: .success
        )
    }

    private func replaceImageGeometry(_ geometry: EditorImageGeometry) {
        let current = EditorImageGeometry(
            annotations: session.annotations,
            resize: session.manifest.resize
        )
        window?.undoManager?.registerUndo(withTarget: self) { target in
            target.replaceImageGeometry(current)
        }
        window?.undoManager?.setActionName("Resize Image")
        applyImageGeometry(geometry)
    }

    private func applyImageGeometry(_ geometry: EditorImageGeometry) {
        session.annotations = geometry.annotations
        session.manifest.resize = geometry.resize
        canvas.resize(
            to: session.manifest.outputPixelSize,
            annotations: geometry.annotations
        )
        toolbar.updateImageSize(session.manifest.outputPixelSize, showsLogicalSize: false)
        styleSession?.styleScaleChanged(currentStyleScale, imageSize: session.manifest.outputPixelSize)
        fitCanvasAfterResize()
        schedulePersist()
    }

    private func fitCanvasAfterResize() {
        scrollView.layoutSubtreeIfNeeded()
        let fit = min(
            scrollView.contentSize.width / canvas.frame.width,
            scrollView.contentSize.height / canvas.frame.height,
            1
        )
        scrollView.magnification = min(scrollView.maxMagnification, max(scrollView.minMagnification, fit * 0.92))
        scrollView.contentView.scroll(to: scrollView.contentView.bounds.origin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        updateZoom()
    }

    /// Any undo or redo (annotations, resize, backdrop, Clear All Edits…)
    /// ends the gesture being coalesced.
    @objc private func undoHistoryDidChange(_ notification: Notification) {
        undoCoalescer.reset()
    }

    private func selectionChanged(_ selection: [Annotation]) {
        // A gesture never spans selections: recoloring A then B is two steps.
        let ids = Set(selection.map(\.id))
        if ids != lastSelectedIDs {
            lastSelectedIDs = ids
            undoCoalescer.reset()
        }
        styleSession?.selectionChanged()
    }

    /// Records an edit for Undo. Changes that share a coalescing key and
    /// arrive close together (a slider drag, held arrow keys) become one step.
    private func annotationsChanged(_ annotations: [Annotation], change: AnnotationChange) {
        let previous = session.annotations
        let undoManager = window?.undoManager
        if undoCoalescer.registersNewStep(
            for: change,
            at: Date(),
            canUndo: undoManager?.canUndo == true,
            canRedo: undoManager?.canRedo == true,
            undoActionName: undoManager?.undoActionName ?? ""
        ) {
            undoManager?.registerUndo(withTarget: self) { target in
                target.replaceAnnotations(previous, actionName: change.actionName)
            }
            undoManager?.setActionName(change.actionName)
        }
        session.annotations = annotations
        schedulePersist()
    }

    @objc private func undo() {
        canvas.commitTextEditing()
        window?.undoManager?.undo()
    }

    @objc private func redo() {
        canvas.commitTextEditing()
        window?.undoManager?.redo()
    }

    // Edit menu Undo/Redo, for when no responder before the window controller handles them.
    @objc func undo(_ sender: Any?) { undo() }
    @objc func redo(_ sender: Any?) { redo() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let undoManager = window?.undoManager else { return false }
        switch menuItem.action {
        case #selector(undo(_:)):
            menuItem.title = undoManager.undoMenuItemTitle
            return undoManager.canUndo
        case #selector(redo(_:)):
            menuItem.title = undoManager.redoMenuItemTitle
            return undoManager.canRedo
        default:
            return true
        }
    }

    private func confirmDiscardCapture() {
        guard let window, !isDiscardingCapture else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Discard Capture?"
        alert.informativeText = retainsCaptureInHistory
            ? "This permanently removes the capture from history."
            : "History is off. Closing this editor permanently discards the in-memory capture."
        alert.addButton(withTitle: "Discard").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.discardCapture()
        }
    }

    private func discardCapture() {
        guard !isDiscardingCapture else { return }
        isDiscardingCapture = true
        persistTask?.cancel()
        guard retainsCaptureInHistory else {
            window?.close()
            return
        }
        Task {
            do {
                try await waitForInitialPersistence()
                try await onDiscardCapture(session.id)
                window?.close()
            } catch {
                isDiscardingCapture = false
                present(error)
            }
        }
    }

    private func clearAllEdits() {
        let current = EditorEdits(
            annotations: session.annotations,
            ocrResults: session.ocrResults,
            backdrop: session.manifest.backdrop,
            isOCRSelectionActive: canvas.isOCRSelectionActive
        )
        guard !current.annotations.isEmpty
                || !current.ocrResults.isEmpty
                || current.backdrop != BackdropConfiguration() else {
            noticePresenter.show("Nothing to clear", style: .information)
            return
        }
        window?.undoManager?.registerUndo(withTarget: self) { target in
            target.replaceEdits(current)
        }
        window?.undoManager?.setActionName("Clear All Edits")
        applyEdits(EditorEdits())
        noticePresenter.show("Edits cleared — Undo restores them", style: .success)
    }

    private func replaceEdits(_ edits: EditorEdits) {
        let current = EditorEdits(
            annotations: session.annotations,
            ocrResults: session.ocrResults,
            backdrop: session.manifest.backdrop,
            isOCRSelectionActive: canvas.isOCRSelectionActive
        )
        window?.undoManager?.registerUndo(withTarget: self) { target in
            target.replaceEdits(current)
        }
        window?.undoManager?.setActionName("Clear All Edits")
        applyEdits(edits)
    }

    private func applyEdits(_ edits: EditorEdits) {
        session.annotations = edits.annotations
        session.ocrResults = edits.ocrResults
        session.manifest.backdrop = edits.backdrop
        canvas.replaceEdits(
            annotations: edits.annotations,
            ocrResults: edits.ocrResults,
            isOCRSelectionActive: edits.isOCRSelectionActive
        )
        toolbar.updateOCRState(
            hasResults: !edits.ocrResults.isEmpty,
            isSelectionActive: canvas.isOCRSelectionActive
        )
        schedulePersist()
    }

    @objc private func toggleRecognizedText() {
        if canvas.isOCRSelectionActive {
            canvas.isOCRSelectionActive = false
            toolbar.updateOCRState(hasResults: !canvas.ocrResults.isEmpty, isSelectionActive: false)
            noticePresenter.show("Text selection hidden", style: .information)
            return
        }
        if !canvas.ocrResults.isEmpty {
            canvas.isOCRSelectionActive = true
            toolbar.updateOCRState(hasResults: true, isSelectionActive: true)
            noticePresenter.show("Click text or drag across regions to copy", style: .tip)
            return
        }
        guard ocrTask == nil else { return }
        ocrTask = Task {
            defer { ocrTask = nil }
            do {
                let results = try await ocrService.recognize(ImagePayload(image: sourceImage))
                try Task.checkCancellation()
                session.ocrResults = results
                canvas.ocrResults = results
                canvas.isOCRSelectionActive = !results.isEmpty
                toolbar.updateOCRState(
                    hasResults: !results.isEmpty,
                    isSelectionActive: canvas.isOCRSelectionActive
                )
                schedulePersist(cancellingExport: false)
                if !results.isEmpty {
                    noticePresenter.show("Text ready — click or drag across regions to copy", style: .success)
                } else {
                    noticePresenter.show("No text recognized", style: .information)
                }
            } catch is CancellationError { }
            catch { present(error) }
        }
    }

    @objc private func showBackdrop() {
        guard let window else { return }
        if let backdropPanelController {
            backdropPanelController.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = BackdropPanelController(
            configuration: session.manifest.backdrop,
            image: sourceImage,
            imagePixelSize: session.manifest.outputPixelSize
        ) { [weak self] configuration in
            self?.session.manifest.backdrop = configuration
            self?.schedulePersist()
        }
        backdropPanelController = controller
        guard let panel = controller.window else { return }
        window.beginSheet(panel) { [weak self] _ in
            self?.backdropPanelController = nil
        }
    }

    private func showSmartRedact() {
        guard let window else { return }
        if let smartRedactPanelController {
            smartRedactPanelController.window?.makeKeyAndOrderFront(nil)
            window.makeKeyAndOrderFront(nil)
            return
        }
        canvas.commitTextEditing()
        let controller = SmartRedactPanelController(
            image: sourceImage,
            canvasSize: session.manifest.outputPixelSize,
            existingAnnotations: session.annotations,
            service: sensitiveContentDetectionService,
            allowsAppleIntelligence: isSmartRedactAppleIntelligenceEnabled(),
            displayScale: session.manifest.displayScale
        ) { [weak self] suggestions, effect in
            self?.applySmartRedactions(suggestions, effect: effect)
        }
        smartRedactPanelController = controller
        guard let panel = controller.window else { return }
        window.beginSheet(panel) { [weak self] _ in
            self?.smartRedactPanelController = nil
        }
    }

    private func applySmartRedactions(
        _ suggestions: [SensitiveContentSuggestion],
        effect: RedactionEffect
    ) {
        guard !suggestions.isEmpty else { return }
        let additions = suggestions.map { suggestion in
            Annotation(
                kind: effect.annotationKind,
                frame: suggestion.frame,
                style: AnnotationStyle(
                    strokeColor: .black,
                    fillColor: effect == .solid ? .black : nil
                )
            )
        }
        replaceAnnotations(session.annotations + additions, actionName: "Smart Redact")
        noticePresenter.show(
            "Applied \(additions.count) redaction\(additions.count == 1 ? "" : "s") — Undo restores them",
            style: .success
        )
    }

    private func showEnhanceScreenshot() {
        guard let window, !isPreparingEnhancement else { return }
        if let enhanceScreenshotPanelController {
            enhanceScreenshotPanelController.window?.makeKeyAndOrderFront(nil)
            window.makeKeyAndOrderFront(nil)
            return
        }
        canvas.commitTextEditing()
        isPreparingEnhancement = true
        let progressWindow = EnhancementProgressSheet.make(
            target: self,
            cancelAction: #selector(cancelEnhancementPreparation)
        )
        enhancementProgressWindow = progressWindow
        window.beginSheet(progressWindow)

        let currentSession = session
        let source = ImagePayload(image: sourceImage)
        let canvasSize = session.manifest.outputPixelSize
        let annotations = session.annotations
        let renderer = self.renderer
        enhancementGeneration = UUID()
        let generation = enhancementGeneration
        enhancementPreparationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let suggestion = try await screenshotEnhancementService.propose(
                    for: source,
                    canvasSize: canvasSize,
                    annotations: annotations
                )
                try Task.checkCancellation()
                let previews = try await CancellableWorker.run {
                    try Self.makeEnhancementPreviews(
                        source: source,
                        session: currentSession,
                        suggestion: suggestion,
                        renderer: renderer
                    )
                }
                try Task.checkCancellation()
                guard self.enhancementGeneration == generation else { return }
                guard self.isPreparingEnhancement, self.window?.isVisible == true else {
                    self.finishEnhancementPreparation()
                    return
                }
                self.dismissEnhancementProgressSheet()
                self.isPreparingEnhancement = false
                self.enhancementPreparationTask = nil
                let controller = EnhanceScreenshotPanelController(
                    beforeImage: previews.before,
                    currentContentImage: previews.currentContent,
                    proposedContentImage: previews.proposedContent,
                    currentContentPixelSize: previews.currentPixelSize,
                    proposedContentPixelSize: previews.proposedPixelSize,
                    suggestion: suggestion
                ) { [weak self] suggestion in
                    self?.applyEnhancement(suggestion)
                }
                self.enhanceScreenshotPanelController = controller
                guard let host = self.window, let panel = controller.window else { return }
                host.beginSheet(panel) { [weak self] _ in
                    self?.enhanceScreenshotPanelController = nil
                }
            } catch is CancellationError {
                guard self.enhancementGeneration == generation else { return }
                self.finishEnhancementPreparation()
            } catch {
                guard self.enhancementGeneration == generation else { return }
                self.finishEnhancementPreparation()
                if self.window?.isVisible == true {
                    self.present(error)
                }
            }
        }
    }

    @objc private func cancelEnhancementPreparation() {
        enhancementPreparationTask?.cancel()
        finishEnhancementPreparation()
    }

    private func finishEnhancementPreparation() {
        enhancementGeneration = UUID()
        dismissEnhancementProgressSheet()
        isPreparingEnhancement = false
        enhancementPreparationTask = nil
    }

    private func dismissEnhancementProgressSheet() {
        guard let progress = enhancementProgressWindow else { return }
        enhancementProgressWindow = nil
        if let host = progress.sheetParent {
            host.endSheet(progress)
        } else {
            progress.orderOut(nil)
        }
    }

    nonisolated private static func makeEnhancementPreviews(
        source: ImagePayload,
        session: CaptureSession,
        suggestion: ScreenshotEnhancementSuggestion,
        renderer: any ImageRenderer
    ) throws -> EnhancePreviewImages {
        var currentContentSession = session
        currentContentSession.manifest.backdrop = BackdropConfiguration()
        let currentContent = try renderer.render(
            source: source,
            session: currentContentSession,
            options: ExportOptions(flattenAnnotations: true)
        ).image
        let before = session.manifest.backdrop.isEnabled
            ? try renderer.render(source: source, session: session, options: ExportOptions()).image
            : currentContent
        var proposedContentSession = currentContentSession
        if let cropFrame = suggestion.cropFrame {
            proposedContentSession.annotations.removeAll { $0.kind == .crop }
            proposedContentSession.annotations.append(Annotation(kind: .crop, frame: cropFrame))
        }
        let proposedContent = suggestion.cropFrame == nil ? currentContent : try renderer.render(
            source: source, session: proposedContentSession, options: ExportOptions()
        ).image
        return EnhancePreviewImages(
            before: try ImageCodec.thumbnail(from: before, maximumPixelSize: 1024),
            currentContent: try ImageCodec.thumbnail(from: currentContent, maximumPixelSize: 1024),
            proposedContent: try ImageCodec.thumbnail(from: proposedContent, maximumPixelSize: 1024),
            currentPixelSize: CGSize(width: currentContent.width, height: currentContent.height),
            proposedPixelSize: CGSize(width: proposedContent.width, height: proposedContent.height)
        )
    }

    private func applyEnhancement(_ suggestion: ScreenshotEnhancementSuggestion) {
        let previous = EditorPresentation(
            annotations: session.annotations,
            backdrop: session.manifest.backdrop
        )
        window?.undoManager?.registerUndo(withTarget: self) { target in
            target.replacePresentation(previous)
        }
        window?.undoManager?.setActionName("Enhance Screenshot")
        var annotations = session.annotations
        if let cropFrame = suggestion.cropFrame {
            annotations.removeAll { $0.kind == .crop }
            annotations.append(Annotation(kind: .crop, frame: cropFrame))
        }
        applyPresentation(EditorPresentation(
            annotations: annotations,
            backdrop: suggestion.backdrop
        ))
        noticePresenter.show("Screenshot enhanced — Undo restores it", style: .success)
    }

    private func replacePresentation(_ presentation: EditorPresentation) {
        let current = EditorPresentation(
            annotations: session.annotations,
            backdrop: session.manifest.backdrop
        )
        window?.undoManager?.registerUndo(withTarget: self) { target in
            target.replacePresentation(current)
        }
        window?.undoManager?.setActionName("Enhance Screenshot")
        applyPresentation(presentation)
    }

    private func applyPresentation(_ presentation: EditorPresentation) {
        session.annotations = presentation.annotations
        session.manifest.backdrop = presentation.backdrop
        canvas.annotations = presentation.annotations
        styleSession?.selectionChanged()
        schedulePersist()
    }

    private func replaceAnnotations(_ annotations: [Annotation], actionName: String) {
        undoCoalescer.reset()
        let current = session.annotations
        window?.undoManager?.registerUndo(withTarget: self) { target in
            target.replaceAnnotations(current, actionName: actionName)
        }
        window?.undoManager?.setActionName(actionName)
        session.annotations = annotations
        canvas.annotations = annotations
        styleSession?.selectionChanged()
        schedulePersist()
    }

    @objc private func copyRendered() {
        copyRendered(closingWindow: true)
    }

    /// The toolbar Copy button finishes the capture; ⌘C with nothing selected
    /// copies and keeps editing.
    private func copyRendered(closingWindow: Bool) {
        canvas.commitTextEditing()
        exportTask?.cancel()
        exportTask = Task {
            do {
                await exportService.copy(
                    try await renderedImage(),
                    displayScale: session.manifest.displayScale
                )
                try Task.checkCancellation()
                if closingWindow {
                    window?.close()
                } else {
                    noticePresenter.show("Image copied", style: .success)
                }
            } catch is CancellationError { }
            catch { present(error) }
        }
    }

    @objc private func saveRendered() {
        canvas.commitTextEditing()
        exportTask?.cancel()
        let snapshot = session
        let source = ImagePayload(image: sourceImage)
        let renderer = self.renderer
        let options = exportOptionsProvider().normalized
        exportTask = Task {
            do {
                _ = try await exportService.save(
                    suggestedName: exportService.defaultFilename(format: options.format, date: snapshot.manifest.createdAt),
                    options: options, displayScale: snapshot.manifest.displayScale
                ) { selectedOptions in
                    try await CancellableWorker.run {
                        try renderer.render(source: source, session: snapshot, options: selectedOptions)
                    }
                }
            } catch is CancellationError { }
            catch { present(error) }
        }
    }

    @objc private func shareRendered() {
        let anchor = toolbar.sharingAnchor
        canvas.commitTextEditing()
        exportTask?.cancel()
        exportTask = Task {
            do {
                let options = exportOptionsProvider().normalized
                try await exportService.share(
                    try await renderedImage(options: options),
                    suggestedName: exportService.defaultFilename(
                        format: options.format,
                        date: session.manifest.createdAt
                    ),
                    options: options,
                    displayScale: session.manifest.displayScale,
                    relativeTo: anchor.rect,
                    of: anchor.view
                )
            } catch is CancellationError { }
            catch { present(error) }
        }
    }

    private func renderedImage(options: ExportOptions = ExportOptions()) async throws -> CGImage {
        canvas.commitTextEditing()
        let renderer = self.renderer
        let source = ImagePayload(image: sourceImage)
        let session = self.session
        return try await CancellableWorker.run {
            try renderer.render(source: source, session: session, options: options)
        }.image
    }

    private func copyOCRResults(_ results: [OCRResult]) {
        guard !results.isEmpty else { return }
        let text = results.map(\.text).joined(separator: "\n")
        exportService.copyText(text)
        if results.count == 1 {
            noticePresenter.show("Text copied", style: .success)
        } else {
            noticePresenter.show("\(results.count) text regions copied", style: .success)
        }
    }

    private func schedulePersist(cancellingExport: Bool = true) {
        if cancellingExport { exportTask?.cancel() }
        guard retainsCaptureInHistory else { return }
        persistTask?.cancel()
        let session = self.session
        persistTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled,
                  (try? await waitForInitialPersistence()) != nil,
                  !Task.isCancelled else { return }
            do {
                try await historyStore.save(session, source: ImagePayload(image: sourceImage))
                guard !Task.isCancelled else { return }
                onSessionSaved(session.id)
            } catch is CancellationError { }
            catch {
                logger.error("Could not save editor edits: \(error.localizedDescription, privacy: .private)")
                if window?.isVisible == true { noticePresenter.show("Could not save edits to History", style: .information) }
            }
        }
    }

    private func waitForInitialPersistence() async throws {
        guard let initialPersistence else { return }
        try await initialPersistence.value
        self.initialPersistence = nil
    }

    func closeWithoutPersisting() {
        isDiscardingCapture = true
        persistTask?.cancel()
        window?.close()
    }

    /// Synchronously flush any debounced edits so app termination does not lose them.
    /// Called by the coordinator during `applicationShouldTerminate`.
    func persistForTermination() async {
        canvas.commitTextEditing()
        persistTask?.cancel()
        persistTask = nil
        guard retainsCaptureInHistory, !isDiscardingCapture else { return }
        guard (try? await waitForInitialPersistence()) != nil else { return }
        do { try await historyStore.save(session, source: ImagePayload(image: sourceImage)) }
        catch { logger.error("Editor termination save failed: \(error.localizedDescription, privacy: .private)") }
    }

    private func present(_ error: Error) {
        let alert = NSAlert(error: error)
        if let window { alert.beginSheetModal(for: window) }
    }
}
