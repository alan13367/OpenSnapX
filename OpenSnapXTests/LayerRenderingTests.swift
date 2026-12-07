import AppKit
import IOSurface
import XCTest
@testable import OpenSnapX

@MainActor
final class LayerRenderingTests: XCTestCase {
    // MARK: Surfaces

    func testSurfaceHoldsTheImageUprightInItsOwnColorSpace() throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        // Top row red, the rest blue.
        let image = try drawn(width: 6, height: 4, space: p3) { context in
            context.setFillColor(CGColor(colorSpace: p3, components: [0, 0, 1, 1])!)
            context.fill(CGRect(x: 0, y: 0, width: 6, height: 4))
            context.setFillColor(CGColor(colorSpace: p3, components: [1, 0, 0, 1])!)
            context.fill(CGRect(x: 0, y: 3, width: 6, height: 1))
        }
        let surface = try XCTUnwrap(IOSurface.displaying(image))
        XCTAssertEqual(surface.width, 6)
        XCTAssertEqual(surface.height, 4)
        XCTAssertEqual(pixel(surface, 2, 0), [0, 0, 255, 255], "BGRA red on top")
        XCTAssertEqual(pixel(surface, 2, 3), [255, 0, 0, 255], "BGRA blue below")
        XCTAssertNotNil(IOSurfaceCopyValue(surface, kIOSurfaceColorSpace))
    }

    func testReducedSurfaceAveragesInsteadOfSkippingPixels() throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        // One-pixel stripes: dropping every other column would give solid black or white.
        let image = try drawn(width: 64, height: 64, space: space) { context in
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            for x in stride(from: 0, to: 64, by: 2) { context.fill(CGRect(x: x, y: 0, width: 1, height: 64)) }
        }
        let surface = try XCTUnwrap(IOSurface.displaying(image, size: PixelSize(width: 16, height: 16)))
        XCTAssertEqual(surface.width, 16)
        XCTAssertEqual(Int(pixel(surface, 8, 8)[0]), 128, accuracy: 30)
    }

    func testContentsMatchTheScreenWhenShownSmallerAndTheImageOtherwise() {
        let image = PixelSize(width: 2_000, height: 1_000)
        func contents(_ width: Int, _ height: Int) -> PixelSize? {
            ImageLayerView.contentsSize(for: image, displayedAt: PixelSize(width: width, height: height))
        }
        XCTAssertEqual(contents(1_461, 731), PixelSize(width: 1_461, height: 731))
        XCTAssertNil(contents(2_000, 1_000))
        XCTAssertNil(contents(4_000, 2_000), "zooming in shows the capture's own pixels")
        XCTAssertNil(contents(0, 0))
    }

    func testTilesCoverLongCapturesExactlyAndFitOneTexture() {
        XCTAssertEqual(TiledImageView.tileRects(width: 6_016, height: 3_384).count, 1, "a 6K display is one tile")
        let rects = TiledImageView.tileRects(width: 7_000, height: 20_000)
        XCTAssertEqual(rects.reduce(0) { $0 + $1.width * $1.height }, 7_000 * 20_000)
        XCTAssertEqual(rects.reduce(CGRect.null) { $0.union($1) }, CGRect(x: 0, y: 0, width: 7_000, height: 20_000))
        XCTAssertTrue(rects.allSatisfy { $0.width <= 16_384 && $0.height <= 16_384 && !$0.isEmpty })
    }

    func testOnlyTilesNearTheVisibleAreaAreLoaded() throws {
        let image = try drawn(width: 100, height: 30_000, space: CGColorSpace(name: CGColorSpace.sRGB)!) { _ in }
        let view = TiledImageView(image: image, frame: CGRect(x: 0, y: 0, width: 100, height: 30_000))
        let size = PixelSize(width: 100, height: 30_000)
        func loaded() -> [Bool] { view.subviews.compactMap { ($0 as? ImageLayerView)?.isLoaded } }

        view.layoutTiles(visible: CGRect(x: 0, y: 0, width: 100, height: 800), displaySize: size)
        XCTAssertEqual(loaded(), [true, false, false, false, false])
        view.layoutTiles(visible: CGRect(x: 0, y: 12_000, width: 100, height: 800), displaySize: size)
        XCTAssertEqual(loaded(), [false, true, true, false, false])
        for (upper, lower) in zip(view.subviews, view.subviews.dropFirst()) {
            XCTAssertEqual(upper.frame.maxY, lower.frame.minY, accuracy: 0.001)
        }
    }

    func testSurfaceOfACroppedImageHoldsOnlyThatPart() throws {
        let image = try drawn(width: 10, height: 100, space: CGColorSpace(name: CGColorSpace.sRGB)!) { context in
            for y in 0..<100 {
                context.setFillColor(CGColor(srgbRed: CGFloat(99 - y) / 255, green: 0, blue: 0, alpha: 1))
                context.fill(CGRect(x: 0, y: y, width: 10, height: 1))
            }
        }
        let part = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 40, width: 10, height: 20)))
        let surface = try XCTUnwrap(IOSurface.displaying(part))
        XCTAssertEqual(surface.height, 20)
        XCTAssertEqual(pixel(surface, 5, 0)[2], 40)
        XCTAssertEqual(pixel(surface, 5, 19)[2], 59)
    }

    func testShrinkingNeverMakesColorsBrighterThanTheirAlpha() throws {
        // A hard translucent edge makes the filter overshoot.
        let image = try drawn(width: 300, height: 300, space: CGColorSpace(name: CGColorSpace.sRGB)!) { context in
            context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.5))
            context.fill(CGRect(x: 100, y: 100, width: 100, height: 100))
        }
        let resized = try ImageCodec.resized(image, to: CGSize(width: 217, height: 217))
        let data = try XCTUnwrap(resized.dataProvider?.data as Data?)
        for y in 0..<217 {
            for x in 0..<217 {
                let i = y * resized.bytesPerRow + x * 4
                XCTAssertLessThanOrEqual(max(data[i], data[i + 1], data[i + 2]), data[i + 3])
            }
        }
    }

    // MARK: Capture overlay

    func testDimmingCoversEverythingButTheSelectionExactlyOnce() {
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 80)
        let holes = [
            CGRect(x: 20, y: 10, width: 30, height: 40),
            CGRect(x: -15, y: 10, width: 30, height: 40),
            CGRect(x: 90, y: 70, width: 50, height: 50),
            CGRect(x: 10.3, y: 10.2, width: 20.4, height: 20.1),
            bounds
        ]
        for hole in holes {
            let rects = CaptureSelectionChromeView.dimRects(around: hole, in: bounds, scale: 2)
            for (index, rect) in rects.enumerated() {
                XCTAssertTrue(bounds.contains(rect))
                for other in rects.dropFirst(index + 1) {
                    let overlap = rect.intersection(other)
                    XCTAssertTrue(overlap.isNull || overlap.isEmpty, "seams would show twice as dark")
                }
            }
            let visible = hole.intersection(bounds)
            let covered = rects.reduce(0) { $0 + $1.width * $1.height }
            // Snapping to device pixels moves each edge by at most a quarter point.
            XCTAssertEqual(covered, 8_000 - visible.width * visible.height, accuracy: 0.25 * 2 * (visible.width + visible.height) + 0.5)
        }
    }

    func testDimmingCoversTheWholeDisplayWithoutASelectionOnIt() {
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 80)
        XCTAssertEqual(CaptureSelectionChromeView.dimRects(around: nil, in: bounds, scale: 2), [bounds])
        XCTAssertEqual(
            CaptureSelectionChromeView.dimRects(around: CGRect(x: 300, y: 0, width: 50, height: 50), in: bounds, scale: 2),
            [bounds]
        )
    }

    // MARK: Canvas

    func testAnnotationOverlayFollowsTheVisiblePartOfTheCanvas() throws {
        let image = try drawn(width: 2_000, height: 1_500, space: CGColorSpace(name: CGColorSpace.sRGB)!) { _ in }
        let canvas = EditorCanvasView(
            image: image, canvasSize: CGSize(width: 2_000, height: 1_500), annotations: [], ocrResults: []
        )
        let scrollView = NSScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        scrollView.documentView = canvas
        let overlay = try XCTUnwrap(canvas.subviews.compactMap { $0 as? EditorAnnotationOverlayView }.first)
        XCTAssertTrue(overlay.isHidden, "an unedited capture needs no overlay bitmap")

        canvas.annotations = [Annotation(kind: .rectangle, frame: CanvasRect(CGRect(x: 10, y: 10, width: 50, height: 50)))]
        XCTAssertFalse(overlay.isHidden)
        canvas.scroll(CGPoint(x: 700, y: 500))
        XCTAssertEqual(overlay.frame, canvas.visibleRect.intersection(canvas.bounds))
        XCTAssertEqual(overlay.bounds, overlay.frame, "overlay coordinates are canvas coordinates")
        XCTAssertLessThanOrEqual(overlay.frame.width, 400)
    }

    func testOverlayCoversWholeScreenPixelsAtFractionalZoom() throws {
        let image = try drawn(width: 1_001, height: 777, space: CGColorSpace(name: CGColorSpace.sRGB)!) { _ in }
        let canvas = EditorCanvasView(
            image: image, canvasSize: CGSize(width: 1_001, height: 777), annotations: [], ocrResults: []
        )
        let scrollView = NSScrollView(frame: CGRect(x: 0, y: 0, width: 800, height: 800))
        scrollView.contentView = CenteredClipView()
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.1
        scrollView.documentView = canvas
        let tiles = try XCTUnwrap(canvas.subviews.compactMap { $0 as? TiledImageView }.first)
        let overlay = try XCTUnwrap(canvas.subviews.compactMap { $0 as? EditorAnnotationOverlayView }.first)
        for magnification in [0.4137, 0.3333, 0.2719] as [CGFloat] {
            scrollView.magnification = magnification
            // Views outside a window assume a Retina display.
            let pixels = overlay.frame.width * scrollView.magnification * 2
            XCTAssertEqual(pixels, pixels.rounded(), accuracy: 0.001)
            XCTAssertEqual(overlay.frame.width, tiles.frame.width, accuracy: 0.001)
            XCTAssertEqual(overlay.frame.height, tiles.frame.height, accuracy: 0.001)
            XCTAssertEqual(overlay.bounds, overlay.frame)
        }
    }

    func testResizingTheImageResizesWhatIsShown() throws {
        let image = try drawn(width: 400, height: 300, space: CGColorSpace(name: CGColorSpace.sRGB)!) { _ in }
        let canvas = EditorCanvasView(
            image: image, canvasSize: CGSize(width: 400, height: 300), annotations: [], ocrResults: []
        )
        let scrollView = NSScrollView(frame: CGRect(x: 0, y: 0, width: 800, height: 800))
        scrollView.documentView = canvas
        for size in [CGSize(width: 200, height: 150), CGSize(width: 600, height: 450)] {
            canvas.resize(to: size, annotations: [])
            let tiles = try XCTUnwrap(canvas.subviews.compactMap { $0 as? TiledImageView }.first)
            let overlay = try XCTUnwrap(canvas.subviews.compactMap { $0 as? EditorAnnotationOverlayView }.first)
            XCTAssertEqual(tiles.frame, CGRect(origin: .zero, size: size))
            XCTAssertEqual(tiles.subviews.first?.frame, CGRect(origin: .zero, size: size))
            XCTAssertEqual(overlay.frame, CGRect(origin: .zero, size: size))
            XCTAssertEqual(overlay.bounds, overlay.frame)
        }
    }

    // MARK: Helpers

    private func pixel(_ surface: IOSurface, _ x: Int, _ y: Int) -> [UInt8] {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let start = surface.baseAddress + y * surface.bytesPerRow + x * 4
        return Array(UnsafeRawBufferPointer(start: start, count: 4))
    }

    private func drawn(width: Int, height: Int, space: CGColorSpace, _ body: (CGContext) -> Void) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        body(context)
        return try XCTUnwrap(context.makeImage())
    }
}
