import AppKit
import XCTest
@testable import OpenSnapX

@MainActor
final class AnnotationInteractionTests: XCTestCase {
    // MARK: Hit testing

    func testEmptyShapesAreHitOnlyNearTheirStroke() {
        var rectangle = Annotation(kind: .rectangle, frame: CanvasRect(CGRect(x: 100, y: 100, width: 200, height: 100)))
        rectangle.style.lineWidth = 4
        XCTAssertFalse(AnnotationCanvasGeometry.hits(rectangle, at: CGPoint(x: 200, y: 150), tolerance: 5))
        XCTAssertTrue(AnnotationCanvasGeometry.hits(rectangle, at: CGPoint(x: 103, y: 150), tolerance: 5))
        XCTAssertTrue(AnnotationCanvasGeometry.hits(rectangle, at: CGPoint(x: 200, y: 96), tolerance: 5))

        rectangle.style.fillColor = .red
        XCTAssertTrue(AnnotationCanvasGeometry.hits(rectangle, at: CGPoint(x: 200, y: 150), tolerance: 5))

        var ellipse = Annotation(kind: .ellipse, frame: CanvasRect(CGRect(x: 0, y: 0, width: 200, height: 100)))
        ellipse.style.lineWidth = 2
        XCTAssertFalse(AnnotationCanvasGeometry.hits(ellipse, at: CGPoint(x: 100, y: 50), tolerance: 5))
        XCTAssertTrue(AnnotationCanvasGeometry.hits(ellipse, at: CGPoint(x: 199, y: 50), tolerance: 5))
        XCTAssertFalse(AnnotationCanvasGeometry.hits(ellipse, at: CGPoint(x: 3, y: 3), tolerance: 5), "frame corners are outside the ellipse")
    }

    func testFreehandIsHitAlongItsPathNotItsBoundingBox() {
        var pen = Annotation(kind: .pen, frame: CanvasRect(.zero), points: [
            CanvasPoint(CGPoint(x: 0, y: 0)), CanvasPoint(CGPoint(x: 100, y: 0)), CanvasPoint(CGPoint(x: 100, y: 100))
        ])
        pen.style.lineWidth = 4
        XCTAssertTrue(AnnotationCanvasGeometry.hits(pen, at: CGPoint(x: 50, y: 3), tolerance: 4))
        XCTAssertFalse(AnnotationCanvasGeometry.hits(pen, at: CGPoint(x: 30, y: 70), tolerance: 4))
    }

    func testSelectedEmptyShapeCanBeGrabbedFromItsInterior() {
        let rectangle = Annotation(kind: .rectangle, frame: CanvasRect(CGRect(x: 0, y: 0, width: 100, height: 100)))
        XCTAssertNil(AnnotationCanvasGeometry.annotation(at: CGPoint(x: 50, y: 50), in: [rectangle]))
        XCTAssertEqual(
            AnnotationCanvasGeometry.annotation(at: CGPoint(x: 50, y: 50), in: [rectangle], selectedIDs: [rectangle.id])?.id,
            rectangle.id
        )
    }

    func testHandlesMatchWhatEachKindCanDo() {
        let frame = CanvasRect(CGRect(x: 10, y: 10, width: 100, height: 50))
        func count(_ kind: AnnotationKind) -> Int {
            var annotation = Annotation(kind: kind, frame: frame, points: [CanvasPoint(CGPoint(x: 10, y: 10)), CanvasPoint(CGPoint(x: 110, y: 60))])
            annotation.style.lineWidth = 2
            return AnnotationCanvasGeometry.handles(for: annotation, selectionPadding: 5, handleSize: 20).count
        }
        XCTAssertEqual(count(.rectangle), 8)
        XCTAssertEqual(count(.text), 6, "text height follows its content")
        XCTAssertEqual(count(.counter), 4, "counters scale uniformly")
        XCTAssertEqual(count(.arrow), 2)
    }

