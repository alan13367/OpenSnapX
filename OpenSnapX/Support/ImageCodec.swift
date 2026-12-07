import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ImageCodec {
    static func dpi(forDisplayScale displayScale: Double) -> Double {
        72 * max(1, displayScale)
    }

    static func data(
        from image: CGImage,
        format: ExportFormat,
        quality: Double = 0.9,
        dpi: Double? = nil
    ) throws -> Data {
        let quality = min(max(quality, 0.1), 1)
        let data = NSMutableData()
        let type = format == .png ? UTType.png.identifier : UTType.jpeg.identifier
        guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else {
            throw OpenSnapXError.captureFailed("Could not create an image encoder.")
        }
        CGImageDestinationAddImage(
            destination,
            image,
            encodingProperties(format: format, quality: quality, dpi: dpi) as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw OpenSnapXError.captureFailed("Could not encode the image.")
        }
        return data as Data
    }

    /// Uncompressed TIFF for pasteboard consumers that read only `public.tiff`,
    /// mirroring what `screencapture -c` publishes next to PNG.
    static func tiffData(from image: CGImage, dpi: Double? = nil) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil) else {
            throw OpenSnapXError.captureFailed("Could not create an image encoder.")
        }
        CGImageDestinationAddImage(
            destination,
            image,
            encodingProperties(format: .png, quality: 1, dpi: dpi) as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw OpenSnapXError.captureFailed("Could not encode the image.")
        }
        return data as Data
    }

    static func write(
        _ image: CGImage,
        to url: URL,
        format: ExportFormat,
        quality: Double = 0.9,
        dpi: Double? = nil
    ) throws {
        let quality = min(max(quality, 0.1), 1)
        let type = format == .png ? UTType.png.identifier : UTType.jpeg.identifier
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else {
            throw OpenSnapXError.captureFailed("Could not create an image encoder.")
        }
        CGImageDestinationAddImage(
            destination,
            image,
            encodingProperties(format: format, quality: quality, dpi: dpi) as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw OpenSnapXError.captureFailed("Could not encode the image.")
        }
    }

    static func image(from data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw OpenSnapXError.invalidHistoryEntry
        }
        return image
    }

    static func image(at url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCache: false
              ] as CFDictionary) else {
            throw OpenSnapXError.invalidHistoryEntry
        }
        return image
    }

    static func resized(_ image: CGImage, to pixelSize: CGSize) throws -> CGImage {
        try ImageRenderGeometry.validate(pixelSize)
        guard pixelSize.width.isFinite, pixelSize.height.isFinite,
              pixelSize.width >= 1, pixelSize.height >= 1,
              pixelSize.width <= CGFloat(Int.max), pixelSize.height <= CGFloat(Int.max) else {
            throw OpenSnapXError.captureFailed("The requested image size is invalid.")
        }
        let width = Int(pixelSize.width.rounded())
        let height = Int(pixelSize.height.rounded())
        guard width != image.width || height != image.height else { return image }
        guard let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: bitmapColorSpace(for: image),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw OpenSnapXError.captureFailed("Could not resize the image.")
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let resized = context.makeImage() else {
            throw OpenSnapXError.captureFailed("Could not finish resizing the image.")
        }
        return resized
    }

    static func thumbnail(from image: CGImage, maximumPixelSize: Int = 480) throws -> CGImage {
        guard maximumPixelSize > 0 else {
            throw OpenSnapXError.captureFailed("Could not create a history thumbnail.")
        }
        let largestDimension = max(image.width, image.height)
        guard largestDimension > maximumPixelSize else { return image }

        let scale = Double(maximumPixelSize) / Double(largestDimension)
        let size = CGSize(
            width: max(1, Int((Double(image.width) * scale).rounded())),
            height: max(1, Int((Double(image.height) * scale).rounded()))
        )
        return try resized(image, to: size)
    }

    /// The image's own color space when a bitmap context can render into it
    /// (captures carry the display's ICC profile), otherwise sRGB.
    static func bitmapColorSpace(for image: CGImage) -> CGColorSpace {
        if let colorSpace = image.colorSpace,
           colorSpace.model == .rgb,
           colorSpace.supportsOutput {
            return colorSpace
        }
        return CGColorSpace(name: CGColorSpace.sRGB)!
    }

    /// Crops `rect` (top-left pixel origin) into newly allocated pixels.
    ///
    /// `CGImage.cropping(to:)` returns a view that keeps the *whole* parent
    /// image alive. For a capture cut from a frozen display that would retain
    /// the full-screen buffer — including every unselected pixel — for as long
    /// as the capture lives. The copy is a 1:1 draw into the image's own color
    /// space, so pixels and ICC profile are preserved.
    static func detachedCrop(of image: CGImage, to rect: CGRect) -> CGImage? {
        guard let view = image.cropping(to: rect) else { return nil }
        return detachedCopy(of: view)
    }

    /// An independently backed copy of `image` with identical size and color space.
    static func detachedCopy(of image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let isWide = image.bitsPerComponent > 8
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: isWide ? 16 : 8,
            bytesPerRow: 0,
            space: bitmapColorSpace(for: image),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                | (isWide ? CGBitmapInfo.byteOrder16Little.rawValue : 0)
        ) else { return nil }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Pixel bounds (top-left origin, as used by `CGImage.cropping(to:)`) of
    /// every pixel with non-zero alpha, or `nil` when the image is fully clear.
    static func visibleBounds(of image: CGImage) -> CGRect? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
              ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let bytesPerRow = context.bytesPerRow
        let alpha = data.assumingMemoryBound(to: UInt8.self)

        func rowIsClear(_ y: Int) -> Bool {
            let row = alpha + y * bytesPerRow
            for x in 0..<width where row[x] != 0 { return false }
            return true
        }
        func columnIsClear(_ x: Int, rows: ClosedRange<Int>) -> Bool {
            for y in rows where alpha[y * bytesPerRow + x] != 0 { return false }
            return true
        }

        guard let top = (0..<height).first(where: { !rowIsClear($0) }),
              let bottom = (0..<height).reversed().first(where: { !rowIsClear($0) }) else { return nil }
        let rows = top...bottom
        let left = (0..<width).first { !columnIsClear($0, rows: rows) } ?? 0
        let right = (0..<width).reversed().first { !columnIsClear($0, rows: rows) } ?? width - 1
        return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
    }

    /// Crops fully transparent margins without resampling. Returns the image
    /// unchanged when it has no such margins or is entirely transparent.
    static func trimmingTransparentEdges(of image: CGImage) -> CGImage {
        guard image.alphaInfo != .none,
              image.alphaInfo != .noneSkipFirst,
              image.alphaInfo != .noneSkipLast,
              let bounds = visibleBounds(of: image),
              bounds.size != CGSize(width: image.width, height: image.height) else { return image }
        return image.cropping(to: bounds) ?? image
    }

    private static func encodingProperties(
        format: ExportFormat,
        quality: Double,
        dpi: Double?
    ) -> [CFString: Any] {
        var properties: [CFString: Any] = [:]
        if format == .jpeg {
            properties[kCGImageDestinationLossyCompressionQuality] = quality
        }
        if let dpi, dpi.isFinite, dpi > 0 {
            properties[kCGImagePropertyDPIWidth] = dpi
            properties[kCGImagePropertyDPIHeight] = dpi
        }
        return properties
    }
}
