import CoreGraphics
import Foundation

/// One display's pixels, captured at native resolution.
struct FrozenDisplayFrame: @unchecked Sendable {
    let displayID: UInt32
    /// The display's frame in AppKit global screen coordinates (points, bottom-left origin).
    let frame: CGRect
    /// Pixels per point of `image` (ScreenCaptureKit's `pointPixelScale`, else the screen's backing scale).
    let scale: CGFloat
    let image: CGImage

    var descriptor: DisplayGeometry.ScreenDescriptor {
        DisplayGeometry.ScreenDescriptor(displayID: displayID, frame: frame, scale: scale)
    }
}

/// A still of the desktop taken *before* the selection overlay appears, so menus,
/// tooltips and hover states survive while the user picks an area. Captures are
/// cropped from it with `crop(_:mode:)`.
///
/// Frames are large (a 5K display is ~59 MB). Hold a snapshot only for the
/// duration of a selection and drop it as soon as the crop is done.
struct DesktopSnapshot: @unchecked Sendable {
    let frames: [FrozenDisplayFrame]
    let includesCursor: Bool
    let capturedAt: Date

    init(frames: [FrozenDisplayFrame], includesCursor: Bool, capturedAt: Date = Date()) {
        self.frames = frames
        self.includesCursor = includesCursor
        self.capturedAt = capturedAt
    }

    func frame(forDisplayID displayID: UInt32) -> FrozenDisplayFrame? {
        frames.first { $0.displayID == displayID }
    }

    /// Crops `screenRect` (AppKit global screen coordinates) out of the snapshot.
    ///
    /// A selection on one display is a pixel-exact copy of the captured pixels
    /// (native colour profile, no resampling) in its own buffer, so the result
    /// never keeps the rest of the frozen display alive. A selection spanning displays
    /// is composited at the highest scale among them into a common wide-gamut space.
    func crop(_ screenRect: CGRect, mode: CaptureMode) throws -> CaptureResult {
        guard let layout = DisplayGeometry.regionLayout(
            for: screenRect,
            screens: frames.map(\.descriptor)
        ) else {
            throw OpenSnapXError.captureFailed("The selected area does not intersect a display.")
        }

        var displayImages: [UInt32: CGImage] = [:]
        for slice in layout.slices {
            if let frame = frame(forDisplayID: slice.displayID) {
                displayImages[slice.displayID] = frame.image
            }
        }

        if layout.slices.count == 1,
           let slice = layout.slices.first,
           let displayImage = displayImages[slice.displayID] {
            let imageBounds = CGRect(x: 0, y: 0, width: displayImage.width, height: displayImage.height)
            let cropRect = slice.sourcePixelRect.standardized.integral.intersection(imageBounds)
            // Detached so the capture does not keep the whole frozen display alive.
            if cropRect.size == layout.pixelSize,
               let cropped = ImageCodec.detachedCrop(of: displayImage, to: cropRect) {
                return CaptureResult(
                    image: cropped,
                    mode: mode,
                    displayScale: Double(layout.scale),
                    sourceRect: CanvasRect(CGRect(origin: .zero, size: layout.pixelSize))
                )
            }
        }

        let width = max(1, Int(layout.pixelSize.width))
        let height = max(1, Int(layout.pixelSize.height))
        // Displays carry different profiles; composite into a common wide-gamut space.
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw OpenSnapXError.captureFailed("Could not create the multi-display capture canvas.")
        }

        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        var drewSlice = false
        for slice in layout.slices {
            guard let displayImage = displayImages[slice.displayID] else { continue }
            let imageBounds = CGRect(
                x: 0,
                y: 0,
                width: displayImage.width,
                height: displayImage.height
            )
            let cropRect = slice.sourcePixelRect.standardized.integral.intersection(imageBounds)
            guard cropRect.width > 0,
                  cropRect.height > 0,
                  let cropped = displayImage.cropping(to: cropRect) else { continue }
            context.draw(cropped, in: slice.destinationPixelRect)
            drewSlice = true
        }
        guard drewSlice, let image = context.makeImage() else {
            throw OpenSnapXError.captureFailed("Could not finish the multi-display capture.")
        }
        return CaptureResult(
            image: image,
            mode: mode,
            displayScale: Double(layout.scale),
            sourceRect: CanvasRect(CGRect(origin: .zero, size: layout.pixelSize))
        )
    }
}
