import Accelerate
import CoreGraphics
import Foundation

struct ScrollStitchMatch: Sendable {
    let overlapRows: Int
    let score: Float
}

struct ScrollingCaptureBudget: Sendable {
    static let defaultMaximumWorkingBytes = 384 * 1_024 * 1_024

    let maximumWorkingBytes: Int
    private(set) var retainedImageBytes = 0
    private(set) var outputWidth = 0
    private(set) var outputHeight = 0

    init(maximumWorkingBytes: Int = Self.defaultMaximumWorkingBytes) {
        self.maximumWorkingBytes = max(1, maximumWorkingBytes)
    }

    /// Reserve room for acquisition and the two grayscale samples plus matcher scratch.
    /// Framework-private allocations are not included, so this is a conservative estimate.
    func canAcquireFrame(width: Int, height: Int, bytesPerRow: Int) -> Bool {
        guard width > 0, height > 0, bytesPerRow > 0 else { return false }
        let (frame, a) = bytesPerRow.multipliedReportingOverflow(by: height)
        let (samples, b) = min(width, 256).multipliedReportingOverflow(by: height)
        let (scratch, c) = samples.multipliedReportingOverflow(by: 12)
        let (acquisition, d) = frame.multipliedReportingOverflow(by: 2)
        let (outputPixels, e) = outputWidth.multipliedReportingOverflow(by: outputHeight)
        let (output, f) = outputPixels.multipliedReportingOverflow(by: 4)
        let (base, g) = retainedImageBytes.addingReportingOverflow(output)
        let (withAcquisition, h) = base.addingReportingOverflow(acquisition)
        let (total, i) = withAcquisition.addingReportingOverflow(scratch)
        return ![a, b, c, d, e, f, g, h, i].contains(true) && total <= maximumWorkingBytes
    }

    mutating func reserveFrame(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        overlapRows: Int
    ) -> Bool {
        guard width > 0,
              height > 0,
              bytesPerRow > 0,
              overlapRows >= 0,
              overlapRows < height else { return false }

        let (frameBytes, frameOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        let (projectedRetainedBytes, retainedOverflow) = retainedImageBytes.addingReportingOverflow(frameBytes)
        guard !frameOverflow, !retainedOverflow else { return false }

        let projectedWidth = outputWidth == 0 ? width : min(outputWidth, width)
        let additionalRows = outputHeight == 0 ? height : height - overlapRows
        let (projectedHeight, heightOverflow) = outputHeight.addingReportingOverflow(additionalRows)
        let (projectedPixels, pixelOverflow) = projectedWidth.multipliedReportingOverflow(by: projectedHeight)
        let (projectedOutputBytes, outputOverflow) = projectedPixels.multipliedReportingOverflow(by: 4)
        let (projectedWorkingBytes, workingOverflow) = projectedRetainedBytes.addingReportingOverflow(projectedOutputBytes)
        guard !heightOverflow,
              !pixelOverflow,
              !outputOverflow,
              !workingOverflow,
              projectedWorkingBytes <= maximumWorkingBytes else { return false }

        retainedImageBytes = projectedRetainedBytes
        outputWidth = projectedWidth
        outputHeight = projectedHeight
        return true
    }
}

protocol ScrollingCaptureEngine: Sendable {
    func stitch(_ frames: [ImagePayload]) throws -> ImagePayload
    func match(previous: ImagePayload, next: ImagePayload) throws -> ScrollStitchMatch
    func stitch(_ frames: [ImagePayload], matches: [ScrollStitchMatch]) throws -> ImagePayload
}

extension ScrollingCaptureEngine {
    func stitch(_ frames: [ImagePayload], matches: [ScrollStitchMatch]) throws -> ImagePayload {
        try stitch(frames)
    }
}

struct AccelerateScrollingCaptureEngine: ScrollingCaptureEngine {
    var minimumOverlapFraction: Double = 0.12
    var maximumOverlapFraction: Double = 0.82
    var maximumMeanSquaredError: Float = 650

    func stitch(_ frames: [ImagePayload]) throws -> ImagePayload {
        guard let first = frames.first else { throw OpenSnapXError.noScrollOverlap }
        guard frames.count > 1 else { return first }
        var matches: [ScrollStitchMatch] = []
        for pair in zip(frames, frames.dropFirst()) {
            matches.append(try match(previous: pair.0, next: pair.1))
        }
        return try stitch(frames, matches: matches)
    }

