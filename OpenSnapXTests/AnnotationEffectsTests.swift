import CoreGraphics
import CoreImage
import XCTest
@testable import OpenSnapX

final class AnnotationEffectsTests: XCTestCase {
    // MARK: Strength

    func testStrengthIsDefinedInPointsAndScalesWithDisplayScale() {
        XCTAssertEqual(AnnotationEffects.strength(displayScale: 1), .init(blurRadius: 12, pixelateBlockSize: 14))
        XCTAssertEqual(AnnotationEffects.strength(displayScale: 2), .init(blurRadius: 24, pixelateBlockSize: 28))
        XCTAssertEqual(AnnotationEffects.strength(displayScale: 3), .init(blurRadius: 36, pixelateBlockSize: 42))
    }

    func testStrengthFollowsNonDestructiveResize() {
        // 2x capture shrunk to half size: the exporter filters the smaller image,
        // so effects shrink with it and look the same relative to the content.
        XCTAssertEqual(
            AnnotationEffects.strength(displayScale: 2, imageScale: 0.5),
            .init(blurRadius: 12, pixelateBlockSize: 14)
        )
        XCTAssertEqual(
            AnnotationEffects.strength(displayScale: 1, imageScale: 2),
            .init(blurRadius: 24, pixelateBlockSize: 28)
        )
    }

    func testStrengthIgnoresInvalidScales() {
        XCTAssertEqual(AnnotationEffects.strength(displayScale: 0), AnnotationEffects.strength(displayScale: 1))
        XCTAssertEqual(AnnotationEffects.strength(displayScale: .nan), AnnotationEffects.strength(displayScale: 1))
        XCTAssertEqual(
            AnnotationEffects.strength(displayScale: 1, imageScale: -3),
            AnnotationEffects.strength(displayScale: 1)
        )
    }

    func testStrengthNeverDropsBelowOnePixel() {
        let tiny = AnnotationEffects.strength(displayScale: 1, imageScale: 0.01)
        XCTAssertEqual(tiny.blurRadius, 1)
        XCTAssertEqual(tiny.pixelateBlockSize, 1)
    }

    func testResizeScaleIsTheGeometricMeanOfBothAxes() {
        XCTAssertEqual(
            AnnotationEffects.resizeScale(
                sourcePixelSize: CGSize(width: 200, height: 100),
                outputPixelSize: CGSize(width: 100, height: 50)
            ),
            0.5,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            AnnotationEffects.resizeScale(
                sourcePixelSize: CGSize(width: 100, height: 100),
                outputPixelSize: CGSize(width: 200, height: 50)
            ),
            1,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            AnnotationEffects.resizeScale(sourcePixelSize: .zero, outputPixelSize: CGSize(width: 5, height: 5)),
            1
        )
    }

    // MARK: Rendering

    func testRegionRenderEqualsCropOfWholeImageRender() throws {
        let source = try stripedImage(width: 64, height: 48)
        let context = CIContext(options: [.cacheIntermediates: false])
        let strength = AnnotationEffects.strength(displayScale: 1)
        let region = CGRect(x: 13, y: 9, width: 30, height: 22)

        for kind in [AnnotationKind.blur, .pixelate] {
            let whole = try XCTUnwrap(AnnotationEffects.render(
                kind: kind,
                from: source,
                region: CGRect(x: 0, y: 0, width: 64, height: 48),
                strength: strength,
                context: context
            ))
            let part = try XCTUnwrap(AnnotationEffects.render(
                kind: kind, from: source, region: region, strength: strength, context: context
            ))
            XCTAssertEqual(part.rect, region)
            let expected = try XCTUnwrap(whole.image.cropping(to: part.rect))
            let partBytes = try rgbaBytes(of: part.image)
            let expectedBytes = try rgbaBytes(of: expected)
            XCTAssertEqual(partBytes.count, expectedBytes.count)
            // Core Image renders in tiles, so blur may differ by a level or two.
            let tolerance = kind == .pixelate ? 0 : 2
            let worst = zip(partBytes, expectedBytes).map { abs(Int($0) - Int($1)) }.max() ?? 0
            XCTAssertLessThanOrEqual(worst, tolerance, "\(kind)")
        }
    }

    func testPixelateGridIsAnchoredToTheImageTopLeft() throws {
        let source = try stripedImage(width: 48, height: 48)
        let strength = AnnotationEffects.Strength(blurRadius: 4, pixelateBlockSize: 8)
        let rendered = try XCTUnwrap(AnnotationEffects.render(
            kind: .pixelate,
            from: source,
            region: CGRect(x: 0, y: 0, width: 48, height: 48),
            strength: strength,
            context: CIContext()
        ))
        let bytes = try rgbaBytes(of: rendered.image)
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(bytes[(y * 48 + x) * 4..<(y * 48 + x) * 4 + 4]) }
        XCTAssertEqual(pixel(0, 0)[3], 255, "border cells must stay opaque")
        XCTAssertEqual(pixel(47, 47)[3], 255, "border cells must stay opaque")

