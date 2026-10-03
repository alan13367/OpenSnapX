import AppKit
import CoreGraphics
import CoreImage
import CoreText
import Foundation

protocol ImageRenderer: Sendable {
    func render(source: ImagePayload, session: CaptureSession, options: ExportOptions) throws -> ImagePayload
}

/// Class (not struct): `CIContext` is a reference type that is safe for
/// concurrent use but not `Sendable`. A struct holding it would copy the
/// reference on every pass and misrepresent value semantics.
final class CoreGraphicsImageRenderer: ImageRenderer, @unchecked Sendable {
    private let ciContext = CIContext(options: [.cacheIntermediates: false])

    func render(source: ImagePayload, session: CaptureSession, options: ExportOptions) throws -> ImagePayload {
        let sourceImage = try ImageCodec.resized(source.image, to: session.manifest.outputPixelSize)
        let cropAnnotation = session.annotations.last(where: { $0.kind == .crop })
        let sourceBounds = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
        let crop = cropAnnotation?.frame.cgRect.intersection(sourceBounds).integral ?? sourceBounds
        guard crop.width > 0, crop.height > 0 else {
            throw OpenSnapXError.captureFailed("The crop is empty.")
        }
        let cropped: CGImage
        if crop == sourceBounds {
            cropped = sourceImage
        } else {
            guard let result = sourceImage.cropping(to: CGRect(
                x: crop.minX,
                y: sourceBounds.height - crop.maxY,
                width: crop.width,
                height: crop.height
            )) else { throw OpenSnapXError.captureFailed("The crop is empty.") }
            cropped = result
        }

        let visibleAnnotations = options.flattenAnnotations
            ? session.annotations.filter { $0.kind != .crop }
            : []
        // Effects are sized from the capture's display scale and the non-destructive
        // resize, exactly like the editor preview.
        let effectStrength = AnnotationEffects.strength(
            displayScale: session.manifest.displayScale,
            imageScale: AnnotationEffects.resizeScale(
                sourcePixelSize: CGSize(
                    width: session.manifest.pixelWidth,
                    height: session.manifest.pixelHeight
                ),
                outputPixelSize: session.manifest.outputPixelSize
            )
        )
        let annotated = visibleAnnotations.isEmpty
            ? cropped
            : try drawAnnotations(
                on: cropped,
                fullImage: sourceImage,
                annotations: visibleAnnotations,
                cropOrigin: crop.origin,
                effectStrength: effectStrength
            )
        let final = session.manifest.backdrop.isEnabled
            ? try drawBackdrop(around: annotated, configuration: session.manifest.backdrop)
            : annotated
        return ImagePayload(image: final)
    }

