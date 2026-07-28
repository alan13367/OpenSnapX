import AppKit
import XCTest
@testable import OpenSnapX

@MainActor
final class EditorUIComponentTests: XCTestCase {
    func testTextFormattingFontSizeActionReachesFormattingTarget() throws {
        let target = TextFormattingTargetSpy()
        let controller = TextFormattingToolbarController(target: target)
        controller.loadViewIfNeeded()
        let sizeCombo = try XCTUnwrap(findSubview(of: NSComboBox.self, in: controller.view))

        sizeCombo.stringValue = "48"
        _ = sizeCombo.sendAction(sizeCombo.action, to: sizeCombo.target)

        XCTAssertEqual(target.fontSize, 48)
    }

    func testTypedTextFormattingFontSizeAppliesWhenEditingEnds() throws {
        let target = TextFormattingTargetSpy()
        let controller = TextFormattingToolbarController(target: target)
        controller.loadViewIfNeeded()
        let sizeCombo = try XCTUnwrap(findSubview(of: NSComboBox.self, in: controller.view))

        sizeCombo.stringValue = "36"
        controller.controlTextDidEndEditing(Notification(
            name: NSControl.textDidEndEditingNotification,
            object: sizeCombo
        ))

        XCTAssertEqual(target.fontSize, 36)
    }

    func testFontSizeActionIsNotRepeatedWhenEditingEnds() throws {
        let target = TextFormattingTargetSpy()
        let controller = TextFormattingToolbarController(target: target)
        controller.loadViewIfNeeded()
        let sizeCombo = try XCTUnwrap(findSubview(of: NSComboBox.self, in: controller.view))

        sizeCombo.stringValue = "36"
        _ = sizeCombo.sendAction(sizeCombo.action, to: sizeCombo.target)
        controller.controlTextDidEndEditing(Notification(
            name: NSControl.textDidEndEditingNotification,
            object: sizeCombo
        ))

        XCTAssertEqual(target.fontSizeCalls, 1)
    }

    func testChangingFontSizeAtCaretOnlyUpdatesTypingAttributes() throws {
        let text = "Existing text"
        let annotation = Annotation(
            kind: .text,
            frame: CanvasRect(CGRect(x: 10, y: 10, width: 220, height: 48)),
            text: text,
            style: AnnotationStyle(fontSize: 24)
        )
        let canvas = EditorCanvasView(
            image: try solidImage(width: 320, height: 120),
            canvasSize: CGSize(width: 320, height: 120),
            annotations: [annotation],
            ocrResults: []
        )
        let canvasPoint = CGPoint(x: 20, y: 20)
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: canvas.convert(canvasPoint, to: nil),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 2,
            pressure: 1
        ))
        canvas.mouseDown(with: event)
        let editor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? NSTextView }.first)
        editor.setSelectedRange(NSRange(location: text.utf16.count, length: 0))

        canvas.setTextFontSize(40)

        let existingFont = try XCTUnwrap(editor.textStorage?.attribute(
            .font,
            at: 0,
            effectiveRange: nil
        ) as? NSFont)
        let typingFont = try XCTUnwrap(editor.typingAttributes[.font] as? NSFont)
        XCTAssertEqual(existingFont.pointSize, 24)
        XCTAssertEqual(typingFont.pointSize, 40)
    }

    func testTextReviewCopiesCorrectedText() throws {
        var copiedText: String?
        let controller = TextReviewWindowController(text: "Rec0gnized text") { text in
            copiedText = text
        }
        let content = try XCTUnwrap(controller.window?.contentView)
        let textView = try XCTUnwrap(findSubview(of: NSTextView.self, in: content))
        let copyButton = try XCTUnwrap(findSubview(of: NSButton.self, in: content))

        textView.string = "Recognized text"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        copyButton.performClick(nil)

        XCTAssertEqual(copiedText, "Recognized text")
    }

    func testTextReviewDisablesCopyForEmptyText() throws {
        let controller = TextReviewWindowController(text: "") { _ in
            XCTFail("Empty text should not be copied")
        }
        let content = try XCTUnwrap(controller.window?.contentView)
        let copyButton = try XCTUnwrap(findSubview(of: NSButton.self, in: content))

        XCTAssertFalse(copyButton.isEnabled)
    }

    func testEditorToolbarExposesShareAction() throws {
        let delegate = EditorToolbarDelegateSpy()
        let controller = EditorToolbarController(
            originalPixelSize: CGSize(width: 640, height: 480),
            currentPixelSize: CGSize(width: 640, height: 480),
            displayScale: 2,
            showsLogicalImageSize: true
        )
        controller.delegate = delegate
        controller.loadViewIfNeeded()
        let share = try XCTUnwrap(findSubview(of: NSButton.self, in: controller.view) {
            $0.accessibilityLabel() == "Share"
        })

        share.performClick(nil)

        XCTAssertTrue(delegate.receivedShare)
    }

    func testMemoryOnlyEditorDoesNotPersistWhenClosed() async throws {
        let history = EditorHistoryStoreSpy()
        let image = try solidImage(width: 64, height: 48)
        let result = CaptureResult(image: image, mode: .region)
        let controller = EditorWindowController(
            session: CaptureSession(captureResult: result),
            image: image,
            historyStore: history,
            renderer: CoreGraphicsImageRenderer(),
            ocrService: VisionOCRService(),
            exportService: ExportService(),
            retainsCaptureInHistory: false,
            onSessionSaved: { _ in
                XCTFail("Memory-only editor should not report a saved session")
            },
            onDiscardCapture: { _ in
                XCTFail("Memory-only editor should not delete a History package")
            }
        )

        controller.windowWillClose(Notification(
            name: NSWindow.willCloseNotification,
            object: controller.window
        ))
        await Task.yield()

        let saveCallCount = await history.saveCallCount()
        XCTAssertEqual(saveCallCount, 0)
    }

    func testHistoryPersistenceTrackerWaitsForPendingCreatesBeforeClearCanContinue() async {
        let gate = AsyncTestGate()
        let completion = AsyncTestFlag()
        let persistence = Task<Void, Error> {
            await gate.wait()
        }
        let tracker = HistoryPersistenceTracker()
        tracker.track(persistence, id: UUID())

        let drain = Task {
            await tracker.waitForAll()
            await completion.set()
        }
        await Task.yield()
        let completedBeforeOpeningGate = await completion.value
        XCTAssertFalse(completedBeforeOpeningGate)

        await gate.open()
        await drain.value

        let completedAfterOpeningGate = await completion.value
        XCTAssertTrue(completedAfterOpeningGate)
    }

    private func findSubview<T: NSView>(
        of type: T.Type,
        in view: NSView,
        matching predicate: (T) -> Bool = { _ in true }
    ) -> T? {
        if let match = view as? T, predicate(match) { return match }
        for subview in view.subviews {
            if let match = findSubview(of: type, in: subview, matching: predicate) { return match }
        }
        return nil
    }
}

