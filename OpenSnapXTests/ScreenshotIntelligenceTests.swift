import CoreGraphics
import XCTest
@testable import OpenSnapX

final class ScreenshotIntelligenceTests: XCTestCase {
    func testStandardDetectionFindsCommonSensitiveValues() {
        let text = "Email alan@example.com phone +34 612 345 678 card 4242 4242 4242 4242 host 192.168.1.20 api_key=sk-secret-value"
        let categories = Set(VisionSensitiveContentDetectionService.standardMatches(in: text).map(\.category))

        XCTAssertTrue(categories.contains(.email))
        XCTAssertTrue(categories.contains(.phoneNumber))
        XCTAssertTrue(categories.contains(.paymentCard))
        XCTAssertTrue(categories.contains(.networkAddress))
        XCTAssertTrue(categories.contains(.credential))
    }

    func testPaymentCardRequiresValidLuhnChecksum() {
        XCTAssertTrue(VisionSensitiveContentDetectionService.passesLuhn("4242424242424242"))
        XCTAssertFalse(VisionSensitiveContentDetectionService.passesLuhn("4242424242424241"))
        XCTAssertFalse(VisionSensitiveContentDetectionService.standardMatches(
            in: "card 4242 4242 4242 4241"
        ).contains { $0.category == .paymentCard })
    }

    func testCredentialAuthHeadersIgnoreStandaloneBasic() {
        let benign = [
            "The basic information about the project is here",
            "Basic settings are available in the panel",
            "basic authentication is required",
            "Please read the basic guidelines before starting",
        ]
        for sentence in benign {
            XCTAssertFalse(
                VisionSensitiveContentDetectionService.standardMatches(in: sentence)
                    .contains { $0.category == .credential },
                sentence
            )
        }

        XCTAssertTrue(
            VisionSensitiveContentDetectionService.standardMatches(
                in: "Authorization: Bearer abcdefghijklmnop"
            ).contains { $0.category == .credential }
        )
        XCTAssertTrue(
            VisionSensitiveContentDetectionService.standardMatches(
                in: "Bearer abcdefghijklmnop"
            ).contains { $0.category == .credential }
        )
        XCTAssertTrue(
            VisionSensitiveContentDetectionService.standardMatches(
                in: "authorization: basic dXNlcjpwYXNzd29yZA=="
            ).contains { $0.category == .credential }
        )
    }

    func testMaskedLabelsDoNotExposeSensitiveValue() {
        XCTAssertEqual(
            VisionSensitiveContentDetectionService.maskedLabel(
                for: "alan@example.com",
                category: .email
            ),
            "a•••@example.com"
        )
        XCTAssertEqual(
            VisionSensitiveContentDetectionService.maskedLabel(
                for: "4242 4242 4242 4242",
                category: .paymentCard
            ),
            "•••• 4242"
        )
    }

