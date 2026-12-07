import CoreGraphics
import XCTest
@testable import OpenSnapX

final class OCRServiceTests: XCTestCase {
    func testVisionBoundsConvertToTopLeftCoordinates() {
        let converted = VisionOCRService.topLeftNormalizedBounds(
            fromVisionBounds: CGRect(x: 0.2, y: 0.1, width: 0.4, height: 0.25)
        )
        XCTAssertEqual(converted.minX, 0.2, accuracy: 0.0001)
        XCTAssertEqual(converted.minY, 0.65, accuracy: 0.0001)
        XCTAssertEqual(converted.width, 0.4, accuracy: 0.0001)
        XCTAssertEqual(converted.height, 0.25, accuracy: 0.0001)
    }

    func testReadingOrderSortsRowsThenColumns() {
        let lower = OCRResult(text: "C", confidence: 1, normalizedBounds: CanvasRect(CGRect(x: 0, y: 0.5, width: 0.1, height: 0.1)))
        let upperRight = OCRResult(text: "B", confidence: 1, normalizedBounds: CanvasRect(CGRect(x: 0.5, y: 0.1, width: 0.1, height: 0.1)))
        let upperLeft = OCRResult(text: "A", confidence: 1, normalizedBounds: CanvasRect(CGRect(x: 0.1, y: 0.105, width: 0.1, height: 0.1)))
        XCTAssertEqual(VisionOCRService.readingOrder([lower, upperRight, upperLeft]).map(\.text), ["A", "B", "C"])
    }
    func testReadingOrderIsIndependentOfInputPermutationForOverlappingRows() {
        let positions: [(String, CGFloat, CGFloat)] = [("A", 0.9, 0.10), ("B", 0.5, 0.11), ("C", 0.1, 0.12)]
        let results = positions.map { text, x, y in
            OCRResult(text: text, confidence: 1, normalizedBounds: CanvasRect(CGRect(x: x, y: y, width: 0.1, height: 0.01)))
        }
        for order in [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]] {
            XCTAssertEqual(VisionOCRService.readingOrder(order.map { results[$0] }).map(\.text), ["B", "A", "C"])
        }
    }

}

