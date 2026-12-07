import CoreGraphics
import CoreImage

/// Blur and pixelate, shared by the editor preview and the exporter so the two
/// cannot drift apart.
///
/// Both always filter the *whole* image and then take the annotated region from
/// the result. Blur therefore samples real neighbouring pixels at the edges of
/// the box (rather than clamping the box edge), and the pixelate grid is
/// anchored to the image's top-left corner no matter which region is rendered.
enum AnnotationEffects {
    /// Shared by the exporter and every editor, and created by the first effect
    /// that is actually rendered: a `CIContext` boots Metal and its shader
    /// archives, which costs several megabytes the app never gets back.
    /// `CIContext` supports concurrent rendering; filter graphs are per request.
    static let sharedContext = CIContext(options: [.cacheIntermediates: false])

    /// Effect strength expressed in points. The values are the ones that were
    /// tuned on 1x displays; they are multiplied by the capture's display scale
    /// so a Retina capture hides text just as well as a 1x one.
    static let blurRadiusPoints = 12.0
    static let pixelateBlockPoints = 14.0

    struct Strength: Equatable, Sendable {
        /// Gaussian blur radius, in pixels of the image being filtered.
        var blurRadius: Double
        /// Pixelate block edge, in pixels of the image being filtered.
        var pixelateBlockSize: Double
    }

    /// - Parameters:
    ///   - displayScale: physical pixels per point of the original capture.
    ///   - imageScale: pixels of the image being filtered per pixel of the
    ///     original capture. `1` for the untouched source (what the editor
    ///     previews, then scales on screen); `outputWidth / pixelWidth` for the
    ///     resized image the exporter filters. Using the same ratio in both keeps
    ///     the look identical under the editor's non-destructive resize.
    static func strength(displayScale: Double, imageScale: Double = 1) -> Strength {
        let display = displayScale.isFinite ? max(1, displayScale) : 1
        let image = imageScale.isFinite && imageScale > 0 ? imageScale : 1
        let factor = display * image
        return Strength(
            blurRadius: max(1, blurRadiusPoints * factor),
            pixelateBlockSize: max(1, pixelateBlockPoints * factor)
        )
    }

    /// Ratio of the output size to the captured size (geometric mean of both
    /// axes, like `ImageResizeGeometry` uses for stroke widths).
    static func resizeScale(sourcePixelSize: CGSize, outputPixelSize: CGSize) -> Double {
        guard sourcePixelSize.width > 0, sourcePixelSize.height > 0,
              outputPixelSize.width > 0, outputPixelSize.height > 0 else { return 1 }
        let x = Double(outputPixelSize.width / sourcePixelSize.width)
        let y = Double(outputPixelSize.height / sourcePixelSize.height)
        return (x * y).squareRoot()
    }

    static func supports(_ kind: AnnotationKind) -> Bool {
        kind == .blur || kind == .pixelate
    }

    /// The filtered image, with the same extent as `image`.
    static func filtered(_ image: CIImage, kind: AnnotationKind, strength: Strength) -> CIImage? {
        let extent = image.extent
        switch kind {
        case .blur:
            return image.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: strength.blurRadius])
                .cropped(to: extent)
        case .pixelate:
            // CIPixellate starts a cell on `inputCenter`, so putting it on the
            // image's top-left corner makes the grid start there too.
            let center = CIVector(x: extent.minX, y: extent.maxY)
            // Clamp first: cells at the image border would otherwise average in
            // transparent pixels and come out see-through.
            return image.clampedToExtent()
                .applyingFilter("CIPixellate", parameters: [
                    kCIInputScaleKey: strength.pixelateBlockSize,
                    kCIInputCenterKey: center
                ])
                .cropped(to: extent)
        default:
            return nil
        }
    }

    /// Renders `region` (top-left origin pixel coordinates in `source`) of the
    /// filtered whole image. The region is expanded to whole pixels and clipped
    /// to the image; the returned rect says what was actually rendered.
    static func render(
        kind: AnnotationKind,
        from source: CGImage,
        region: CGRect,
        strength: Strength,
        context: CIContext
    ) -> (image: CGImage, rect: CGRect)? {
        let bounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        let pixels = region.standardized.integral.intersection(bounds)
        guard !pixels.isNull, !pixels.isEmpty,
              let effect = filtered(CIImage(cgImage: source), kind: kind, strength: strength) else { return nil }
        // Core Image sizes the input it reads from the rect it is asked to render.
        // CIPixellate samples each cell at its centre, which can lie outside a
        // region that cuts through a cell, so render a margin of one block and crop
        // it away again: the result then matches the same pixels of a whole-image render.
        let margin = kind == .pixelate ? ceil(strength.pixelateBlockSize) : 0
        let padded = pixels.insetBy(dx: -margin, dy: -margin).intersection(bounds)
        let ciRect = CGRect(
            x: padded.minX,
            y: bounds.height - padded.maxY,
            width: padded.width,
            height: padded.height
        )
        guard let rendered = context.createCGImage(
            effect,
            from: ciRect,
            format: .RGBA8,
            colorSpace: ImageCodec.bitmapColorSpace(for: source)
        ) else { return nil }
        let inset = CGRect(
            x: pixels.minX - padded.minX,
            y: pixels.minY - padded.minY,
            width: pixels.width,
            height: pixels.height
        )
        guard let image = inset.size == padded.size ? rendered : rendered.cropping(to: inset) else { return nil }
        return (image, pixels)
    }
}
