import AppKit
import XCTest
@testable import OpenSnapX

@MainActor
final class EditorStyleTests: XCTestCase {
    // MARK: Model compatibility

    func testAnnotationStyleDecodesPackagesWrittenBeforeNewStyleFields() throws {
        let legacy = """
        {"strokeColor":{"red":1,"green":0,"blue":0,"alpha":1},"lineWidth":7,"opacity":1,"fontSize":24,"arrowHead":"end"}
        """
        let style = try JSONDecoder().decode(AnnotationStyle.self, from: Data(legacy.utf8))
        XCTAssertEqual(style.lineWidth, 7)
        XCTAssertNil(style.fillColor)
        XCTAssertEqual(style.strokePattern, .solid)
        XCTAssertFalse(style.roundedCorners)
        XCTAssertEqual(style.textEffect, .none)
    }

    func testNewStyleFieldsAndTextSizingRoundTrip() throws {
        var annotation = Annotation(kind: .text, frame: CanvasRect(CGRect(x: 1, y: 2, width: 3, height: 4)))
        annotation.style.strokePattern = .dotted
        annotation.style.roundedCorners = true
        annotation.style.textEffect = .pill
        annotation.textSizing = .autoWidth
        let decoded = try JSONDecoder().decode(Annotation.self, from: JSONEncoder().encode(annotation))
        XCTAssertEqual(decoded, annotation)
    }

    // MARK: Remembered tool styles

    func testToolDefaultsAreThinPointSizedStrokes() {
        let styles = EditorToolStyles()
        XCTAssertEqual(styles.style(for: .arrow).lineWidth, 4)
        XCTAssertEqual(styles.style(for: .rectangle).lineWidth, 4)
        XCTAssertGreaterThan(styles.style(for: .highlighter).lineWidth, 10)
        XCTAssertEqual(styles.style(for: .redact).color, .black)
    }

    func testAnnotationStyleConvertsPointsToCanvasPixels() {
        var styles = EditorToolStyles()
        styles.update(.rectangle) {
            $0.lineWidth = 5
            $0.shapeFill = .translucent
            $0.roundedCorners = true
        }
        let style = styles.annotationStyle(for: .rectangle, scale: 2)
        XCTAssertEqual(style.lineWidth, 10)
        XCTAssertEqual(style.fillColor?.alpha ?? 0, ShapeFill.translucentAlpha, accuracy: 0.0001)
        XCTAssertTrue(style.roundedCorners)
        XCTAssertEqual(styles.textStyle(scale: 2).fontSize, styles.text.fontSize * 2)
        XCTAssertEqual(styles.annotationStyle(for: .counter, scale: 3).fontSize, styles.style(for: .counter).fontSize * 3)
    }

    func testColorIsSharedAcrossDrawingToolsButNotTheHighlighter() {
        var styles = EditorToolStyles()
        let blue = RGBAColor(red: 0, green: 0, blue: 1, alpha: 1)
        styles.setColor(blue, for: .arrow)
        XCTAssertEqual(styles.color(for: .rectangle), blue)
        XCTAssertEqual(styles.color(for: .text), blue)
        XCTAssertEqual(styles.color(for: .counter), blue)
        XCTAssertNotEqual(styles.color(for: .highlighter), blue)

        let green = RGBAColor(red: 0, green: 1, blue: 0, alpha: 1)
        styles.setColor(green, for: .highlighter)
        XCTAssertEqual(styles.color(for: .highlighter), green)
        XCTAssertEqual(styles.color(for: .arrow), blue)
    }

    func testRestyledAnnotationIsRememberedInPoints() {
        var styles = EditorToolStyles()
        var arrow = Annotation(kind: .arrow, frame: CanvasRect(.zero))
        arrow.style.lineWidth = 16
        arrow.style.strokePattern = .dashed
        arrow.style.arrowHead = .both
        arrow.style.strokeColor = RGBAColor(red: 0, green: 0.5, blue: 1, alpha: 1)
        styles.remember(arrow, scale: 2)
        XCTAssertEqual(styles.style(for: .arrow).lineWidth, 8)
        XCTAssertEqual(styles.style(for: .arrow).strokePattern, .dashed)
        XCTAssertEqual(styles.style(for: .arrow).arrowHead, .both)
        XCTAssertEqual(styles.color(for: .line), arrow.style.strokeColor)

        let runStyle = RichTextStyle(fontFamily: "Menlo", fontSize: 60, isItalic: true, foregroundColor: .white)
        var text = Annotation(kind: .text, frame: CanvasRect(.zero), text: "Hi",
                              richText: RichTextDocument(string: "Hi", runs: [RichTextRun(location: 0, length: 2, style: runStyle)]))
        text.style.textEffect = .outline
        styles.remember(text, scale: 2)
        XCTAssertEqual(styles.text.fontFamily, "Menlo")
        XCTAssertEqual(styles.text.fontSize, 30)
        XCTAssertTrue(styles.text.isItalic)
        XCTAssertEqual(styles.textEffect, .outline)
    }

