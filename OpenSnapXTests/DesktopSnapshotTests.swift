import CoreGraphics
import XCTest
@testable import OpenSnapX

final class DesktopSnapshotTests: XCTestCase {
    private let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!

    func testSingleDisplayCropReturnsNativePixelsUntouched() throws {
        // 100x80 pt display at 2x: left half red, right half blue.
        let image = try halves(width: 200, height: 160, colorSpace: displayP3)
        let snapshot = DesktopSnapshot(
            frames: [FrozenDisplayFrame(displayID: 1, frame: CGRect(x: 0, y: 0, width: 100, height: 80), scale: 2, image: image)],
            includesCursor: false
        )

        let result = try snapshot.crop(CGRect(x: 60, y: 10, width: 20, height: 20), mode: .region)

        XCTAssertEqual(result.image.width, 40)
        XCTAssertEqual(result.image.height, 40)
        XCTAssertEqual(result.displayScale, 2)
        XCTAssertEqual(result.mode, .region)
        XCTAssertEqual(result.image.colorSpace?.name, CGColorSpace.displayP3, "single-display crops must not be re-rendered")
        let bytes = try rgbaBytes(of: result.image)
        XCTAssertGreaterThan(bytes[2], 200, "right half is blue")
        XCTAssertLessThan(bytes[0], 40)
    }

