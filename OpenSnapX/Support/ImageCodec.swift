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
        quality: Double = ExportOptions.defaultJPEGQuality,
        dpi: Double? = nil
    ) throws -> Data {
        if format == .png, let png = ParallelPNGEncoder.data(from: image, dpi: dpi) { return png }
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
        quality: Double = ExportOptions.defaultJPEGQuality,
        dpi: Double? = nil
    ) throws {
        if format == .png, let png = ParallelPNGEncoder.data(from: image, dpi: dpi) {
            try png.write(to: url)
            return
        }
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
        let isReduction = width <= image.width && height <= image.height
        if !isReduction || !PixelReader.copy(
            image, scaledTo: width, height,
            destination: context.data!, bytesPerRow: context.bytesPerRow,
            colorSpace: bitmapColorSpace(for: image),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        ) {
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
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
        let bytesPerRow = width * 4
        guard width > 0, height > 0,
              let memory = ScratchMemory(byteCount: bytesPerRow * height),
              PixelReader.copy(
                  image,
                  to: memory.bytes,
                  bytesPerRow: bytesPerRow,
                  colorSpace: bitmapColorSpace(for: image),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
              ) else { return nil }
        defer { withExtendedLifetime(memory) {} }
        let pixels = UnsafeRawPointer(memory.bytes)
        // Alpha is the last byte of each pixel in memory.
        let alphaMask = UInt32(bigEndian: 0x0000_00FF)
        let alphaPairMask = UInt64(alphaMask) << 32 | UInt64(alphaMask)

        // Rows are scanned front to back (never column by column) to stay
        // sequential in memory, and only as far as the margin found so far.
        func firstVisible(inRow y: Int, before limit: Int) -> Int {
            let row = pixels + y * bytesPerRow
            var x = 0
            while x + 2 <= limit,
                  row.loadUnaligned(fromByteOffset: x * 4, as: UInt64.self) & alphaPairMask == 0 { x += 2 }
            while x < limit, row.load(fromByteOffset: x * 4, as: UInt32.self) & alphaMask == 0 { x += 1 }
            return x
        }
        func lastVisible(inRow y: Int, after limit: Int) -> Int {
            let row = pixels + y * bytesPerRow
            var x = width - 1
            while x - 1 > limit,
                  row.loadUnaligned(fromByteOffset: (x - 1) * 4, as: UInt64.self) & alphaPairMask == 0 { x -= 2 }
            while x > limit, row.load(fromByteOffset: x * 4, as: UInt32.self) & alphaMask == 0 { x -= 1 }
            return x
        }

        guard let top = (0..<height).first(where: { firstVisible(inRow: $0, before: width) < width }),
              let bottom = (0..<height).last(where: { firstVisible(inRow: $0, before: width) < width }) else { return nil }
        var left = width
        var right = -1
        for y in top...bottom {
            left = firstVisible(inRow: y, before: left)
            right = lastVisible(inRow: y, after: right)
        }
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
        // Detached: a cropping view would keep the padded window capture alive.
        return detachedCrop(of: image, to: bounds) ?? image.cropping(to: bounds) ?? image
    }

    private static func encodingProperties(
        format: ExportFormat,
        quality: Double,
        dpi: Double?
    ) -> [CFString: Any] {
        var properties: [CFString: Any] = [:]
        if format == .jpeg {
            // ImageIO halves the color resolution at every quality up to 99%, which
            // smears colored text. From 95% on that is what limits the result: files
            // grow without looking better. Give those settings full color instead.
            // Rounded like the percentage in the UI, whose slider has no fixed steps.
            let keepsFullColor = (quality * 100).rounded() >= 95
            properties[kCGImageDestinationLossyCompressionQuality] = keepsFullColor ? 1 : quality
        }
        if let dpi, dpi.isFinite, dpi > 0 {
            properties[kCGImagePropertyDPIWidth] = dpi
            properties[kCGImagePropertyDPIHeight] = dpi
        }
        return properties
    }
}
