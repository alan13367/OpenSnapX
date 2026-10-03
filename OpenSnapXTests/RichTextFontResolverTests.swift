import AppKit
import CoreText
import XCTest
@testable import OpenSnapX

@MainActor
final class RichTextFontResolverTests: XCTestCase {
    func testSystemFamilyNamesAreRecognised() {
        for name in ["SF Pro", "sf pro", "SF Pro Text", "System Font", ".AppleSystemUIFont", ".SFNS-Regular", "", "  "] {
            XCTAssertTrue(RichTextFontResolver.isSystemFamily(name), name)
        }
        for name in ["Helvetica", "Helvetica Neue", "Menlo", "Times New Roman"] {
            XCTAssertFalse(RichTextFontResolver.isSystemFamily(name), name)
        }
    }

    func testLegacySFProDefaultResolvesToTheSystemFontNotHelvetica() {
        // Documents saved before this fix store "SF Pro"; they must keep decoding
        // and render in the system font that the editor preview shows.
        XCTAssertEqual(RichTextStyle().fontFamily, "SF Pro")
        let font = RichTextFontResolver.font(for: RichTextStyle(fontSize: 20))
        let system = NSFont.systemFont(ofSize: 20)

        XCTAssertEqual(font.fontName, system.fontName)
        XCTAssertEqual(font.familyName, system.familyName)
        XCTAssertNotEqual(font.familyName, "Helvetica")
        XCTAssertEqual(font.pointSize, 20)
    }

    func testBoldAndItalicTraitsArePreservedOnTheSystemFont() {
        let bold = RichTextFontResolver.font(family: "SF Pro", size: 18, bold: true, italic: false)
        XCTAssertEqual(bold.fontName, NSFont.systemFont(ofSize: 18, weight: .bold).fontName)
        XCTAssertTrue(bold.fontDescriptor.symbolicTraits.contains(.bold))

        let italic = RichTextFontResolver.font(family: "SF Pro", size: 18, bold: false, italic: true)
        XCTAssertTrue(italic.fontDescriptor.symbolicTraits.contains(.italic))
        XCTAssertEqual(italic.familyName, NSFont.systemFont(ofSize: 18).familyName)

        let both = RichTextFontResolver.font(family: ".AppleSystemUIFont", size: 18, bold: true, italic: true)
        XCTAssertTrue(both.fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertTrue(both.fontDescriptor.symbolicTraits.contains(.italic))
    }

    func testInstalledFamiliesStillResolveAndUnknownFamiliesFallBackToSystem() {
        let menlo = RichTextFontResolver.font(family: "Menlo", size: 14, bold: true, italic: false)
        XCTAssertEqual(menlo.familyName, "Menlo")
        XCTAssertTrue(menlo.fontDescriptor.symbolicTraits.contains(.bold))

        let missing = RichTextFontResolver.font(family: "No Such Font Family", size: 14, bold: false, italic: false)
        XCTAssertEqual(missing.fontName, NSFont.systemFont(ofSize: 14).fontName)
    }

    func testCoreTextFontMatchesPreviewFont() {
        var style = RichTextStyle(fontSize: 22)
        style.isBold = true
        let preview = RichTextBridge.font(for: style)
        let export = RichTextFontResolver.ctFont(for: style)

        XCTAssertTrue(CFEqual(export, preview as CTFont), "preview and export must resolve the same font")
        XCTAssertEqual(CTFontGetSize(export), 22)
    }

    func testExportedTextUsesTheSystemFontForSFProAndMatchesExplicitSystemFamily() throws {
        let legacy = try renderText(family: "SF Pro")
        let system = try renderText(family: ".AppleSystemUIFont")
        let helvetica = try renderText(family: "Helvetica")

        XCTAssertEqual(legacy, system, "\"SF Pro\" must render exactly like the system font")
        XCTAssertNotEqual(legacy, helvetica, "\"SF Pro\" must not fall back to Helvetica")
    }

    func testCounterNumberIsDrawnInBoldSystemFont() throws {
        // A bold "8" covers clearly more ink than a regular one; the exporter must
        // draw counters bold like the preview does.
        let exported = try renderCounterInk()
        XCTAssertGreaterThan(exported, 0)
        let regularInk = try referenceInk(of: RichTextFontResolver.systemFont(ofSize: 40, bold: false))
        let boldInk = try referenceInk(of: RichTextFontResolver.systemFont(ofSize: 40, bold: true))
        XCTAssertGreaterThan(boldInk, regularInk)
        XCTAssertGreaterThan(exported, regularInk)
    }

    // MARK: Helpers

    private func renderText(family: String) throws -> [UInt8] {
        let style = RichTextStyle(
            fontFamily: family,
            fontSize: 30,
            isBold: false,
            foregroundColor: .black
        )
        let text = "Sphinx 123"
        let annotation = Annotation(
            kind: .text,
            frame: CanvasRect(CGRect(x: 4, y: 4, width: 200, height: 50)),
            text: text,
            richText: RichTextDocument(
                string: text,
                runs: [RichTextRun(location: 0, length: text.utf16.count, style: style)]
            )
        )
        return try renderedBytes(of: annotation, size: CGSize(width: 208, height: 58))
    }

    private func renderCounterInk() throws -> Int {
        let annotation = Annotation(
            kind: .counter,
            frame: CanvasRect(CGRect(x: 4, y: 4, width: 80, height: 80)),
            counter: 8,
            style: AnnotationStyle(strokeColor: .black, fontSize: 40)
        )
        let bytes = try renderedBytes(of: annotation, size: CGSize(width: 88, height: 88))
        var white = 0
        for index in stride(from: 0, to: bytes.count, by: 4)
        where bytes[index] > 200 && bytes[index + 1] > 200 && bytes[index + 2] > 200 {
            // Only the circle's interior counts, not the white page outside it.
            let pixel = index / 4
            let x = pixel % 88, y = pixel / 88
            let dx = Double(x) - 44, dy = Double(y) - 44
            if dx * dx + dy * dy < 36 * 36 { white += 1 }
        }
        return white
    }

    /// White pixels inside the circle when `font` draws the same digit, for comparison.
    private func referenceInk(of font: NSFont) throws -> Int {
        let width = 88, height = 88
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: "8",
            attributes: [.font: font as CTFont, .foregroundColor: CGColor(gray: 1, alpha: 1)]
        ))
        context.textPosition = CGPoint(x: 30, y: 30)
        CTLineDraw(line, context)
        let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var count = 0
        for y in 0..<height {
            for x in 0..<width where data[y * context.bytesPerRow + x * 4] > 200 { count += 1 }
        }
        return count
    }

    private func renderedBytes(of annotation: Annotation, size: CGSize) throws -> [UInt8] {
        let source = try solidImage(
            width: Int(size.width),
            height: Int(size.height),
            color: CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        )
        let session = CaptureSession(
            manifest: CaptureManifest(
                id: UUID(), createdAt: .now, modifiedAt: .now, captureMode: .region,
                pixelWidth: source.width, pixelHeight: source.height, displayScale: 1
            ),
            annotations: [annotation],
            ocrResults: []
        )
        let output = try CoreGraphicsImageRenderer().render(
            source: ImagePayload(image: source),
            session: session,
            options: ExportOptions()
        ).image
        return try rgbaBytes(of: output)
    }
}

func rgbaBytes(of image: CGImage) throws -> [UInt8] {
    let width = image.width, height = image.height
    let bytesPerRow = width * 4
    var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
    let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(
            data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    guard drawn else { throw OpenSnapXError.captureFailed("Could not read pixels.") }
    return bytes
}