    func testCropUsesAppKitBottomLeftCoordinates() throws {
        // Top half red, bottom half blue (image rows are top-down).
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 100, height: 50))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 50, width: 100, height: 50))
        let image = try XCTUnwrap(context.makeImage())
        let snapshot = DesktopSnapshot(
            frames: [FrozenDisplayFrame(displayID: 1, frame: CGRect(x: 0, y: 0, width: 100, height: 100), scale: 1, image: image)],
            includesCursor: false
        )

        // y: 80..100 in AppKit coordinates is the *top* of the screen.
        let top = try rgbaBytes(of: try snapshot.crop(CGRect(x: 10, y: 80, width: 10, height: 10), mode: .text).image)
        let bottom = try rgbaBytes(of: try snapshot.crop(CGRect(x: 10, y: 5, width: 10, height: 10), mode: .text).image)
        XCTAssertGreaterThan(top[0], 200)
        XCTAssertGreaterThan(bottom[2], 200)
    }

    func testSelectionSpanningMixedScaleDisplaysCompositesAtTheHigherScale() throws {
        // Left display 100x100 pt @1x (red), right display 100x100 pt @2x (blue).
        let red = try solid(width: 100, height: 100, color: CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        let blue = try solid(width: 200, height: 200, color: CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        let snapshot = DesktopSnapshot(
            frames: [
                FrozenDisplayFrame(displayID: 1, frame: CGRect(x: 0, y: 0, width: 100, height: 100), scale: 1, image: red),
                FrozenDisplayFrame(displayID: 2, frame: CGRect(x: 100, y: 0, width: 100, height: 100), scale: 2, image: blue)
            ],
            includesCursor: false
        )

        let result = try snapshot.crop(CGRect(x: 80, y: 10, width: 40, height: 40), mode: .region)

        XCTAssertEqual(result.displayScale, 2)
        XCTAssertEqual(result.image.width, 80)
        XCTAssertEqual(result.image.height, 80)
        let bytes = try rgbaBytes(of: result.image)
        func pixel(_ x: Int, _ y: Int) -> (r: UInt8, b: UInt8) {
            let index = (y * 80 + x) * 4
            return (bytes[index], bytes[index + 2])
        }
        XCTAssertGreaterThan(pixel(10, 40).r, 200, "left part comes from the 1x display")
        XCTAssertGreaterThan(pixel(70, 40).b, 200, "right part comes from the 2x display")
    }

    func testSelectionOutsideEveryDisplayThrows() throws {
        let image = try solid(width: 100, height: 100, color: CGColor(gray: 0.5, alpha: 1))
        let snapshot = DesktopSnapshot(
            frames: [FrozenDisplayFrame(displayID: 1, frame: CGRect(x: 0, y: 0, width: 100, height: 100), scale: 1, image: image)],
            includesCursor: false
        )
        XCTAssertThrowsError(try snapshot.crop(CGRect(x: 500, y: 500, width: 10, height: 10), mode: .region))
    }

    func testFrameLookupByDisplayID() throws {
        let image = try solid(width: 10, height: 10, color: CGColor(gray: 1, alpha: 1))
        let snapshot = DesktopSnapshot(
            frames: [FrozenDisplayFrame(displayID: 7, frame: CGRect(x: 0, y: 0, width: 10, height: 10), scale: 1, image: image)],
            includesCursor: true
        )
        XCTAssertNotNil(snapshot.frame(forDisplayID: 7))
        XCTAssertNil(snapshot.frame(forDisplayID: 8))
    }

    func testProtocolCropDelegatesToTheSnapshot() throws {
        struct StubService: CaptureService {
            func capture(_ request: CaptureRequest) async throws -> CaptureResult { throw OpenSnapXError.displayNotFound }
            func availableWindows() async throws -> [WindowCandidate] { [] }
            func captureDesktopSnapshot(includeCursor: Bool) async throws -> DesktopSnapshot { throw OpenSnapXError.displayNotFound }
        }
        let image = try solid(width: 100, height: 100, color: CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        let snapshot = DesktopSnapshot(
            frames: [FrozenDisplayFrame(displayID: 1, frame: CGRect(x: 0, y: 0, width: 100, height: 100), scale: 1, image: image)],
            includesCursor: false
        )
        let result = try StubService().crop(snapshot, to: CGRect(x: 10, y: 10, width: 30, height: 20), mode: .text)
        XCTAssertEqual(result.image.width, 30)
        XCTAssertEqual(result.image.height, 20)
        XCTAssertEqual(result.mode, .text)
    }

    @MainActor
    func testFreezeScreenSettingDefaultsOnAndPersists() {
        let suiteName = "OpenSnapXTests.freeze.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        XCTAssertTrue(settings.freezeScreenWhileSelecting)
        settings.freezeScreenWhileSelecting = false
        XCTAssertFalse(SettingsStore(defaults: defaults).freezeScreenWhileSelecting)
    }

    func testSingleDisplayCropDoesNotRetainTheFrozenDisplay() throws {
        weak var weakDisplayImage: CGImage?
        var result: CaptureResult?
        try autoreleasepool {
            let image = try halves(width: 400, height: 300, colorSpace: displayP3)
            weakDisplayImage = image
            let snapshot = DesktopSnapshot(
                frames: [FrozenDisplayFrame(displayID: 1, frame: CGRect(x: 0, y: 0, width: 200, height: 150), scale: 2, image: image)],
                includesCursor: false
            )
            result = try snapshot.crop(CGRect(x: 10, y: 10, width: 20, height: 10), mode: .region)
        }
        XCTAssertNil(weakDisplayImage, "a small capture must not keep the full display buffer alive")
        let image = try XCTUnwrap(result?.image)
        XCTAssertEqual(image.width, 40)
        XCTAssertEqual(image.height, 20)
        XCTAssertEqual(image.colorSpace?.name, CGColorSpace.displayP3)
    }

    func testDetachedCropKeepsExactPixels() throws {
        let image = try halves(width: 200, height: 160, colorSpace: displayP3)
        let rect = CGRect(x: 90, y: 20, width: 20, height: 10)
        let view = try XCTUnwrap(image.cropping(to: rect))
        let copy = try XCTUnwrap(ImageCodec.detachedCrop(of: image, to: rect))
        XCTAssertEqual(try rgbaBytes(of: copy), try rgbaBytes(of: view))
    }

    private func solid(width: Int, height: Int, color: CGColor) throws -> CGImage {
        try solidImage(width: width, height: height, color: color)
    }

    private func halves(width: Int, height: Int, colorSpace: CGColorSpace) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
        return try XCTUnwrap(context.makeImage())
    }
}
