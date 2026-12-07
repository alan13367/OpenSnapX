import AppKit
import Carbon
import XCTest
@testable import OpenSnapX

@MainActor
final class ShortcutSettingsTests: XCTestCase {
    func testCustomShortcutPersistsAndOtherActionsKeepDefaults() {
        let suiteName = "OpenSnapXTests.shortcuts.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        let custom = ShortcutDefinition(
            keyCode: UInt32(kVK_ANSI_S),
            modifiers: UInt32(controlKey | optionKey),
            keyLabel: "S"
        )
        settings.setShortcut(custom, for: .captureRegion)

        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.shortcut(for: .captureRegion), custom)
        XCTAssertEqual(reloaded.shortcut(for: .captureDisplay), ShortcutAction.captureDisplay.defaultShortcut)
        XCTAssertEqual(reloaded.shortcut(for: .captureScrolling), ShortcutAction.captureScrolling.defaultShortcut)
        XCTAssertEqual(reloaded.shortcut(for: .colorPicker), ShortcutAction.colorPicker.defaultShortcut)
    }

    func testColorPickerDefaultsToCommandShiftC() {
        let shortcut = ShortcutAction.colorPicker.defaultShortcut
        XCTAssertEqual(shortcut.keyCode, UInt32(kVK_ANSI_C))
        XCTAssertEqual(shortcut.modifiers, UInt32(cmdKey | shiftKey))
        XCTAssertEqual(shortcut.keyLabel, "C")
        XCTAssertEqual(shortcut.displayString, "⇧⌘C")
    }

    func testScrollingCaptureDefaultsToCommandShift6() {
        let shortcut = ShortcutAction.captureScrolling.defaultShortcut
        XCTAssertEqual(shortcut.keyCode, UInt32(kVK_ANSI_6))
        XCTAssertEqual(shortcut.modifiers, UInt32(cmdKey | shiftKey))
        XCTAssertEqual(shortcut.keyLabel, "6")
        XCTAssertEqual(shortcut.displayString, "⇧⌘6")
    }

    func testCaptureSoundDefaultsToEnabledAndPersists() {
        let suiteName = "OpenSnapXTests.captureSound.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        XCTAssertTrue(settings.captureSoundEnabled)

        settings.captureSoundEnabled = false
        XCTAssertFalse(SettingsStore(defaults: defaults).captureSoundEnabled)
    }

    func testExportPreferencesDefaultPersistAndClampJPEGQuality() {
        let suiteName = "OpenSnapXTests.exportPreferences.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        XCTAssertEqual(settings.exportOptions, ExportOptions(format: .png, jpegQuality: 0.95))

        settings.exportFormat = .jpeg
        settings.jpegQuality = 0.72

        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.exportOptions, ExportOptions(format: .jpeg, jpegQuality: 0.72))
        reloaded.jpegQuality = 2
        XCTAssertEqual(reloaded.jpegQuality, 1)
        reloaded.jpegQuality = 0
        XCTAssertEqual(reloaded.jpegQuality, 0.1)
    }

    func testHistoryCanBeDisabledWithoutTreatingItAsForever() {
        let suiteName = "OpenSnapXTests.historyDisabled.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        XCTAssertTrue(settings.isHistoryEnabled)

        settings.historyRetentionDays = SettingsStore.disabledHistoryRetentionDays

        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertFalse(reloaded.isHistoryEnabled)
        XCTAssertEqual(reloaded.historyRetentionDays, -1)
        XCTAssertEqual(
            PostCaptureAction.keepInHistoryOnly.resolvedForHistory(isEnabled: false),
            .openEditor
        )
        XCTAssertEqual(
            PostCaptureAction.keepInHistoryOnly.resolvedForHistory(isEnabled: true),
            .keepInHistoryOnly
        )
    }

    func testPostCaptureActionsPreserveExistingDefaults() {
        let suiteName = "OpenSnapXTests.postCaptureDefaults.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        XCTAssertEqual(settings.postCaptureAction(for: .region), .openEditor)
        XCTAssertEqual(settings.postCaptureAction(for: .window), .openEditor)
        XCTAssertEqual(settings.postCaptureAction(for: .display), .openEditor)
        XCTAssertEqual(settings.postCaptureAction(for: .scrolling), .openEditor)
        XCTAssertEqual(settings.postCaptureAction(for: .text), .copyRecognizedText)
    }

    func testPostCaptureActionsPersistPerCaptureMode() {
        let suiteName = "OpenSnapXTests.postCapturePersistence.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        settings.setPostCaptureAction(.copyToClipboard, for: .region)
        settings.setPostCaptureAction(.keepInHistoryOnly, for: .window)
        settings.setPostCaptureAction(.reviewBeforeCopy, for: .text)

        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.postCaptureAction(for: .region), .copyToClipboard)
        XCTAssertEqual(reloaded.postCaptureAction(for: .window), .keepInHistoryOnly)
        XCTAssertEqual(reloaded.postCaptureAction(for: .display), .openEditor)
        XCTAssertEqual(reloaded.postCaptureAction(for: .text), .reviewBeforeCopy)
    }

    func testTextCaptureOnlyOffersNonRetainingTextActions() {
        XCTAssertEqual(
            PostCaptureAction.availableActions(for: .text),
            [.copyRecognizedText, .reviewBeforeCopy]
        )
        XCTAssertFalse(PostCaptureAction.copyRecognizedText.isAvailable(for: .region))
        XCTAssertFalse(PostCaptureAction.keepInHistoryOnly.isAvailable(for: .text))
    }

    func testInvalidPostCaptureActionFallsBackToModeDefault() {
        let suiteName = "OpenSnapXTests.postCaptureValidation.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        settings.setPostCaptureAction(.reviewBeforeCopy, for: .display)
        settings.setPostCaptureAction(.openEditor, for: .text)

        XCTAssertEqual(settings.postCaptureAction(for: .display), .openEditor)
        XCTAssertEqual(settings.postCaptureAction(for: .text), .copyRecognizedText)
    }

    func testSettingsExposeGeneralAndActionsTabs() throws {
        let suiteName = "OpenSnapXTests.settingsTabs.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = SettingsWindowController(
            settings: SettingsStore(defaults: defaults),
            registerShortcuts: { [] },
            showOnboarding: {},
            setMCPEnabled: { _ in },
            installAgentSkill: {},
            copyMCPConfiguration: {}
        )
        let toolbar = try XCTUnwrap(controller.window?.toolbar)

        XCTAssertEqual(toolbar.items.map(\.label), ["General", "Actions"])
        XCTAssertEqual(toolbar.selectedItemIdentifier?.rawValue, "GeneralSettings")
    }

    func testChangingHistoryRetentionRequestsImmediateCleanup() throws {
        let suiteName = "OpenSnapXTests.historyRetention.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        var requestedRetentionDays: [Int] = []
        let controller = SettingsWindowController(
            settings: settings,
            registerShortcuts: { [] },
            showOnboarding: {},
            historyRetentionChanged: { requestedRetentionDays.append($0) },
            setMCPEnabled: { _ in },
            installAgentSkill: {},
            copyMCPConfiguration: {}
        )
        let contentView = try XCTUnwrap(controller.window?.contentView)
        let retention = try XCTUnwrap(findView(in: contentView) { view in
            guard let popUp = view as? NSPopUpButton else { return false }
            return popUp.itemTitles == ["Off — Keep Existing", "1 day", "7 days", "30 days", "Forever"]
        } as? NSPopUpButton)

        retention.selectItem(withTitle: "1 day")
        XCTAssertTrue(retention.sendAction(retention.action, to: retention.target))

        XCTAssertEqual(settings.historyRetentionDays, 1)
        XCTAssertEqual(requestedRetentionDays, [1])
    }

    func testExportControlsUpdateDefaultFormatAndJPEGQuality() throws {
        let suiteName = "OpenSnapXTests.exportControls.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        let controller = SettingsWindowController(
            settings: settings,
            registerShortcuts: { [] },
            showOnboarding: {},
            setMCPEnabled: { _ in },
            installAgentSkill: {},
            copyMCPConfiguration: {}
        )
        let contentView = try XCTUnwrap(controller.window?.contentView)
        let format = try XCTUnwrap(findView(in: contentView) { view in
            (view as? NSPopUpButton)?.itemTitles == ["PNG", "JPEG"]
        } as? NSPopUpButton)
        let quality = try XCTUnwrap(findView(in: contentView) { view in
            (view as? NSSlider)?.accessibilityLabel() == "JPEG quality"
        } as? NSSlider)

        let qualityTitle = try XCTUnwrap(findView(in: contentView) { view in
            (view as? NSTextField)?.stringValue == "JPEG quality"
        })

        XCTAssertTrue(quality.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(qualityTitle.isHiddenOrHasHiddenAncestor)
        format.selectItem(withTitle: "JPEG")
        XCTAssertTrue(format.sendAction(format.action, to: format.target))
        quality.doubleValue = 64
        XCTAssertTrue(quality.sendAction(quality.action, to: quality.target))

        XCTAssertFalse(quality.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(qualityTitle.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(settings.exportFormat, .jpeg)
        XCTAssertEqual(settings.jpegQuality, 0.64)

        format.selectItem(withTitle: "PNG")
        XCTAssertTrue(format.sendAction(format.action, to: format.target))
        XCTAssertTrue(quality.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(qualityTitle.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(settings.exportFormat, .png)
        XCTAssertEqual(settings.jpegQuality, 0.64)
    }

    func testSettingsDetailTextStaysVisibleWhenTheWindowWidens() throws {
        let suiteName = "OpenSnapXTests.settingsDetailWidth.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = SettingsWindowController(
            settings: SettingsStore(defaults: defaults),
            registerShortcuts: { [] },
            showOnboarding: {},
            setMCPEnabled: { _ in },
            installAgentSkill: {},
            copyMCPConfiguration: {}
        )
        let window = try XCTUnwrap(controller.window)
        let details = [
            "Off stops saving new captures but keeps existing History",
            "Captures stay in the app container until cleared or expired",
            "PNG is lossless; JPEG produces smaller files",
            "After capturing a window, including one selected with Space",
            "Pick any on-screen color and copy its hex value"
        ]

        layout(window, width: 760)
        var widthsAtDefault: [CGFloat] = []
        for text in details {
            let field = try detailField(text, in: window)
            XCTAssertTrue(renderedTextFits(field), text)
            widthsAtDefault.append(field.bounds.width)
        }

        layout(window, width: 980)
        for (text, previousWidth) in zip(details, widthsAtDefault) {
            let field = try detailField(text, in: window)
            XCTAssertTrue(renderedTextFits(field), text)
            XCTAssertGreaterThan(field.bounds.width, previousWidth + 40, text)
        }

        layout(window, width: window.minSize.width)
        for text in details {
            let field = try detailField(text, in: window)
            XCTAssertTrue(renderedTextFits(field), text)
        }
    }

    func testSaveAccessoryHidesJPEGQualityUntilJPEGIsSelected() throws {
        let accessory = ExportAccessoryViewController(options: ExportOptions(format: .png, jpegQuality: 0.8)) { _ in }
        accessory.loadViewIfNeeded()
        let contentView = accessory.view
        let format = try XCTUnwrap(findView(in: contentView) { view in
            (view as? NSPopUpButton)?.accessibilityLabel() == "Save format"
        } as? NSPopUpButton)
        let quality = try XCTUnwrap(findView(in: contentView) { view in
            (view as? NSSlider)?.accessibilityLabel() == "JPEG quality"
        } as? NSSlider)
        let qualityCaption = try XCTUnwrap(findView(in: contentView) { view in
            (view as? NSTextField)?.stringValue == "JPEG quality:"
        })

        XCTAssertEqual(format.titleOfSelectedItem, "PNG")
        XCTAssertTrue(quality.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(qualityCaption.isHiddenOrHasHiddenAncestor)
        let pngHeight = contentView.frame.height

        format.selectItem(withTitle: "JPEG")
        XCTAssertTrue(format.sendAction(format.action, to: format.target))
        XCTAssertFalse(quality.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(qualityCaption.isHiddenOrHasHiddenAncestor)
        XCTAssertGreaterThan(contentView.frame.height, pngHeight)
        XCTAssertEqual(accessory.options.format, .jpeg)

        format.selectItem(withTitle: "PNG")
        XCTAssertTrue(format.sendAction(format.action, to: format.target))
        XCTAssertTrue(quality.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(qualityCaption.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(contentView.frame.height, pngHeight, accuracy: 0.5)
        XCTAssertEqual(accessory.options.format, .png)
        XCTAssertEqual(accessory.options.jpegQuality, 0.8)
    }

    func testVisibleSettingsPanesStayReachableAtMinimumWindowSize() throws {
        let suiteName = "OpenSnapXTests.minimumSettings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = SettingsWindowController(settings: SettingsStore(defaults: defaults), registerShortcuts: { [] },
                                                  showOnboarding: {}, setMCPEnabled: { _ in }, installAgentSkill: {}, copyMCPConfiguration: {})
        let window = try XCTUnwrap(controller.window)
        window.setFrame(NSRect(origin: .zero, size: window.minSize), display: false)
        for item in try XCTUnwrap(window.toolbar).items {
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
            window.layoutIfNeeded()
            let scroll = try XCTUnwrap(window.contentView?.subviews.compactMap { $0 as? NSScrollView }.first { !$0.isHidden })
            let document = try XCTUnwrap(scroll.documentView)
            let text = item.label == "Actions" ? "Copy OCR immediately or review and correct it first" : "Pick any on-screen color and copy its hex value"
            let field = try detailField(text, in: window)
            XCTAssertFalse(field.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(renderedTextFits(field))
            let frame = field.convert(field.bounds, to: document)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, frame.maxY - scroll.contentView.bounds.height)))
            scroll.reflectScrolledClipView(scroll.contentView)
            XCTAssertTrue(scroll.contentView.documentVisibleRect.contains(frame), "Last controls must remain reachable")
        }
    }

    func testTextFitCheckRejectsTruncatedLabels() {
        let field = NSTextField(labelWithString: "Captures stay in the app container until cleared or expired")
        field.font = .systemFont(ofSize: 11)
        field.lineBreakMode = .byTruncatingTail
        field.frame = NSRect(x: 0, y: 0, width: 305, height: 14)
        XCTAssertFalse(renderedTextFits(field))
        field.setFrameSize(field.cell!.cellSize)
        XCTAssertTrue(renderedTextFits(field))
    }

    func testJPEGAccessoryQualityChangesPreserveHostWidthAndHeight() throws {
        var changes: [ExportOptions] = []
        let accessory = ExportAccessoryViewController(options: ExportOptions(format: .jpeg)) { changes.append($0) }
        accessory.loadViewIfNeeded()
        accessory.view.setFrameSize(NSSize(width: 440, height: accessory.view.frame.height))
        let size = accessory.view.frame.size
        let quality = try XCTUnwrap(findView(in: accessory.view) { $0 is NSSlider } as? NSSlider)
        quality.doubleValue = 65
        XCTAssertTrue(quality.sendAction(quality.action, to: quality.target))
        XCTAssertEqual(accessory.view.frame.size, size)
        XCTAssertEqual(changes, [ExportOptions(format: .jpeg, jpegQuality: 0.65)])
    }

    func testDisablingHistoryReplacesHistoryOnlyActions() throws {
        let suiteName = "OpenSnapXTests.historyActionDisabled.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        settings.setPostCaptureAction(.keepInHistoryOnly, for: .region)
        let controller = SettingsWindowController(
            settings: settings,
            registerShortcuts: { [] },
            showOnboarding: {},
            setMCPEnabled: { _ in },
            installAgentSkill: {},
            copyMCPConfiguration: {}
        )
        let contentView = try XCTUnwrap(controller.window?.contentView)
        let retention = try XCTUnwrap(findView(in: contentView) { view in
            guard let popUp = view as? NSPopUpButton else { return false }
            return popUp.itemTitles.first == "Off — Keep Existing"
        } as? NSPopUpButton)

        retention.selectItem(withTitle: "Off — Keep Existing")
        XCTAssertTrue(retention.sendAction(retention.action, to: retention.target))

        XCTAssertFalse(settings.isHistoryEnabled)
        XCTAssertEqual(settings.postCaptureAction(for: .region), .openEditor)
    }

    func testMCPDefaultsToDisabledAndPersistsExplicitOptIn() {
        let suiteName = "OpenSnapXTests.mcp.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        XCTAssertFalse(settings.mcpEnabled)

        settings.mcpEnabled = true
        XCTAssertTrue(SettingsStore(defaults: defaults).mcpEnabled)
    }

    func testSmartRedactAppleIntelligenceDefaultsToEnabledAndPersistsOptOut() {
        let suiteName = "OpenSnapXTests.smartRedactAI.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        XCTAssertTrue(settings.smartRedactAppleIntelligenceEnabled)

        settings.smartRedactAppleIntelligenceEnabled = false
        XCTAssertFalse(SettingsStore(defaults: defaults).smartRedactAppleIntelligenceEnabled)
    }

    func testShortcutDisplayStringUsesMacModifierOrder() {
        let shortcut = ShortcutDefinition(
            keyCode: UInt32(kVK_ANSI_4),
            modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey),
            keyLabel: "4"
        )
        XCTAssertEqual(shortcut.displayString, "⌃⌥⇧⌘4")
    }

    func testNumberRowShortcutUsesKeyCapInsteadOfShiftedCharacter() throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "&",
            charactersIgnoringModifiers: "&",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_6)
        ))
        XCTAssertEqual(ShortcutRecorderControl.keyLabel(for: event), "6")
    }

    func testPersistedShiftedNumberLabelIsNormalizedToKeyCap() {
        let suiteName = "OpenSnapXTests.numberLabel.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        settings.setShortcut(ShortcutDefinition(
            keyCode: UInt32(kVK_ANSI_6),
            modifiers: UInt32(cmdKey | shiftKey),
            keyLabel: "&"
        ), for: .captureScrolling)

        let shortcut = settings.shortcut(for: .captureScrolling)
        XCTAssertEqual(shortcut.keyCode, UInt32(kVK_ANSI_6))
        XCTAssertEqual(shortcut.keyLabel, "6")
        XCTAssertEqual(shortcut.displayString, "⇧⌘6")
    }

    func testKnownAppleScreenshotShortcutsAreIdentified() {
        XCTAssertTrue(ShortcutAction.captureDisplay.defaultShortcut.matchesBuiltInScreenshotShortcut)
        XCTAssertTrue(ShortcutAction.captureRegion.defaultShortcut.matchesBuiltInScreenshotShortcut)
        XCTAssertTrue(ShortcutAction.captureScrolling.defaultShortcut.matchesBuiltInScreenshotShortcut)
        XCTAssertFalse(ShortcutAction.captureText.defaultShortcut.matchesBuiltInScreenshotShortcut)
        XCTAssertFalse(ShortcutAction.colorPicker.defaultShortcut.matchesBuiltInScreenshotShortcut)

        let clipboardVariant = ShortcutDefinition(
            keyCode: UInt32(kVK_ANSI_4),
            modifiers: UInt32(controlKey | shiftKey | cmdKey),
            keyLabel: "4"
        )
        XCTAssertTrue(clipboardVariant.matchesBuiltInScreenshotShortcut)

        let conflictFreeVariant = ShortcutDefinition(
            keyCode: UInt32(kVK_ANSI_4),
            modifiers: UInt32(controlKey | shiftKey),
            keyLabel: "4"
        )
        XCTAssertFalse(conflictFreeVariant.matchesBuiltInScreenshotShortcut)
    }

    func testGlobalShortcutsAreRegisteredExclusivelyAgainstOtherAppHotKeys() {
        XCTAssertEqual(
            CarbonShortcutManager.registrationOptions,
            OptionBits(kEventHotKeyExclusive)
        )
    }
}

@MainActor
private func layout(_ window: NSWindow, width: CGFloat) {
    window.setFrame(NSRect(x: 0, y: 0, width: width, height: 900), display: false)
    window.layoutIfNeeded()
}

@MainActor
private func detailField(_ text: String, in window: NSWindow) throws -> NSTextField {
    let contentView = try XCTUnwrap(window.contentView)
    return try XCTUnwrap(findView(in: contentView) { view in
        (view as? NSTextField)?.stringValue == text
    } as? NSTextField)
}

@MainActor
private func renderedTextFits(_ field: NSTextField) -> Bool {
    guard field.bounds.width > 1, field.bounds.height > 1, let cell = field.cell else { return false }
    let required = cell.wraps
        ? cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: field.bounds.width, height: .greatestFiniteMagnitude))
        : cell.cellSize
    return ceil(required.width) <= ceil(field.bounds.width) && ceil(required.height) <= field.bounds.height + 1
}

@MainActor
private func findView(in root: NSView, matching predicate: (NSView) -> Bool) -> NSView? {
    if predicate(root) { return root }
    for subview in root.subviews {
        if let match = findView(in: subview, matching: predicate) { return match }
    }
    return nil
}
