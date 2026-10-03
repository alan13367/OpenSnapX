import CoreGraphics
import CoreText
import Foundation

/// Arrowhead geometry shared by drawing and hit testing.
enum ArrowGeometry {
    struct Head: Equatable {
        /// Tip, left wing, inner notch, right wing.
        var polygon: [CGPoint]
        /// Where the shaft should stop so it never pokes through the tip.
        var shaftEnd: CGPoint
    }

    /// Natural head length for a stroke width, before shortening for short arrows.
    static func headLength(lineWidth: CGFloat) -> CGFloat {
        max(10, lineWidth * 3 + 6)
    }

    /// A filled, swept-back head at `tip`, pointing away from `tail`.
    /// - Parameter sharesShaft: true when the other end also has a head, so
    ///   each head may use less of the shaft.
    static func head(tip: CGPoint, tail: CGPoint, lineWidth: CGFloat, sharesShaft: Bool = false) -> Head? {
        let dx = tip.x - tail.x
        let dy = tip.y - tail.y
        let length = hypot(dx, dy)
        guard length > 0.5 else { return nil }
        let direction = CGPoint(x: dx / length, y: dy / length)
        let normal = CGPoint(x: -direction.y, y: direction.x)
        let headLength = min(Self.headLength(lineWidth: lineWidth), length * (sharesShaft ? 0.45 : 0.7))
        let halfWidth = max(headLength * 0.5, lineWidth)
        let base = CGPoint(x: tip.x - direction.x * headLength, y: tip.y - direction.y * headLength)
        let notch = CGPoint(x: tip.x - direction.x * headLength * 0.78, y: tip.y - direction.y * headLength * 0.78)
        return Head(
            polygon: [
                tip,
                CGPoint(x: base.x + normal.x * halfWidth, y: base.y + normal.y * halfWidth),
                notch,
                CGPoint(x: base.x - normal.x * halfWidth, y: base.y - normal.y * halfWidth)
            ],
            shaftEnd: notch
        )
    }
}

/// Draws vector annotations into a Core Graphics context whose user space is
/// the annotation canvas (top-left origin, y down, one unit per canvas pixel).
///
/// The editor preview (a flipped `NSView`) and the exporter (a bitmap context
/// flipped to match) both call this, so shapes, arrows, dashes and counters
/// cannot drift between what you see and what you export. Rich text glyphs
/// are laid out by each renderer; this type supplies their decorations.
enum AnnotationPainter {
    static let highlighterOpacity = 0.38

    static func draw(_ annotation: Annotation, in context: CGContext) {
        let style = annotation.style
        let frame = annotation.frame.cgRect
        let lineWidth = CGFloat(max(0.5, style.lineWidth))
        context.saveGState()
        defer { context.restoreGState() }
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setStrokeColor(style.strokeColor.cgColor)
        context.setAlpha(CGFloat(min(max(style.opacity, 0), 1)))

        switch annotation.kind {
        case .arrow, .line:
            let start = annotation.points.first?.cgPoint ?? frame.origin
            let end = annotation.points.last?.cgPoint ?? CGPoint(x: frame.maxX, y: frame.maxY)
            drawLine(
                from: start,
                to: end,
                style: style,
                headAtEnd: annotation.kind == .arrow && style.arrowHead != .none,
                headAtStart: annotation.kind == .arrow && style.arrowHead == .both,
                in: context
            )
        case .rectangle:
            let path = shapePath(for: annotation)
            if let fill = style.fillColor {
                context.setFillColor(fill.cgColor)
                context.addPath(path)
                context.fillPath()
            }
            applyPattern(style.strokePattern, lineWidth: lineWidth, to: context)
            context.addPath(path)
            context.strokePath()
        case .ellipse:
            if let fill = style.fillColor {
                context.setFillColor(fill.cgColor)
                context.fillEllipse(in: frame)
            }
            applyPattern(style.strokePattern, lineWidth: lineWidth, to: context)
            context.strokeEllipse(in: frame)
        case .pen, .highlighter:
            guard let first = annotation.points.first else { break }
            if annotation.kind == .highlighter {
                context.setAlpha(CGFloat(min(style.opacity, highlighterOpacity)))
            }
            applyPattern(style.strokePattern, lineWidth: lineWidth, to: context)
            context.move(to: first.cgPoint)
            if annotation.points.count == 1 {
                context.addLine(to: first.cgPoint)
            }
            for point in annotation.points.dropFirst() { context.addLine(to: point.cgPoint) }
            context.strokePath()
        case .redact:
            context.setFillColor((style.fillColor ?? .black).cgColor)
            context.fill(frame)
        case .counter:
            drawCounter(annotation, in: context)
        case .text, .blur, .pixelate, .crop:
            break
        }
    }

