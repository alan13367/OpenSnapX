import AppKit
import ServiceManagement

@MainActor
final class SettingsWindowController: NSWindowController {
    private let settings: SettingsStore
    private let registerShortcuts: () -> [ShortcutRegistrationResult]
    private let showOnboarding: () -> Void
    private let historyRetentionChanged: (Int) -> Void
    private let historyStatistics: () async -> HistoryStatistics
    private let clearHistory: () async throws -> Void
    private let setMCPEnabled: (Bool) -> Void
    private let installAgentSkill: () -> Void
    private let copyMCPConfiguration: () -> Void
    private let permissionService = ScreenPermissionService()

    private let retention = NSPopUpButton()
    private let cursor = NSButton(checkboxWithTitle: "Include the pointer in captures", target: nil, action: nil)
    private let captureSound = NSButton(checkboxWithTitle: "Play a sound after capture", target: nil, action: nil)
    private let freezeScreen = NSButton(checkboxWithTitle: "Freeze screen while selecting", target: nil, action: nil)
    private let launch = NSButton(checkboxWithTitle: "Launch OpenSnapX at login", target: nil, action: nil)
    private let historyStorageLabel = NSTextField(labelWithString: "Calculating…")
    private let clearHistoryButton = NSButton(title: "Clear History…", target: nil, action: nil)
    private let exportFormat = NSPopUpButton()
    private let jpegQuality = NSSlider(value: 95, minValue: 10, maxValue: 100, target: nil, action: nil)
    private let jpegQualityLabel = NSTextField(labelWithString: "95%")
    private var jpegQualitySeparator: NSView?
    private var jpegQualityRow: NSView?
    private let mcpEnabled = NSButton(checkboxWithTitle: "Enable local MCP for AI agents", target: nil, action: nil)
    private let mcpStatus = NSTextField(labelWithString: "Off")
    private let smartRedactAppleIntelligence = NSButton(
        checkboxWithTitle: "Use Apple Intelligence for Smart Redact suggestions",
        target: nil,
        action: nil
    )
    private var shortcutRecorders: [ShortcutAction: ShortcutRecorderControl] = [:]
    private var shortcutStatusLabels: [ShortcutAction: NSTextField] = [:]
    private var postCaptureActionPopUps: [CaptureMode: NSPopUpButton] = [:]
    private var settingsPanes: [NSToolbarItem.Identifier: NSView] = [:]
    private var historyStatisticsTask: Task<Void, Never>?

    private static let historyRetentionOptions: [(title: String, days: Int)] = [
        ("Off — Keep Existing", SettingsStore.disabledHistoryRetentionDays),
        ("1 day", 1),
        ("7 days", 7),
        ("30 days", 30),
        ("Forever", 0)
    ]

