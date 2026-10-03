import Foundation

/// Fill choices for closed shapes. Stored as `AnnotationStyle.fillColor`
/// (the stroke color at an alpha), so the fill follows color changes.
enum ShapeFill: String, CaseIterable, Sendable {
    case none
    case translucent
    case solid

    static let translucentAlpha = 0.28

    init(fillColor: RGBAColor?) {
        guard let fillColor else { self = .none; return }
        self = fillColor.alpha > 0.6 ? .solid : .translucent
    }

    func fillColor(for color: RGBAColor) -> RGBAColor? {
        switch self {
        case .none: nil
        case .translucent: color.withAlpha(Self.translucentAlpha)
        case .solid: color.withAlpha(1)
        }
    }
}

/// What the next annotation drawn with a tool looks like. Sizes are in
/// points so a remembered style looks the same on 1x and Retina captures;
/// `EditorToolStyles.annotationStyle(for:scale:)` converts to canvas pixels.
struct EditorToolStyle: Codable, Hashable, Sendable {
    var color: RGBAColor
    var lineWidth: Double
    var strokePattern: StrokePattern = .solid
    var arrowHead: ArrowHeadStyle = .end
    var fill: String = ShapeFill.none.rawValue
    var roundedCorners = false
    /// Counter number size.
    var fontSize: Double = 16

    var shapeFill: ShapeFill {
        get { ShapeFill(rawValue: fill) ?? .none }
        set { fill = newValue.rawValue }
    }
}

/// Remembered per-tool styles plus the text style and recent fonts.
struct EditorToolStyles: Codable, Hashable, Sendable {
    static let lineWidthRange: ClosedRange<Double> = 1...40
    static let counterSizeRange: ClosedRange<Double> = 8...96
    static let fontSizeRange: ClosedRange<Double> = 6...288
    /// Width presets offered next to the slider, in points.
    static let lineWidthPresets: [Double] = [2, 4, 8]
    static let maximumRecentFonts = 5
    static let systemFontFamily = "System"

    /// Tools that share one color: picking a color for any of them picks it
    /// for all, which is what people expect when switching between an arrow
    /// and a box. The highlighter and redaction keep their own colors.
    static let sharedColorTools: Set<EditorTool> = [.arrow, .line, .rectangle, .ellipse, .pen, .text, .counter]

    var tools: [String: EditorToolStyle] = [:]
    /// Default text style, sizes in points.
    var text = Self.defaultTextStyle
    var textEffect: TextEffect = .none
    var recentFontFamilies: [String] = []

    static let defaultTextStyle = RichTextStyle(
        fontFamily: systemFontFamily,
        fontSize: 20,
        isBold: true,
        foregroundColor: .red
    )

    static func defaultStyle(for tool: EditorTool) -> EditorToolStyle {
        switch tool {
        case .highlighter:
            EditorToolStyle(color: RGBAColor(red: 1, green: 0.82, blue: 0.1, alpha: 1), lineWidth: 18)
        case .redact:
            EditorToolStyle(color: .black, lineWidth: 4)
        default:
            EditorToolStyle(color: .red, lineWidth: 4)
        }
    }

    func style(for tool: EditorTool) -> EditorToolStyle {
        tools[tool.rawValue] ?? Self.defaultStyle(for: tool)
    }

    mutating func setStyle(_ style: EditorToolStyle, for tool: EditorTool) {
        tools[tool.rawValue] = style
    }

    mutating func update(_ tool: EditorTool, _ change: (inout EditorToolStyle) -> Void) {
        var style = style(for: tool)
        change(&style)
        setStyle(style, for: tool)
    }

    /// The color a tool draws with (text uses its text color).
    func color(for tool: EditorTool) -> RGBAColor {
        tool == .text ? text.foregroundColor : style(for: tool).color
    }

    mutating func setColor(_ color: RGBAColor, for tool: EditorTool) {
        let opaque = color.withAlpha(1)
        let targets = Self.sharedColorTools.contains(tool) ? Self.sharedColorTools : [tool]
        for target in targets {
            if target == .text {
                text.foregroundColor = opaque
            } else {
                update(target) { $0.color = opaque }
            }
        }
    }

    mutating func noteRecentFont(_ family: String) {
        recentFontFamilies.removeAll { $0.caseInsensitiveCompare(family) == .orderedSame }
        recentFontFamilies.insert(family, at: 0)
        if recentFontFamilies.count > Self.maximumRecentFonts {
            recentFontFamilies.removeLast(recentFontFamilies.count - Self.maximumRecentFonts)
        }
    }

    // MARK: Canvas conversion

    /// Style for a new annotation, sizes converted to canvas pixels.
    /// - Parameter scale: canvas pixels per point (`displayScale × resize ratio`).
    func annotationStyle(for tool: EditorTool, scale: Double) -> AnnotationStyle {
        let toolStyle = style(for: tool)
        var style = AnnotationStyle()
        style.strokeColor = color(for: tool)
        style.lineWidth = toolStyle.lineWidth * scale
        style.strokePattern = toolStyle.strokePattern
        style.arrowHead = toolStyle.arrowHead
        style.roundedCorners = toolStyle.roundedCorners
        style.opacity = 1
        switch tool {
        case .rectangle, .ellipse:
            style.fillColor = toolStyle.shapeFill.fillColor(for: toolStyle.color)
        case .redact:
            style.fillColor = toolStyle.color
        case .counter:
            style.fontSize = toolStyle.fontSize * scale
        case .text:
            style.fontSize = text.fontSize * scale
            style.textEffect = textEffect
        default:
            break
        }
        return style
    }