    /// Rectangle outline, with corners rounded in proportion to the stroke.
    static func shapePath(for annotation: Annotation) -> CGPath {
        let frame = annotation.frame.cgRect.standardized
        guard annotation.kind == .rectangle, annotation.style.roundedCorners else {
            return CGPath(rect: frame, transform: nil)
        }
        let radius = cornerRadius(for: frame, lineWidth: annotation.style.lineWidth)
        return CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    static func cornerRadius(for frame: CGRect, lineWidth: Double) -> CGFloat {
        min(min(frame.width, frame.height) / 2, max(CGFloat(lineWidth) * 2.5, 10))
    }

    /// Dash lengths for a pattern; empty for solid. Round caps extend every
    /// dash by the line width, so dots are zero-length dashes.
    static func dashLengths(for pattern: StrokePattern, lineWidth: CGFloat) -> [CGFloat] {
        let width = max(1, lineWidth)
        switch pattern {
        case .solid: return []
        case .dashed: return [width * 2, width * 3]
        case .dotted: return [0, width * 2]
        }
    }

    private static func applyPattern(_ pattern: StrokePattern, lineWidth: CGFloat, to context: CGContext) {
        let lengths = dashLengths(for: pattern, lineWidth: lineWidth)
        guard !lengths.isEmpty else { return }
        context.setLineDash(phase: 0, lengths: lengths)
    }

    private static func drawLine(
        from start: CGPoint,
        to end: CGPoint,
        style: AnnotationStyle,
        headAtEnd: Bool,
        headAtStart: Bool,
        in context: CGContext
    ) {
        let lineWidth = CGFloat(max(0.5, style.lineWidth))
        let endHead = headAtEnd
            ? ArrowGeometry.head(tip: end, tail: start, lineWidth: lineWidth, sharesShaft: headAtStart)
            : nil
        let startHead = headAtStart
            ? ArrowGeometry.head(tip: start, tail: end, lineWidth: lineWidth, sharesShaft: true)
            : nil

        context.saveGState()
        applyPattern(style.strokePattern, lineWidth: lineWidth, to: context)
        context.move(to: startHead?.shaftEnd ?? start)
        context.addLine(to: endHead?.shaftEnd ?? end)
        context.strokePath()
        context.restoreGState()

        context.setFillColor(style.strokeColor.cgColor)
        context.setLineWidth(min(lineWidth * 0.5, 3))
        for head in [endHead, startHead].compactMap({ $0 }) {
            context.addLines(between: head.polygon)
            context.closePath()
            context.drawPath(using: .fillStroke)
        }
    }

    private static func drawCounter(_ annotation: Annotation, in context: CGContext) {
        let frame = annotation.frame.cgRect
        let color = annotation.style.strokeColor
        context.setFillColor(color.cgColor)
        context.fillEllipse(in: frame)

        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, CGFloat(max(1, annotation.style.fontSize)), nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, CGFloat(annotation.style.fontSize), nil)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color.contrastingColor.cgColor
        ]
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: String(annotation.counter ?? 1), attributes: attributes)
        )
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        // y-down user space: flip glyphs upright and put the baseline so the
        // ascent+descent box is centered in the circle.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(
            x: frame.midX - width / 2,
            y: frame.midY + (ascent - descent) / 2
        )
        CTLineDraw(line, context)
    }

    // MARK: Text decorations

    /// The color a text annotation is mostly drawn in: its first run, else the stroke color.
    static func primaryTextColor(of annotation: Annotation) -> RGBAColor {
        annotation.richText?.runs.first?.style.foregroundColor ?? annotation.style.strokeColor
    }

    static func primaryFontSize(of annotation: Annotation) -> Double {
        let sizes = annotation.richText?.runs.map(\.style.fontSize) ?? []
        return sizes.max() ?? annotation.style.fontSize
    }

    /// Rounded box drawn behind a `.pill` text annotation, in canvas space.
    static func pillRect(for annotation: Annotation) -> CGRect {
        let em = CGFloat(primaryFontSize(of: annotation))
        return annotation.frame.cgRect.insetBy(dx: -em * 0.3, dy: -em * 0.12)
    }

    static func pillColor(for annotation: Annotation) -> RGBAColor {
        primaryTextColor(of: annotation).prefersDarkForeground
            ? RGBAColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 0.82)
            : RGBAColor(red: 1, green: 1, blue: 1, alpha: 0.94)
    }

    static func outlineColor(for annotation: Annotation) -> RGBAColor {
        primaryTextColor(of: annotation).contrastingColor
    }

    /// `NSAttributedString.Key.strokeWidth` value (percent of the font size)
    /// for the outline pass. The stroke is centered on the glyph edge, so half
    /// of it shows outside the fill drawn on top.
    static let outlineStrokePercent: CGFloat = 18

    static func drawPill(for annotation: Annotation, in context: CGContext) {
        guard annotation.kind == .text, annotation.style.textEffect == .pill else { return }
        let rect = pillRect(for: annotation)
        let radius = min(rect.height / 2, CGFloat(primaryFontSize(of: annotation)) * 0.45)
        context.saveGState()
        context.setFillColor(pillColor(for: annotation).cgColor)
        context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.fillPath()
        context.restoreGState()
    }

    /// Configures a drop shadow for `.shadow` text. Shadows are specified in
    /// device space, so they are scaled by the context's current transform to
    /// look the same in the zoomed editor and in the exported pixels.
    static func applyTextShadow(for annotation: Annotation, in context: CGContext) {
        guard annotation.kind == .text, annotation.style.textEffect == .shadow else { return }
        let transform = context.ctm
        let deviceScale = sqrt(abs(transform.a * transform.d - transform.b * transform.c))
        let em = CGFloat(primaryFontSize(of: annotation)) * max(deviceScale, 0.01)
        context.setShadow(
            offset: CGSize(width: 0, height: -max(1, em * 0.06)),
            blur: max(2, em * 0.22),
            color: CGColor(gray: 0, alpha: 0.6)
        )
    }
}
