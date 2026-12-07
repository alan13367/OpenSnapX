import CoreGraphics
import ImageIO
import XCTest
@testable import OpenSnapX

/// The encoder writes PNGs by hand, so everything here is read back by ImageIO.
final class ParallelPNGEncoderTests: XCTestCase {
    func testOpaqueImageRoundTripsExactly() throws {
        let image = try noise(width: 317, height: 203, alpha: .noneSkipLast, space: srgb)
        let decoded = try roundTrip(image)
        XCTAssertEqual(try rgba(decoded), try rgba(image))
        XCTAssertEqual(decoded.colorSpace?.name, CGColorSpace.sRGB)
        XCTAssertEqual(try colorType(of: image), 2, "an opaque image stores no alpha channel")
    }

    func testFullyOpaqueAlphaChannelIsDropped() throws {
        let context = try bitmap(width: 40, height: 30, alpha: .premultipliedLast, space: srgb)
        context.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
        let image = try XCTUnwrap(context.makeImage())
        let decoded = try roundTrip(image)
        XCTAssertEqual(try colorType(of: image), 2)
        XCTAssertEqual(try rgba(decoded), try rgba(image))
    }

    func testTranslucentPixelsSurvive() throws {
        let image = try noise(width: 211, height: 97, alpha: .premultipliedLast, space: srgb)
        let decoded = try roundTrip(image)
        XCTAssertEqual(try colorType(of: image), 6)
        for (a, b) in zip(try rgba(decoded), try rgba(image)) {
            // PNG stores straight alpha; converting both ways may round by one.
            XCTAssertLessThanOrEqual(abs(Int(a) - Int(b)), 1)
        }
    }

    func testBGRACapturesKeepTheirChannelOrder() throws {
        let bgra = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: bgra
        ))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let pixel = try rgba(roundTrip(XCTUnwrap(context.makeImage()))).prefix(4)
        XCTAssertEqual(Array(pixel), [255, 0, 0, 255])
    }

    func testImagesSpanningManyStripsAndTinyOnes() throws {
        for (width, height) in [(1, 1), (1, 700), (3, 2), (1_900, 1_300), (9_001, 5)] {
            let image = try noise(width: width, height: height, alpha: .noneSkipLast, space: srgb)
            let decoded = try roundTrip(image)
            XCTAssertEqual(decoded.width, width)
            XCTAssertEqual(decoded.height, height)
            XCTAssertEqual(try rgba(decoded), try rgba(image), "\(width)×\(height)")
        }
    }

    func testDisplayProfileIsEmbedded() throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let image = try noise(width: 64, height: 64, alpha: .noneSkipLast, space: p3)
        let decoded = try roundTrip(image)
        XCTAssertEqual(decoded.colorSpace?.copyICCData(), p3.copyICCData())
        XCTAssertEqual(try rgba(decoded, space: p3), try rgba(image, space: p3))
    }

    func testResolutionIsStored() throws {
        let image = try noise(width: 20, height: 20, alpha: .noneSkipLast, space: srgb)
        let data = try XCTUnwrap(ParallelPNGEncoder.data(from: image, dpi: 144))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(try XCTUnwrap(properties[kCGImagePropertyDPIWidth] as? Double), 144, accuracy: 0.01)
    }

    func testUnsupportedPixelsFallBackToImageIO() throws {
        let wide = try XCTUnwrap(CGContext(
            data: nil, width: 10, height: 10, bitsPerComponent: 16, bytesPerRow: 0, space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        )?.makeImage())
        let gray = try XCTUnwrap(CGContext(
            data: nil, width: 10, height: 10, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        )?.makeImage())
        for image in [wide, gray] {
            XCTAssertNil(ParallelPNGEncoder.data(from: image))
            let decoded = try ImageCodec.image(from: ImageCodec.data(from: image, format: .png))
            XCTAssertEqual(decoded.width, 10)
            XCTAssertEqual(decoded.bitsPerComponent, image.bitsPerComponent)
        }
    }

    // MARK: Helpers

    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    /// From the file's IHDR chunk: 2 is RGB, 6 is RGBA.
    private func colorType(of image: CGImage) throws -> UInt8 {
        try XCTUnwrap(ParallelPNGEncoder.data(from: image))[25]
    }

    private func roundTrip(_ image: CGImage) throws -> CGImage {
        try ImageCodec.image(from: XCTUnwrap(ParallelPNGEncoder.data(from: image)))
    }

    private func bitmap(width: Int, height: Int, alpha: CGImageAlphaInfo, space: CGColorSpace) throws -> CGContext {
        try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: space, bitmapInfo: alpha.rawValue
        ))
    }

    /// Repeatable noise: incompressible, so strips hit their worst-case size.
    private func noise(width: Int, height: Int, alpha: CGImageAlphaInfo, space: CGColorSpace) throws -> CGImage {
        let context = try bitmap(width: width, height: height, alpha: alpha, space: space)
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var state: UInt32 = 0x9E37_79B9
        for pixel in 0..<(width * height) {
            state = state &* 1_664_525 &+ 1_013_904_223
            let a = alpha == .premultipliedLast ? Int(state >> 24) : 255
            for channel in 0..<3 {
                bytes[pixel * 4 + channel] = UInt8(Int((state >> (channel * 8)) & 0xFF) * a / 255)
            }
            bytes[pixel * 4 + 3] = UInt8(a)
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func rgba(_ image: CGImage, space: CGColorSpace? = nil) throws -> [UInt8] {
        let context = try bitmap(
            width: image.width, height: image.height, alpha: .premultipliedLast, space: space ?? srgb
        )
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Array(UnsafeRawBufferPointer(start: context.data, count: image.width * image.height * 4))
    }
}
