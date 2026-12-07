import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import OpenSnapX

final class ImageRendererTests: XCTestCase {
    /// Saturated one-pixel detail is what reduced color resolution destroys.
    func testHighJPEGQualityKeepsFullColorResolution() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        for x in 0..<64 {
            context.setFillColor(x % 2 == 0 ? CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1) : CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
            context.fill(CGRect(x: x, y: 0, width: 1, height: 64))
        }
        let image = try XCTUnwrap(context.makeImage())
        // 94.6% is shown as 95% next to the slider.
        for quality in [ExportOptions.defaultJPEGQuality, 0.946, 1] {
            let decoded = NSBitmapImageRep(cgImage: try ImageCodec.image(from: ImageCodec.data(from: image, format: .jpeg, quality: quality)))
            let red = try XCTUnwrap(decoded.colorAt(x: 30, y: 30)), blue = try XCTUnwrap(decoded.colorAt(x: 31, y: 30))
            XCTAssertGreaterThan(red.redComponent, 0.9)
            XCTAssertLessThan(red.blueComponent, 0.1)
            XCTAssertGreaterThan(blue.blueComponent, 0.9)
            XCTAssertLessThan(blue.redComponent, 0.1)
        }
    }

    func testAnnotatedRenderPreservesWideColorProfile() throws {
        let source = try solidImage(
            width: 80,
            height: 60,
            colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!
        )
        let session = CaptureSession(
            manifest: CaptureManifest(
                id: UUID(), createdAt: .now, modifiedAt: .now, captureMode: .region,
                pixelWidth: 80, pixelHeight: 60, displayScale: 2
            ),
            annotations: [Annotation(
                kind: .rectangle,
                frame: CanvasRect(CGRect(x: 10, y: 10, width: 30, height: 20))
            )],
            ocrResults: []
        )

        let output = try CoreGraphicsImageRenderer().render(
            source: ImagePayload(image: source),
            session: session,
            options: ExportOptions()
        ).image

        XCTAssertEqual(output.colorSpace?.name, CGColorSpace.displayP3)
    }

    func testRedactionIsFlattenedIntoRenderedPixels() throws {
        let source = try solidImage(width: 80, height: 80)
        let redact = Annotation(
            kind: .redact,
            frame: CanvasRect(CGRect(x: 10, y: 10, width: 30, height: 30)),
            style: AnnotationStyle(strokeColor: .black, fillColor: .black)
        )
        let session = CaptureSession(
            manifest: CaptureManifest(id: UUID(), createdAt: .now, modifiedAt: .now, captureMode: .region, pixelWidth: 80, pixelHeight: 80, displayScale: 1),
            annotations: [redact],
            ocrResults: []
        )
        let output = try CoreGraphicsImageRenderer().render(source: ImagePayload(image: source), session: session, options: ExportOptions()).image
        let bitmap = NSBitmapImageRep(cgImage: output)
        var redactedPixels = 0
        for y in 0..<80 {
            for x in 0..<80 {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(NSColorSpace.sRGB) else { continue }
                if color.redComponent < 0.05, color.greenComponent < 0.05, color.blueComponent < 0.05 {
                    redactedPixels += 1
                }
            }
        }
        XCTAssertGreaterThanOrEqual(redactedPixels, 850)
        XCTAssertLessThanOrEqual(redactedPixels, 950)
    }

    func testRichTextBackgroundAndForegroundAreFlattened() throws {
        let source = try solidImage(width: 180, height: 90)
        let style = RichTextStyle(
            fontFamily: "Helvetica",
            fontSize: 34,
            isBold: true,
            isUnderlined: true,
            isStruckThrough: true,
            foregroundColor: RGBAColor(red: 0.9, green: 0.05, blue: 0.05, alpha: 1),
            backgroundColor: RGBAColor(red: 1, green: 0.85, blue: 0.05, alpha: 1),
            alignment: .center
        )
        let text = "Rich text"
        let annotation = Annotation(
            kind: .text,
            frame: CanvasRect(CGRect(x: 10, y: 10, width: 160, height: 60)),
            text: text,
            richText: RichTextDocument(
                string: text,
                runs: [RichTextRun(location: 0, length: text.utf16.count, style: style)]
            )
        )
        let session = CaptureSession(
            manifest: CaptureManifest(
                id: UUID(), createdAt: .now, modifiedAt: .now, captureMode: .region,
                pixelWidth: 180, pixelHeight: 90, displayScale: 1
            ),
            annotations: [annotation],
            ocrResults: []
        )

        let output = try CoreGraphicsImageRenderer().render(
            source: ImagePayload(image: source),
            session: session,
            options: ExportOptions()
        ).image
        let bitmap = NSBitmapImageRep(cgImage: output)
        var redPixels = 0
        var yellowPixels = 0
        for y in 0..<output.height {
            for x in 0..<output.width {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.redComponent > 0.65,
                   color.greenComponent < 0.35,
                   color.blueComponent < 0.35 {
                    redPixels += 1
                }
                if color.redComponent > 0.8,
                   color.greenComponent > 0.6,
                   color.blueComponent < 0.35 {
                    yellowPixels += 1
                }
            }
        }

        XCTAssertGreaterThan(redPixels, 50)
        XCTAssertGreaterThan(yellowPixels, 300)
    }

    func testResizeConfigurationChangesRenderedPixelDimensions() throws {
        let source = try solidImage(width: 100, height: 60)
        var manifest = CaptureManifest(
            id: UUID(), createdAt: .now, modifiedAt: .now, captureMode: .region,
            pixelWidth: 100, pixelHeight: 60, displayScale: 2
        )
        manifest.resize = ImageResizeConfiguration(pixelWidth: 50, pixelHeight: 30)
        let session = CaptureSession(manifest: manifest, annotations: [], ocrResults: [])

        let output = try CoreGraphicsImageRenderer().render(
            source: ImagePayload(image: source),
            session: session,
            options: ExportOptions()
        ).image

        XCTAssertEqual(output.width, 50)
        XCTAssertEqual(output.height, 30)
    }

    func testBackdropIsAppliedAfterImageResize() throws {
        let source = try solidImage(width: 100, height: 60)
        var manifest = CaptureManifest(id: UUID(), createdAt: .now, modifiedAt: .now, captureMode: .region, pixelWidth: 100, pixelHeight: 60, displayScale: 1)
        manifest.resize = ImageResizeConfiguration(pixelWidth: 50, pixelHeight: 30)
        manifest.backdrop.isEnabled = true
        manifest.backdrop.padding = 20
        let session = CaptureSession(manifest: manifest, annotations: [], ocrResults: [])
        let output = try CoreGraphicsImageRenderer().render(source: ImagePayload(image: source), session: session, options: ExportOptions()).image
        XCTAssertEqual(output.width, 90)
        XCTAssertEqual(output.height, 70)
    }

    func testRenderCanSkipAnnotationFlattening() throws {
        let source = try solidImage(width: 60, height: 60)
        let annotation = Annotation(
            kind: .redact,
            frame: CanvasRect(CGRect(x: 0, y: 0, width: 60, height: 60)),
            style: AnnotationStyle(strokeColor: .black, fillColor: .black)
        )
        let session = CaptureSession(
            manifest: CaptureManifest(
                id: UUID(), createdAt: .now, modifiedAt: .now, captureMode: .region,
                pixelWidth: 60, pixelHeight: 60, displayScale: 1
            ),
            annotations: [annotation],
            ocrResults: []
        )

        let flattened = try CoreGraphicsImageRenderer().render(
            source: ImagePayload(image: source),
            session: session,
            options: ExportOptions(flattenAnnotations: true)
        ).image
        let unflattened = try CoreGraphicsImageRenderer().render(
            source: ImagePayload(image: source),
            session: session,
            options: ExportOptions(flattenAnnotations: false)
        ).image

        XCTAssertLessThan(NSBitmapImageRep(cgImage: flattened).colorAt(x: 30, y: 30)!.redComponent, 0.1)
        XCTAssertGreaterThan(NSBitmapImageRep(cgImage: unflattened).colorAt(x: 30, y: 30)!.redComponent, 0.9)
    }

    func testJPEGEncodingUsesRequestedTypeDPIAndColorProfile() throws {
        let image = try solidImage(
            width: 80,
            height: 60,
            colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!
        )
        let data = try ImageCodec.data(from: image, format: .jpeg, quality: 0.65, dpi: 144)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        )
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))

        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
        XCTAssertEqual((properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue, 144)
        XCTAssertEqual((properties[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue, 144)
        XCTAssertEqual(decoded.colorSpace?.name, CGColorSpace.displayP3)
    }

    func testTIFFEncodingKeepsPixelsDPIAndColorProfile() throws {
        let image = try solidImage(
            width: 80,
            height: 60,
            colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!
        )
        let data = try ImageCodec.tiffData(from: image, dpi: 144)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        )
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))

        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.tiff.identifier)
        XCTAssertEqual((properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue, 144)
        XCTAssertEqual(decoded.width, 80)
        XCTAssertEqual(decoded.height, 60)
        XCTAssertEqual(decoded.colorSpace?.name, CGColorSpace.displayP3)
    }

    func testTrimmingTransparentEdgesCropsShadowMarginWithoutResampling() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 100, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // Faint "shadow" pixels extend the visible area beyond the opaque window.
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.05))
        context.fill(CGRect(x: 6, y: 2, width: 70, height: 50))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 10, y: 5, width: 60, height: 40))
        let padded = try XCTUnwrap(context.makeImage())

        let trimmed = ImageCodec.trimmingTransparentEdges(of: padded)

        // Bottom-left (6, 2, 70×50) in a 100×80 canvas is top-left (6, 28).
        XCTAssertEqual(ImageCodec.visibleBounds(of: padded), CGRect(x: 6, y: 28, width: 70, height: 50))
        XCTAssertEqual(trimmed.width, 70)
        XCTAssertEqual(trimmed.height, 50)
        let window = try XCTUnwrap(NSBitmapImageRep(cgImage: trimmed).colorAt(x: 4, y: 7))
        XCTAssertEqual(window.alphaComponent, 1, accuracy: 0.001)
        XCTAssertEqual(window.redComponent, 1, accuracy: 0.01)
    }

    func testTrimmingLeavesOpaqueAndFullyClearImagesUntouched() throws {
        let opaque = try solidImage(width: 40, height: 30)
        XCTAssertTrue(ImageCodec.trimmingTransparentEdges(of: opaque) === opaque)

        let clear = try solidImage(width: 40, height: 30, color: CGColor(gray: 0, alpha: 0))
        XCTAssertNil(ImageCodec.visibleBounds(of: clear))
        XCTAssertTrue(ImageCodec.trimmingTransparentEdges(of: clear) === clear)
    }

    func testBitmapColorSpaceKeepsRenderableRGBProfiles() throws {
        let wide = try solidImage(
            width: 4,
            height: 4,
            colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!
        )
        XCTAssertEqual(ImageCodec.bitmapColorSpace(for: wide).name, CGColorSpace.displayP3)

        let gray = try XCTUnwrap(CGContext(
            data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )?.makeImage())
        XCTAssertEqual(ImageCodec.bitmapColorSpace(for: gray).name, CGColorSpace.sRGB)
    }

    @MainActor
    func testExportFilenamesUseConsistentPreferredExtensions() {
        let service = ExportService()
        let date = Date(timeIntervalSince1970: 0)

        XCTAssertTrue(service.defaultFilename(format: .png, date: date).hasSuffix(".png"))
        XCTAssertTrue(service.defaultFilename(format: .jpeg, date: date).hasSuffix(".jpg"))
        XCTAssertEqual(service.filename("Capture.png", for: .jpeg), "Capture.jpg")
        XCTAssertEqual(service.filename("Capture.jpeg", for: .png), "Capture.png")
    }
}