    func testMarqueeCatchesLinesThatCrossIt() {
        let line = Annotation(kind: .line, frame: CanvasRect(.zero), points: [
            CanvasPoint(CGPoint(x: 0, y: 50)), CanvasPoint(CGPoint(x: 200, y: 50))
        ])
        let far = Annotation(kind: .rectangle, frame: CanvasRect(CGRect(x: 300, y: 300, width: 10, height: 10)))
        let caught = AnnotationCanvasGeometry.annotations(intersecting: CGRect(x: 90, y: 40, width: 20, height: 20), in: [line, far])
        XCTAssertEqual(caught.map(\.id), [line.id])
    }

    // MARK: Modifier constraints

    func testShiftDrawsSquaresAndOptionDrawsFromTheCenter() {
        let square = AnnotationCanvasGeometry.constrainedRect(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 110, y: 40), square: true, fromCenter: false)
        XCTAssertEqual(square, CGRect(x: 10, y: 10, width: 100, height: 100))
        let upLeft = AnnotationCanvasGeometry.constrainedRect(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 70, y: 20), square: true, fromCenter: false)
        XCTAssertEqual(upLeft, CGRect(x: 20, y: 20, width: 80, height: 80))
        let centered = AnnotationCanvasGeometry.constrainedRect(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 130, y: 120), square: false, fromCenter: true)
        XCTAssertEqual(centered, CGRect(x: 70, y: 80, width: 60, height: 40))
        let wide = AnnotationCanvasGeometry.constrainedRect(from: .zero, to: CGPoint(x: 160, y: 10), square: false, fromCenter: false, aspect: 16.0 / 9.0)
        XCTAssertEqual(wide.width / wide.height, 16.0 / 9.0, accuracy: 0.0001)
    }

    func testShiftSnapsLinesTo45Degrees() {
        let anchor = CGPoint(x: 0, y: 0)
        let nearlyFlat = AnnotationCanvasGeometry.snapped45(CGPoint(x: 100, y: 8), from: anchor)
        XCTAssertEqual(nearlyFlat.y, 0, accuracy: 0.0001)
        let diagonal = AnnotationCanvasGeometry.snapped45(CGPoint(x: 100, y: 90), from: anchor)
        XCTAssertEqual(diagonal.x, diagonal.y, accuracy: 0.0001)
        XCTAssertEqual(AnnotationCanvasGeometry.axisLocked(CGPoint(x: 3, y: -9)), CGPoint(x: 0, y: -9))
    }

    func testAspectResizeKeepsRatioFromCornersAndSides() {
        let frame = CGRect(x: 0, y: 0, width: 200, height: 100)
        let corner = AnnotationCanvasGeometry.aspectResizedFrame(frame, for: .resizeBottomRight, by: CGPoint(x: 100, y: 0))
        XCTAssertEqual(corner, CGRect(x: 0, y: 0, width: 300, height: 150))
        let topLeft = AnnotationCanvasGeometry.aspectResizedFrame(frame, for: .resizeTopLeft, by: CGPoint(x: -20, y: -80))
        XCTAssertEqual(topLeft.maxX, 200, accuracy: 0.001)
        XCTAssertEqual(topLeft.maxY, 100, accuracy: 0.001)
        XCTAssertEqual(topLeft.width / topLeft.height, 2, accuracy: 0.0001)
        let side = AnnotationCanvasGeometry.aspectResizedFrame(frame, for: .resizeRight, by: CGPoint(x: 100, y: 0), aspect: 1)
        XCTAssertEqual(side.width, side.height, accuracy: 0.0001)
        XCTAssertEqual(side.midY, frame.midY, accuracy: 0.0001)
        XCTAssertEqual(AnnotationCanvasGeometry.fitted(aspect: 1, in: frame), CGRect(x: 50, y: 0, width: 100, height: 100))
    }

    func testCornerResizeScalesEveryTextRun() {
        let runs = [
            RichTextRun(location: 0, length: 1, style: RichTextStyle(fontSize: 20)),
            RichTextRun(location: 1, length: 1, style: RichTextStyle(fontSize: 40))
        ]
        var text = Annotation(kind: .text, frame: CanvasRect(CGRect(x: 0, y: 0, width: 100, height: 30)), text: "ab",
                              richText: RichTextDocument(string: "ab", runs: runs))
        text.style.fontSize = 20
        let scaled = AnnotationCanvasGeometry.scaledText(text, from: CGRect(x: 0, y: 0, width: 100, height: 30), to: CGRect(x: 0, y: 0, width: 150, height: 45))
        XCTAssertEqual(scaled.richText?.runs.map(\.style.fontSize), [30, 60])
        XCTAssertEqual(scaled.style.fontSize, 30)
    }

    func testScaledToFitKeepsRatioAndAnchor() {
        let bounds = CGRect(x: 0, y: 0, width: 240, height: 160)
        let rect = CGRect(x: 200, y: 20, width: 100, height: 100)
        let fitted = AnnotationCanvasGeometry.scaledToFit(rect, about: CGPoint(x: 200, y: 20), in: bounds)
        XCTAssertEqual(fitted, CGRect(x: 200, y: 20, width: 40, height: 40))
        XCTAssertEqual(AnnotationCanvasGeometry.scaledToFit(CGRect(x: 10, y: 10, width: 20, height: 20), about: .zero, in: bounds),
                       CGRect(x: 10, y: 10, width: 20, height: 20))
    }

    // MARK: Painting

    func testArrowheadPointsAtTheTipAndShaftStopsInsideIt() throws {
        let head = try XCTUnwrap(ArrowGeometry.head(tip: CGPoint(x: 100, y: 0), tail: .zero, lineWidth: 4))
        XCTAssertEqual(head.polygon.first, CGPoint(x: 100, y: 0))
        XCTAssertLessThan(head.shaftEnd.x, 100)
        XCTAssertGreaterThan(head.shaftEnd.x, 100 - ArrowGeometry.headLength(lineWidth: 4))
        // Short arrows get a shorter head instead of one longer than the arrow.
        let short = try XCTUnwrap(ArrowGeometry.head(tip: CGPoint(x: 10, y: 0), tail: .zero, lineWidth: 8))
        XCTAssertGreaterThan(short.polygon[1].x, 0)
        XCTAssertNil(ArrowGeometry.head(tip: .zero, tail: .zero, lineWidth: 4))
    }

    func testDashPatternsScaleWithWidth() {
        XCTAssertEqual(AnnotationPainter.dashLengths(for: .solid, lineWidth: 4), [])
        XCTAssertEqual(AnnotationPainter.dashLengths(for: .dashed, lineWidth: 4), [8, 12])
        XCTAssertEqual(AnnotationPainter.dashLengths(for: .dotted, lineWidth: 4), [0, 8])
    }

    func testCountersAndPillsPickContrastingColors() {
        XCTAssertTrue(RGBAColor(red: 1, green: 0.8, blue: 0, alpha: 1).prefersDarkForeground)
        XCTAssertFalse(RGBAColor.red.prefersDarkForeground)
        XCTAssertFalse(RGBAColor.black.prefersDarkForeground)
        var text = Annotation(kind: .text, frame: CanvasRect(.zero))
        text.style.strokeColor = .white
        XCTAssertLessThan(AnnotationPainter.pillColor(for: text).relativeLuminance, 0.1)
        XCTAssertEqual(AnnotationPainter.outlineColor(for: text), .black)
    }

    func testExportDrawsDashesFilledArrowheadsAndRoundedCorners() throws {
        var dashed = Annotation(kind: .line, frame: CanvasRect(.zero), points: [
            CanvasPoint(CGPoint(x: 10, y: 20)), CanvasPoint(CGPoint(x: 190, y: 20))
        ])
        dashed.style.lineWidth = 4
        dashed.style.strokePattern = .dashed
        dashed.style.strokeColor = .black
        var arrow = Annotation(kind: .arrow, frame: CanvasRect(.zero), points: [
            CanvasPoint(CGPoint(x: 10, y: 80)), CanvasPoint(CGPoint(x: 190, y: 80))
        ])
        arrow.style.lineWidth = 4
        arrow.style.strokeColor = .black
        var rounded = Annotation(kind: .rectangle, frame: CanvasRect(CGRect(x: 20, y: 110, width: 120, height: 60)))
        rounded.style.lineWidth = 6
        rounded.style.roundedCorners = true
        rounded.style.strokeColor = .black
        let bitmap = try render([dashed, arrow, rounded], width: 200, height: 200)

        let dashSamples = (12...188).map { isDark(bitmap, $0, 20) }
        XCTAssertTrue(dashSamples.contains(true))
        XCTAssertTrue(dashSamples.contains(false), "dashed lines have gaps")

        // Off the shaft but inside the filled head near the tip.
        let headLength = ArrowGeometry.headLength(lineWidth: 4)
        XCTAssertTrue(isDark(bitmap, Int(190 - headLength * 0.65), 80 + 4))
        XCTAssertFalse(isDark(bitmap, 180, 80 + 12), "nothing outside the head")

        XCTAssertFalse(isDark(bitmap, 21, 111), "rounded corner leaves the corner empty")
        XCTAssertTrue(isDark(bitmap, 80, 110), "edge is still stroked")
    }

    func testExportedPillTextHasAContrastingBox() throws {
        let style = RichTextStyle(fontFamily: "System", fontSize: 20, foregroundColor: .white)
        var text = Annotation(kind: .text, frame: CanvasRect(CGRect(x: 40, y: 40, width: 120, height: 30)), text: "Hi",
                              richText: RichTextDocument(string: "Hi", runs: [RichTextRun(location: 0, length: 2, style: style)]))
        text.style.textEffect = .pill
        let bitmap = try render([text], width: 200, height: 120)
        // Right part of the frame has no glyphs: only the dark pill.
        XCTAssertTrue(isDark(bitmap, 150, 55))
        XCTAssertFalse(isDark(bitmap, 150, 100))
    }

    // MARK: Canvas interaction

    func testClickInsideAnEmptyRectangleDoesNotSelectItButItsEdgeDoes() throws {
        var rectangle = Annotation(kind: .rectangle, frame: CanvasRect(CGRect(x: 40, y: 40, width: 120, height: 80)))
        rectangle.style.lineWidth = 4
        let canvas = try makeCanvas([rectangle])
        click(canvas, at: CGPoint(x: 100, y: 80))
        XCTAssertTrue(canvas.selectedIDs.isEmpty)
        click(canvas, at: CGPoint(x: 41, y: 80))
        XCTAssertEqual(canvas.selectedIDs, [rectangle.id])
    }

    func testJustDrawnShapeCanBeResizedWithoutSwitchingTools() throws {
        let canvas = try makeCanvas([])
        canvas.tool = .rectangle
        canvas.style.lineWidth = 2
        drag(canvas, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 120, y: 80))
        XCTAssertEqual(canvas.annotations.count, 1)
        let drawn = try XCTUnwrap(canvas.annotations.first)
        XCTAssertEqual(canvas.selectedIDs, [drawn.id])

        let corner = AnnotationCanvasGeometry.selectionFrame(for: drawn, overlayPadding: 5)
        drag(canvas, from: CGPoint(x: corner.maxX, y: corner.maxY), to: CGPoint(x: corner.maxX + 30, y: corner.maxY + 20))
        XCTAssertEqual(canvas.annotations.count, 1, "dragging the handle resizes instead of drawing a new box")
        XCTAssertEqual(canvas.annotations[0].frame.width, drawn.frame.width + 30, accuracy: 0.5)
    }

    func testShiftDrawsASquareAndAClickAloneDrawsNothing() throws {
        let canvas = try makeCanvas([])
        canvas.tool = .ellipse
        click(canvas, at: CGPoint(x: 50, y: 50))
        XCTAssertTrue(canvas.annotations.isEmpty)
        drag(canvas, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 120, y: 60), flags: .shift)
        let frame = try XCTUnwrap(canvas.annotations.first?.frame)
        XCTAssertEqual(frame.width, frame.height, accuracy: 0.001)
    }

    func testMarqueeAndShiftClickBuildMultiSelections() throws {
        let first = Annotation(kind: .counter, frame: CanvasRect(CGRect(x: 20, y: 20, width: 30, height: 30)), counter: 1)
        let second = Annotation(kind: .counter, frame: CanvasRect(CGRect(x: 100, y: 20, width: 30, height: 30)), counter: 2)
        let canvas = try makeCanvas([first, second])
        drag(canvas, from: CGPoint(x: 5, y: 5), to: CGPoint(x: 150, y: 60))
        XCTAssertEqual(canvas.selectedIDs, [first.id, second.id])
        click(canvas, at: CGPoint(x: 115, y: 35), flags: .shift)
        XCTAssertEqual(canvas.selectedIDs, [first.id])
        click(canvas, at: CGPoint(x: 115, y: 35), flags: .shift)
        XCTAssertEqual(canvas.selectedIDs, [first.id, second.id])

        // Moving the group moves both.
        drag(canvas, from: CGPoint(x: 35, y: 35), to: CGPoint(x: 45, y: 55))
        XCTAssertEqual(canvas.annotations.map { $0.frame.x }, [30, 110])
        XCTAssertEqual(canvas.annotations.map { $0.frame.y }, [40, 40])
    }

    func testOptionDragDuplicatesTheSelection() throws {
        let counter = Annotation(kind: .counter, frame: CanvasRect(CGRect(x: 20, y: 20, width: 30, height: 30)), counter: 1)
        let canvas = try makeCanvas([counter])
        var changes: [AnnotationChange] = []
        canvas.onAnnotationsChanged = { _, change in changes.append(change) }
        click(canvas, at: CGPoint(x: 35, y: 35))
        drag(canvas, from: CGPoint(x: 35, y: 35), to: CGPoint(x: 95, y: 35), flags: .option)
        XCTAssertEqual(canvas.annotations.count, 2)
        XCTAssertEqual(canvas.annotations[0].frame.x, 20, "the original stays put")
        XCTAssertEqual(canvas.annotations[1].frame.x, 80)
        XCTAssertEqual(changes.last?.actionName, "Duplicate")
    }

    func testNewCountersContinueFromTheHighestNumber() throws {
        let existing = Annotation(kind: .counter, frame: CanvasRect(CGRect(x: 20, y: 20, width: 30, height: 30)), counter: 4)
        let canvas = try makeCanvas([existing])
        canvas.tool = .counter
        canvas.style.fontSize = 16
        click(canvas, at: CGPoint(x: 150, y: 100))
        XCTAssertEqual(canvas.annotations.last?.counter, 5)
    }

    func testClickWithTextToolStartsAutoWidthText() throws {
        let canvas = try makeCanvas([])
        canvas.tool = .text
        canvas.textStyle = RichTextStyle(fontSize: 20)
        click(canvas, at: CGPoint(x: 30, y: 30))
        XCTAssertEqual(canvas.annotations.first?.textSizing, .autoWidth)
        XCTAssertTrue(canvas.isEditingText)
        canvas.commitTextEditing()
        XCTAssertTrue(canvas.annotations.isEmpty, "empty text is discarded")
    }

    func testAutoWidthTextKeepsAlignedGlyphsInsideTheEditor() throws {
        for alignment in [RichTextAlignment.center, .right] {
            let canvas = try makeCanvas([])
            canvas.tool = .text
            canvas.textStyle = RichTextStyle(fontSize: 20)
            click(canvas, at: CGPoint(x: 10, y: 10))
            let editor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? NSTextView }.first)
            editor.insertText("Hello", replacementRange: NSRange(location: NSNotFound, length: 0))
            canvas.setTextAlignment(alignment)

            try assertTextFitsInsideEditor(editor)
            XCTAssertLessThan(editor.frame.width, 100, "short text still uses auto width")
            let editingFrame = editor.frame
            canvas.commitTextEditing()
            XCTAssertEqual(canvas.annotations[0].frame.cgRect, editingFrame, "commit keeps the editing layout")
        }
    }

    func testAutoWidthTextGrowsShrinksAndWrapsWhileTyping() throws {
        for alignment in [RichTextAlignment.left, .center, .right] {
            let canvas = try makeCanvas([])
            canvas.tool = .text
            canvas.textStyle = RichTextStyle(fontSize: 16, alignment: alignment)
            click(canvas, at: CGPoint(x: 140, y: 10))
            let editor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? NSTextView }.first)
            editor.insertText("Hi", replacementRange: NSRange(location: NSNotFound, length: 0))
            let shortSize = editor.frame.size
            try assertTextFitsInsideEditor(editor)

            editor.insertText(" a longer sentence that wraps", replacementRange: NSRange(location: NSNotFound, length: 0))
            let wrappedSize = editor.frame.size
            XCTAssertGreaterThan(wrappedSize.width, shortSize.width)
            XCTAssertGreaterThan(wrappedSize.height, shortSize.height)
            XCTAssertLessThanOrEqual(editor.frame.maxX, canvas.bounds.maxX)
            try assertTextFitsInsideEditor(editor)

            editor.selectAll(nil)
            editor.insertText("Hi", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertEqual(editor.frame.width, shortSize.width, accuracy: 0.01)
            XCTAssertEqual(editor.frame.height, shortSize.height, accuracy: 0.01)
            try assertTextFitsInsideEditor(editor)
        }
    }

    func testEscapeFromDrawingToolKeepsTheShapeSelectedForMovingAndResizing() throws {
        let canvas = try makeCanvas([])
        canvas.onRequest = { [weak canvas] request in
            if request == .escape { canvas?.tool = .select }
        }
        canvas.tool = .rectangle
        drag(canvas, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 120, y: 80))
        let shape = try XCTUnwrap(canvas.annotations.first)
        canvas.keyDown(with: try key(keyCode: 53, characters: "\u{1b}"))
        XCTAssertEqual(canvas.tool, .select)
        XCTAssertEqual(canvas.selectedIDs, [shape.id])

        drag(canvas, from: CGPoint(x: 70, y: 50), to: CGPoint(x: 80, y: 55))
        XCTAssertEqual(canvas.annotations[0].frame.x, shape.frame.x + 10)
        XCTAssertEqual(canvas.annotations[0].frame.y, shape.frame.y + 5)
        let moved = canvas.annotations[0]
        let corner = AnnotationCanvasGeometry.selectionFrame(for: moved, overlayPadding: 5)
        drag(canvas, from: CGPoint(x: corner.maxX, y: corner.maxY), to: CGPoint(x: corner.maxX + 20, y: corner.maxY + 10))
        XCTAssertGreaterThan(canvas.annotations[0].frame.width, moved.frame.width)
        XCTAssertGreaterThan(canvas.annotations[0].frame.height, moved.frame.height)
        XCTAssertEqual(canvas.annotations.count, 1)

        canvas.keyDown(with: try key(keyCode: 53, characters: "\u{1b}"))
        XCTAssertEqual(canvas.tool, .select)
        XCTAssertTrue(canvas.selectedIDs.isEmpty, "a second Escape deselects in Select mode")
    }

    func testEscapeFromInlineTextCommitsAndKeepsTextSelected() throws {
        for tool in [EditorTool.text, .select] {
            let canvas = try makeCanvas([])
            canvas.onRequest = { [weak canvas] request in
                if request == .escape { canvas?.tool = .select }
            }
            canvas.tool = .text
            click(canvas, at: CGPoint(x: 30, y: 30))
            let editor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? NSTextView }.first)
            editor.insertText("Hello", replacementRange: NSRange(location: NSNotFound, length: 0))
            if tool == .select {
                canvas.tool = .select
                canvas.keyDown(with: try key(keyCode: 36, characters: "\r"))
            }
            let activeEditor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? NSTextView }.first)
            activeEditor.keyDown(with: try key(keyCode: 53, characters: "\u{1b}"))
            XCTAssertFalse(canvas.isEditingText)
            XCTAssertEqual(canvas.tool, .select)
            XCTAssertEqual(canvas.annotations[0].text, "Hello")
            XCTAssertEqual(canvas.selectedIDs, [canvas.annotations[0].id])
        }
    }

    func testCounterSizeEditRefitsTheCircle() throws {
        var counter = Annotation(kind: .counter, frame: CanvasRect(CGRect(x: 20, y: 20, width: 40, height: 40)), counter: 1)
        counter.style.fontSize = 16
        let canvas = try makeCanvas([counter])
        canvas.setSelection([counter.id])
        XCTAssertTrue(canvas.applyStyleEdit(.counterSize(48)))
        let frame = canvas.annotations[0].frame.cgRect
        XCTAssertGreaterThan(frame.width, 40)
        XCTAssertEqual(frame.midX, 40, accuracy: 0.5, "stays centered")
    }

    func testAspectLockedCropKeepsItsRatioAtTheCanvasEdge() throws {
        let canvas = try makeCanvas([])
        canvas.tool = .crop
        canvas.setCropAspect(1)
        drag(canvas, from: CGPoint(x: 200, y: 20), to: CGPoint(x: 300, y: 70))
        let frame = try XCTUnwrap(canvas.annotations.first?.frame.cgRect)
        XCTAssertEqual(frame.width, frame.height, accuracy: 0.001)
        XCTAssertLessThanOrEqual(frame.maxX, 240.001)

        // Resizing the locked crop past the edge also keeps the ratio.
        canvas.setSelection([canvas.annotations[0].id])
        drag(canvas, from: CGPoint(x: frame.maxX, y: frame.maxY), to: CGPoint(x: 239, y: 150))
        let resized = canvas.annotations[0].frame.cgRect
        XCTAssertEqual(resized.width, resized.height, accuracy: 0.001)
        XCTAssertTrue(CGRect(x: 0, y: 0, width: 240, height: 160).insetBy(dx: -0.001, dy: -0.001).contains(resized))
    }

    func testAutoWidthTextWrapsAtTheCanvasEdgeAndGrowsTaller() throws {
        let style = RichTextStyle(fontSize: 16)
        let string = "A long sentence that cannot fit"
        var text = Annotation(kind: .text, frame: CanvasRect(CGRect(x: 150, y: 10, width: 20, height: 24)), text: string,
                              richText: RichTextDocument(string: string, runs: [RichTextRun(location: 0, length: string.utf16.count, style: style)]))
        text.textSizing = .autoWidth
        let canvas = try makeCanvas([text])
        let single = canvas.fittedTextFrame(for: Annotation(kind: .text, frame: CanvasRect(CGRect(x: 0, y: 10, width: 20, height: 24)), text: "A",
                                                            richText: RichTextDocument(string: "A", runs: [RichTextRun(location: 0, length: 1, style: style)])))
        let fitted = canvas.fittedTextFrame(for: text)
        XCTAssertLessThanOrEqual(fitted.maxX, 240.001)
        XCTAssertGreaterThan(fitted.height, single.height * 1.5, "wrapped lines add height instead of being clipped")
    }

    func testCropAspectFitsTheExistingCrop() throws {
        let crop = Annotation(kind: .crop, frame: CanvasRect(CGRect(x: 0, y: 0, width: 200, height: 100)))
        let canvas = try makeCanvas([crop])
        canvas.setCropAspect(1)
        XCTAssertEqual(canvas.annotations[0].frame.cgRect, CGRect(x: 50, y: 0, width: 100, height: 100))
        canvas.removeCrop()
        XCTAssertFalse(canvas.hasCrop)
    }

    func testDeleteKeyAndLayerOrderActOnTheSelection() throws {
        let back = Annotation(kind: .counter, frame: CanvasRect(CGRect(x: 20, y: 20, width: 30, height: 30)), counter: 1)
        let front = Annotation(kind: .counter, frame: CanvasRect(CGRect(x: 25, y: 25, width: 30, height: 30)), counter: 2)
        let canvas = try makeCanvas([back, front])
        canvas.setSelection([back.id])
        canvas.arrange(.front, actionName: "Bring to Front")
        XCTAssertEqual(canvas.annotations.map(\.id), [front.id, back.id])
        canvas.keyDown(with: try key(keyCode: 51, characters: "\u{7f}"))
        XCTAssertEqual(canvas.annotations.map(\.id), [front.id])
    }

    func testSingleKeyShortcutsMapToRequests() {
        XCTAssertEqual(EditorCanvasView.request(forKey: "r", shift: false), .selectTool(.rectangle))
        XCTAssertEqual(EditorCanvasView.request(forKey: "T", shift: false), .selectTool(.text))
        XCTAssertEqual(EditorCanvasView.request(forKey: "[", shift: false), .adjustSize(-1))
        XCTAssertEqual(EditorCanvasView.request(forKey: "]", shift: false), .adjustSize(1))
        XCTAssertEqual(EditorCanvasView.request(forKey: "3", shift: false), .paletteColor(2))
        XCTAssertEqual(EditorCanvasView.request(forKey: "?", shift: true), .showShortcuts)
        XCTAssertNil(EditorCanvasView.request(forKey: "z", shift: false))
        XCTAssertEqual(Set(EditorTool.allCases.map(\.shortcutKey)).count, EditorTool.allCases.count, "tool keys are unique")
    }

    // MARK: Helpers

    private func assertTextFitsInsideEditor(_ editor: NSTextView, file: StaticString = #filePath, line: UInt = #line) throws {
        let container = try XCTUnwrap(editor.textContainer, file: file, line: line)
        let layout = try XCTUnwrap(editor.layoutManager, file: file, line: line)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        let contentWidth = editor.bounds.width - editor.textContainerInset.width * 2
        XCTAssertEqual(container.containerSize.width, contentWidth, accuracy: 0.01, file: file, line: line)
        XCTAssertGreaterThanOrEqual(used.minX, -0.01, file: file, line: line)
        XCTAssertLessThanOrEqual(used.maxX, contentWidth + 0.01, "aligned glyphs must stay visible", file: file, line: line)
        XCTAssertLessThanOrEqual(used.maxY + editor.textContainerInset.height * 2, editor.bounds.height + 0.01, file: file, line: line)
    }

    private func makeCanvas(_ annotations: [Annotation]) throws -> EditorCanvasView {
        EditorCanvasView(
            image: try solidImage(width: 240, height: 160),
            canvasSize: CGSize(width: 240, height: 160),
            annotations: annotations,
            ocrResults: []
        )
    }

    private func mouseEvent(_ type: NSEvent.EventType, _ canvas: EditorCanvasView, _ point: CGPoint, flags: NSEvent.ModifierFlags = [], clicks: Int = 1) -> NSEvent {
        NSEvent.mouseEvent(
            with: type,
            location: canvas.convert(point, to: nil),
            modifierFlags: flags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: clicks,
            pressure: 1
        )!
    }

    private func click(_ canvas: EditorCanvasView, at point: CGPoint, flags: NSEvent.ModifierFlags = []) {
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, canvas, point, flags: flags))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, canvas, point, flags: flags))
    }

    private func drag(_ canvas: EditorCanvasView, from start: CGPoint, to end: CGPoint, flags: NSEvent.ModifierFlags = []) {
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, canvas, start, flags: flags))
        let middle = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, canvas, middle, flags: flags))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, canvas, end, flags: flags))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, canvas, end, flags: flags))
    }

    private func key(keyCode: UInt16, characters: String, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    private func render(_ annotations: [Annotation], width: Int, height: Int) throws -> NSBitmapImageRep {
        let source = try solidImage(width: width, height: height)
        let session = CaptureSession(
            manifest: CaptureManifest(id: UUID(), createdAt: .now, modifiedAt: .now, captureMode: .region, pixelWidth: width, pixelHeight: height, displayScale: 1),
            annotations: annotations,
            ocrResults: []
        )
        let output = try CoreGraphicsImageRenderer().render(source: ImagePayload(image: source), session: session, options: ExportOptions()).image
        return NSBitmapImageRep(cgImage: output)
    }

    /// Top-left pixel coordinates, like the canvas.
    private func isDark(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) -> Bool {
        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
        return color.redComponent + color.greenComponent + color.blueComponent < 1.2
    }
}
