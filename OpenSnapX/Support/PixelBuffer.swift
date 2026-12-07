import Accelerate
import CoreGraphics
import Foundation
import IOSurface

/// Reads an image's pixels without `CGContext.draw`. CoreGraphics answers a
/// full-size draw by caching a second, converted copy of the whole capture, and
/// keeps it after the image is gone.
enum PixelReader {
    /// Copies `image` at its own size into `destination` in the given 32-bit layout.
    static func copy(
        _ image: CGImage,
        to destination: UnsafeMutableRawPointer,
        bytesPerRow: Int,
        colorSpace: CGColorSpace,
        bitmapInfo: CGBitmapInfo
    ) -> Bool {
        guard var format = vImage_CGImageFormat(
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            colorSpace: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return false }
        var buffer = vImage_Buffer(
            data: destination,
            height: vImagePixelCount(image.height),
            width: vImagePixelCount(image.width),
            rowBytes: bytesPerRow
        )
        return vImageBuffer_InitWithCGImage(
            &buffer, &format, nil, image, vImage_Flags(kvImageNoAllocate)
        ) == kvImageNoError
    }

    /// Shrinks `image` into `destination` with a Lanczos filter, which keeps small
    /// text crisper than the interpolation of `CGContext` or the compositor.
    /// `bitmapInfo` must store premultiplied alpha in the last byte in memory.
    static func copy(
        _ image: CGImage,
        scaledTo width: Int,
        _ height: Int,
        destination: UnsafeMutableRawPointer,
        bytesPerRow: Int,
        colorSpace: CGColorSpace,
        bitmapInfo: CGBitmapInfo
    ) -> Bool {
        let sourceBytesPerRow = image.width * 4
        guard let scratch = ScratchMemory(byteCount: sourceBytesPerRow * image.height),
              copy(
                  image, to: scratch.bytes, bytesPerRow: sourceBytesPerRow,
                  colorSpace: colorSpace, bitmapInfo: bitmapInfo
              ) else { return false }
        // `source` only holds a raw pointer, which does not keep the memory alive.
        defer { withExtendedLifetime(scratch) {} }
        var source = vImage_Buffer(
            data: scratch.bytes, height: vImagePixelCount(image.height),
            width: vImagePixelCount(image.width), rowBytes: sourceBytesPerRow
        )
        var scaled = vImage_Buffer(
            data: destination, height: vImagePixelCount(height),
            width: vImagePixelCount(width), rowBytes: bytesPerRow
        )
        let flags = vImage_Flags(kvImageEdgeExtend | kvImageHighQualityResampling)
        // Channel order does not matter to the filter. It can overshoot at edges,
        // where a premultiplied color must still not exceed its alpha.
        return vImageScale_ARGB8888(&source, &scaled, nil, flags) == kvImageNoError
            && vImageClipToAlpha_RGBA8888(&scaled, &scaled, vImage_Flags(kvImageNoFlags)) == kvImageNoError
    }
}

/// Page-aligned working memory that goes back to the system the moment it is
/// released. `malloc` would keep buffers of this size around, dirty, for reuse.
final class ScratchMemory: @unchecked Sendable {
    let bytes: UnsafeMutablePointer<UInt8>
    private let length: Int

    init?(byteCount: Int) {
        guard byteCount > 0,
              let memory = mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
              memory != MAP_FAILED else { return nil }
        length = byteCount
        bytes = memory.bindMemory(to: UInt8.self, capacity: byteCount)
    }

    deinit { munmap(bytes, length) }
}

struct PixelSize: Equatable, Sendable {
    let width: Int
    let height: Int
}

extension IOSurface {
    /// An image the window server can show as it is. Any other layer contents
    /// are first copied, and usually converted, into memory of its own.
    /// - Parameter size: shrinks the image to this many pixels; nil keeps its own size.
    static func displaying(_ image: CGImage, size: PixelSize? = nil) -> IOSurface? {
        let size = size ?? PixelSize(width: image.width, height: image.height)
        // The image keeps its own color space; the window server matches it to the display.
        let colorSpace = ImageCodec.bitmapColorSpace(for: image)
        return make(width: size.width, height: size.height, colorSpace: colorSpace) { surface in
            if size.width == image.width, size.height == image.height {
                return PixelReader.copy(
                    image, to: surface.baseAddress, bytesPerRow: surface.bytesPerRow,
                    colorSpace: colorSpace, bitmapInfo: layerBitmapInfo
                )
            }
            return PixelReader.copy(
                image, scaledTo: size.width, size.height,
                destination: surface.baseAddress, bytesPerRow: surface.bytesPerRow,
                colorSpace: colorSpace, bitmapInfo: layerBitmapInfo
            )
        }
    }

    /// A transparent surface to draw into with `redraw`.
    static func canvas(width: Int, height: Int, colorSpace: CGColorSpace) -> IOSurface? {
        make(width: width, height: height, colorSpace: colorSpace) { _ in true }
    }

    /// Erases the surface and runs `body` with a bitmap context over its pixels.
    func redraw(colorSpace: CGColorSpace, _ body: (CGContext) -> Void) {
        lock(options: [], seed: nil)
        defer { unlock(options: [], seed: nil) }
        guard let context = CGContext(
            data: baseAddress, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: Self.layerBitmapInfo.rawValue
        ) else { return }
        memset(baseAddress, 0, bytesPerRow * height)
        body(context)
    }

    private static let layerBitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )

    private static func make(
        width: Int,
        height: Int,
        colorSpace: CGColorSpace,
        fill: (IOSurface) -> Bool
    ) -> IOSurface? {
        let bytesPerRow = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4)
        guard let surface = IOSurface(properties: [
            .width: width,
            .height: height,
            .bytesPerElement: 4,
            .bytesPerRow: bytesPerRow,
            .allocSize: IOSurfaceAlignProperty(kIOSurfaceAllocSize, bytesPerRow * height),
            .pixelFormat: kCVPixelFormatType_32BGRA
        ]) else { return nil }
        if let description = colorSpace.copyPropertyList() {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, description)
        }
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        return fill(surface) ? surface : nil
    }
}