    func stitch(_ frames: [ImagePayload], matches: [ScrollStitchMatch]) throws -> ImagePayload {
        guard let first = frames.first, matches.count == frames.count - 1 else { throw OpenSnapXError.noScrollOverlap }
        if frames.count == 1 { return first }
        for (index, match) in matches.enumerated() {
            guard match.score.isFinite, match.overlapRows >= 0,
                  match.overlapRows < min(frames[index].image.height, frames[index + 1].image.height) else { throw OpenSnapXError.noScrollOverlap }
        }
        let width = frames.map { $0.image.width }.min() ?? first.image.width
        let totalHeight = first.image.height + zip(frames.dropFirst(), matches).reduce(0) { partial, item in
            partial + item.0.image.height - item.1.overlapRows
        }
        try Task.checkCancellation()
        try ImageRenderGeometry.validate(CGSize(width: width, height: totalHeight))
        guard let context = CGContext(
                data: nil,
                width: width,
                height: totalHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: ImageCodec.bitmapColorSpace(for: first.image),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { throw OpenSnapXError.captureFailed("Could not create the scrolling canvas.") }

        var top = totalHeight
        for (index, frame) in frames.enumerated() {
            try Task.checkCancellation()
            let overlap = index == 0 ? 0 : matches[index - 1].overlapRows
            let sourceHeight = frame.image.height - overlap
            guard sourceHeight > 0,
                  let slice = frame.image.cropping(to: CGRect(
                    x: 0,
                    y: overlap,
                    width: width,
                    height: sourceHeight
                  )) else { continue }
            top -= sourceHeight
            context.draw(slice, in: CGRect(x: 0, y: top, width: width, height: sourceHeight))
        }
        guard let image = context.makeImage() else { throw OpenSnapXError.captureFailed("Could not finish the scrolling image.") }
        return ImagePayload(image: image)
    }

    func match(previous: ImagePayload, next: ImagePayload) throws -> ScrollStitchMatch {
        try Task.checkCancellation()
        let width = min(previous.image.width, next.image.width)
        let height = min(previous.image.height, next.image.height)
        guard width > 16, height > 40 else { throw OpenSnapXError.noScrollOverlap }
        let sampleWidth = min(width, 256)
        let previousGray = try grayscale(previous.image, width: sampleWidth, height: height)
        let nextGray = try grayscale(next.image, width: sampleWidth, height: height)
        let minimum = max(24, Int(Double(height) * minimumOverlapFraction))
        let maximum = min(height - 12, Int(Double(height) * maximumOverlapFraction))
        let headerInset = min(48, height / 10)
        var best: ScrollStitchMatch?
        let maximumComparableValues = max(8, maximum - headerInset) * sampleWidth
        var differences = [Float](repeating: 0, count: maximumComparableValues)

        previousGray.withUnsafeBufferPointer { previousBuffer in
            nextGray.withUnsafeBufferPointer { nextBuffer in
                differences.withUnsafeMutableBufferPointer { differenceBuffer in
                    guard let previousBase = previousBuffer.baseAddress,
                          let nextBase = nextBuffer.baseAddress,
                          let differenceBase = differenceBuffer.baseAddress else { return }
                    for overlap in stride(from: minimum, through: maximum, by: max(2, height / 240)) {
                        let comparableRows = max(8, overlap - headerInset)
                        let previousStart = (height - comparableRows) * sampleWidth
                        let nextStart = headerInset * sampleWidth
                        let count = comparableRows * sampleWidth
                        guard previousStart + count <= previousGray.count,
                              nextStart + count <= nextGray.count else { continue }
                        vDSP_vsub(
                            previousBase.advanced(by: previousStart),
                            1,
                            nextBase.advanced(by: nextStart),
                            1,
                            differenceBase,
                            1,
                            vDSP_Length(count)
                        )
                        var mse: Float = 0
                        vDSP_measqv(differenceBase, 1, &mse, vDSP_Length(count))
                        if best.map({ mse < $0.score }) ?? true {
                            best = ScrollStitchMatch(overlapRows: overlap, score: mse)
                        }
                    }
                }
            }
        }
        try Task.checkCancellation()
        guard let best, best.score <= maximumMeanSquaredError else { throw OpenSnapXError.noScrollOverlap }
        return best
    }

    private func grayscale(_ image: CGImage, width: Int, height: Int) throws -> [Float] {
        var bytes = [UInt8](repeating: 0, count: width * height)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.linearGray),
              let context = CGContext(
                data: &bytes,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
              ) else { throw OpenSnapXError.noScrollOverlap }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return vDSP.integerToFloatingPoint(bytes, floatingPointType: Float.self)
    }
}
