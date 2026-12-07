import Accelerate
import CoreGraphics
import Foundation
import zlib

/// Lossless PNG encoder for 8-bit RGB bitmaps, which is what captures are.
///
/// ImageIO deflates a PNG on a single core, making it the slowest step of every
/// copy, save and history write. Here horizontal strips are filtered and
/// deflated concurrently; each ends on a byte boundary (`Z_FULL_FLUSH`), so
/// joining them yields one ordinary zlib stream that any PNG decoder reads.
///
/// Returns `nil` for pixels it cannot represent exactly (wide-gamut 16-bit,
/// non-RGB, non-premultiplied alpha); callers then fall back to ImageIO.
enum ParallelPNGEncoder {
    /// On screenshots the Sub filter at this level is smaller than ImageIO's
    /// output; higher levels cost far more time than they save bytes.
    private static let compressionLevel: Int32 = 2
    /// Large enough that restarting the deflate window per strip costs next to nothing.
    private static let targetStripBytes = 512 * 1_024

    static func data(from image: CGImage, dpi: Double? = nil) -> Data? {
        guard let bitmap = Bitmap(image),
              let colorChunk = colorChunk(for: bitmap.colorSpace) else { return nil }
        let lineBytes = bitmap.width * bitmap.channels + 1
        let rowsPerStrip = max(1, targetStripBytes / lineBytes)
        let stripCount = (bitmap.height + rowsPerStrip - 1) / rowsPerStrip

        // A slot per strip with room for incompressible data. Untouched pages cost
        // nothing, so this only ever occupies the size of the compressed image.
        let slotBytes = rowsPerStrip * lineBytes * 5 / 4 + 1_024
        guard let output = ScratchMemory(byteCount: stripCount * slotBytes) else { return nil }

        // Each worker writes only its own element.
        nonisolated(unsafe) let strips = UnsafeMutableBufferPointer<Strip?>.allocate(capacity: stripCount)
        strips.initialize(repeating: nil)
        defer {
            strips.deinitialize()
            strips.deallocate()
        }
        // Raw pointers into these do not keep them alive.
        return withExtendedLifetime((bitmap, output)) {
            DispatchQueue.concurrentPerform(iterations: stripCount) { index in
                let firstRow = index * rowsPerStrip
                strips[index] = compress(
                    rows: firstRow..<min(bitmap.height, firstRow + rowsPerStrip),
                    of: bitmap,
                    into: output.bytes + index * slotBytes,
                    capacity: slotBytes,
                    isFirst: index == 0,
                    isLast: index == stripCount - 1
                )
            }
            return assemble(Array(strips), bitmap: bitmap, colorChunk: colorChunk, dpi: dpi)
        }
    }