        // Every 8x8 cell starting at the top-left corner is a single flat colour.
        for cellY in 0..<6 {
            for cellX in 0..<6 {
                let reference = pixel(cellX * 8, cellY * 8)
                for dy in 0..<8 {
                    for dx in 0..<8 {
                        if pixel(cellX * 8 + dx, cellY * 8 + dy) != reference {
                            return XCTFail("cell \(cellX),\(cellY) is not flat")
                        }
                    }
                }
            }
        }
    }

    func testPixelateGridDoesNotDependOnTheRequestedRegion() throws {
        let source = try stripedImage(width: 48, height: 48)
        let strength = AnnotationEffects.Strength(blurRadius: 4, pixelateBlockSize: 8)
        let context = CIContext()
        let whole = try XCTUnwrap(AnnotationEffects.render(
            kind: .pixelate, from: source,
            region: CGRect(x: 0, y: 0, width: 48, height: 48), strength: strength, context: context
        ))
        let offset = try XCTUnwrap(AnnotationEffects.render(
            kind: .pixelate, from: source,
            region: CGRect(x: 5, y: 3, width: 20, height: 20), strength: strength, context: context
        ))
        let expected = try XCTUnwrap(whole.image.cropping(to: offset.rect))
        XCTAssertTrue(try rgbaBytes(of: offset.image) == (try rgbaBytes(of: expected)))
    }

    func testRenderClipsToImageAndRejectsEmptyRegions() throws {
        let source = try stripedImage(width: 20, height: 20)
        let context = CIContext()
        let strength = AnnotationEffects.strength(displayScale: 1)

        let clipped = try XCTUnwrap(AnnotationEffects.render(
            kind: .blur, from: source,
            region: CGRect(x: 10, y: 10, width: 50, height: 50), strength: strength, context: context
        ))
        XCTAssertEqual(clipped.rect, CGRect(x: 10, y: 10, width: 10, height: 10))
        XCTAssertNil(AnnotationEffects.render(
            kind: .blur, from: source,
            region: CGRect(x: 40, y: 40, width: 5, height: 5), strength: strength, context: context
        ))
        XCTAssertNil(AnnotationEffects.render(
            kind: .rectangle, from: source,
            region: CGRect(x: 0, y: 0, width: 5, height: 5), strength: strength, context: context
        ))
    }

    // MARK: Export parity

    func testExportedBlurSamplesPixelsOutsideTheBoxLikeThePreview() throws {
        // Left half red, right half blue; blur only the right half. Sampling the
        // whole image bleeds red into the box's left edge, as the preview shows.
        // Cropping to the box first (the old export) left that edge pure blue.
        let output = try render(
            source: try halvesImage(width: 120, height: 40),
            annotations: [Annotation(kind: .blur, frame: CanvasRect(CGRect(x: 60, y: 0, width: 60, height: 40)))]
        )
        let bytes = try rgbaBytes(of: output)
        let edge = pixel(bytes, width: 120, x: 61, y: 20)
        XCTAssertGreaterThan(edge.r, 60, "red should bleed into the blurred box from the outside")
        XCTAssertGreaterThan(edge.b, 60)
        let farInside = pixel(bytes, width: 120, x: 115, y: 20)
        XCTAssertLessThan(farInside.r, 10)
        let outside = pixel(bytes, width: 120, x: 20, y: 20)
        XCTAssertGreaterThan(outside.r, 240, "pixels outside the box are untouched")
    }

    func testExportedEffectMatchesTheSharedPreviewFunction() throws {
        let source = try stripedImage(width: 80, height: 60)
        let frame = CGRect(x: 10, y: 8, width: 40, height: 30)
        for kind in [AnnotationKind.blur, .pixelate] {
            let exported = try render(source: source, annotations: [Annotation(kind: kind, frame: CanvasRect(frame))])
            let preview = try XCTUnwrap(AnnotationEffects.render(
                kind: kind, from: source, region: frame,
                strength: AnnotationEffects.strength(displayScale: 1), context: CIContext()
            ))
            let exportedBytes = try rgbaBytes(of: exported)
            let previewBytes = try rgbaBytes(of: preview.image)
            for y in 0..<Int(frame.height) {
                for x in 0..<Int(frame.width) {
                    let a = pixel(exportedBytes, width: 80, x: Int(frame.minX) + x, y: Int(frame.minY) + y)
                    let b = pixel(previewBytes, width: Int(frame.width), x: x, y: y)
                    XCTAssertEqual(a.r, b.r, accuracy: 1, "\(kind) \(x),\(y)")
                    XCTAssertEqual(a.g, b.g, accuracy: 1)
                    XCTAssertEqual(a.b, b.b, accuracy: 1)
                }
            }
        }
    }

    func testBlurNearACropBoundaryStillSamplesTheUncroppedImage() throws {
        // Crop away the red half but blur the crop's left edge: the preview shows the
        // blur reaching into the cropped-away red, and so does the export.
        let source = try halvesImage(width: 120, height: 40)
        let output = try render(
            source: source,
            annotations: [
                Annotation(kind: .crop, frame: CanvasRect(CGRect(x: 60, y: 0, width: 60, height: 40))),
                Annotation(kind: .blur, frame: CanvasRect(CGRect(x: 60, y: 0, width: 60, height: 40)))
            ]
        )
        XCTAssertEqual(output.width, 60)
        let bytes = try rgbaBytes(of: output)
        XCTAssertGreaterThan(pixel(bytes, width: 60, x: 1, y: 20).r, 60)
        XCTAssertLessThan(pixel(bytes, width: 60, x: 55, y: 20).r, 10)
    }

    func testEffectsAreStrongerOnRetinaCaptures() throws {
        // A 1px checkerboard: the 2x capture must come out at least as smooth as 1x.
        let source = try checkerboard(width: 120, height: 60)
        func contrast(displayScale: Double) throws -> Int {
            let output = try render(
                source: source,
                annotations: [Annotation(kind: .blur, frame: CanvasRect(CGRect(x: 0, y: 0, width: 120, height: 60)))],
                displayScale: displayScale
            )
            let bytes = try rgbaBytes(of: output)
            let values = (30..<90).map { Int(pixel(bytes, width: 120, x: $0, y: 30).r) }
            return (values.max() ?? 0) - (values.min() ?? 0)
        }
        let oneX = try contrast(displayScale: 1)
        let twoX = try contrast(displayScale: 2)
        XCTAssertLessThanOrEqual(twoX, oneX)
        XCTAssertLessThan(twoX, 8)
    }

    func testPixelateBlockSizeScalesWithResize() throws {
        // displayScale 2 and the image halved: block = 14 * 2 * 0.5 = 14 output px.
        let source = try stripedImage(width: 112, height: 112)
        var manifest = CaptureManifest(
            id: UUID(), createdAt: .now, modifiedAt: .now, captureMode: .region,
            pixelWidth: 112, pixelHeight: 112, displayScale: 2
        )
        manifest.resize = ImageResizeConfiguration(pixelWidth: 56, pixelHeight: 56)
        let session = CaptureSession(
            manifest: manifest,
            annotations: [Annotation(kind: .pixelate, frame: CanvasRect(CGRect(x: 0, y: 0, width: 56, height: 56)))],
            ocrResults: []
        )
        let output = try CoreGraphicsImageRenderer().render(
            source: ImagePayload(image: source), session: session, options: ExportOptions()
        ).image
        let bytes = try rgbaBytes(of: output)
        // 56 / 14 = 4 flat cells per axis (block 14px).
        for cell in 0..<4 {
            let reference = pixel(bytes, width: 56, x: cell * 14, y: 0)
            for dx in 0..<14 {
                XCTAssertEqual(pixel(bytes, width: 56, x: cell * 14 + dx, y: 0).r, reference.r, accuracy: 1)
            }
        }
    }

    // MARK: Helpers

    private func render(source: CGImage, annotations: [Annotation], displayScale: Double = 1) throws -> CGImage {
        let session = CaptureSession(
            manifest: CaptureManifest(
                id: UUID(), createdAt: .now, modifiedAt: .now, captureMode: .region,
                pixelWidth: source.width, pixelHeight: source.height, displayScale: displayScale
            ),
            annotations: annotations,
            ocrResults: []
        )
        return try CoreGraphicsImageRenderer().render(
            source: ImagePayload(image: source), session: session, options: ExportOptions()
        ).image
    }

    private func pixel(_ bytes: [UInt8], width: Int, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        let index = (y * width + x) * 4
        return (bytes[index], bytes[index + 1], bytes[index + 2])
    }

    private func halvesImage(width: Int, height: Int) throws -> CGImage {
        try drawn(width: width, height: height) { context in
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
            context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
            context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
        }
    }

    /// Deterministic busy image: diagonal colour stripes.
    private func stripedImage(width: Int, height: Int) throws -> CGImage {
        try drawn(width: width, height: height) { context in
            for y in 0..<height {
                for x in 0..<width {
                    let value = CGFloat((x * 7 + y * 13) % 17) / 16
                    context.setFillColor(CGColor(red: value, green: 1 - value, blue: CGFloat((x + y) % 5) / 4, alpha: 1))
                    context.fill(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
        }
    }

    private func checkerboard(width: Int, height: Int) throws -> CGImage {
        try drawn(width: width, height: height) { context in
            for y in 0..<height {
                for x in 0..<width where (x + y) % 2 == 0 {
                    context.setFillColor(CGColor(gray: 1, alpha: 1))
                    context.fill(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
        }
    }

    private func drawn(width: Int, height: Int, _ body: (CGContext) -> Void) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        body(context)
        return try XCTUnwrap(context.makeImage())
    }
}