    init(
        settings: SettingsStore,
        registerShortcuts: @escaping () -> [ShortcutRegistrationResult],
        showOnboarding: @escaping () -> Void,
        historyRetentionChanged: @escaping (Int) -> Void = { _ in },
        historyStatistics: @escaping () async -> HistoryStatistics = { .empty },
        clearHistory: @escaping () async throws -> Void = {},
        setMCPEnabled: @escaping (Bool) -> Void,
        installAgentSkill: @escaping () -> Void,
        copyMCPConfiguration: @escaping () -> Void
    ) {
        self.settings = settings
        self.registerShortcuts = registerShortcuts
        self.showOnboarding = showOnboarding
        self.historyRetentionChanged = historyRetentionChanged
        self.historyStatistics = historyStatistics
        self.clearHistory = clearHistory
        self.setMCPEnabled = setMCPEnabled
        self.installAgentSkill = installAgentSkill
        self.copyMCPConfiguration = copyMCPConfiguration

        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 760, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "OpenSnapX Settings"
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 720, height: 520)
        window.backgroundColor = .windowBackgroundColor
        super.init(window: window)
        configure()
    }

    required init?(coder: NSCoder) { nil }

    func show() {
        ApplicationPresentation.activateRegularApplication()
        showWindow(nil)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refreshShortcutStatuses(registerShortcuts())
        refreshHistoryStatistics()
    }

    private func configure() {
        guard let content = window?.contentView else { return }

        configureControls()

        let generalPane = makeGeneralPane()
        let actionsPane = makeActionsPane()
        settingsPanes = [
            .generalSettings: generalPane,
            .captureActions: actionsPane
        ]
        refreshHistoryDependentActions()
        for pane in settingsPanes.values {
            pane.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(pane)
            NSLayoutConstraint.activate([
                pane.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                pane.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                pane.topAnchor.constraint(equalTo: content.topAnchor),
                pane.bottomAnchor.constraint(equalTo: content.bottomAnchor)
            ])
        }
        showSettingsPane(.generalSettings)

        let toolbar = NSToolbar(identifier: "SettingsToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.selectedItemIdentifier = .generalSettings
        window?.toolbar = toolbar
        window?.toolbarStyle = .preference
    }

    private func makeGeneralPane() -> NSView {
        let header = makeHeader(
            title: "Settings",
            subtitle: "Make OpenSnapX fit the way you capture."
        )
        let captureSection = makeCaptureSection()
        let exportSection = makeExportSection()
        let smartRedactSection = makeSmartRedactSection()
        let mcpSection = makeMCPSection()
        let shortcutSection = makeShortcutSection()
        let footer = makeFooter()

        let views = [header, captureSection, exportSection, smartRedactSection, mcpSection, shortcutSection, footer]
        for view in views {
            view.setContentHuggingPriority(.required, for: .vertical)
            view.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        return scrollablePane(root: verticalStack([
            header,
            separator(),
            captureSection,
            separator(),
            exportSection,
            separator(),
            smartRedactSection,
            separator(),
            mcpSection,
            separator(),
            shortcutSection,
            separator(),
            footer
        ], spacing: 14))
    }

    private func makeActionsPane() -> NSView {
        let header = makeHeader(
            title: "Actions",
            subtitle: "Choose what OpenSnapX does after each type of capture."
        )
        let actionSection = makePostCaptureActionSection()
        for view in [header, actionSection] {
            view.setContentHuggingPriority(.required, for: .vertical)
            view.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        return scrollablePane(root: verticalStack([
            header,
            separator(),
            actionSection
        ], spacing: 14))
    }

    private func makeHeader(title: String, subtitle: String) -> NSView {
        let appIcon = NSImageView(image: NSApp.applicationIconImage)
        appIcon.imageScaling = .scaleProportionallyUpOrDown
        appIcon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            appIcon.widthAnchor.constraint(equalToConstant: 56),
            appIcon.heightAnchor.constraint(equalToConstant: 56)
        ])

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 28, weight: .bold)
        let subtitleLabel = NSTextField(labelWithString: subtitle)
        subtitleLabel.font = .systemFont(ofSize: 13)
        subtitleLabel.textColor = .secondaryLabelColor
        let labels = verticalStack([titleLabel, subtitleLabel], spacing: 4)
        labels.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = horizontalStack([appIcon, labels], spacing: 16)
        header.alignment = .centerY
        labels.trailingAnchor.constraint(equalTo: header.trailingAnchor).isActive = true
        return header
    }

    private func scrollablePane(root: NSStackView) -> NSView {
        let documentView = SettingsDocumentView()
        documentView.translatesAutoresizingMaskIntoConstraints = false
        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = documentView

        root.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(root)
        NSLayoutConstraint.activate([
            documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            root.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 36),
            root.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -36),
            root.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 32),
            root.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -24)
        ])
        for view in root.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }
        return scrollView
    }

    private func configureControls() {
        retention.addItems(withTitles: Self.historyRetentionOptions.map(\.title))
        retention.selectItem(
            at: Self.historyRetentionOptions.firstIndex {
                $0.days == settings.historyRetentionDays
            } ?? 2
        )
        cursor.state = settings.includeCursor ? .on : .off
        captureSound.state = settings.captureSoundEnabled ? .on : .off
        freezeScreen.state = settings.freezeScreenWhileSelecting ? .on : .off
        freezeScreen.toolTip = "Captures the screen before you drag, so menus and tooltips stay put, and shows a magnifier while selecting an area"
        freezeScreen.setAccessibilityLabel("Freeze screen while selecting")
        freezeScreen.setAccessibilityHelp(freezeScreen.toolTip)
        // SMAppService is the source of truth; the stored bool can drift if the
        // user toggles Login Items in System Settings. Reconcile on every open.
        let loginEnabled = SMAppService.mainApp.status == .enabled
        if loginEnabled != settings.launchAtLogin { settings.launchAtLogin = loginEnabled }
        launch.state = loginEnabled ? .on : .off
        mcpEnabled.state = settings.mcpEnabled ? .on : .off
        smartRedactAppleIntelligence.state = settings.smartRedactAppleIntelligenceEnabled ? .on : .off
        exportFormat.addItems(withTitles: ExportFormat.allCases.map(\.displayName))
        exportFormat.selectItem(at: ExportFormat.allCases.firstIndex(of: settings.exportFormat) ?? 0)
        jpegQuality.doubleValue = settings.jpegQuality * 100

        retention.target = self
        retention.action = #selector(historyRetentionSelectionChanged)
        for control in [cursor, captureSound, freezeScreen] {
            control.target = self
            control.action = #selector(preferencesChanged)
        }
        launch.target = self
        launch.action = #selector(launchAtLoginChanged)
        clearHistoryButton.target = self
        clearHistoryButton.action = #selector(clearHistoryRequested)
        exportFormat.target = self
        exportFormat.action = #selector(exportPreferencesChanged)
        jpegQuality.target = self
        jpegQuality.action = #selector(exportPreferencesChanged)
        jpegQuality.isContinuous = true
        mcpEnabled.target = self
        mcpEnabled.action = #selector(mcpEnabledChanged)
        smartRedactAppleIntelligence.target = self
        smartRedactAppleIntelligence.action = #selector(smartRedactAppleIntelligenceChanged)

        retention.controlSize = .regular
        retention.widthAnchor.constraint(equalToConstant: 220).isActive = true
        historyStorageLabel.font = .systemFont(ofSize: 11)
        historyStorageLabel.textColor = .secondaryLabelColor
        historyStorageLabel.alignment = .right
        historyStorageLabel.lineBreakMode = .byTruncatingMiddle
        historyStorageLabel.setAccessibilityLabel("History storage usage")
        clearHistoryButton.bezelStyle = .rounded
        clearHistoryButton.isEnabled = false
        clearHistoryButton.toolTip = "Permanently delete all captures from History"
        clearHistoryButton.setAccessibilityHelp(clearHistoryButton.toolTip)
        exportFormat.widthAnchor.constraint(equalToConstant: 220).isActive = true
        exportFormat.setAccessibilityLabel("Default save format")
        jpegQuality.widthAnchor.constraint(equalToConstant: 168).isActive = true
        jpegQuality.setAccessibilityLabel("JPEG quality")
        jpegQualityLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        jpegQualityLabel.alignment = .right
        jpegQualityLabel.widthAnchor.constraint(equalToConstant: 44).isActive = true
        updateExportControls()
    }

    private func makeCaptureSection() -> NSView {
        let heading = sectionHeading(
            "Capture",
            detail: "Configure what happens after capture in the Actions tab.",
            symbol: "camera.viewfinder",
            color: .systemBlue
        )

        let storageControls = horizontalStack([historyStorageLabel, clearHistoryButton], spacing: 10)
        storageControls.widthAnchor.constraint(equalToConstant: 300).isActive = true
        let options = verticalStack([
            preferenceRow(
                "History retention",
                detail: "Off stops saving new captures but keeps existing History",
                control: retention
            ),
            insetSeparator(),
            preferenceRow(
                "History storage",
                detail: "Captures stay in the app container until cleared or expired",
                control: storageControls
            )
        ], spacing: 0)

        cursor.font = .systemFont(ofSize: 13)
        captureSound.font = .systemFont(ofSize: 13)
        launch.font = .systemFont(ofSize: 13)
        freezeScreen.font = .systemFont(ofSize: 13)
        cursor.widthAnchor.constraint(equalToConstant: 210).isActive = true
        let checkSpacer = NSView()
        checkSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let captureChecks = horizontalStack([cursor, captureSound, checkSpacer], spacing: 24)
        captureChecks.edgeInsets = NSEdgeInsets(top: 4, left: 34, bottom: 0, right: 0)

        let launchSpacer = NSView()
        launchSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let launchRow = horizontalStack([launch, launchSpacer], spacing: 0)
        launchRow.edgeInsets = NSEdgeInsets(top: 0, left: 34, bottom: 0, right: 0)
        let freezeSpacer = NSView()
        freezeSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let freezeRow = horizontalStack([freezeScreen, freezeSpacer], spacing: 0)
        freezeRow.edgeInsets = NSEdgeInsets(top: 0, left: 34, bottom: 0, right: 0)
        let checks = verticalStack([captureChecks, freezeRow, launchRow], spacing: 8)

        return verticalStack([heading, options, checks], spacing: 10)
    }

    private func makeExportSection() -> NSView {
        let heading = sectionHeading(
            "Export",
            detail: "Save can override these defaults per export. Share uses a sandboxed temporary export deleted after ten minutes.",
            symbol: "square.and.arrow.up",
            color: .systemTeal
        )
        let qualityControls = horizontalStack([jpegQuality, jpegQualityLabel], spacing: 8)
        qualityControls.widthAnchor.constraint(equalToConstant: 220).isActive = true
        let qualitySeparator = insetSeparator()
        let qualityRow = preferenceRow(
            "JPEG quality",
            detail: "Used when saving or sharing JPEG files",
            control: qualityControls
        )
        jpegQualitySeparator = qualitySeparator
        jpegQualityRow = qualityRow
        let options = verticalStack([
            preferenceRow(
                "Default format",
                detail: "PNG is lossless; JPEG produces smaller files",
                control: exportFormat
            ),
            qualitySeparator,
            qualityRow
        ], spacing: 0)
        updateExportControls()
        return verticalStack([heading, options], spacing: 10)
    }

    private func makePostCaptureActionSection() -> NSView {
        let heading = sectionHeading(
            "After Capture",
            detail: "When History is on, image captures remain editable until they expire. When it is off, copied images and editor sessions are not retained. Capture Text is never saved.",
            symbol: "bolt.fill",
            color: .systemOrange
        )

        var rows: [NSView] = []
        for (index, mode) in CaptureMode.allCases.enumerated() {
            if index > 0 { rows.append(insetSeparator()) }
            rows.append(postCaptureActionRow(for: mode))
        }
        return verticalStack([heading, verticalStack(rows, spacing: 0)], spacing: 10)
    }

    private func postCaptureActionRow(for mode: CaptureMode) -> NSView {
        let popUp = NSPopUpButton()
        popUp.controlSize = .regular
        popUp.widthAnchor.constraint(equalToConstant: 220).isActive = true
        popUp.target = self
        popUp.action = #selector(postCaptureActionChanged(_:))
        popUp.setAccessibilityLabel("Action after \(mode.displayName)")

        for action in PostCaptureAction.availableActions(for: mode) {
            let item = NSMenuItem(title: action.title, action: nil, keyEquivalent: "")
            item.representedObject = action.rawValue
            if action == .keepInHistoryOnly {
                item.isEnabled = settings.isHistoryEnabled
            }
            popUp.menu?.addItem(item)
        }
        let selectedAction = settings.postCaptureAction(for: mode)
        popUp.selectItem(withTitle: selectedAction.title)
        postCaptureActionPopUps[mode] = popUp

        let detail: String
        switch mode {
        case .region: detail = "After selecting an area"
        case .window: detail = "After capturing a window, including one selected with Space"
        case .display: detail = "After capturing an entire display"
        case .scrolling: detail = "After completing a scrolling capture"
        case .text: detail = "Copy OCR immediately or review and correct it first"
        }
        return preferenceRow(mode.displayName, detail: detail, control: popUp)
    }

    private func makeSmartRedactSection() -> NSView {
        let heading = sectionHeading(
            "Smart Redact",
            detail: "Editor review that finds sensitive text and faces on this Mac. Turn off Apple Intelligence to keep Vision and pattern matching only.",
            symbol: "eye.slash",
            color: .systemOrange
        )
        smartRedactAppleIntelligence.font = .systemFont(ofSize: 13)
        smartRedactAppleIntelligence.toolTip = "When available on macOS 26 or later, Smart Redact may use Apple's on-device Foundation Model for additional suggestions. Recognized text stays on this Mac."
        smartRedactAppleIntelligence.setAccessibilityHelp(smartRedactAppleIntelligence.toolTip)
        let row = horizontalStack([smartRedactAppleIntelligence], spacing: 10)
        row.edgeInsets = NSEdgeInsets(top: 4, left: 34, bottom: 0, right: 0)
        return verticalStack([heading, row], spacing: 8)
    }

    private func makeMCPSection() -> NSView {
        let heading = sectionHeading(
            "AI Agents",
            detail: "Optional local MCP access for window OCR by clients running as your macOS user, without per-request confirmation. Captures are not added to history.",
            symbol: "network",
            color: .systemGreen
        )

        mcpEnabled.font = .systemFont(ofSize: 13)
        mcpEnabled.toolTip = "Allow local MCP clients running as your macOS user to list and capture non-focused windows. Responses are buffered within limits; stalled readers are disconnected after 30 seconds."
        mcpEnabled.setAccessibilityHelp(mcpEnabled.toolTip)
        mcpStatus.font = .systemFont(ofSize: 11, weight: .medium)
        mcpStatus.alignment = .right
        mcpStatus.lineBreakMode = .byTruncatingMiddle
        mcpStatus.widthAnchor.constraint(equalToConstant: 180).isActive = true
        let statusSpacer = NSView()
        statusSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let statusRow = horizontalStack([mcpEnabled, statusSpacer, mcpStatus], spacing: 10)
        statusRow.edgeInsets = NSEdgeInsets(top: 4, left: 34, bottom: 0, right: 0)

        let install = NSButton(title: "Install Agent Skill…", target: self, action: #selector(installSkill))
        install.bezelStyle = .rounded
        install.toolTip = "Install globally by default, or choose a project-specific .agents/skills folder"
        install.setAccessibilityHelp(install.toolTip)
        let copy = NSButton(title: "Copy Global Config", target: self, action: #selector(copyConfiguration))
        copy.bezelStyle = .rounded
        copy.toolTip = "Copy a client configuration for the default global skill location"
        copy.setAccessibilityHelp(copy.toolTip)
        let privacy = NSButton(title: "Screen Recording Settings…", target: self, action: #selector(openScreenRecordingSettings))
        privacy.bezelStyle = .rounded
        let buttonSpacer = NSView()
        buttonSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = horizontalStack([buttonSpacer, privacy, copy, install], spacing: 8)

        return verticalStack([heading, statusRow, buttons], spacing: 8)
    }

    private func makeShortcutSection() -> NSView {
        let heading = sectionHeading(
            "Keyboard shortcuts",
            detail: "Apple’s ⌘⇧3/4/5 actions can run at the same time. To use those combinations only with OpenSnapX, disable their matches in Apple’s Screenshot settings.",
            symbol: "command",
            color: .systemPurple
        )

        var rows: [NSView] = []
        for (index, action) in ShortcutAction.presentationOrder.enumerated() {
            if index > 0 { rows.append(insetSeparator()) }
            rows.append(shortcutRow(for: action))
        }
        let shortcuts = verticalStack(rows, spacing: 0)

        let appleSettings = NSButton(title: "Apple Screenshot Settings…", target: self, action: #selector(openKeyboardSettings))
        appleSettings.bezelStyle = .rounded
        appleSettings.toolTip = "In Keyboard Shortcuts, select Screenshots and turn off the shortcuts assigned to OpenSnapX"
        appleSettings.setAccessibilityHelp(appleSettings.toolTip)

        let reset = NSButton(title: "Restore Shortcut Defaults", target: self, action: #selector(resetShortcuts))
        reset.bezelStyle = .rounded

        let buttonSpacer = NSView()
        buttonSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = horizontalStack([buttonSpacer, reset, appleSettings], spacing: 8)

        return verticalStack([heading, shortcuts, buttons], spacing: 10)
    }

    private func makeFooter() -> NSView {
        let rerun = NSButton(title: "Run Onboarding Again…", target: self, action: #selector(rerunOnboarding))
        rerun.bezelStyle = .rounded
        rerun.toolTip = "Review screen access, local MCP, and keyboard shortcut setup"
        rerun.setAccessibilityHelp(rerun.toolTip)

        let note = NSTextField(labelWithString: "Screen access, local MCP, and shortcut setup")
        note.font = .systemFont(ofSize: 11)
        note.textColor = .tertiaryLabelColor

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return horizontalStack([rerun, note, spacer], spacing: 10)
    }

    private func preferenceRow(_ title: String, detail: String, control: NSView) -> NSView {
        let labels = flexibleLabelColumn(title: title, detail: detail)
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = horizontalStack([labels, control], spacing: 16)
        row.distribution = .fill
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 6, left: 34, bottom: 6, right: 0)
        row.setContentHuggingPriority(.required, for: .vertical)
        row.setContentCompressionResistancePriority(.required, for: .vertical)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        return row
    }

    private func flexibleLabelColumn(title: String, detail: String) -> NSStackView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let detailLabel = NSTextField(wrappingLabelWithString: detail)
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.toolTip = detail
        detailLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let labels = verticalStack([titleLabel, detailLabel], spacing: 2)
        labels.setContentHuggingPriority(.defaultLow, for: .horizontal)
        labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return labels
    }

    private func shortcutRow(for action: ShortcutAction) -> NSView {
        let icon = symbolView(action.symbolName, size: 14, color: .secondaryLabelColor)

        let labels = flexibleLabelColumn(title: action.title, detail: action.detail)

        let recorder = ShortcutRecorderControl(shortcut: settings.shortcut(for: action))
        recorder.onChange = { [weak self] shortcut in
            guard let self else { return }
            self.settings.setShortcut(shortcut, for: action)
            self.refreshShortcutStatuses(self.registerShortcuts())
        }
        recorder.widthAnchor.constraint(equalToConstant: 126).isActive = true
        shortcutRecorders[action] = recorder

        let status = NSTextField(labelWithString: "")
        status.font = .systemFont(ofSize: 11, weight: .medium)
        status.alignment = .left
        status.lineBreakMode = .byTruncatingTail
        status.widthAnchor.constraint(equalToConstant: 96).isActive = true
        shortcutStatusLabels[action] = status

        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        recorder.setContentHuggingPriority(.required, for: .horizontal)
        recorder.setContentCompressionResistancePriority(.required, for: .horizontal)
        status.setContentHuggingPriority(.required, for: .horizontal)
        status.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = horizontalStack([icon, labels, recorder, status], spacing: 10)
        row.distribution = .fill
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        row.setContentHuggingPriority(.required, for: .vertical)
        row.setContentCompressionResistancePriority(.required, for: .vertical)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 47).isActive = true
        return row
    }

    private func sectionHeading(_ title: String, detail: String, symbol: String, color: NSColor) -> NSView {
        let icon = symbolView(symbol, size: 17, color: color)
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        let detailLabel = NSTextField(wrappingLabelWithString: detail)
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.maximumNumberOfLines = 2
        let labels = verticalStack([titleLabel, detailLabel], spacing: 3)
        labels.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let heading = horizontalStack([icon, labels], spacing: 10)
        heading.alignment = .top
        labels.trailingAnchor.constraint(equalTo: heading.trailingAnchor).isActive = true
        return heading
    }

    private func symbolView(_ name: String, size: CGFloat, color: NSColor) -> NSImageView {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage()
        let view = NSImageView(image: image)
        view.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
        view.contentTintColor = color
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalToConstant: 24).isActive = true
        view.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return view
    }

    private func verticalStack(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        for view in views { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }

    private func horizontalStack(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        return stack
    }

    private func separator() -> NSBox {
        let separator = NSBox()
        separator.boxType = .separator
        return separator
    }

    private func insetSeparator() -> NSView {
        let container = NSView()
        let line = separator()
        line.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 34),
            line.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            line.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            container.heightAnchor.constraint(equalToConstant: 1)
        ])
        return container
    }

    @objc private func preferencesChanged() {
        settings.includeCursor = cursor.state == .on
        settings.captureSoundEnabled = captureSound.state == .on
        settings.freezeScreenWhileSelecting = freezeScreen.state == .on
    }

    @objc private func exportPreferencesChanged() {
        guard ExportFormat.allCases.indices.contains(exportFormat.indexOfSelectedItem) else { return }
        settings.exportFormat = ExportFormat.allCases[exportFormat.indexOfSelectedItem]
        settings.jpegQuality = jpegQuality.doubleValue / 100
        updateExportControls()
    }

    private func updateExportControls() {
        jpegQuality.doubleValue = settings.jpegQuality * 100
        jpegQualityLabel.stringValue = "\(Int((settings.jpegQuality * 100).rounded()))%"
        let showsJPEGQuality = settings.exportFormat == .jpeg
        jpegQualityRow?.isHidden = !showsJPEGQuality
        jpegQualitySeparator?.isHidden = !showsJPEGQuality
    }

    @objc private func historyRetentionSelectionChanged() {
        guard Self.historyRetentionOptions.indices.contains(retention.indexOfSelectedItem) else { return }
        let retentionDays = Self.historyRetentionOptions[retention.indexOfSelectedItem].days
        guard settings.historyRetentionDays != retentionDays else { return }
        settings.historyRetentionDays = retentionDays
        refreshHistoryDependentActions()
        historyRetentionChanged(retentionDays)
        refreshHistoryStatistics()
    }

    @objc private func clearHistoryRequested() {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Clear All History?"
        alert.informativeText = "This permanently deletes every saved capture. Any capture currently open in an editor will also close."
        alert.addButton(withTitle: "Clear History").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.performClearHistory()
        }
    }

    private func performClearHistory() {
        historyStatisticsTask?.cancel()
        clearHistoryButton.isEnabled = false
        historyStorageLabel.stringValue = "Clearing…"
        Task { [weak self] in
            guard let self else { return }
            do {
                try await clearHistory()
                refreshHistoryStatistics()
            } catch {
                clearHistoryButton.isEnabled = true
                if let window {
                    _ = await NSAlert(error: error).beginSheetModal(for: window)
                }
                refreshHistoryStatistics()
            }
        }
    }

    func refreshHistoryStatistics() {
        historyStatisticsTask?.cancel()
        historyStatisticsTask = Task { [weak self] in
            guard let self else { return }
            let statistics = await historyStatistics()
            guard !Task.isCancelled else { return }
            let captureLabel = statistics.captureCount == 1
                ? "1 capture"
                : "\(statistics.captureCount) captures"
            let storageLabel = ByteCountFormatter.string(
                fromByteCount: statistics.totalBytes,
                countStyle: .file
            )
            historyStorageLabel.stringValue = "\(captureLabel) • \(storageLabel)"
            clearHistoryButton.isEnabled = statistics.totalBytes > 0
        }
    }

    private func refreshHistoryDependentActions() {
        for (mode, popUp) in postCaptureActionPopUps where mode != .text {
            popUp.itemArray.first {
                ($0.representedObject as? String) == PostCaptureAction.keepInHistoryOnly.rawValue
            }?.isEnabled = settings.isHistoryEnabled
            if !settings.isHistoryEnabled,
               settings.postCaptureAction(for: mode) == .keepInHistoryOnly {
                settings.setPostCaptureAction(.openEditor, for: mode)
                popUp.selectItem(withTitle: PostCaptureAction.openEditor.title)
            }
        }
    }

    @objc private func postCaptureActionChanged(_ sender: NSPopUpButton) {
        guard let mode = postCaptureActionPopUps.first(where: { $0.value === sender })?.key,
              let rawValue = sender.selectedItem?.representedObject as? String,
              let action = PostCaptureAction(rawValue: rawValue) else { return }
        settings.setPostCaptureAction(action, for: mode)
    }

    @objc private func selectSettingsPane(_ sender: NSToolbarItem) {
        showSettingsPane(sender.itemIdentifier)
    }

    /// What a rebuilt Settings window should keep from the one that was closed.
    struct RestorableState {
        let windowSize: CGSize
        let pane: NSToolbarItem.Identifier
    }

    var restorableState: RestorableState? {
        guard let window, let pane = window.toolbar?.selectedItemIdentifier else { return nil }
        return RestorableState(windowSize: window.frame.size, pane: pane)
    }

    func restore(_ state: RestorableState) {
        window?.setFrame(CGRect(origin: .zero, size: state.windowSize), display: false)
        if settingsPanes[state.pane] != nil { showSettingsPane(state.pane) }
    }

    private func showSettingsPane(_ identifier: NSToolbarItem.Identifier) {
        for (paneIdentifier, pane) in settingsPanes {
            pane.isHidden = paneIdentifier != identifier
        }
        window?.toolbar?.selectedItemIdentifier = identifier
    }

    @objc private func mcpEnabledChanged() {
        setMCPEnabled(mcpEnabled.state == .on)
    }

    @objc private func smartRedactAppleIntelligenceChanged() {
        settings.smartRedactAppleIntelligenceEnabled = smartRedactAppleIntelligence.state == .on
    }

    @objc private func installSkill() {
        installAgentSkill()
    }

    @objc private func copyConfiguration() {
        copyMCPConfiguration()
    }

    @objc private func openScreenRecordingSettings() {
        permissionService.openSystemSettings()
    }

    @objc private func launchAtLoginChanged() {
        let shouldLaunch = launch.state == .on
        do {
            if shouldLaunch { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            settings.launchAtLogin = shouldLaunch
        } catch {
            launch.state = settings.launchAtLogin ? .on : .off
            if let window { NSAlert(error: error).beginSheetModal(for: window) }
        }
    }

    @objc private func openKeyboardSettings() {
        permissionService.openKeyboardShortcutSettings()
    }

    @objc private func resetShortcuts() {
        for action in ShortcutAction.allCases {
            settings.setShortcut(action.defaultShortcut, for: action)
            shortcutRecorders[action]?.shortcut = action.defaultShortcut
        }
        refreshShortcutStatuses(registerShortcuts())
    }

    @objc private func rerunOnboarding() {
        window?.orderOut(nil)
        showOnboarding()
    }

    func updateMCPStatus(_ status: String) {
        mcpEnabled.state = settings.mcpEnabled ? .on : .off
        mcpStatus.stringValue = "●  \(status)"
        if status == "Ready" || status.contains("Connected") || status == "Agent Request Active…" {
            mcpStatus.textColor = .systemGreen
        } else if status == "Off" {
            mcpStatus.textColor = .secondaryLabelColor
        } else {
            mcpStatus.textColor = .systemOrange
        }
    }

    private func refreshShortcutStatuses(_ results: [ShortcutRegistrationResult]) {
        for result in results {
            guard let label = shortcutStatusLabels[result.action] else { continue }
            let shortcut = settings.shortcut(for: result.action)
            if !result.succeeded {
                label.stringValue = "●  In use"
                label.textColor = .systemOrange
                label.toolTip = "Another app has reserved this shortcut (error \(result.status))."
            } else if shortcut.matchesBuiltInScreenshotShortcut {
                label.stringValue = "●  Check Apple"
                label.textColor = .systemOrange
                label.toolTip = "Registered in OpenSnapX, but this matches a built-in macOS screenshot shortcut. Disable the matching Apple shortcut if both actions run."
            } else {
                label.stringValue = "●  Ready"
                label.textColor = .systemGreen
                label.toolTip = "Shortcut registered while OpenSnapX is running."
            }
        }
    }
}

extension SettingsWindowController: NSToolbarDelegate {
    nonisolated func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.generalSettings, .captureActions]
    }

    nonisolated func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.generalSettings, .captureActions]
    }

    nonisolated func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.generalSettings, .captureActions]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        switch identifier {
        case .generalSettings:
            item.label = "General"
            item.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "General settings")
        case .captureActions:
            item.label = "Actions"
            item.image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "Capture actions")
        default:
            return nil
        }
        item.target = self
        item.action = #selector(selectSettingsPane(_:))
        return item
    }
}

private extension NSToolbarItem.Identifier {
    static let generalSettings = NSToolbarItem.Identifier("GeneralSettings")
    static let captureActions = NSToolbarItem.Identifier("CaptureActions")
}

@MainActor
private final class SettingsDocumentView: NSView {
    override var isFlipped: Bool { true }
}
