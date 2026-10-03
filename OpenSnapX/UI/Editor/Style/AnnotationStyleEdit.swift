import Foundation

/// One style change from the style bar, a shortcut, or Paste Style. Applied
/// to every selected annotation it makes sense for; sizes are canvas pixels.
enum AnnotationStyleEdit: Equatable {
    case color(RGBAColor)
    case lineWidth(Double)
    case strokePattern(StrokePattern)
    case arrowHead(ArrowHeadStyle)
    case fill(ShapeFill)
    case roundedCorners(Bool)
    case counterSize(Double)
    case counterNumber(Int)
    case textEffect(TextEffect)
    /// Switch between blur, pixelate and redact.
    case effectKind(AnnotationKind)
    /// Paste Style: the parts of a copied style that apply to each kind.
    case paste(AnnotationStyle)

    static let effectKinds: [AnnotationKind] = [.blur, .pixelate, .redact]

    var actionName: String {
        switch self {
        case .color: "Change Color"
        case .lineWidth: "Change Width"
        case .strokePattern: "Change Line Style"
        case .arrowHead: "Change Arrowheads"
        case .fill: "Change Fill"
        case .roundedCorners: "Change Corners"
        case .counterSize: "Change Number Size"
        case .counterNumber: "Change Number"
        case .textEffect: "Change Text Style"
        case .effectKind: "Change Effect"
        case .paste: "Paste Style"
        }
    }

    func applies(to kind: AnnotationKind) -> Bool {
        switch self {
        case .color: ![.blur, .pixelate, .crop].contains(kind)
        case .lineWidth: [.arrow, .line, .rectangle, .ellipse, .pen, .highlighter].contains(kind)
        case .strokePattern: [.arrow, .line, .rectangle, .ellipse, .pen].contains(kind)
        case .arrowHead: kind == .arrow
        case .fill: kind == .rectangle || kind == .ellipse
        case .roundedCorners: kind == .rectangle
        case .counterSize, .counterNumber: kind == .counter
        case .textEffect: kind == .text
        case .effectKind: Self.effectKinds.contains(kind)
        case .paste: kind != .crop
        }
    }

    /// Applies the edit; returns false when the annotation is unchanged.
    @discardableResult
    func apply(to annotation: inout Annotation) -> Bool {
        guard applies(to: annotation.kind) else { return false }
        let before = annotation
        switch self {
        case let .color(color):
            Self.setColor(color.withAlpha(1), on: &annotation)
        case let .lineWidth(width):
            annotation.style.lineWidth = max(0.5, width)
        case let .strokePattern(pattern):
            annotation.style.strokePattern = pattern
        case let .arrowHead(head):
            annotation.style.arrowHead = head
        case let .fill(fill):
            annotation.style.fillColor = fill.fillColor(for: annotation.style.strokeColor)
        case let .roundedCorners(rounded):
            annotation.style.roundedCorners = rounded
        case let .counterSize(size):
            annotation.style.fontSize = max(1, size)
        case let .counterNumber(number):
            annotation.counter = max(0, number)
        case let .textEffect(effect):
            annotation.style.textEffect = effect
        case let .effectKind(kind):
            guard Self.effectKinds.contains(kind) else { return false }
            annotation.kind = kind
            if kind == .redact {
                annotation.style.fillColor = annotation.style.fillColor ?? .black
            }
        case let .paste(style):
            Self.paste(style, onto: &annotation)
        }
        return annotation != before
    }

    private static func setColor(_ color: RGBAColor, on annotation: inout Annotation) {
        switch annotation.kind {
        case .redact:
            annotation.style.fillColor = color
        case .text:
            annotation.style.strokeColor = color
            if var document = annotation.richText {
                document.runs = document.runs.map { run in
                    var recolored = run
                    recolored.style.foregroundColor = color
                    return recolored
                }
                annotation.richText = document
            }
        default:
            if let fill = annotation.style.fillColor {
                annotation.style.fillColor = color.withAlpha(fill.alpha)
            }
            annotation.style.strokeColor = color
        }
    }

    private static func paste(_ style: AnnotationStyle, onto annotation: inout Annotation) {
        setColor(style.strokeColor, on: &annotation)
        switch annotation.kind {
        case .arrow, .line, .rectangle, .ellipse, .pen, .highlighter:
            annotation.style.lineWidth = style.lineWidth
            if annotation.kind != .highlighter {
                annotation.style.strokePattern = style.strokePattern
            }
            if annotation.kind == .arrow { annotation.style.arrowHead = style.arrowHead }
            if annotation.kind == .rectangle { annotation.style.roundedCorners = style.roundedCorners }
            if annotation.kind == .rectangle || annotation.kind == .ellipse {
                annotation.style.fillColor = ShapeFill(fillColor: style.fillColor)
                    .fillColor(for: annotation.style.strokeColor)
            }
        case .counter:
            annotation.style.fontSize = style.fontSize
        case .text:
            annotation.style.textEffect = style.textEffect
        case .redact:
            annotation.style.fillColor = style.fillColor ?? style.strokeColor
        case .blur, .pixelate, .crop:
            break
        }
    }
}

/// Edits that change which annotations exist or their order.
enum AnnotationArrangement {
    enum LayerMove { case front, forward, backward, back }

    /// Moves the selected annotations in z-order, keeping their relative order.
    static func move(_ ids: Set<UUID>, _ move: LayerMove, in annotations: [Annotation]) -> [Annotation] {
        guard !ids.isEmpty else { return annotations }
        switch move {
        case .front:
            return annotations.filter { !ids.contains($0.id) } + annotations.filter { ids.contains($0.id) }
        case .back:
            return annotations.filter { ids.contains($0.id) } + annotations.filter { !ids.contains($0.id) }
        case .forward:
            var result = annotations
            var index = result.count - 2
            while index >= 0 {
                if ids.contains(result[index].id), !ids.contains(result[index + 1].id) {
                    result.swapAt(index, index + 1)
                }
                index -= 1
            }
            return result
        case .backward:
            var result = annotations
            var index = 1
            while index < result.count {
                if ids.contains(result[index].id), !ids.contains(result[index - 1].id) {
                    result.swapAt(index, index - 1)
                }
                index += 1
            }
            return result
        }
    }

    /// Renumbers step counters 1, 2, 3… in the order they were added, closing gaps.
    static func renumberedCounters(_ annotations: [Annotation]) -> [Annotation] {
        var next = 1
        return annotations.map { annotation in
            guard annotation.kind == .counter else { return annotation }
            var renumbered = annotation
            renumbered.counter = next
            next += 1
            return renumbered
        }
    }

    static func nextCounterNumber(in annotations: [Annotation]) -> Int {
        (annotations.compactMap { $0.kind == .counter ? $0.counter : nil }.max() ?? 0) + 1
    }
}
