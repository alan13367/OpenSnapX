import AppKit

/// Small template images for style choices that SF Symbols does not cover
/// precisely (line weights, dash patterns, fills). Template images follow
/// the control's tint, so they work in light and dark mode.
@MainActor
enum StyleBarIcons {
    private static let size = CGSize(width: 20, height: 16)

    static func lineWeight(_ width: CGFloat, label: String) -> NSImage {
        image(label) { rect in
            let path = NSBezierPath()
            path.move(to: CGPoint(x: rect.minX + 3, y: rect.midY))
            path.line(to: CGPoint(x: rect.maxX - 3, y: rect.midY))
            path.lineWidth = width
            path.lineCapStyle = .round
            path.stroke()
        }
    }

    static func pattern(_ pattern: StrokePattern, label: String) -> NSImage {
        image(label) { rect in
            let path = NSBezierPath()
            path.move(to: CGPoint(x: rect.minX + 2, y: rect.midY))
            path.line(to: CGPoint(x: rect.maxX - 2, y: rect.midY))
            path.lineWidth = 2
            path.lineCapStyle = .round
            switch pattern {
            case .solid: break
            case .dashed: path.setLineDash([4, 4], count: 2, phase: 0)
            case .dotted: path.setLineDash([0, 3.5], count: 2, phase: 0)
            }
            path.stroke()
        }
    }

    static func arrowHead(_ head: ArrowHeadStyle, label: String) -> NSImage {
        image(label) { rect in
            let start = CGPoint(x: rect.minX + 3, y: rect.midY)
            let end = CGPoint(x: rect.maxX - 3, y: rect.midY)
            let shaft = NSBezierPath()
            shaft.move(to: CGPoint(x: start.x + (head == .both ? 4 : 0), y: start.y))
            shaft.line(to: CGPoint(x: end.x - (head == .none ? 0 : 4), y: end.y))
            shaft.lineWidth = 1.6
            shaft.lineCapStyle = .round
            shaft.stroke()
            func tip(at point: CGPoint, pointingRight: Bool) {
                let direction: CGFloat = pointingRight ? -1 : 1
                let triangle = NSBezierPath()
                triangle.move(to: point)
                triangle.line(to: CGPoint(x: point.x + direction * 6, y: point.y + 4))
                triangle.line(to: CGPoint(x: point.x + direction * 6, y: point.y - 4))
                triangle.close()
                triangle.fill()
            }
            if head != .none { tip(at: end, pointingRight: true) }
            if head == .both { tip(at: start, pointingRight: false) }
        }
    }

    static func fill(_ fill: ShapeFill, label: String) -> NSImage {
        image(label) { rect in
            let box = NSBezierPath(roundedRect: rect.insetBy(dx: 4, dy: 2), xRadius: 2, yRadius: 2)
            switch fill {
            case .none:
                break
            case .translucent:
                NSColor.black.withAlphaComponent(0.35).setFill()
                box.fill()
            case .solid:
                box.fill()
            }
            box.lineWidth = 1.5
            box.stroke()
        }
    }

    static func corners(rounded: Bool, label: String) -> NSImage {
        image(label) { rect in
            let inner = rect.insetBy(dx: 4, dy: 2)
            let radius: CGFloat = rounded ? 5 : 0
            let box = NSBezierPath(roundedRect: inner, xRadius: radius, yRadius: radius)
            box.lineWidth = 1.5
            box.stroke()
        }
    }

    private static func image(_ label: String, draw: @escaping (CGRect) -> Void) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setStroke()
            NSColor.black.setFill()
            draw(rect)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = label
        return image
    }
}