    func testRecentFontsAreDeduplicatedAndCapped() {
        var styles = EditorToolStyles()
        for family in ["A", "B", "C", "D", "E", "F", "b"] { styles.noteRecentFont(family) }
        XCTAssertEqual(styles.recentFontFamilies, ["b", "F", "E", "D", "C"])
    }

    func testSizeStepsFollowAnEvenLadderAndClamp() {
        XCTAssertEqual(EditorToolStyles.steppedLineWidth(4, direction: 1), 5)
        XCTAssertEqual(EditorToolStyles.steppedLineWidth(6, direction: 1), 8)
        XCTAssertEqual(EditorToolStyles.steppedLineWidth(8, direction: -1), 6)
        XCTAssertEqual(EditorToolStyles.steppedLineWidth(1, direction: -1), 1)
        XCTAssertEqual(EditorToolStyles.steppedLineWidth(40, direction: 1), 40)
        XCTAssertEqual(EditorToolStyles.steppedFontSize(20, direction: 1), 22)
        XCTAssertEqual(EditorToolStyles.steppedFontSize(7, direction: 1), 8)
    }

    func testPreferencesSurviveUnknownAndMissingFields() throws {
        let json = """
        {"tools":{"arrow":{"lineWidth":9,"strokePattern":"zigzag"}},"textEffect":"sparkle","recentFontFamilies":["Menlo"]}
        """
        let styles = try JSONDecoder().decode(EditorToolStyles.self, from: Data(json.utf8))
        XCTAssertEqual(styles.style(for: .arrow).lineWidth, 9)
        XCTAssertEqual(styles.style(for: .arrow).strokePattern, .solid)
        XCTAssertEqual(styles.textEffect, .none)
        XCTAssertEqual(styles.text, EditorToolStyles.defaultTextStyle)
        XCTAssertEqual(styles.recentFontFamilies, ["Menlo"])
    }

    func testSettingsStorePersistsEditorStyles() throws {
        let suite = "EditorStyleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.editorToolStyles, EditorToolStyles())
        var styles = EditorToolStyles()
        styles.update(.ellipse) { $0.lineWidth = 12 }
        store.editorToolStyles = styles
        XCTAssertEqual(SettingsStore(defaults: defaults).editorToolStyles.style(for: .ellipse).lineWidth, 12)
    }

    // MARK: Style edits

    func testEditsOnlyApplyToKindsTheyFit() {
        XCTAssertTrue(AnnotationStyleEdit.lineWidth(3).applies(to: .highlighter))
        XCTAssertFalse(AnnotationStyleEdit.lineWidth(3).applies(to: .text))
        XCTAssertFalse(AnnotationStyleEdit.strokePattern(.dashed).applies(to: .highlighter))
        XCTAssertTrue(AnnotationStyleEdit.fill(.solid).applies(to: .ellipse))
        XCTAssertFalse(AnnotationStyleEdit.roundedCorners(true).applies(to: .ellipse))
        XCTAssertFalse(AnnotationStyleEdit.color(.red).applies(to: .blur))

        var text = Annotation(kind: .text, frame: CanvasRect(.zero))
        XCTAssertFalse(AnnotationStyleEdit.lineWidth(9).apply(to: &text))
    }