    /// - Parameters:
    ///   - source: the cropped image that is drawn into and returned.
    ///   - fullImage: the uncropped (resized) image. Blur and pixelate filter this,
    ///     as the editor preview does, so pixels just outside a crop still feed
    ///     the blur at the crop boundary.
    private func drawAnnotations(
        on source: CGImage,
        fullImage: CGImage,
        annotations: [Annotation],
        cropOrigin: CGPoint,
        effectStrength: AnnotationEffects.Strength
    ) throws -> CGImage {
        let colorSpace = ImageCodec.bitmapColorSpace(for: source)
        guard let context = CGContext(
                data: nil,
                width: source.width,
                height: source.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { throw OpenSnapXError.captureFailed("Could not create the annotation renderer.") }

        let bounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        context.draw(source, in: bounds)

        for annotation in annotations where AnnotationEffects.supports(annotation.kind) {
            applyEffect(
                annotation,
                cropOrigin: cropOrigin,
                fullImage: fullImage,
                strength: effectStrength,
                croppedSize: CGSize(width: source.width, height: source.height),
                to: context
            )
        }

        for annotation in annotations where !AnnotationEffects.supports(annotation.kind) {
            drawVector(annotation, cropOrigin: cropOrigin, canvasHeight: bounds.height, in: context)
        }
        guard let result = context.makeImage() else { throw OpenSnapXError.captureFailed("Could not finish annotation rendering.") }
        return result
    }

    private func applyEffect(
        _ annotation: Annotation,
        cropOrigin: CGPoint,
        fullImage: CGImage,
        strength: AnnotationEffects.Strength,
        croppedSize: CGSize,
        to context: CGContext
    ) {
        // Everything below is in top-left pixel coordinates of the uncropped image.
        let croppedBounds = CGRect(origin: cropOrigin, size: croppedSize)
        let visible = annotation.frame.cgRect.standardized.intersection(croppedBounds)
        guard !visible.isNull, !visible.isEmpty,
              let effect = AnnotationEffects.render(
                  kind: annotation.kind,
                  from: fullImage,
                  region: visible,
                  strength: strength,
                  context: ciContext
              ) else { return }

        func destination(_ rect: CGRect) -> CGRect {
            CGRect(
                x: rect.minX - cropOrigin.x,
                y: croppedSize.height - (rect.maxY - cropOrigin.y),
                width: rect.width,
                height: rect.height
            )
        }
        context.saveGState()
        context.clip(to: destination(visible))
        context.draw(effect.image, in: destination(effect.rect))
        context.restoreGState()
    }

    private func drawVector(_ annotation: Annotation, cropOrigin: CGPoint, canvasHeight: CGFloat, in context: CGContext) {
        if annotation.kind == .text {
            drawRichText(annotation, cropOrigin: cropOrigin, canvasHeight: canvasHeight, context: context)
            return
        }
        // AnnotationPainter works in canvas space (top-left origin); map it onto
        // this bottom-left bitmap, shifted by the crop.
        context.saveGState()
        context.translateBy(x: -cropOrigin.x, y: canvasHeight + cropOrigin.y)
        context.scaleBy(x: 1, y: -1)
        AnnotationPainter.draw(annotation, in: context)
        context.restoreGState()
    }

    private func drawRichText(_ annotation: Annotation, cropOrigin: CGPoint, canvasHeight: CGFloat, context: CGContext) {
        let topLeftFrame = annotation.frame.cgRect.offsetBy(dx: -cropOrigin.x, dy: -cropOrigin.y)
        let frame = CGRect(
            x: topLeftFrame.minX,
            y: canvasHeight - topLeftFrame.maxY,
            width: topLeftFrame.width,
            height: topLeftFrame.height
        )
        if annotation.style.textEffect == .pill {
            context.saveGState()
            context.translateBy(x: -cropOrigin.x, y: canvasHeight + cropOrigin.y)
            context.scaleBy(x: 1, y: -1)
            AnnotationPainter.drawPill(for: annotation, in: context)
            context.restoreGState()
        }
        let fallback = RichTextStyle(
            fontFamily: "SF Pro",
            fontSize: annotation.style.fontSize,
            foregroundColor: annotation.style.strokeColor
        )
        let document = annotation.richText ?? RichTextDocument(
            string: annotation.text ?? "",
            runs: []
        )
        guard !document.string.isEmpty, frame.width > 0, frame.height > 0 else { return }

        let attributed = NSMutableAttributedString(
            string: document.string,
            attributes: coreTextAttributes(for: fallback)
        )
        for run in document.runs {
            let location = min(max(0, run.location), attributed.length)
            let length = min(max(0, run.length), attributed.length - location)
            guard length > 0 else { continue }
            attributed.setAttributes(
                coreTextAttributes(for: run.style),
                range: NSRange(location: location, length: length)
            )
        }

        let textFrame = frame.insetBy(dx: 2, dy: 2)
        guard textFrame.width > 0, textFrame.height > 0 else { return }
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let path = CGPath(rect: textFrame, transform: nil)
        let coreTextFrame = CTFramesetterCreateFrame(
            framesetter,
            CFRange(location: 0, length: attributed.length),
            path,
            nil
        )

        context.saveGState()
        if annotation.style.textEffect == .shadow {
            // Outset the clip so the shadow is not cut off at the frame edge.
            let em = CGFloat(AnnotationPainter.primaryFontSize(of: annotation))
            context.clip(to: frame.insetBy(dx: -em, dy: -em))
            AnnotationPainter.applyTextShadow(for: annotation, in: context)
        } else if annotation.style.textEffect == .outline {
            let em = CGFloat(AnnotationPainter.primaryFontSize(of: annotation))
            context.clip(to: frame.insetBy(dx: -em * 0.2, dy: -em * 0.2))
        } else {
            context.clip(to: frame)
        }
        context.textMatrix = .identity
        drawTextDecorations(in: coreTextFrame, context: context, drawBackgrounds: true)
        if annotation.style.textEffect == .outline {
            CTFrameDraw(outlineFrame(for: attributed, annotation: annotation, path: path), context)
        }
        CTFrameDraw(coreTextFrame, context)
        drawTextDecorations(in: coreTextFrame, context: context, drawBackgrounds: false)
        context.restoreGState()
    }

    /// Same layout as the fill pass, stroke only, in the contrasting outline color.
    private func outlineFrame(for attributed: NSAttributedString, annotation: Annotation, path: CGPath) -> CTFrame {
        let outline = NSMutableAttributedString(attributedString: attributed)
        let range = NSRange(location: 0, length: outline.length)
        outline.removeAttribute(.underlineStyle, range: range)
        outline.addAttributes([
            NSAttributedString.Key(kCTStrokeColorAttributeName as String): AnnotationPainter.outlineColor(for: annotation).cgColor,
            NSAttributedString.Key(kCTStrokeWidthAttributeName as String): AnnotationPainter.outlineStrokePercent
        ], range: range)
        let framesetter = CTFramesetterCreateWithAttributedString(outline)
        return CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: outline.length), path, nil)
    }

    private func coreTextAttributes(for style: RichTextStyle) -> [NSAttributedString.Key: Any] {
        // Same resolution as the editor preview (see RichTextFontResolver).
        let font = RichTextFontResolver.ctFont(for: style)

        var alignment: CTTextAlignment
        switch style.alignment {
        case .left: alignment = .left
        case .center: alignment = .center
        case .right: alignment = .right
        case .justified: alignment = .justified
        }
        let paragraph = withUnsafePointer(to: &alignment) { pointer in
            var setting = CTParagraphStyleSetting(
                spec: .alignment,
                valueSize: MemoryLayout<CTTextAlignment>.size,
                value: pointer
            )
            return CTParagraphStyleCreate(&setting, 1)
        }
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: style.foregroundColor.cgColor,
            .paragraphStyle: paragraph,
            .underlineStyle: style.isUnderlined ? NSUnderlineStyle.single.rawValue : 0,
            Self.strikeMarkerKey: style.isStruckThrough
        ]
        if let background = style.backgroundColor {
            attributes[Self.backgroundMarkerKey] = background.cgColor
        }
        return attributes
    }

    private func drawTextDecorations(in frame: CTFrame, context: CGContext, drawBackgrounds: Bool) {
        let lines = CTFrameGetLines(frame) as? [CTLine] ?? []
        guard !lines.isEmpty else { return }
        var origins = Array(repeating: CGPoint.zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)

        for (lineIndex, line) in lines.enumerated() {
            for runValue in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
                let attributes = CTRunGetAttributes(runValue) as NSDictionary
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                var leading: CGFloat = 0
                let width = CGFloat(CTRunGetTypographicBounds(
                    runValue,
                    CFRange(location: 0, length: 0),
                    &ascent,
                    &descent,
                    &leading
                ))
                guard width > 0 else { continue }
                let range = CTRunGetStringRange(runValue)
                let xOffset = CTLineGetOffsetForStringIndex(line, range.location, nil)
                let origin = origins[lineIndex]

                if drawBackgrounds,
                   let colorValue = attributes[Self.backgroundMarkerKey.rawValue] {
                    let color = colorValue as! CGColor
                    context.setFillColor(color)
                    context.fill(CGRect(
                        x: origin.x + xOffset,
                        y: origin.y - descent,
                        width: width,
                        height: ascent + descent + leading
                    ))
                } else if !drawBackgrounds,
                          (attributes[Self.strikeMarkerKey.rawValue] as? Bool) == true {
                    let color: CGColor
                    if let colorValue = attributes[kCTForegroundColorAttributeName] {
                        color = colorValue as! CGColor
                    } else {
                        color = CGColor(gray: 0, alpha: 1)
                    }
                    context.setStrokeColor(color)
                    context.setLineWidth(max(1, ascent / 14))
                    let y = origin.y + ascent * 0.32
                    context.move(to: CGPoint(x: origin.x + xOffset, y: y))
                    context.addLine(to: CGPoint(x: origin.x + xOffset + width, y: y))
                    context.strokePath()
                }
            }
        }
    }

    private static let backgroundMarkerKey = NSAttributedString.Key("OpenSnapXRichTextBackground")
    private static let strikeMarkerKey = NSAttributedString.Key("OpenSnapXRichTextStrikethrough")

    private func drawBackdrop(around image: CGImage, configuration: BackdropConfiguration) throws -> CGImage {
        let padding = max(0, configuration.padding)
        let naturalSize = CGSize(width: Double(image.width) + padding * 2, height: Double(image.height) + padding * 2)
        var outputSize = naturalSize
        switch configuration.aspect {
        case .automatic: break
        case .square:
            let side = max(naturalSize.width, naturalSize.height)
            outputSize = CGSize(width: side, height: side)
        case .fourByThree:
            outputSize = fittedCanvas(content: naturalSize, aspect: 4.0 / 3.0)
        case .sixteenByNine:
            outputSize = fittedCanvas(content: naturalSize, aspect: 16.0 / 9.0)
        }
        let colorSpace = ImageCodec.bitmapColorSpace(for: image)
        guard let context = CGContext(
                data: nil,
                width: Int(ceil(outputSize.width)),
                height: Int(ceil(outputSize.height)),
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { throw OpenSnapXError.captureFailed("Could not create the backdrop renderer.") }
        let canvas = CGRect(origin: .zero, size: outputSize)
        if configuration.useGradient,
           let gradient = CGGradient(colorsSpace: colorSpace, colors: [configuration.startColor.cgColor, configuration.endColor.cgColor] as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 0), end: CGPoint(x: canvas.maxX, y: canvas.maxY), options: [])
        } else {
            context.setFillColor(configuration.startColor.cgColor)
            context.fill(canvas)
        }
        let imageRect = CGRect(
            x: (outputSize.width - Double(image.width)) / 2,
            y: (outputSize.height - Double(image.height)) / 2,
            width: Double(image.width),
            height: Double(image.height)
        )
        let path = CGPath(roundedRect: imageRect, cornerWidth: configuration.cornerRadius, cornerHeight: configuration.cornerRadius, transform: nil)
        if configuration.shadowRadius > 0 {
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -6), blur: configuration.shadowRadius, color: NSColor.black.withAlphaComponent(0.32).cgColor)
            context.setFillColor(NSColor.black.cgColor)
            context.addPath(path)
            context.fillPath()
            context.restoreGState()
        }
        context.saveGState()
        context.addPath(path)
        context.clip()
        context.draw(image, in: imageRect)
        context.restoreGState()
        guard let result = context.makeImage() else { throw OpenSnapXError.captureFailed("Could not finish the backdrop.") }
        return result
    }

    private func fittedCanvas(content: CGSize, aspect: Double) -> CGSize {
        if content.width / content.height > aspect {
            return CGSize(width: content.width, height: content.width / aspect)
        }
        return CGSize(width: content.height * aspect, height: content.height)
    }
}
