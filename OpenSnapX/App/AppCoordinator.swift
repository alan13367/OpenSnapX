import AppKit
import Carbon
import CoreGraphics
import OSLog
import ServiceManagement

@MainActor
final class HistoryPersistenceTracker {
    private var tasks: [UUID: Task<Void, Error>] = [:]

    func track(_ task: Task<Void, Error>, id: UUID) {
        tasks[id] = task
    }

    func finish(id: UUID) {
        tasks.removeValue(forKey: id)
    }

    func waitForAll() async {
        for task in Array(tasks.values) {
            _ = try? await task.value
        }
    }
}

@MainActor
final class AppCoordinator: NSObject {
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "OpenSnapX", category: "App")
    private let settings = SettingsStore.shared
    private let permissionService = ScreenPermissionService()
    private let captureService = ScreenCaptureService()
    private let historyStore: any HistoryStore = LocalHistoryStore()
    private let renderer: any ImageRenderer = CoreGraphicsImageRenderer()
    private let ocrService: any OCRService = VisionOCRService()
    private let sensitiveContentDetectionService: any SensitiveContentDetectionService = VisionSensitiveContentDetectionService()
    private let screenshotEnhancementService: any ScreenshotEnhancementService = LocalScreenshotEnhancementService()
    private let scrollingEngine: any ScrollingCaptureEngine = AccelerateScrollingCaptureEngine()
    private let exportService = ExportService()
    private let captureSoundPlayer: any CaptureSoundPlaying = SystemCaptureSoundPlayer()
    private let shortcutManager: any ShortcutManager = CarbonShortcutManager()
    private let overlayController = CaptureOverlayController()
    private let pinnedController = PinnedImageController()
    private let agentSkillInstaller: any AgentSkillInstalling = LocalAgentSkillInstaller()
    private lazy var mcpServer: any MCPServer = UnixSocketMCPServer(
        toolHandler: MCPToolService(windowService: captureService, ocrService: ocrService)
    )

    private var statusItem: NSStatusItem!
    private var onboardingController: OnboardingWindowController?
    private var settingsController: SettingsWindowController?
    private var historyController: HistoryWindowController?
    private var settingsWindowState: SettingsWindowController.RestorableState?
    private var historyWindowSize: CGSize?
    private var editorControllers: [UUID: EditorWindowController] = [:]
    private var latestEditorID: UUID?
    private var textReviewControllers: [UUID: TextReviewWindowController] = [:]
    private var scrollingController: ScrollingCaptureController?
    private var captureTask: Task<Void, Never>?
    private var historyRefreshGeneration = UUID()
    private var historyItemGenerations: [UUID: UUID] = [:]
    private var shortcutConflicts: [ShortcutAction] = []
    private let noticePresenter = AppNoticePresenter()
    private var historyCleanupTask: Task<Void, Never>?
    private var historyClearTask: Task<Void, Error>?
    private let historyPersistenceTracker = HistoryPersistenceTracker()

    private static let historyCleanupInterval: Duration = .seconds(15 * 60)

    func start() {
        NSApp.setActivationPolicy(.accessory)
        syncLaunchAtLoginStatus()
        configureStatusItem()
        mcpServer.onStatusChange = { [weak self] status in
            self?.mcpStatusDidChange(status)
        }
        if settings.mcpEnabled { mcpServer.start() }
        shortcutManager.onAction = { [weak self] action in self?.handleShortcut(action) }
        _ = registerConfiguredShortcuts()
        NotificationCenter.default.addObserver(self, selector: #selector(windowClosed), name: NSWindow.willCloseNotification, object: nil)
        startHistoryCleanupSchedule()
        if !settings.completedOnboarding { showOnboarding() }
    }

    func stop() {
        captureTask?.cancel()
        scrollingController?.cancel()
        overlayController.cancel()
        historyCleanupTask?.cancel()
        historyCleanupTask = nil
        mcpServer.stop()
        shortcutManager.unregisterAll()
    }

    /// Reconcile the stored preference with `SMAppService` on launch so a change
    /// made in System Settings → Login Items does not leave the checkbox stale.
    private func syncLaunchAtLoginStatus() {
        let enabled = SMAppService.mainApp.status == .enabled
        if enabled != settings.launchAtLogin { settings.launchAtLogin = enabled }
    }

    private func configureStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let icon = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "OpenSnapX")?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .medium))
        icon?.isTemplate = true
        statusItem.button?.image = icon
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.toolTip = "OpenSnapX"
        statusItem.menu = NSMenu(title: "OpenSnapX")
        rebuildMenuSynchronously(recent: [])
    }

    private func rebuildMenu() async {
        let recent = await historyStore.recent(limit: 5)
        rebuildMenuSynchronously(recent: recent)
    }

    private func rebuildMenuSynchronously(recent: [CaptureSession]) {
        let menu = NSMenu(title: "OpenSnapX")
        menu.addItem(captureItem("Capture Area", #selector(captureRegion), shortcut: .captureRegion))
        menu.addItem(item("Capture Window", #selector(captureWindow)))
        menu.addItem(captureItem("Capture Display", #selector(captureDisplay), shortcut: .captureDisplay))
        menu.addItem(captureItem("Scrolling Capture", #selector(captureScrolling), shortcut: .captureScrolling))
        menu.addItem(captureItem("Capture Text", #selector(captureText), shortcut: .captureText))
        menu.addItem(.separator())
        menu.addItem(captureItem("Color Picker", #selector(pickColor), shortcut: .colorPicker))
        if settings.mcpEnabled {
            menu.addItem(.separator())
            let mcpItem = item(mcpMenuTitle, #selector(showSettings))
            mcpItem.tag = 9_001
            mcpItem.image = NSImage(
                systemSymbolName: mcpServer.status.activeRequests > 0 ? "sparkles.rectangle.stack.fill" : "network",
                accessibilityDescription: "Local MCP status"
            )
            menu.addItem(mcpItem)
        }
        if !shortcutConflicts.isEmpty {
            let warning = NSMenuItem(title: "⚠ Keyboard shortcut conflict", action: #selector(showOnboarding), keyEquivalent: "")
            warning.target = self
            menu.addItem(.separator())
            menu.addItem(warning)
        }
        menu.addItem(.separator())
        if !recent.isEmpty {
            let heading = NSMenuItem(title: "Recent Captures", action: nil, keyEquivalent: "")
            heading.isEnabled = false
            menu.addItem(heading)
            let formatter = RelativeDateTimeFormatter()
            for session in recent {
                let title = "\(session.manifest.captureMode.displayName) • \(formatter.localizedString(for: session.manifest.createdAt, relativeTo: Date()))"
                let recentItem = NSMenuItem(title: title, action: #selector(openRecent(_:)), keyEquivalent: "")
                recentItem.target = self
                recentItem.representedObject = session.id.uuidString
                menu.addItem(recentItem)
            }
        }
        menu.addItem(item("History…", #selector(showHistory), key: "h"))
        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(showSettings), key: ","))
        menu.addItem(item("About OpenSnapX", #selector(showAbout)))
        menu.addItem(.separator())
        menu.addItem(item("Quit OpenSnapX", #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))
        statusItem.menu = menu
    }

    private func item(_ title: String, _ action: Selector, key: String = "", target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target ?? self
        if ["2", "3", "4", "5"].contains(key) { item.keyEquivalentModifierMask = [.command, .shift] }
        return item
    }

    private var mcpPresentationStatus: String {
        guard settings.mcpEnabled else { return "Off" }
        switch mcpServer.status.phase {
        case .stopped, .starting:
            return "Starting…"
        case let .failed(message):
            return "Error — \(message)"
        case .listening:
            if !permissionService.isAuthorized { return "Screen Access Needed" }
            if mcpServer.status.activeRequests > 0 { return "Agent Request Active…" }
            if mcpServer.status.connectedClients == 1 { return "1 Agent Connected" }
            if mcpServer.status.connectedClients > 1 {
                return "\(mcpServer.status.connectedClients) Agents Connected"
            }
            return "Ready"
        }
    }

    private var mcpMenuTitle: String { "Local MCP: \(mcpPresentationStatus)" }

    private func captureItem(_ title: String, _ selector: Selector, shortcut action: ShortcutAction) -> NSMenuItem {
        let definition = settings.shortcut(for: action)
        let key = definition.keyLabel.count == 1 ? definition.keyLabel.lowercased() : ""
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        var modifiers: NSEvent.ModifierFlags = []
        if definition.modifiers & UInt32(cmdKey) != 0 { modifiers.insert(.command) }
        if definition.modifiers & UInt32(shiftKey) != 0 { modifiers.insert(.shift) }
        if definition.modifiers & UInt32(optionKey) != 0 { modifiers.insert(.option) }
        if definition.modifiers & UInt32(controlKey) != 0 { modifiers.insert(.control) }
        item.keyEquivalentModifierMask = modifiers
        return item
    }

    @discardableResult
    private func registerConfiguredShortcuts() -> [ShortcutRegistrationResult] {
        let results = shortcutManager.register(settings.shortcutDefinitions)
        shortcutConflicts = results.filter { !$0.succeeded }.map(\.action)
        if statusItem != nil { Task { await rebuildMenu() } }
        return results
    }

    private func handleShortcut(_ action: ShortcutAction) {
        switch action {
        case .captureText: performCapture(mode: .text)
        case .captureDisplay: performCapture(mode: .display)
        case .captureRegion: performCapture(mode: .region)
        case .captureScrolling: performCapture(mode: .scrolling)
        case .colorPicker: pickColor()
        }
    }

    @objc private func captureRegion() { performCapture(mode: .region) }
    @objc private func captureWindow() { performCapture(mode: .window) }
    @objc private func captureDisplay() { performCapture(mode: .display) }
    @objc private func captureScrolling() { performCapture(mode: .scrolling) }
    @objc private func captureText() { performCapture(mode: .text) }

    @objc private func pickColor() {
        NSColorSampler().show { [weak self] color in
            Task { @MainActor [weak self] in
                guard let self, let color, let hex = AppNoticePresenter.hexString(for: color) else { return }
                self.exportService.copyText(hex)
                self.noticePresenter.showColorNotice(color: color, hex: hex)
            }
        }
    }

    private func performCapture(mode: CaptureMode) {
        guard captureTask == nil else { return }
        guard permissionService.isAuthorized else {
            showOnboarding()
            return
        }
        logger.info("Starting \(mode.rawValue, privacy: .public) capture")
        captureTask = Task {
            defer { captureTask = nil }
            do {
                let result: CaptureResult
                if mode == .display {
                    let screen = DisplayGeometry.screen(containing: NSEvent.mouseLocation) ?? NSScreen.main
                    let displayID = screen.flatMap(DisplayGeometry.displayID(for:))
                    result = try await captureService.capture(CaptureRequest(mode: .display, includeCursor: settings.includeCursor, displayID: displayID))
                } else if mode == .region || mode == .text, settings.freezeScreenWhileSelecting {
                    result = try await captureFrozenSelection(mode: mode)
                } else {
                    let candidates = mode == .window || mode == .region
                        ? try await captureService.availableWindows()
                        : []
                    let selection = try await overlayController.select(
                        mode: mode,
                        candidates: candidates
                    )
                    let request = CaptureRequest(
                        mode: selection.mode == .window ? .window : mode,
                        includeCursor: settings.includeCursor,
                        displayID: selection.displayID,
                        selection: selection.pixelRect,
                        screenSelection: selection.mode == .window || mode == .scrolling
                            ? nil
                            : selection.screenRect,
                        windowID: selection.windowID
                    )
                    if mode == .scrolling {
                        let controller = ScrollingCaptureController(captureService: captureService, engine: scrollingEngine)
                        scrollingController = controller
                        do {
                            let stitched = try await controller.start(request: request)
                            scrollingController = nil
                            let displayScale = NSScreen.screens.first {
                                DisplayGeometry.displayID(for: $0) == selection.displayID
                            }?.backingScaleFactor ?? 1
                            result = CaptureResult(
                                image: stitched.image,
                                mode: .scrolling,
                                displayScale: displayScale,
                                sourceRect: selection.pixelRect
                            )
                        } catch {
                            scrollingController = nil
                            throw error
                        }
                    } else {
                        result = try await captureService.capture(request)
                    }
                }
                try Task.checkCancellation()
                playCaptureSoundIfNeeded(for: result.mode)
                try await completeCapture(result)
            } catch is CancellationError {
                logger.debug("Capture cancelled")
            } catch OpenSnapXError.selectionCancelled {
                logger.debug("Capture cancelled")
            } catch {
                present(error)
            }
        }
    }

    /// Area/text capture against a frozen desktop: snapshot every display first, select
    /// on the frozen frames, then crop. The snapshot lives only inside this function so
    /// its frames are released as soon as the selection finishes or is cancelled.
    private func captureFrozenSelection(mode: CaptureMode) async throws -> CaptureResult {
        // The overlay needs the frames and the window list; ask for both at once.
        async let windows = mode == .region ? captureService.availableWindows() : []
        var snapshot: DesktopSnapshot?
        do {
            snapshot = try await captureService.captureDesktopSnapshot(includeCursor: settings.includeCursor)
        } catch {
            // Freezing is an enhancement: fall back to selecting on the live desktop.
            logger.error("Freeze failed, selecting on the live screen: \(error.localizedDescription, privacy: .public)")
            snapshot = nil
        }
        let candidates = try await windows
        let selection = try await overlayController.select(
            mode: mode,
            candidates: candidates,
            snapshot: snapshot
        )
        if selection.mode == .window {
            // Window snapping captures the window itself, independent of occlusion,
            // so the frozen frames are no longer needed.
            snapshot = nil
            return try await captureService.capture(CaptureRequest(
                mode: .window,
                includeCursor: settings.includeCursor,
                displayID: selection.displayID,
                selection: selection.pixelRect,
                windowID: selection.windowID
            ))
        }
        if let snapshot {
            return try captureService.crop(snapshot, to: selection.screenRect.cgRect, mode: mode)
        }
        return try await captureService.capture(CaptureRequest(
            mode: mode,
            includeCursor: settings.includeCursor,
            displayID: selection.displayID,
            selection: selection.pixelRect,
            screenSelection: selection.screenRect,
            windowID: selection.windowID
        ))
    }

    private func playCaptureSoundIfNeeded(for mode: CaptureMode) {
        guard settings.captureSoundEnabled else { return }
        switch mode {
        case .region, .window, .display:
            captureSoundPlayer.playCaptureSound()
        case .scrolling, .text:
            break
        }
    }

    private func completeCapture(_ result: CaptureResult) async throws {
        if result.mode == .text {
            try await completeTextCapture(result)
            return
        }

        if let historyClearTask {
            _ = try? await historyClearTask.value
        }
        let configuredAction = settings.postCaptureAction(for: result.mode)
        let action = configuredAction.resolvedForHistory(isEnabled: settings.isHistoryEnabled)
        let initialPersistence: Task<Void, Error>? = if settings.isHistoryEnabled {
            Task(priority: .utility) {
                _ = try await historyStore.create(from: result)
            }
        } else {
            nil
        }
        if let initialPersistence {
            historyPersistenceTracker.track(initialPersistence, id: result.id)
            observeHistoryPersistence(initialPersistence, id: result.id)
        }

        switch action {
        case .openEditor:
            openEditor(
                session: CaptureSession(captureResult: result),
                image: result.image,
                initialPersistence: initialPersistence,
                retainsCaptureInHistory: settings.isHistoryEnabled
            )
            if configuredAction == .keepInHistoryOnly, !settings.isHistoryEnabled {
                noticePresenter.showNotice("History is off — opened editor instead")
            }
        case .copyToClipboard:
            await exportService.copy(result.image, displayScale: result.displayScale)
            noticePresenter.showNotice("Image copied")
        case .keepInHistoryOnly:
            break
        case .copyRecognizedText, .reviewBeforeCopy:
            assertionFailure("Text-only post-capture action used for an image capture")
        }
    }

    private func completeTextCapture(_ result: CaptureResult) async throws {
        let results = try await ocrService.recognize(ImagePayload(image: result.image))
        let text = results.map(\.text).joined(separator: "\n")

        switch settings.postCaptureAction(for: .text) {
        case .copyRecognizedText:
            if text.isEmpty {
                noticePresenter.showNotice("No text recognized")
            } else {
                exportService.copyText(text)
                noticePresenter.showNotice("Text copied")
            }
        case .reviewBeforeCopy:
            showTextReview(text)
        case .openEditor, .copyToClipboard, .keepInHistoryOnly:
            assertionFailure("Image post-capture action used for Capture Text")
        }
    }

    private func observeHistoryPersistence(_ persistence: Task<Void, Error>, id: UUID) {
        Task {
            defer { historyPersistenceTracker.finish(id: id) }
            do {
                try await persistence.value
                refreshHistoryStatisticsIfVisible()
                await rebuildMenu()
            } catch {
                present(error)
            }
        }
    }

    private func showTextReview(_ text: String) {
        let id = UUID()
        let controller = TextReviewWindowController(
            text: text,
            onCopy: { [weak self] text in
                self?.exportService.copyText(text)
                self?.noticePresenter.showNotice("Text copied")
            },
            onClose: { [weak self] in
                self?.textReviewControllers.removeValue(forKey: id)
            }
        )
        textReviewControllers[id] = controller
        controller.show()
    }

    private func openEditor(id: UUID) {
        latestEditorID = id
        if let editor = editorControllers[id] {
            editor.show()
            return
        }
        Task {
            do {
                let (session, payload) = try await historyStore.load(id: id)
                openEditor(session: session, image: payload.image)
            } catch { present(error) }
        }
    }

    private func openEditor(
        session: CaptureSession,
        image: CGImage,
        initialPersistence: Task<Void, Error>? = nil,
        retainsCaptureInHistory: Bool = true
    ) {
        let id = session.id
        latestEditorID = id
        if let editor = editorControllers[id] {
            editor.show()
            return
        }
        let editor = EditorWindowController(
            session: session,
            image: image,
            historyStore: historyStore,
            renderer: renderer,
            ocrService: ocrService,
            sensitiveContentDetectionService: sensitiveContentDetectionService,
            screenshotEnhancementService: screenshotEnhancementService,
            exportService: exportService,
            exportOptionsProvider: { [settings] in settings.exportOptions },
            isSmartRedactAppleIntelligenceEnabled: { [settings] in
                settings.smartRedactAppleIntelligenceEnabled
            },
            initialPersistence: initialPersistence,
            retainsCaptureInHistory: retainsCaptureInHistory,
            onSessionSaved: { [weak self] id in
                self?.historySessionDidChange(id: id)
            },
            onDiscardCapture: { [weak self] id in
                guard let self else { return }
                try await self.discardCaptureFromEditor(id: id)
            }
        )
        editorControllers[id] = editor
        editor.show()
    }

    func reopenLastEditor() {
        guard let latestEditorID else { return }
        openEditor(id: latestEditorID)
    }

    @objc private func showHistory() {
        let controller = historyController ?? HistoryWindowController(historyStore: historyStore)
        controller.onOpen = { [weak self] id in self?.openEditor(id: id) }
        controller.onCopy = { [weak self] id in
            self?.withHistoryImage(id: id) { image, displayScale in
                await self?.exportService.copy(image, displayScale: displayScale)
            }
        }
        controller.onPin = { [weak self] id in
            self?.withHistoryImage(id: id) { image, displayScale in
                self?.pinnedController.pin(image, displayScale: displayScale)
            }
        }
        controller.onDelete = { [weak self] ids in self?.deleteHistory(ids: ids) }
        if historyController == nil, let historyWindowSize {
            controller.window?.setFrame(CGRect(origin: .zero, size: historyWindowSize), display: false)
        }
        historyController = controller
        controller.show()
        Task { await refreshHistoryWindow(controller) }
    }

    @objc private func showSettings() {
        let controller = settingsController ?? SettingsWindowController(
            settings: settings,
            registerShortcuts: { [weak self] in self?.registerConfiguredShortcuts() ?? [] },
            showOnboarding: { [weak self] in self?.showOnboarding() },
            historyRetentionChanged: { [weak self] _ in self?.startHistoryCleanupSchedule() },
            historyStatistics: { [weak self] in
                guard let self else { return .empty }
                return await self.historyStore.statistics()
            },
            clearHistory: { [weak self] in
                guard let self else { return }
                try await self.clearHistory()
            },
            setMCPEnabled: { [weak self] enabled in self?.setMCPEnabled(enabled) },
            installAgentSkill: { [weak self] in self?.installAgentSkill() },
            copyMCPConfiguration: { [weak self] in self?.copyMCPConfiguration() }
        )
        if settingsController == nil, let settingsWindowState { controller.restore(settingsWindowState) }
        settingsController = controller
        controller.updateMCPStatus(mcpPresentationStatus)
        controller.show()
    }

    private func startHistoryCleanupSchedule() {
        historyCleanupTask?.cancel()
        historyCleanupTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.performHistoryCleanup()
                do {
                    try await Task.sleep(for: Self.historyCleanupInterval)
                } catch {
                    return
                }
            }
        }
    }

    private func performHistoryCleanup() async {
        await historyStore.cleanup(retentionDays: settings.historyRetentionDays)
        guard !Task.isCancelled else { return }
        if let historyController, historyController.window?.isVisible == true {
            await refreshHistoryWindow(historyController)
        }
        settingsController?.refreshHistoryStatistics()
        await rebuildMenu()
    }

    private func clearHistory() async throws {
        if let historyClearTask {
            try await historyClearTask.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            try await self.performClearHistory()
        }
        historyClearTask = task
        do {
            try await task.value
            historyClearTask = nil
        } catch {
            historyClearTask = nil
            throw error
        }
    }

    private func performClearHistory() async throws {
        for editor in Array(editorControllers.values) {
            editor.closeWithoutPersisting()
        }
        editorControllers.removeAll()
        latestEditorID = nil
        await historyPersistenceTracker.waitForAll()
        try await historyStore.deleteAll()
        if let historyController {
            await refreshHistoryWindow(historyController)
        }
        refreshHistoryStatisticsIfVisible()
        await rebuildMenu()
    }

    @objc private func showOnboarding() {
        let controller = onboardingController ?? OnboardingWindowController(
            permissionService: permissionService,
            settings: settings,
            registerShortcuts: { [weak self] in self?.registerConfiguredShortcuts() ?? [] },
            setMCPEnabled: { [weak self] enabled in self?.setMCPEnabled(enabled) },
            installAgentSkill: { [weak self] in self?.installAgentSkill() },
            onFinish: { [weak self] in
                guard let self else { return }
                self.settings.completedOnboarding = true
                _ = self.registerConfiguredShortcuts()
                Task { await self.rebuildMenu() }
            }
        )
        onboardingController = controller
        controller.show()
    }

    private func setMCPEnabled(_ enabled: Bool) {
        settings.mcpEnabled = enabled
        if enabled { mcpServer.start() }
        else { mcpServer.stop() }
        settingsController?.updateMCPStatus(mcpPresentationStatus)
        onboardingController?.updateMCPEnabled(enabled)
        Task { await rebuildMenu() }
    }

    private func mcpStatusDidChange(_: MCPServerStatus) {
        settingsController?.updateMCPStatus(mcpPresentationStatus)
        guard let mcpItem = statusItem.menu?.item(withTag: 9_001) else { return }
        mcpItem.title = mcpMenuTitle
        mcpItem.image = NSImage(
            systemSymbolName: mcpServer.status.activeRequests > 0 ? "sparkles.rectangle.stack.fill" : "network",
            accessibilityDescription: "Local MCP status"
        )
    }

    private func installAgentSkill() {
        let choice = NSAlert()
        choice.messageText = "Install the OpenSnapX OCR agent skill"
        choice.informativeText = "Install globally for all projects, or choose a specific project. OpenSnapX will ask you to select the destination before writing files."
        choice.addButton(withTitle: "Install Globally")
        choice.addButton(withTitle: "Install in Project")
        choice.addButton(withTitle: "Cancel")

        let scope: AgentSkillInstallScope
        switch choice.runModal() {
        case .alertFirstButtonReturn: scope = .global
        case .alertSecondButtonReturn: scope = .project
        default: return
        }

        do {
            guard let destination = try agentSkillInstaller.install(
                scope: scope,
                presentingWindow: settingsController?.window ?? onboardingController?.window
            ) else { return }
            copyToPasteboard(LocalAgentSkillInstaller.mcpConfiguration(for: destination))
            let confirmation = NSAlert()
            confirmation.messageText = "Agent skill installed"
            confirmation.informativeText = "Installed at \(destination.path). An MCP client configuration using its connector has been copied to the clipboard."
            confirmation.runModal()
        } catch {
            present(error)
        }
    }

    private func copyMCPConfiguration() {
        let destination = LocalAgentSkillInstaller.globalSkillsDirectory
            .appendingPathComponent("opensnapx-ocr", isDirectory: true)
        copyToPasteboard(LocalAgentSkillInstaller.mcpConfiguration(for: destination))
        noticePresenter.showNotice("MCP configuration copied")
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func showAbout() {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "OpenSnapX",
            .applicationVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
            .credits: NSAttributedString(string: "Native, private, and open source. Licensed under GPLv3.")
        ])
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openRecent(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let id = UUID(uuidString: value) else { return }
        openEditor(id: id)
    }

    private func withHistoryImage(
        id: UUID,
        action: @escaping (CGImage, Double) async -> Void
    ) {
        Task {
            do {
                let (session, payload) = try await historyStore.load(id: id)
                let renderer = self.renderer
                let rendered = try await Task.detached(priority: .userInitiated) {
                    try renderer.render(source: payload, session: session, options: ExportOptions()).image
                }.value
                await action(rendered, session.manifest.displayScale)
            } catch { present(error) }
        }
    }

    private func deleteHistory(ids: [UUID]) {
        Task {
            for id in ids {
                try? await historyStore.delete(id: id)
            }
            if let historyController { await refreshHistoryWindow(historyController) }
            refreshHistoryStatisticsIfVisible()
            await rebuildMenu()
        }
    }

    private func discardCaptureFromEditor(id: UUID) async throws {
        try await historyStore.delete(id: id)
        editorControllers.removeValue(forKey: id)
        if latestEditorID == id { latestEditorID = nil }
        if let historyController { await refreshHistoryWindow(historyController) }
        refreshHistoryStatisticsIfVisible()
        await rebuildMenu()
    }

    private func refreshHistoryWindow(_ controller: HistoryWindowController) async {
        let generation = UUID()
        historyRefreshGeneration = generation
        let summaries = await historyStore.summaries()
        guard historyRefreshGeneration == generation else { return }
        controller.update(summaries)
    }

    private func historySessionDidChange(id: UUID) {
        refreshHistoryStatisticsIfVisible()
        guard let controller = historyController, controller.window?.isVisible == true else { return }
        let generation = UUID()
        historyItemGenerations[id] = generation
        Task {
            defer {
                if historyItemGenerations[id] == generation { historyItemGenerations[id] = nil }
            }
            guard let session = try? await historyStore.summary(id: id),
                  let thumbnail = try? await historyStore.thumbnail(id: id),
                  let current = try? await historyStore.summary(id: id),
                  current.thumbnailKey == session.thumbnailKey,
                  historyItemGenerations[id] == generation else { return }
            // A previously started full refresh must not overwrite this newer item.
            historyRefreshGeneration = UUID()
            if !controller.update(session: session, thumbnail: thumbnail.image) {
                await refreshHistoryWindow(controller)
            }
        }
    }

    private func refreshHistoryStatisticsIfVisible() {
        guard settingsController?.window?.isVisible == true else { return }
        settingsController?.refreshHistoryStatistics()
    }

    /// Flush debounced editor saves so termination does not lose the last ~350ms of edits.
    func prepareForTermination() async {
        for editor in Array(editorControllers.values) {
            await editor.persistForTermination()
        }
        await historyPersistenceTracker.waitForAll()
    }

    private func present(_ error: Error) {
        logger.error("Presenting error: \(error.localizedDescription, privacy: .public)")
        let alert = NSAlert(error: error)
        if let window = NSApp.keyWindow ?? settingsController?.window ?? historyController?.window {
            alert.beginSheetModal(for: window)
        } else {
            // Accessory app with no key window: non-blocking floating alert, never runModal.
            alert.window.level = .floating
            NSApp.activate(ignoringOtherApps: true)
            alert.window.center()
            alert.window.orderFrontRegardless()
            Task {
                try? await Task.sleep(for: .seconds(6))
                alert.window.orderOut(nil)
            }
        }
    }

    /// Settings, History and Onboarding are opened rarely but hold megabytes of
    /// views and thumbnails, so a closed one is rebuilt the next time it is needed.
    private func releaseController(of closedWindow: NSWindow) {
        // After the current event: the controller may be the one closing its window.
        DispatchQueue.main.async { [weak self] in
            guard let self, !closedWindow.isVisible else { return }
            if closedWindow === self.settingsController?.window {
                self.settingsWindowState = self.settingsController?.restorableState
                self.settingsController = nil
            } else if closedWindow === self.historyController?.window {
                self.historyWindowSize = closedWindow.frame.size
                self.historyController = nil
            } else if closedWindow === self.onboardingController?.window {
                self.onboardingController = nil
            }
        }
    }

    @objc private func windowClosed(_ notification: Notification) {
        if let closedWindow = notification.object as? NSWindow,
           let closedEditor = editorControllers.first(where: { $0.value.window === closedWindow }) {
            let closedEditorID = closedEditor.key
            editorControllers.removeValue(forKey: closedEditorID)
            if latestEditorID == closedEditorID, !closedEditor.value.isRetainedInHistory {
                latestEditorID = nil
            }
        }
        if let closedWindow = notification.object as? NSWindow { releaseController(of: closedWindow) }
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            let hasRegularWindow = NSApp.windows.contains { $0.isVisible && !($0 is NSPanel && $0.styleMask.contains(.nonactivatingPanel)) }
            if !hasRegularWindow, latestEditorID == nil { NSApp.setActivationPolicy(.accessory) }
        }
    }
}
