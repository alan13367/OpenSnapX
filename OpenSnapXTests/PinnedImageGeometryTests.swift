import CoreGraphics
import XCTest
@testable import OpenSnapX

final class PinnedImageGeometryTests: XCTestCase {
    func testRetinaCaptureIsSizedInPointsNotPixels() {
        let size = PinnedImageGeometry.initialPanelSize(pixelSize: CGSize(width: 400, height: 300), displayScale: 2)
        XCTAssertEqual(size, CGSize(width: 200, height: 150))
    }

    func testOneXCaptureKeepsItsPixelSize() {
        let size = PinnedImageGeometry.initialPanelSize(pixelSize: CGSize(width: 400, height: 300), displayScale: 1)
        XCTAssertEqual(size, CGSize(width: 400, height: 300))
    }

    func testLargeImagesAreShrunkToTheCapsKeepingAspectRatio() {
        // 4000x1000 px @2x = 2000x500 pt -> fit 520 wide.
        let wide = PinnedImageGeometry.initialPanelSize(pixelSize: CGSize(width: 4000, height: 1000), displayScale: 2)
        XCTAssertEqual(wide.width, 520, accuracy: 0.001)
        XCTAssertEqual(wide.height, 130, accuracy: 0.001)

        // Tall image is limited by the 420 height cap; at 105 pt wide the
        // panel is padded to the minimum width around it.
        let tallImage = PinnedImageGeometry.fittedImageSize(pixelSize: CGSize(width: 1000, height: 4000), displayScale: 2)
        XCTAssertEqual(tallImage.height, 420, accuracy: 0.001)
        XCTAssertEqual(tallImage.width / tallImage.height, 0.25, accuracy: 0.0001)
        let tallPanel = PinnedImageGeometry.initialPanelSize(pixelSize: CGSize(width: 1000, height: 4000), displayScale: 2)
        XCTAssertEqual(tallPanel, CGSize(width: PinnedImageGeometry.minimumPanelSize.width, height: 420))
    }

    func testPanelNeverExceedsTheCapsOrEnlargesSmallImages() {
        let small = PinnedImageGeometry.fittedImageSize(pixelSize: CGSize(width: 60, height: 40), displayScale: 2)
        XCTAssertEqual(small, CGSize(width: 30, height: 20))
        for scale in [1.0, 2.0, 3.0] {
            let size = PinnedImageGeometry.initialPanelSize(pixelSize: CGSize(width: 9000, height: 7000), displayScale: scale)
            XCTAssertLessThanOrEqual(size.width, PinnedImageGeometry.maximumSize.width + 0.001)
            XCTAssertLessThanOrEqual(size.height, PinnedImageGeometry.maximumSize.height + 0.001)
            XCTAssertEqual(size.width / size.height, 9000.0 / 7000.0, accuracy: 0.0001)
        }
    }

    func testInvalidScaleFallsBackToOneX() {
        XCTAssertEqual(PinnedImageGeometry.logicalSize(pixelSize: CGSize(width: 100, height: 50), displayScale: 0), CGSize(width: 100, height: 50))
        XCTAssertEqual(PinnedImageGeometry.logicalSize(pixelSize: CGSize(width: 100, height: 50), displayScale: .nan), CGSize(width: 100, height: 50))
    }

    func testEmptyImageGetsAUsableMinimumPanel() {
        XCTAssertEqual(PinnedImageGeometry.initialPanelSize(pixelSize: .zero, displayScale: 2), CGSize(width: 120, height: 80))
    }

    func testTinyCaptureGetsAPanelLargeEnoughForTheCloseButton() {
        let pixelSize = CGSize(width: 60, height: 40)
        let size = PinnedImageGeometry.initialPanelSize(pixelSize: pixelSize, displayScale: 2)
        XCTAssertEqual(size, PinnedImageGeometry.minimumPanelSize)
        XCTAssertTrue(PinnedImageGeometry.isLetterboxed(pixelSize: pixelSize, displayScale: 2))
        // Close button: 24 pt plus 8 pt inset on each side.
        XCTAssertGreaterThanOrEqual(size.width, 40)
        XCTAssertGreaterThanOrEqual(size.height, 40)
    }

    func testThinCaptureIsPaddedOnlyInTheShortDimension() {
        let size = PinnedImageGeometry.initialPanelSize(pixelSize: CGSize(width: 800, height: 20), displayScale: 2)
        XCTAssertEqual(size, CGSize(width: 400, height: 80))
    }

    func testNormalCaptureIsNotLetterboxed() {
        XCTAssertFalse(PinnedImageGeometry.isLetterboxed(pixelSize: CGSize(width: 400, height: 300), displayScale: 2))
    }
}