@MainActor
private final class EditorToolbarDelegateSpy: EditorToolbarControllerDelegate {
    private(set) var receivedShare = false

    func editorToolbar(_ toolbar: EditorToolbarController, perform command: EditorToolbarCommand) {
        if case .shareRendered = command {
            receivedShare = true
        }
    }
}

private actor EditorHistoryStoreSpy: HistoryStore {
    private var saves = 0

    func create(from result: CaptureResult) async throws -> CaptureSession {
        CaptureSession(captureResult: result)
    }

    func list() async -> [CaptureSession] { [] }

    func load(id: UUID) async throws -> (CaptureSession, ImagePayload) {
        throw OpenSnapXError.invalidHistoryEntry
    }

    func save(_ session: CaptureSession) async throws {
        saves += 1
    }

    func delete(id: UUID) async throws {}
    func deleteAll() async throws {}
    func cleanup(retentionDays: Int) async {}

    func thumbnail(id: UUID) async throws -> ImagePayload {
        throw OpenSnapXError.invalidHistoryEntry
    }

    func statistics() async -> HistoryStatistics { .empty }

    func saveCallCount() -> Int { saves }
}

private actor AsyncTestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

private actor AsyncTestFlag {
    private(set) var value = false

    func set() {
        value = true
    }
}

@MainActor
private final class TextFormattingTargetSpy: EditorTextFormattingTarget {
    var fontSize: CGFloat?
    var fontSizeCalls = 0

    func setTextFontFamily(_ family: String) {}
    func setTextFontSize(_ size: CGFloat) {
        fontSize = size
        fontSizeCalls += 1
    }
    func toggleTextBold() {}
    func toggleTextItalic() {}
    func toggleTextUnderline() {}
    func toggleTextStrikethrough() {}
    func setTextForegroundColor(_ color: NSColor) {}
    func toggleTextBackground() {}
    func setTextBackgroundColor(_ color: NSColor) {}
    func setTextAlignment(_ alignment: RichTextAlignment) {}
}