    func testColorEditKeepsFillOpacityAndRecolorsTextRuns() {
        var rectangle = Annotation(kind: .rectangle, frame: CanvasRect(.zero))
        rectangle.style.fillColor = RGBAColor.red.withAlpha(ShapeFill.translucentAlpha)
        let blue = RGBAColor(red: 0, green: 0, blue: 1, alpha: 1)
        XCTAssertTrue(AnnotationStyleEdit.color(blue).apply(to: &rectangle))
        XCTAssertEqual(rectangle.style.strokeColor, blue)
        XCTAssertEqual(rectangle.style.fillColor, blue.withAlpha(ShapeFill.translucentAlpha))

        let run = RichTextRun(location: 0, length: 2, style: RichTextStyle(foregroundColor: .red))
        var text = Annotation(kind: .text, frame: CanvasRect(.zero), text: "Hi", richText: RichTextDocument(string: "Hi", runs: [run, run]))
        AnnotationStyleEdit.color(blue).apply(to: &text)
        XCTAssertEqual(text.richText?.runs.map(\.style.foregroundColor), [blue, blue])

        var redaction = Annotation(kind: .redact, frame: CanvasRect(.zero))
        AnnotationStyleEdit.color(.white).apply(to: &redaction)
        XCTAssertEqual(redaction.style.fillColor, .white)
    }

    func testEffectKindSwitchesBlurToRedactionWithAFill() {
        var blur = Annotation(kind: .blur, frame: CanvasRect(.zero))
        XCTAssertTrue(AnnotationStyleEdit.effectKind(.redact).apply(to: &blur))
        XCTAssertEqual(blur.kind, .redact)
        XCTAssertEqual(blur.style.fillColor, .black)
        XCTAssertFalse(AnnotationStyleEdit.effectKind(.arrow).apply(to: &blur))
    }

    func testPasteStyleCopiesOnlyWhatFitsTheTarget() {
        var source = AnnotationStyle()
        source.strokeColor = .white
        source.lineWidth = 3
        source.strokePattern = .dashed
        source.fillColor = RGBAColor.white.withAlpha(1)
        source.roundedCorners = true
        var ellipse = Annotation(kind: .ellipse, frame: CanvasRect(.zero))
        AnnotationStyleEdit.paste(source).apply(to: &ellipse)
        XCTAssertEqual(ellipse.style.lineWidth, 3)
        XCTAssertEqual(ellipse.style.strokePattern, .dashed)
        XCTAssertEqual(ShapeFill(fillColor: ellipse.style.fillColor), .solid)
        XCTAssertFalse(ellipse.style.roundedCorners, "ellipses have no corners")
    }

    func testLayerMovesKeepRelativeOrder() {
        let items = (0..<5).map { _ in Annotation(kind: .rectangle, frame: CanvasRect(.zero)) }
        let ids = items.map(\.id)
        let selected: Set<UUID> = [ids[1], ids[2]]
        XCTAssertEqual(AnnotationArrangement.move(selected, .front, in: items).map(\.id), [ids[0], ids[3], ids[4], ids[1], ids[2]])
        XCTAssertEqual(AnnotationArrangement.move(selected, .back, in: items).map(\.id), [ids[1], ids[2], ids[0], ids[3], ids[4]])
        XCTAssertEqual(AnnotationArrangement.move(selected, .forward, in: items).map(\.id), [ids[0], ids[3], ids[1], ids[2], ids[4]])
        XCTAssertEqual(AnnotationArrangement.move(selected, .backward, in: items).map(\.id), [ids[1], ids[2], ids[0], ids[3], ids[4]])
        XCTAssertEqual(AnnotationArrangement.move([ids[4]], .forward, in: items).map(\.id), ids)
    }

    func testCountersRenumberInCreationOrderAndNextNumberFollowsTheHighest() {
        var annotations = [5, 2, 9].map { Annotation(kind: .counter, frame: CanvasRect(.zero), counter: $0) }
        annotations.insert(Annotation(kind: .arrow, frame: CanvasRect(.zero)), at: 1)
        XCTAssertEqual(AnnotationArrangement.nextCounterNumber(in: annotations), 10)
        let renumbered = AnnotationArrangement.renumberedCounters(annotations)
        XCTAssertEqual(renumbered.compactMap(\.counter), [1, 2, 3])
        XCTAssertEqual(renumbered[1].kind, .arrow)
    }

    // MARK: Undo coalescing

    func testContinuousChangesCoalesceIntoOneUndoStep() {
        var coalescer = UndoCoalescer()
        let change = AnnotationChange(actionName: "Change Width", coalescingKey: "width-1")
        let start = Date()
        XCTAssertTrue(coalescer.registersNewStep(for: change, at: start, canUndo: false, canRedo: false, undoActionName: ""))
        XCTAssertFalse(coalescer.registersNewStep(for: change, at: start.addingTimeInterval(0.1), canUndo: true, canRedo: false, undoActionName: "Change Width"))
        XCTAssertFalse(coalescer.registersNewStep(for: change, at: start.addingTimeInterval(0.2), canUndo: true, canRedo: false, undoActionName: "Change Width"))
        // A new gesture key starts a new step.
        let next = AnnotationChange(actionName: "Change Width", coalescingKey: "width-2")
        XCTAssertTrue(coalescer.registersNewStep(for: next, at: start.addingTimeInterval(0.3), canUndo: true, canRedo: false, undoActionName: "Change Width"))
    }