    private static func assemble(_ strips: [Strip?], bitmap: Bitmap, colorChunk: Data, dpi: Double?) -> Data? {
        var checksum = adler32(0, nil, 0)
        var compressedBytes = 0
        for strip in strips {
            guard let strip else { return nil }
            checksum = adler32_combine(checksum, strip.adler, .init(strip.rawCount))
            compressedBytes += strip.count
        }

        var output = Data(capacity: compressedBytes + colorChunk.count + strips.count * 12 + 128)
        output.append(contentsOf: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        var header = Data()
        header.append(bigEndian: UInt32(bitmap.width))
        header.append(bigEndian: UInt32(bitmap.height))
        // 8 bits per channel, RGB or RGBA, deflate, adaptive filtering, no interlace.
        header.append(contentsOf: [8, bitmap.channels == 4 ? 6 : 2, 0, 0, 0])
        output.append(chunk("IHDR", header))
        output.append(colorChunk)
        if let dpi, dpi.isFinite, dpi > 0, dpi < 1_000_000 {
            let pixelsPerMeter = UInt32((dpi / 0.0254).rounded())
            var density = Data()
            density.append(bigEndian: pixelsPerMeter)
            density.append(bigEndian: pixelsPerMeter)
            density.append(1)
            output.append(chunk("pHYs", density))
        }
        for (index, strip) in strips.enumerated() {
            guard let strip else { return nil }
            var trailer = Data()
            if index == strips.count - 1 { trailer.append(bigEndian: UInt32(truncatingIfNeeded: checksum)) }
            appendImageData(strip, trailer: trailer, to: &output)
        }
        output.append(chunk("IEND", Data()))
        return output
    }

    // MARK: Pixels

    /// The image's pixels as tightly defined RGBA bytes with straight alpha.
    /// Immutable once initialized, so workers may read it concurrently.
    private struct Bitmap: @unchecked Sendable {
        let width: Int
        let height: Int
        /// 3 when every pixel is opaque, so the alpha channel is not stored.
        let channels: Int
        let colorSpace: CGColorSpace
        let bytesPerRow: Int
        let pixels: UnsafePointer<UInt8>
        /// Owns `pixels`.
        private let memory: ScratchMemory

        init?(_ image: CGImage) {
            let sourceIsOpaque: Bool
            switch image.alphaInfo {
            case .none, .noneSkipFirst, .noneSkipLast: sourceIsOpaque = true
            case .premultipliedFirst, .premultipliedLast: sourceIsOpaque = false
            default: return nil
            }
            guard image.bitsPerComponent == 8,
                  !image.bitmapInfo.contains(.floatComponents),
                  let colorSpace = image.colorSpace,
                  colorSpace.model == .rgb,
                  colorSpace.supportsOutput,
                  let memory = ScratchMemory(byteCount: image.width * 4 * image.height),
                  // A 1:1 copy within one color space: the bytes are the source's, in a known layout.
                  PixelReader.copy(
                      image,
                      to: memory.bytes,
                      bytesPerRow: image.width * 4,
                      colorSpace: colorSpace,
                      bitmapInfo: CGBitmapInfo(rawValue: sourceIsOpaque
                          ? CGImageAlphaInfo.noneSkipLast.rawValue
                          : CGImageAlphaInfo.premultipliedLast.rawValue)
                  ) else { return nil }

            width = image.width
            height = image.height
            bytesPerRow = image.width * 4
            self.colorSpace = colorSpace
            self.memory = memory
            let bytes = memory.bytes
            pixels = UnsafePointer(bytes)
            if sourceIsOpaque || Self.isOpaque(bytes, width: width, height: height, bytesPerRow: bytesPerRow) {
                channels = 3
            } else {
                channels = 4
                var buffer = vImage_Buffer(
                    data: bytes,
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: bytesPerRow
                )
                guard vImageUnpremultiplyData_RGBA8888(&buffer, &buffer, vImage_Flags(kvImageNoFlags)) == kvImageNoError else {
                    return nil
                }
            }
        }

        private static func isOpaque(_ pixels: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int) -> Bool {
            for y in 0..<height {
                let row = pixels + y * bytesPerRow
                var alpha: UInt8 = 255
                for x in 0..<width { alpha &= row[x * 4 + 3] }
                if alpha != 255 { return false }
            }
            return true
        }
    }

    // MARK: Compression

    private struct Strip {
        let bytes: UnsafePointer<UInt8>
        let count: Int
        let adler: uLong
        let rawCount: Int
        /// CRC of the `IDAT` tag and `bytes`.
        let crc: uLong
    }

    private static func compress(
        rows: Range<Int>,
        of bitmap: Bitmap,
        into bytes: UnsafeMutablePointer<UInt8>,
        capacity: Int,
        isFirst: Bool,
        isLast: Bool
    ) -> Strip? {
        let lineBytes = bitmap.width * bitmap.channels + 1
        let rawCount = rows.count * lineBytes
        // The filtered rows, followed by zlib's own working memory.
        guard let scratch = ScratchMemory(byteCount: rawCount + deflateStateBytes) else { return nil }
        defer { withExtendedLifetime(scratch) {} }
        let raw = scratch.bytes
        for (line, y) in rows.enumerated() {
            let destination = raw + line * lineBytes
            destination[0] = 1 // Sub: each byte minus the same channel of the pixel to its left.
            filterSub(
                bitmap.pixels + y * bitmap.bytesPerRow,
                into: destination + 1,
                width: bitmap.width,
                channels: bitmap.channels
            )
        }

        var arena = DeflateArena(next: raw + rawCount, end: raw + rawCount + deflateStateBytes)
        return withUnsafeMutablePointer(to: &arena) { arena in
            deflateStrip(
                raw, count: rawCount, arena: arena, into: bytes, capacity: capacity,
                isFirst: isFirst, isLast: isLast
            )
        }
    }

    /// zlib asks for about 270 KB per stream at these settings.
    private static let deflateStateBytes = 512 * 1_024

    /// Hands out scratch memory to zlib, which frees it all at once at the end.
    private struct DeflateArena {
        var next: UnsafeMutablePointer<UInt8>
        let end: UnsafeMutablePointer<UInt8>

        mutating func allocate(_ byteCount: Int) -> UnsafeMutableRawPointer? {
            let aligned = (byteCount + 63) & ~63
            guard aligned <= end - next else { return nil }
            defer { next += aligned }
            return UnsafeMutableRawPointer(next)
        }
    }

    private static func deflateStrip(
        _ raw: UnsafeMutablePointer<UInt8>,
        count rawCount: Int,
        arena: UnsafeMutablePointer<DeflateArena>,
        into bytes: UnsafeMutablePointer<UInt8>,
        capacity: Int,
        isFirst: Bool,
        isLast: Bool
    ) -> Strip? {
        var stream = z_stream()
        stream.opaque = UnsafeMutableRawPointer(arena)
        stream.zalloc = { arena, items, size in
            arena?.assumingMemoryBound(to: DeflateArena.self).pointee.allocate(Int(items) * Int(size))
        }
        stream.zfree = { _, _ in }
        // Negative window bits: raw deflate. The zlib header and checksum wrap all strips.
        guard deflateInit2_(
            &stream, compressionLevel, Z_DEFLATED, -15, 9, Z_DEFAULT_STRATEGY,
            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
        ) == Z_OK else { return nil }
        defer { deflateEnd(&stream) }
        let headerCount = isFirst ? 2 : 0
        if isFirst {
            bytes[0] = 0x78
            bytes[1] = 0x5E
        }
        stream.next_in = raw
        stream.avail_in = uInt(rawCount)
        stream.next_out = bytes + headerCount
        stream.avail_out = uInt(capacity - headerCount)
        let status = deflate(&stream, isLast ? Z_FINISH : Z_FULL_FLUSH)
        guard status == (isLast ? Z_STREAM_END : Z_OK), stream.avail_in == 0, stream.avail_out > 0 else {
            return nil
        }
        let count = headerCount + Int(stream.total_out)
        return Strip(
            bytes: bytes,
            count: count,
            adler: adler32(adler32(0, nil, 0), raw, uInt(rawCount)),
            rawCount: rawCount,
            crc: crc32(crc32(0, Array("IDAT".utf8), 4), bytes, uInt(count))
        )
    }

    private static func filterSub(
        _ source: UnsafePointer<UInt8>,
        into destination: UnsafeMutablePointer<UInt8>,
        width: Int,
        channels: Int
    ) {
        for channel in 0..<channels { destination[channel] = source[channel] }
        guard width > 1 else { return }
        if channels == 4 {
            for index in 4..<(width * 4) { destination[index] = source[index] &- source[index - 4] }
        } else {
            for x in 1..<width {
                let from = x * 4
                let to = x * 3
                destination[to] = source[from] &- source[from - 4]
                destination[to + 1] = source[from + 1] &- source[from - 3]
                destination[to + 2] = source[from + 2] &- source[from - 2]
            }
        }
    }

    // MARK: Chunks

    /// `sRGB` for that exact space, otherwise the embedded ICC profile, so
    /// captures keep their display's colors.
    private static func colorChunk(for colorSpace: CGColorSpace) -> Data? {
        if colorSpace.name == CGColorSpace.sRGB { return chunk("sRGB", Data([0])) }
        guard let profile = colorSpace.copyICCData() as Data?, !profile.isEmpty else { return nil }
        var length = compressBound(uLong(profile.count))
        var compressed = [UInt8](repeating: 0, count: Int(length))
        let status = profile.withUnsafeBytes { source in
            compress2(
                &compressed, &length,
                source.bindMemory(to: UInt8.self).baseAddress, uLong(profile.count),
                Z_DEFAULT_COMPRESSION
            )
        }
        guard status == Z_OK else { return nil }
        var body = Data("ICC Profile".utf8)
        body.append(contentsOf: [0, 0]) // Name terminator, then compression method 0 (deflate).
        body.append(contentsOf: compressed.prefix(Int(length)))
        return chunk("iCCP", body)
    }

    private static func chunk(_ type: String, _ body: Data) -> Data {
        var tagged = Data(type.utf8)
        tagged.append(body)
        let crc = tagged.withUnsafeBytes {
            crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(tagged.count))
        }
        var result = Data(capacity: tagged.count + 8)
        result.append(bigEndian: UInt32(body.count))
        result.append(tagged)
        result.append(bigEndian: UInt32(truncatingIfNeeded: crc))
        return result
    }

    private static func appendImageData(_ strip: Strip, trailer: Data, to output: inout Data) {
        output.append(bigEndian: UInt32(strip.count + trailer.count))
        output.append(contentsOf: Array("IDAT".utf8))
        output.append(strip.bytes, count: strip.count)
        output.append(trailer)
        let crc = trailer.isEmpty ? strip.crc : trailer.withUnsafeBytes {
            crc32(strip.crc, $0.bindMemory(to: UInt8.self).baseAddress, uInt(trailer.count))
        }
        output.append(bigEndian: UInt32(truncatingIfNeeded: crc))
    }
}

private extension Data {
    mutating func append(bigEndian value: UInt32) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