    /// Default rich-text style in canvas pixels.
    func textStyle(scale: Double) -> RichTextStyle {
        var style = text
        style.fontSize = text.fontSize * scale
        return style
    }

    /// Remembers how an annotation the user just restyled looks, so the next
    /// one drawn with the same tool matches it.
    mutating func remember(_ annotation: Annotation, scale: Double) {
        guard let tool = EditorTool(rawValue: annotation.kind.rawValue) else { return }
        let factor = scale > 0 ? scale : 1
        switch annotation.kind {
        case .text:
            if let first = annotation.richText?.runs.first?.style {
                var remembered = first
                remembered.fontSize = Self.clampedFontSize(first.fontSize / factor)
                text = remembered
            }
            textEffect = annotation.style.textEffect
            setColor(AnnotationPainter.primaryTextColor(of: annotation), for: .text)
        case .redact:
            update(.redact) { $0.color = annotation.style.fillColor ?? .black }
        case .blur, .pixelate, .crop:
            break
        default:
            update(tool) { style in
                style.lineWidth = Self.clampedLineWidth(annotation.style.lineWidth / factor)
                style.strokePattern = annotation.style.strokePattern
                style.arrowHead = annotation.style.arrowHead
                style.roundedCorners = annotation.style.roundedCorners
                style.shapeFill = ShapeFill(fillColor: annotation.style.fillColor)
                if annotation.kind == .counter {
                    style.fontSize = Self.clampedCounterSize(annotation.style.fontSize / factor)
                }
            }
            setColor(annotation.style.strokeColor, for: tool)
        }
    }

    static func clampedLineWidth(_ value: Double) -> Double {
        min(max(value.rounded(), lineWidthRange.lowerBound), lineWidthRange.upperBound)
    }

    static func clampedCounterSize(_ value: Double) -> Double {
        min(max(value.rounded(), counterSizeRange.lowerBound), counterSizeRange.upperBound)
    }

    static func clampedFontSize(_ value: Double) -> Double {
        min(max((value * 2).rounded() / 2, fontSizeRange.lowerBound), fontSizeRange.upperBound)
    }

    /// Next width in `direction` (±1) along an even, size-aware ladder, so
    /// `[` / `]` step 1 pt at thin widths and faster at thick ones.
    static func steppedLineWidth(_ value: Double, direction: Int) -> Double {
        let ladder: [Double] = [1, 2, 3, 4, 5, 6, 8, 10, 12, 14, 16, 18, 20, 24, 28, 32, 36, 40]
        return stepped(value, direction: direction, ladder: ladder, range: lineWidthRange)
    }

    static func steppedFontSize(_ value: Double, direction: Int) -> Double {
        let ladder: [Double] = [8, 9, 10, 11, 12, 13, 14, 16, 18, 20, 22, 24, 28, 32, 36, 42, 48, 56, 64, 72, 96, 128, 160, 200, 288]
        return stepped(value, direction: direction, ladder: ladder, range: fontSizeRange)
    }

    private static func stepped(_ value: Double, direction: Int, ladder: [Double], range: ClosedRange<Double>) -> Double {
        let next = direction > 0
            ? ladder.first { $0 > value + 0.01 } ?? range.upperBound
            : ladder.last { $0 < value - 0.01 } ?? range.lowerBound
        return min(max(next, range.lowerBound), range.upperBound)
    }
}

// Preferences outlive app versions: decode field by field so a missing or
// renamed key resets only that field instead of every remembered style.
extension EditorToolStyle {
    private enum CodingKeys: String, CodingKey {
        case color, lineWidth, strokePattern, arrowHead, fill, roundedCorners, fontSize
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        color = try container.decodeIfPresent(RGBAColor.self, forKey: .color) ?? .red
        lineWidth = try container.decodeIfPresent(Double.self, forKey: .lineWidth) ?? 4
        strokePattern = (try? container.decodeIfPresent(StrokePattern.self, forKey: .strokePattern)) ?? .solid
        arrowHead = (try? container.decodeIfPresent(ArrowHeadStyle.self, forKey: .arrowHead)) ?? .end
        fill = try container.decodeIfPresent(String.self, forKey: .fill) ?? ShapeFill.none.rawValue
        roundedCorners = try container.decodeIfPresent(Bool.self, forKey: .roundedCorners) ?? false
        fontSize = try container.decodeIfPresent(Double.self, forKey: .fontSize) ?? 16
    }
}

extension EditorToolStyles {
    private enum CodingKeys: String, CodingKey {
        case tools, text, textEffect, recentFontFamilies
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tools = (try? container.decodeIfPresent([String: EditorToolStyle].self, forKey: .tools)) ?? [:]
        text = (try? container.decodeIfPresent(RichTextStyle.self, forKey: .text)) ?? Self.defaultTextStyle
        textEffect = (try? container.decodeIfPresent(TextEffect.self, forKey: .textEffect)) ?? .none
        recentFontFamilies = (try? container.decodeIfPresent([String].self, forKey: .recentFontFamilies)) ?? []
    }
}