    func testCoalescingEndsAfterPauseOtherChangesOrUndo() {
        var coalescer = UndoCoalescer()
        let nudge = AnnotationChange(actionName: "Move", coalescingKey: "nudge")
        let start = Date()
        _ = coalescer.registersNewStep(for: nudge, at: start, canUndo: false, canRedo: false, undoActionName: "")
        XCTAssertTrue(coalescer.registersNewStep(for: nudge, at: start.addingTimeInterval(5), canUndo: true, canRedo: false, undoActionName: "Move"))
        _ = coalescer.registersNewStep(for: AnnotationChange(actionName: "Delete"), at: start.addingTimeInterval(5.1), canUndo: true, canRedo: false, undoActionName: "Move")
        XCTAssertTrue(coalescer.registersNewStep(for: nudge, at: start.addingTimeInterval(5.2), canUndo: true, canRedo: false, undoActionName: "Delete"))
        coalescer.reset()
        XCTAssertTrue(coalescer.registersNewStep(for: nudge, at: start.addingTimeInterval(5.3), canUndo: true, canRedo: false, undoActionName: "Move"))
    }

    func testRedoStackForcesANewUndoStep() {
        var coalescer = UndoCoalescer()
        let change = AnnotationChange(actionName: "Change Color", coalescingKey: "color")
        let start = Date()
        _ = coalescer.registersNewStep(for: change, at: start, canUndo: false, canRedo: false, undoActionName: "")
        XCTAssertTrue(
            coalescer.registersNewStep(for: change, at: start.addingTimeInterval(0.2), canUndo: true, canRedo: true, undoActionName: "Change Color"),
            "registering clears the stale redo"
        )
    }

    func testEditorUndoStepsDoNotMergeAcrossSelectionsOrLeaveStaleRedo() throws {
        let first = Annotation(kind: .rectangle, frame: CanvasRect(CGRect(x: 10, y: 10, width: 40, height: 40)))
        let second = Annotation(kind: .rectangle, frame: CanvasRect(CGRect(x: 80, y: 10, width: 40, height: 40)))
        let image = try solidImage(width: 200, height: 120)
        var session = CaptureSession(captureResult: CaptureResult(image: image, mode: .region))
        session.annotations = [first, second]
        let controller = EditorWindowController(
            session: session,
            image: image,
            historyStore: NullHistoryStore(),
            renderer: CoreGraphicsImageRenderer(),
            ocrService: VisionOCRService(),
            exportService: ExportService(),
            retainsCaptureInHistory: false,
            stylePreferenceStore: InMemoryStyleStore(),
            onSessionSaved: { _ in },
            onDiscardCapture: { _ in }
        )
        defer { controller.closeWithoutPersisting() }
        let window = try XCTUnwrap(controller.window)
        let undoManager = try XCTUnwrap(window.undoManager)
        undoManager.groupsByEvent = false
        let canvas = try XCTUnwrap(findView(EditorCanvasView.self, in: try XCTUnwrap(window.contentView)))
        let toolbar = EditorToolbarController(originalPixelSize: .zero, currentPixelSize: .zero, displayScale: 1, showsLogicalImageSize: true)
        let blue = RGBAColor(red: 0, green: 0, blue: 1, alpha: 1)
        let green = RGBAColor(red: 0, green: 1, blue: 0, alpha: 1)
        func step(_ command: EditorToolbarCommand) {
            undoManager.beginUndoGrouping()
            controller.editorToolbar(toolbar, perform: command)
            undoManager.endUndoGrouping()
        }

        canvas.setSelection([first.id])
        step(.changeColor(blue))
        canvas.setSelection([second.id])
        step(.changeColor(green))
        undoManager.undo()
        XCTAssertEqual(canvas.annotations[0].style.strokeColor, blue, "undo reverts only the second recolor")
        XCTAssertEqual(canvas.annotations[1].style.strokeColor, .red)

        // Undo, then edit again within the coalescing window: redo must be cleared.
        undoManager.undo()
        XCTAssertTrue(undoManager.canRedo)
        canvas.setSelection([first.id])
        step(.changeColor(green))
        XCTAssertFalse(undoManager.canRedo, "a new edit clears redo")
    }

