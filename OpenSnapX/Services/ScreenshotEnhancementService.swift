import CoreGraphics
import Foundation

protocol ScreenshotEnhancementService: Sendable {
    func propose(
        for image: ImagePayload,
        canvasSize: CGSize,
        annotations: [Annotation]
    ) async throws -> ScreenshotEnhancementSuggestion
}

struct LocalScreenshotEnhancementService: ScreenshotEnhancementService {
    struct PixelBuffer: Sendable {
        var width: Int
        var height: Int
        var bytes: [UInt8]

        func color(x: Int, y: Int) -> SIMD4<Double> {
            let clampedX = min(max(0, x), width - 1)
            let clampedY = min(max(0, y), height - 1)
            let offset = (clampedY * width + clampedX) * 4
            return SIMD4(
                Double(bytes[offset]) / 255,
                Double(bytes[offset + 1]) / 255,
                Double(bytes[offset + 2]) / 255,
                Double(bytes[offset + 3]) / 255
            )
        }
    }

    func propose(
        for image: ImagePayload,
        canvasSize: CGSize,
        annotations: [Annotation]
    ) async throws -> ScreenshotEnhancementSuggestion {
        try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let analysis = try Self.pixelBuffer(for: image.image, maximumDimension: 512)
            let palette = try Self.pixelBuffer(for: image.image, maximumDimension: 40)
            let hasManualCrop = annotations.contains { $0.kind == .crop }
            let protectedFrames = annotations.filter { $0.kind != .crop }.map(\.frame.cgRect)
            let crop = hasManualCrop ? nil : Self.uniformBorderCrop(
                buffer: analysis,
                canvasSize: canvasSize,
                protectedFrames: protectedFrames
            )
            let croppedSize = crop?.size ?? canvasSize
            return ScreenshotEnhancementSuggestion(
                cropFrame: crop.map(CanvasRect.init),
                backdrop: Self.adaptiveBackdrop(buffer: palette, canvasSize: croppedSize),
                uncroppedBackdrop: Self.adaptiveBackdrop(buffer: palette, canvasSize: canvasSize)
            )
        }.value
    }

    static func uniformBorderCrop(
        buffer: PixelBuffer,
        canvasSize: CGSize,
        protectedFrames: [CGRect]
    ) -> CGRect? {
        guard buffer.width >= 8, buffer.height >= 8,
              canvasSize.width > 0, canvasSize.height > 0 else { return nil }
        let corners = [
            buffer.color(x: 0, y: 0),
            buffer.color(x: buffer.width - 1, y: 0),
            buffer.color(x: 0, y: buffer.height - 1),
            buffer.color(x: buffer.width - 1, y: buffer.height - 1)
        ]
        guard corners.dropFirst().allSatisfy({ colorDistance($0, corners[0]) <= 0.075 }) else { return nil }
        let borderColor = corners.reduce(SIMD4<Double>(repeating: 0), +) / Double(corners.count)
        let horizontalLimit = max(1, Int(Double(buffer.width) * 0.15))
        let verticalLimit = max(1, Int(Double(buffer.height) * 0.15))

        var left = scan(limit: horizontalLimit) { offset in
            columnMatches(buffer: buffer, x: offset, color: borderColor)
        }
        var right = scan(limit: horizontalLimit) { offset in
            columnMatches(buffer: buffer, x: buffer.width - 1 - offset, color: borderColor)
        }
        var top = scan(limit: verticalLimit) { offset in
            rowMatches(buffer: buffer, y: offset, color: borderColor)
        }
        var bottom = scan(limit: verticalLimit) { offset in
            rowMatches(buffer: buffer, y: buffer.height - 1 - offset, color: borderColor)
        }
        if left == horizontalLimit,
           columnMatches(buffer: buffer, x: min(buffer.width - 1, horizontalLimit), color: borderColor) { left = 0 }
        if right == horizontalLimit,
           columnMatches(buffer: buffer, x: max(0, buffer.width - 1 - horizontalLimit), color: borderColor) { right = 0 }
        if top == verticalLimit,
           rowMatches(buffer: buffer, y: min(buffer.height - 1, verticalLimit), color: borderColor) { top = 0 }
        if bottom == verticalLimit,
           rowMatches(buffer: buffer, y: max(0, buffer.height - 1 - verticalLimit), color: borderColor) { bottom = 0 }

        let minimumSampleTrim = 2
        guard [left, right, top, bottom].contains(where: { $0 >= minimumSampleTrim }) else { return nil }
        let scaleX = canvasSize.width / Double(buffer.width)
        let scaleY = canvasSize.height / Double(buffer.height)
        var crop = CGRect(
            x: Double(left >= minimumSampleTrim ? left : 0) * scaleX,
            y: Double(top >= minimumSampleTrim ? top : 0) * scaleY,
            width: canvasSize.width - Double((left >= minimumSampleTrim ? left : 0) + (right >= minimumSampleTrim ? right : 0)) * scaleX,
            height: canvasSize.height - Double((top >= minimumSampleTrim ? top : 0) + (bottom >= minimumSampleTrim ? bottom : 0)) * scaleY
        ).integral

        let bounds = CGRect(origin: .zero, size: canvasSize)
        for frame in protectedFrames where !frame.isEmpty {
            crop = crop.union(frame.intersection(bounds))
        }
        crop = crop.intersection(bounds).integral
        guard crop.width > 0, crop.height > 0, crop != bounds else { return nil }
        return crop
    }

    static func adaptiveBackdrop(buffer: PixelBuffer, canvasSize: CGSize) -> BackdropConfiguration {
        var hueX = 0.0
        var hueY = 0.0
        var saturationTotal = 0.0
        var luminanceTotal = 0.0
        var weightTotal = 0.0
        for y in 0..<buffer.height {
            for x in 0..<buffer.width {
                let color = buffer.color(x: x, y: y)
                guard color.w > 0.08 else { continue }
                let hsv = rgbToHSV(color)
                let weight = max(0.08, hsv.saturation) * color.w
                hueX += cos(hsv.hue * 2 * .pi) * weight
                hueY += sin(hsv.hue * 2 * .pi) * weight
                saturationTotal += hsv.saturation * weight
                luminanceTotal += relativeLuminance(color) * color.w
                weightTotal += weight
            }
        }
        let hue = weightTotal > 0
            ? normalizedHue(atan2(hueY, hueX) / (2 * .pi))
            : 0.62
        let saturation = min(0.52, max(0.28, weightTotal > 0 ? saturationTotal / weightTotal * 0.72 + 0.16 : 0.36))
        let meanLuminance = luminanceTotal / max(1, Double(buffer.width * buffer.height))
        let isBright = meanLuminance > 0.52
        let startValue = isBright ? 0.42 : 0.66
        let endValue = isBright ? 0.27 : 0.44
        let shortest = max(1, min(canvasSize.width, canvasSize.height))
        return BackdropConfiguration(
            isEnabled: true,
            padding: min(96, max(32, shortest * 0.06)),
            cornerRadius: min(28, max(12, shortest * 0.015)),
            shadowRadius: min(32, max(14, shortest * 0.02)),
            startColor: hsvToRGBA(hue: normalizedHue(hue - 0.045), saturation: saturation, value: startValue),
            endColor: hsvToRGBA(hue: normalizedHue(hue + 0.055), saturation: min(0.58, saturation + 0.06), value: endValue),
            useGradient: true,
            aspect: .automatic
        )
    }

    static func pixelBuffer(for image: CGImage, maximumDimension: Int) throws -> PixelBuffer {
        let scale = min(1, Double(maximumDimension) / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: &bytes,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw OpenSnapXError.captureFailed("Could not analyze the screenshot.")
        }
        context.interpolationQuality = .medium
        context.translateBy(x: 0, y: Double(height))
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return PixelBuffer(width: width, height: height, bytes: bytes)
    }

    private static func scan(limit: Int, matches: (Int) -> Bool) -> Int {
        for offset in 0..<limit where !matches(offset) { return offset }
        return limit
    }

    private static func rowMatches(buffer: PixelBuffer, y: Int, color: SIMD4<Double>) -> Bool {
        var matching = 0
        let step = max(1, buffer.width / 160)
        var samples = 0
        for x in stride(from: 0, to: buffer.width, by: step) {
            samples += 1
            if colorDistance(buffer.color(x: x, y: y), color) <= 0.085 { matching += 1 }
        }
        return samples > 0 && Double(matching) / Double(samples) >= 0.985
    }

    private static func columnMatches(buffer: PixelBuffer, x: Int, color: SIMD4<Double>) -> Bool {
        var matching = 0
        let step = max(1, buffer.height / 160)
        var samples = 0
        for y in stride(from: 0, to: buffer.height, by: step) {
            samples += 1
            if colorDistance(buffer.color(x: x, y: y), color) <= 0.085 { matching += 1 }
        }
        return samples > 0 && Double(matching) / Double(samples) >= 0.985
    }

    private static func colorDistance(_ lhs: SIMD4<Double>, _ rhs: SIMD4<Double>) -> Double {
        let delta = SIMD4(lhs.x - rhs.x, lhs.y - rhs.y, lhs.z - rhs.z, lhs.w - rhs.w)
        return sqrt((delta * delta).sum() / 4)
    }

    private static func relativeLuminance(_ color: SIMD4<Double>) -> Double {
        0.2126 * color.x + 0.7152 * color.y + 0.0722 * color.z
    }

    private static func rgbToHSV(_ color: SIMD4<Double>) -> (hue: Double, saturation: Double, value: Double) {
        let maximum = max(color.x, color.y, color.z)
        let minimum = min(color.x, color.y, color.z)
        let delta = maximum - minimum
        var hue = 0.0
        if delta > 0 {
            if maximum == color.x {
                hue = ((color.y - color.z) / delta).truncatingRemainder(dividingBy: 6)
            } else if maximum == color.y {
                hue = (color.z - color.x) / delta + 2
            } else {
                hue = (color.x - color.y) / delta + 4
            }
            hue /= 6
        }
        return (normalizedHue(hue), maximum == 0 ? 0 : delta / maximum, maximum)
    }

    private static func hsvToRGBA(hue: Double, saturation: Double, value: Double) -> RGBAColor {
        let h = normalizedHue(hue) * 6
        let sector = Int(floor(h)) % 6
        let fraction = h - floor(h)
        let p = value * (1 - saturation)
        let q = value * (1 - fraction * saturation)
        let t = value * (1 - (1 - fraction) * saturation)
        let rgb: (Double, Double, Double)
        switch sector {
        case 0: rgb = (value, t, p)
        case 1: rgb = (q, value, p)
        case 2: rgb = (p, value, t)
        case 3: rgb = (p, q, value)
        case 4: rgb = (t, p, value)
        default: rgb = (value, p, q)
        }
        return RGBAColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
    }

    private static func normalizedHue(_ hue: Double) -> Double {
        let result = hue.truncatingRemainder(dividingBy: 1)
        return result < 0 ? result + 1 : result
    }
}

private extension SIMD4 where Scalar == Double {
    func sum() -> Double { x + y + z + w }
}
