enum EditorTool: String, CaseIterable {
    case select
    case arrow
    case line
    case rectangle
    case ellipse
    case text
    case pen
    case highlighter
    case counter
    case blur
    case pixelate
    case redact
    case crop

    var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .arrow: "arrow.up.right"
        case .line: "line.diagonal"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .text: "textformat"
        case .pen: "pencil.tip"
        case .highlighter: "highlighter"
        case .counter: "1.circle"
        case .blur: "drop.halffull"
        case .pixelate: "square.grid.3x3"
        case .redact: "rectangle.fill"
        case .crop: "crop"
        }
    }

    var annotationKind: AnnotationKind? { AnnotationKind(rawValue: rawValue) }

    var hint: String {
        switch self {
        case .select: "Select and resize edits"
        case .arrow: "Draw an arrow"
        case .line: "Draw a line"
        case .rectangle: "Draw a rectangle"
        case .ellipse: "Draw an ellipse"
        case .text: "Add text"
        case .pen: "Draw freehand"
        case .highlighter: "Highlight an area"
        case .counter: "Add a step number"
        case .blur: "Blur an area"
        case .pixelate: "Pixelate an area"
        case .redact: "Redact an area"
        case .crop: "Crop the image"
        }
    }

    var displayName: String {
        switch self {
        case .select: "Select"
        case .arrow: "Arrow"
        case .line: "Line"
        case .rectangle: "Rectangle"
        case .ellipse: "Ellipse"
        case .text: "Text"
        case .pen: "Pen"
        case .highlighter: "Highlighter"
        case .counter: "Step Number"
        case .blur: "Blur"
        case .pixelate: "Pixelate"
        case .redact: "Redact"
        case .crop: "Crop"
        }
    }

    /// Single-key shortcut, shown in tooltips and the shortcut guide.
    var shortcutKey: String {
        switch self {
        case .select: "v"
        case .arrow: "a"
        case .line: "l"
        case .rectangle: "r"
        case .ellipse: "o"
        case .text: "t"
        case .pen: "p"
        case .highlighter: "h"
        case .counter: "n"
        case .blur: "b"
        case .pixelate: "x"
        case .redact: "k"
        case .crop: "c"
        }
    }

    /// Tooltip text: what the tool does and its key.
    var tooltip: String { "\(hint) (\(shortcutKey.uppercased()))" }

    var usesStrokeWidth: Bool {
        switch self {
        case .arrow, .line, .rectangle, .ellipse, .pen, .highlighter: true
        case .select, .text, .counter, .blur, .pixelate, .redact, .crop: false
        }
    }
}