    private func findView<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for subview in view.subviews {
            if let match = findView(type, in: subview) { return match }
        }
        return nil
    }

    // MARK: Style bar placement

    func testStyleBarWrapsIntoRowsInsteadOfOverflowing() {
        let bar = AnnotationStyleBarController(recentFontFamilies: { [] })
        bar.loadViewIfNeeded()
        bar.update(StyleBarContext(
            subject: .selection(count: 2),
            kinds: [.arrow, .text],
            color: .red,
            lineWidth: 4,
            strokePattern: .solid,
            arrowHead: .end,
            textEffect: TextEffect.none
        ))
        let oneRow = bar.fittingSize
        XCTAssertGreaterThan(oneRow.width, 700)
        bar.maximumWidth = 600
        let wrapped = bar.fittingSize
        XCTAssertLessThanOrEqual(wrapped.width, 600)
        XCTAssertGreaterThan(wrapped.height, oneRow.height)
    }


    func testStyleBarSitsAboveTheSelectionCentered() {
        let container = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let frame = StyleBarPlacement.frame(barSize: CGSize(width: 300, height: 40), anchor: CGRect(x: 400, y: 200, width: 200, height: 100), container: container)
        XCTAssertEqual(frame.midX, 500, accuracy: 0.001)
        XCTAssertEqual(frame.minY, 310, accuracy: 0.001)
    }

    func testStyleBarFlipsBelowWhenNoRoomAboveAndPinsWhenNeitherFits() {
        let container = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let size = CGSize(width: 300, height: 40)
        let nearTop = StyleBarPlacement.frame(barSize: size, anchor: CGRect(x: 400, y: 600, width: 200, height: 80), container: container)
        XCTAssertEqual(nearTop.maxY, 590, accuracy: 0.001)
        let fills = StyleBarPlacement.frame(barSize: size, anchor: CGRect(x: 0, y: 0, width: 1000, height: 700), container: container)
        XCTAssertEqual(fills.maxY, 692, accuracy: 0.001)
    }

    func testStyleBarStaysInsideHorizontallyAndDocksWithoutAnchor() {
        let container = CGRect(x: 100, y: 0, width: 800, height: 600)
        let size = CGSize(width: 300, height: 40)
        let left = StyleBarPlacement.frame(barSize: size, anchor: CGRect(x: 90, y: 100, width: 20, height: 20), container: container)
        XCTAssertEqual(left.minX, 108, accuracy: 0.001)
        let docked = StyleBarPlacement.frame(barSize: size, anchor: nil, container: container)
        XCTAssertEqual(docked.midX, 500, accuracy: 0.001)
        XCTAssertEqual(docked.maxY, 592, accuracy: 0.001)
    }

    // MARK: Session

    func testSessionGivesNewAnnotationsTheRememberedStyleInCanvasPixels() throws {
        let store = InMemoryStyleStore()
        store.editorToolStyles.update(.rectangle) { $0.lineWidth = 6 }
        let (canvas, session) = try makeSession(store: store, scale: 2)
        canvas.tool = .rectangle
        session.toolChanged()
        XCTAssertEqual(canvas.style.lineWidth, 12)
    }

    func testSessionWidthEditAppliesToSelectionAndIsRemembered() throws {
        let store = InMemoryStyleStore()
        let rectangle = Annotation(kind: .rectangle, frame: CanvasRect(CGRect(x: 10, y: 10, width: 50, height: 40)))
        let (canvas, session) = try makeSession(store: store, scale: 2, annotations: [rectangle])
        var changes: [AnnotationChange] = []
        canvas.onAnnotationsChanged = { _, change in changes.append(change) }
        canvas.setSelection([rectangle.id])
        session.adjustSize(1)
        // 15 px at 2x shows as 8 pt; the next step up is 10 pt = 20 px.
        XCTAssertEqual(canvas.annotations[0].style.lineWidth, 20)
        XCTAssertEqual(changes.last?.actionName, "Change Width")
        XCTAssertNotNil(changes.last?.coalescingKey)
        XCTAssertEqual(store.editorToolStyles.style(for: .rectangle).lineWidth, canvas.annotations[0].style.lineWidth / 2)
    }

    func testSessionQuickColorWithoutSelectionSetsTheToolColor() throws {
        let store = InMemoryStyleStore()
        let (canvas, session) = try makeSession(store: store, scale: 1)
        canvas.tool = .ellipse
        session.toolChanged()
        session.pickQuickColor(3)
        let blue = AnnotationStyleBarController.quickColors[3].color
        XCTAssertEqual(store.editorToolStyles.color(for: .ellipse), blue)
        XCTAssertEqual(canvas.style.strokeColor, blue)
    }

    func testUndoneTextSizeIsReadFreshForTheNextStep() throws {
        let style = RichTextStyle(fontSize: 20)
        let text = Annotation(kind: .text, frame: CanvasRect(CGRect(x: 10, y: 10, width: 120, height: 30)), text: "Hi",
                              richText: RichTextDocument(string: "Hi", runs: [RichTextRun(location: 0, length: 2, style: style)]))
        let (canvas, session) = try makeSession(store: InMemoryStyleStore(), scale: 1, annotations: [text])
        canvas.setSelection([text.id])
        session.adjustSize(1)
        XCTAssertEqual(canvas.currentTextFormatting?.fontSize, 22)
        canvas.annotations = [text] // what Undo does
        session.selectionChanged()
        session.adjustSize(1)
        XCTAssertEqual(canvas.currentTextFormatting?.fontSize, 22, "steps from the restored 20 pt, not the stale 22")
    }

    func testDecorationsOnSelectedTextAreRemembered() throws {
        let store = InMemoryStyleStore()
        let text = Annotation(kind: .text, frame: CanvasRect(CGRect(x: 10, y: 10, width: 120, height: 30)), text: "Hi",
                              richText: RichTextDocument(string: "Hi", runs: [RichTextRun(location: 0, length: 2, style: RichTextStyle())]))
        let (canvas, session) = try makeSession(store: store, scale: 1, annotations: [text])
        canvas.setSelection([text.id])
        session.toggleTextUnderline()
        session.setTextBackgroundColor(.yellow)
        XCTAssertTrue(store.editorToolStyles.text.isUnderlined)
        XCTAssertNotNil(store.editorToolStyles.text.backgroundColor)
        XCTAssertEqual(canvas.annotations[0].richText?.runs.first?.style.isUnderlined, true)
    }

    func testSelectModeColorReadoutMatchesWhatColorEditsChange() throws {
        let (canvas, session) = try makeSession(store: InMemoryStyleStore(), scale: 1)
        XCTAssertEqual(canvas.tool, .select)
        let blue = RGBAColor(red: 0, green: 0, blue: 1, alpha: 1)
        session.setColor(blue)
        XCTAssertEqual(session.currentColor, blue)
    }

    private func makeSession(
        store: InMemoryStyleStore,
        scale: Double,
        annotations: [Annotation] = []
    ) throws -> (EditorCanvasView, EditorStyleSession) {
        let canvas = EditorCanvasView(
            image: try solidImage(width: 200, height: 150),
            canvasSize: CGSize(width: 200, height: 150),
            annotations: annotations,
            ocrResults: []
        )
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let scrollView = NSScrollView(frame: host.bounds)
        scrollView.documentView = canvas
        host.addSubview(scrollView)
        let session = EditorStyleSession(
            canvas: canvas,
            hostView: host,
            scrollView: scrollView,
            styleScale: scale,
            imageSize: CGSize(width: 200, height: 150),
            store: store
        )
        return (canvas, session)
    }
}

@MainActor
final class InMemoryStyleStore: EditorStylePreferenceStore {
    var editorToolStyles = EditorToolStyles()
}

private actor NullHistoryStore: HistoryStore {
    func create(from result: CaptureResult) async throws -> CaptureSession { CaptureSession(captureResult: result) }
    func list() async -> [CaptureSession] { [] }
    func recent(limit: Int) async -> [CaptureSession] { [] }
    func load(id: UUID) async throws -> (CaptureSession, ImagePayload) { throw OpenSnapXError.invalidHistoryEntry }
    func save(_ session: CaptureSession) async throws {}
    func delete(id: UUID) async throws {}
    func deleteAll() async throws {}
    func cleanup(retentionDays: Int) async {}
    func thumbnail(id: UUID) async throws -> ImagePayload { throw OpenSnapXError.invalidHistoryEntry }
    func statistics() async -> HistoryStatistics { .empty }
}