    func testSuggestionNormalizationPrefersHighConfidenceAndSuppressesCoveredRegions() {
        let possible = SensitiveContentSuggestion(
            category: .personName,
            frame: CanvasRect(CGRect(x: 10, y: 10, width: 40, height: 20)),
            maskedLabel: "Name — A•••",
            confidence: .possible,
            source: .appleIntelligence
        )
        let high = SensitiveContentSuggestion(
            category: .email,
            frame: CanvasRect(CGRect(x: 12, y: 10, width: 40, height: 20)),
            maskedLabel: "a•••@example.com",
            confidence: .high,
            source: .standard
        )
        let covered = SensitiveContentSuggestion(
            category: .face,
            frame: CanvasRect(CGRect(x: 100, y: 10, width: 30, height: 30)),
            maskedLabel: "Face",
            confidence: .high,
            source: .standard
        )
        let existing = Annotation(
            kind: .pixelate,
            frame: CanvasRect(CGRect(x: 98, y: 8, width: 36, height: 36))
        )

        let result = VisionSensitiveContentDetectionService.normalizedSuggestions(
            [possible, high, covered],
            canvasBounds: CGRect(x: 0, y: 0, width: 200, height: 100),
            existingAnnotations: [existing]
        )

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.category, .email)
        XCTAssertEqual(result.first?.confidence, .high)
    }

    func testUniformBorderCropFindsConservativeMargins() {
        let buffer = pixelBuffer(width: 100, height: 60) { x, y in
            (10..<90).contains(x) && (8..<52).contains(y)
                ? SIMD4<UInt8>(20, 30, 40, 255)
                : SIMD4<UInt8>(245, 245, 245, 255)
        }

        let crop = LocalScreenshotEnhancementService.uniformBorderCrop(
            buffer: buffer,
            canvasSize: CGSize(width: 200, height: 120),
            protectedFrames: []
        )

        XCTAssertEqual(crop, CGRect(x: 20, y: 16, width: 160, height: 88))
    }

    func testUniformImageIsNotCroppedAndProtectedAnnotationsExpandCrop() throws {
        let uniform = pixelBuffer(width: 100, height: 60) { _, _ in SIMD4<UInt8>(240, 240, 240, 255) }
        XCTAssertNil(LocalScreenshotEnhancementService.uniformBorderCrop(
            buffer: uniform,
            canvasSize: CGSize(width: 100, height: 60),
            protectedFrames: []
        ))

        let bordered = pixelBuffer(width: 100, height: 60) { x, y in
            (10..<90).contains(x) && (8..<52).contains(y)
                ? SIMD4<UInt8>(20, 30, 40, 255)
                : SIMD4<UInt8>(245, 245, 245, 255)
        }
        let crop = try XCTUnwrap(LocalScreenshotEnhancementService.uniformBorderCrop(
            buffer: bordered,
            canvasSize: CGSize(width: 100, height: 60),
            protectedFrames: [CGRect(x: 4, y: 5, width: 10, height: 10)]
        ))
        XCTAssertLessThanOrEqual(crop.minX, 4)
        XCTAssertLessThanOrEqual(crop.minY, 5)
    }

    func testAdaptiveBackdropUsesBoundedPresentationValues() {
        let buffer = pixelBuffer(width: 20, height: 20) { x, _ in
            x < 10 ? SIMD4<UInt8>(35, 100, 210, 255) : SIMD4<UInt8>(160, 55, 190, 255)
        }
        let first = LocalScreenshotEnhancementService.adaptiveBackdrop(
            buffer: buffer,
            canvasSize: CGSize(width: 1_600, height: 900)
        )
        let second = LocalScreenshotEnhancementService.adaptiveBackdrop(
            buffer: buffer,
            canvasSize: CGSize(width: 1_600, height: 900)
        )

        XCTAssertEqual(first, second)
        XCTAssertTrue(first.isEnabled)
        XCTAssertTrue(first.useGradient)
        XCTAssertEqual(first.aspect, .automatic)
        XCTAssertTrue((32...96).contains(first.padding))
        XCTAssertTrue((12...28).contains(first.cornerRadius))
        XCTAssertTrue((14...32).contains(first.shadowRadius))
    }

    func testEnhancementSuggestionSelectsBackdropByTrimState() {
        var cropped = BackdropConfiguration()
        cropped.padding = 32
        var uncropped = BackdropConfiguration()
        uncropped.padding = 64
        let suggestion = ScreenshotEnhancementSuggestion(
            cropFrame: CanvasRect(CGRect(x: 0, y: 0, width: 100, height: 80)),
            backdrop: cropped,
            uncroppedBackdrop: uncropped
        )

        XCTAssertEqual(suggestion.backdrop(trimBorders: true).padding, 32)
        XCTAssertEqual(suggestion.backdrop(trimBorders: false).padding, 64)
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    func testFoundationModelFindingsRejectInvalidRangesAndCategories() {
        let valid = AppleFoundationModelSensitiveContentClassifier.validatedFinding(.init(
            lineID: 2,
            startTokenIndex: 1,
            endTokenIndex: 3,
            category: "person_name"
        ))
        let invalidRange = AppleFoundationModelSensitiveContentClassifier.validatedFinding(.init(
            lineID: 2,
            startTokenIndex: 3,
            endTokenIndex: 1,
            category: "credential"
        ))
        let invalidCategory = AppleFoundationModelSensitiveContentClassifier.validatedFinding(.init(
            lineID: 2,
            startTokenIndex: 1,
            endTokenIndex: 1,
            category: "command"
        ))

        XCTAssertEqual(valid?.category, .personName)
        XCTAssertNil(invalidRange)
        XCTAssertNil(invalidCategory)
    }

    @available(macOS 26.0, *)
    func testFoundationModelInputIsBatchedBelowFixedCharacterBudget() {
        let token = SensitiveTextToken(
            index: 0,
            text: "value",
            normalizedBounds: CanvasRect(CGRect(x: 0, y: 0, width: 0.1, height: 0.1))
        )
        let lines = (0..<4).map {
            SensitiveTextLine(id: $0, text: String(repeating: "x", count: 2_200), tokens: [token])
        }

        let batches = AppleFoundationModelSensitiveContentClassifier.batches(lines)

        XCTAssertEqual(batches.count, 2)
        XCTAssertTrue(batches.allSatisfy { $0.count == 2 })
    }
    #endif

    private func pixelBuffer(
        width: Int,
        height: Int,
        color: (Int, Int) -> SIMD4<UInt8>
    ) -> LocalScreenshotEnhancementService.PixelBuffer {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let value = color(x, y)
                bytes += [value.x, value.y, value.z, value.w]
            }
        }
        return LocalScreenshotEnhancementService.PixelBuffer(width: width, height: height, bytes: bytes)
    }
}
