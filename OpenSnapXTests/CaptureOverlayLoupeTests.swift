import CoreGraphics
import XCTest
@testable import OpenSnapX

final class CaptureOverlayLoupeTests: XCTestCase {
    func testGridIsOddSoOnePixelIsCentred() {
        XCTAssertEqual(LoupeGeometry.gridSize % 2, 1)
        XCTAssertTrue((11...15).contains(LoupeGeometry.gridSize))
    }

    func testCenterPixelUsesTheFrozenImagesOwnScale() {
        // 100x50 pt display captured at 2x -> 200x100 px.
        let size = CGSize(width: 100, height: 50)
        let image = CGSize(width: 200, height: 100)
        XCTAssertEqual(LoupeGeometry.centerPixel(for: CGPoint(x: 10.4, y: 3.9), viewSize: size, imagePixelSize: image), CGPoint(x: 20, y: 7))
        // 1x display: points are pixels.
        XCTAssertEqual(
            LoupeGeometry.centerPixel(for: CGPoint(x: 10.9, y: 3.2), viewSize: size, imagePixelSize: size),
            CGPoint(x: 10, y: 3)
        )
    }

    func testCenterPixelIsClampedIntoTheImage() {
        let size = CGSize(width: 100, height: 50)
        XCTAssertEqual(LoupeGeometry.centerPixel(for: CGPoint(x: -5, y: -5), viewSize: size, imagePixelSize: size), .zero)
        XCTAssertEqual(
            LoupeGeometry.centerPixel(for: CGPoint(x: 100, y: 50), viewSize: size, imagePixelSize: size),
            CGPoint(x: 99, y: 49)
        )
        XCTAssertEqual(LoupeGeometry.centerPixel(for: CGPoint(x: CGFloat.nan, y: 0), viewSize: size, imagePixelSize: size), .zero)
        XCTAssertEqual(LoupeGeometry.centerPixel(for: CGPoint(x: 1, y: 1), viewSize: .zero, imagePixelSize: size), .zero)
    }

    func testSourceRectIsCentredOnThePixel() {
        let rect = LoupeGeometry.sourcePixelRect(centeredOn: CGPoint(x: 50, y: 30), gridSize: 13)
        XCTAssertEqual(rect, CGRect(x: 44, y: 24, width: 13, height: 13))
        XCTAssertEqual(rect.midX - 0.5, 50)
        // Near the corner the wanted rect extends past the image; callers clip it.
        let corner = LoupeGeometry.sourcePixelRect(centeredOn: .zero, gridSize: 13)
        XCTAssertEqual(corner.minX, -6)
        XCTAssertEqual(corner.intersection(CGRect(x: 0, y: 0, width: 100, height: 100)), CGRect(x: 0, y: 0, width: 7, height: 7))
    }

    func testFramePrefersBelowRightOfTheCursor() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let size = CGSize(width: 150, height: 200)
        let frame = LoupeGeometry.frame(near: CGPoint(x: 100, y: 100), size: size, in: bounds, offset: 20)
        XCTAssertEqual(frame.origin, CGPoint(x: 120, y: 120))
        XCTAssertEqual(frame.size, size)
    }

    func testFrameFlipsSidesNearRightAndBottomEdges() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let size = CGSize(width: 150, height: 200)
        let right = LoupeGeometry.frame(near: CGPoint(x: 980, y: 100), size: size, in: bounds, offset: 20)
        XCTAssertEqual(right.maxX, 960, "flipped to the left of the cursor")
        let bottom = LoupeGeometry.frame(near: CGPoint(x: 100, y: 780), size: size, in: bounds, offset: 20)
        XCTAssertEqual(bottom.maxY, 760, "flipped above the cursor")
        let corner = LoupeGeometry.frame(near: CGPoint(x: 995, y: 795), size: size, in: bounds, offset: 20)
        XCTAssertTrue(bounds.contains(corner))
        XCTAssertFalse(corner.contains(CGPoint(x: 995, y: 795)), "the loupe never covers the cursor")
    }

    func testFrameStaysInsideBoundsAtTheTopLeftAndOnSmallScreens() {
        let size = CGSize(width: 150, height: 200)
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        XCTAssertTrue(bounds.contains(LoupeGeometry.frame(near: .zero, size: size, in: bounds)))
        let offsetBounds = CGRect(x: 0, y: 0, width: 320, height: 240)
        for cursor in [CGPoint(x: 0, y: 0), CGPoint(x: 319, y: 239), CGPoint(x: 160, y: 120)] {
            XCTAssertTrue(offsetBounds.contains(LoupeGeometry.frame(near: cursor, size: size, in: offsetBounds)), "\(cursor)")
        }
    }

    func testLoupeViewSizeFitsTheGridAndCaption() {
        XCTAssertGreaterThan(LoupeGeometry.viewSize.width, LoupeGeometry.gridLength)
        XCTAssertGreaterThan(LoupeGeometry.viewSize.height, LoupeGeometry.gridLength + LoupeGeometry.captionHeight)
    }

    @MainActor
    func testLoupeViewIgnoresMouseEventsAndStartsHidden() {
        let loupe = CaptureLoupeView()
        XCTAssertTrue(loupe.isHidden)
        XCTAssertNil(loupe.hitTest(CGPoint(x: 5, y: 5)))
        XCTAssertEqual(loupe.accessibilityLabel(), "Magnifier")
    }
}
