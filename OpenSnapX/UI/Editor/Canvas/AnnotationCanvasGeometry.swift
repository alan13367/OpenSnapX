import AppKit

enum AnnotationDragOperation: Equatable {
    case move
    case startPoint
    case endPoint
    case resizeTopLeft
    case resizeTopRight
    case resizeBottomLeft
    case resizeBottomRight
    case resizeTop
    case resizeBottom
    case resizeLeft
    case resizeRight
}

struct AnnotationHandle: Equatable {
    var operation: AnnotationDragOperation
    var rect: CGRect
}

struct AnnotationCanvasGeometry {
    static func translated(_ annotation: Annotation, by delta: CGPoint) -> Annotation {
        var translated = annotation
        translated.frame = CanvasRect(annotation.frame.cgRect.offsetBy(dx: delta.x, dy: delta.y))
        translated.points = movedPoints(annotation.points, by: delta)
        return translated
    }

    static func movedPoints(_ points: [CanvasPoint], by delta: CGPoint) -> [CanvasPoint] {
        points.map { CanvasPoint(CGPoint(x: $0.x + delta.x, y: $0.y + delta.y)) }
    }

    static func resizedPoints(_ points: [CanvasPoint], from oldFrame: CGRect, to newFrame: CGRect) -> [CanvasPoint] {
        points.map { point in
            let xFraction = oldFrame.width == 0 ? 0 : (point.x - oldFrame.minX) / oldFrame.width
            let yFraction = oldFrame.height == 0 ? 0 : (point.y - oldFrame.minY) / oldFrame.height
            return CanvasPoint(CGPoint(
                x: newFrame.minX + xFraction * newFrame.width,
                y: newFrame.minY + yFraction * newFrame.height
            ))
        }
    }

    static func frame(containing points: [CanvasPoint], fallback: CGRect) -> CGRect {
        guard let first = points.first else { return fallback }
        return points.dropFirst().reduce(CGRect(x: first.x, y: first.y, width: 0, height: 0)) { frame, point in
            frame.union(CGRect(x: point.x, y: point.y, width: 0, height: 0))
        }
    }

    static func geometryFrame(for annotation: Annotation) -> CGRect {
        switch annotation.kind {
        case .pen, .highlighter:
            frame(containing: annotation.points, fallback: annotation.frame.cgRect)
        default:
            annotation.frame.cgRect
        }
    }

    static func resizedFontSize(_ fontSize: Double, from oldFrame: CGRect, to newFrame: CGRect) -> Double {
        let oldDiameter = min(oldFrame.width, oldFrame.height)
        let newDiameter = min(newFrame.width, newFrame.height)
        guard oldDiameter > 0 else { return fontSize }
        return max(1, fontSize * newDiameter / oldDiameter)
    }

    static func resizedFrame(
        _ frame: CGRect,
        for operation: AnnotationDragOperation,
        by delta: CGPoint,
        minimumSize: CGFloat = 4
    ) -> CGRect {
        var left = frame.minX
        var right = frame.maxX
        var top = frame.minY
        var bottom = frame.maxY
        switch operation {
        case .resizeTopLeft, .resizeBottomLeft, .resizeLeft:
            left = min(frame.maxX - minimumSize, frame.minX + delta.x)
        case .resizeTopRight, .resizeBottomRight, .resizeRight:
            right = max(frame.minX + minimumSize, frame.maxX + delta.x)
        case .move, .startPoint, .endPoint, .resizeTop, .resizeBottom:
            break
        }
        switch operation {
        case .resizeTopLeft, .resizeTopRight, .resizeTop:
            top = min(frame.maxY - minimumSize, frame.minY + delta.y)
        case .resizeBottomLeft, .resizeBottomRight, .resizeBottom:
            bottom = max(frame.minY + minimumSize, frame.maxY + delta.y)
        case .move, .startPoint, .endPoint, .resizeLeft, .resizeRight:
            break
        }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    static func selectionFrame(for annotation: Annotation, overlayPadding: CGFloat) -> CGRect {
        let usesStroke = EditorTool(rawValue: annotation.kind.rawValue)?.usesStrokeWidth == true
        let outset = usesStroke ? annotation.style.lineWidth / 2 + overlayPadding : overlayPadding
        return geometryFrame(for: annotation).insetBy(dx: -outset, dy: -outset)
    }

    static func resizeHandles(for frame: CGRect, size: CGFloat) -> [CGRect] {
        let half = size / 2
        let centers = [
            CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.minY),
            CGPoint(x: frame.minX, y: frame.maxY), CGPoint(x: frame.maxX, y: frame.maxY),
            CGPoint(x: frame.midX, y: frame.minY), CGPoint(x: frame.midX, y: frame.maxY),
            CGPoint(x: frame.minX, y: frame.midY), CGPoint(x: frame.maxX, y: frame.midY)
        ]
        return centers.map { CGRect(x: $0.x - half, y: $0.y - half, width: size, height: size) }
    }

    static func selectionHandle(at point: CGPoint, size: CGFloat) -> CGRect {
        CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size)
    }

    /// The handles a single selected annotation offers. Lines get endpoints;
    /// text gets corners (scale) and sides (rewrap) but no top/bottom since
    /// its height follows its content; counters only scale uniformly.
    static func handles(
        for annotation: Annotation,
        selectionPadding: CGFloat,
        handleSize: CGFloat
    ) -> [AnnotationHandle] {
        if annotation.kind == .line || annotation.kind == .arrow,
           let start = annotation.points.first?.cgPoint,
           let end = annotation.points.last?.cgPoint {
            return [
                AnnotationHandle(operation: .startPoint, rect: selectionHandle(at: start, size: handleSize)),
                AnnotationHandle(operation: .endPoint, rect: selectionHandle(at: end, size: handleSize))
            ]
        }
        let rects = resizeHandles(
            for: selectionFrame(for: annotation, overlayPadding: selectionPadding),
            size: handleSize
        )
        let operations: [AnnotationDragOperation] = [
            .resizeTopLeft, .resizeTopRight, .resizeBottomLeft, .resizeBottomRight,
            .resizeTop, .resizeBottom, .resizeLeft, .resizeRight
        ]
        let handles = zip(operations, rects).map { AnnotationHandle(operation: $0, rect: $1) }
        switch annotation.kind {
        case .counter:
            return Array(handles.prefix(4))
        case .text:
            return handles.filter { $0.operation != .resizeTop && $0.operation != .resizeBottom }
        default:
            return handles
        }
    }

    /// True when `point` is on the annotation's visible ink, within `tolerance`.
    /// Unfilled shapes and freehand strokes are hit only near their stroke so
    /// clicks inside an empty box reach whatever is underneath.
    static func hits(_ annotation: Annotation, at point: CGPoint, tolerance: CGFloat) -> Bool {
        let reach = CGFloat(annotation.style.lineWidth) / 2 + tolerance
        let frame = geometryFrame(for: annotation).standardized
        switch annotation.kind {
        case .line, .arrow:
            guard let start = annotation.points.first?.cgPoint,
                  let end = annotation.points.last?.cgPoint else { return false }
            return distance(from: point, toSegmentFrom: start, to: end) <= max(reach, tolerance * 1.6)
        case .pen, .highlighter:
            return distance(from: point, toPolyline: annotation.points.map(\.cgPoint)) <= reach
        case .rectangle:
            if annotation.style.fillColor != nil { return frame.insetBy(dx: -reach, dy: -reach).contains(point) }
            return distance(from: point, toRectBorder: frame) <= reach
        case .ellipse:
            if annotation.style.fillColor != nil {
                return ellipseContains(frame.insetBy(dx: -reach, dy: -reach), point)
            }
            return distance(from: point, toEllipseIn: frame) <= reach
        case .crop:
            return distance(from: point, toRectBorder: frame) <= tolerance * 1.6
        case .text, .counter, .blur, .pixelate, .redact:
            return frame.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
        }
    }

    /// Topmost annotation hit at `point`. Annotations whose ID is in
    /// `selectedIDs` are also hit anywhere inside their frame, so an already
    /// selected box can be dragged from its middle.
    static func annotation(
        at point: CGPoint,
        in annotations: [Annotation],
        tolerance: CGFloat = 5,
        selectedIDs: Set<UUID> = []
    ) -> Annotation? {
        annotations.reversed().first { annotation in
            if hits(annotation, at: point, tolerance: tolerance) { return true }
            guard selectedIDs.contains(annotation.id),
                  annotation.kind != .line, annotation.kind != .arrow, annotation.kind != .crop else { return false }
            return geometryFrame(for: annotation).insetBy(dx: -tolerance, dy: -tolerance).contains(point)
        }
    }

    static func dragOperation(
        for annotation: Annotation,
        at point: CGPoint,
        selectionPadding: CGFloat,
        handleSize: CGFloat
    ) -> AnnotationDragOperation? {
        if let handle = handles(for: annotation, selectionPadding: selectionPadding, handleSize: handleSize)
            .first(where: { $0.rect.contains(point) }) {
            return handle.operation
        }
        if annotation.kind == .line || annotation.kind == .arrow {
            return hits(annotation, at: point, tolerance: selectionPadding) ? .move : nil
        }
        return geometryFrame(for: annotation).insetBy(dx: -selectionPadding, dy: -selectionPadding).contains(point)
            ? .move
            : nil
    }

    /// Annotations touched by a marquee drag.
    static func annotations(intersecting rect: CGRect, in annotations: [Annotation]) -> [Annotation] {
        annotations.filter { annotation in
            if annotation.kind == .line || annotation.kind == .arrow,
               let start = annotation.points.first?.cgPoint,
               let end = annotation.points.last?.cgPoint {
                return rect.contains(start) || rect.contains(end)
                    || segment(from: start, to: end, intersects: rect)
            }
            return geometryFrame(for: annotation).intersects(rect)
        }
    }

    // MARK: Modifier constraints

    /// Rectangle dragged from `start` to `end`. Shift makes it square (or
    /// `aspect` wide/high when given); Option grows it from `start` as center.
    static func constrainedRect(
        from start: CGPoint,
        to end: CGPoint,
        square: Bool,
        fromCenter: Bool,
        aspect: CGFloat? = nil
    ) -> CGRect {
        var dx = end.x - start.x
        var dy = end.y - start.y
        if let ratio = aspect ?? (square ? 1 : nil), ratio > 0 {
            let width = max(abs(dx), abs(dy) * ratio)
            let height = width / ratio
            dx = dx < 0 ? -width : width
            dy = dy < 0 ? -height : height
        }
        if fromCenter {
            return CGRect(x: start.x - abs(dx), y: start.y - abs(dy), width: abs(dx) * 2, height: abs(dy) * 2)
        }
        return rect(from: start, to: CGPoint(x: start.x + dx, y: start.y + dy))
    }

    /// `point` snapped so the segment from `anchor` is a multiple of 45°.
    static func snapped45(_ point: CGPoint, from anchor: CGPoint) -> CGPoint {
        let dx = point.x - anchor.x
        let dy = point.y - anchor.y
        let length = hypot(dx, dy)
        guard length > 0 else { return point }
        let step = CGFloat.pi / 4
        let angle = (atan2(dy, dx) / step).rounded() * step
        // Project onto the snapped direction so the length tracks the pointer.
        let projected = dx * cos(angle) + dy * sin(angle)
        return CGPoint(x: anchor.x + cos(angle) * projected, y: anchor.y + sin(angle) * projected)
    }

    /// Movement delta locked to the dominant axis (Shift while moving).
    static func axisLocked(_ delta: CGPoint) -> CGPoint {
        abs(delta.x) >= abs(delta.y) ? CGPoint(x: delta.x, y: 0) : CGPoint(x: 0, y: delta.y)
    }

    /// Resize that keeps `frame`'s aspect ratio (or `aspect` when given).
    static func aspectResizedFrame(
        _ frame: CGRect,
        for operation: AnnotationDragOperation,
        by delta: CGPoint,
        aspect: CGFloat? = nil,
        minimumSize: CGFloat = 4
    ) -> CGRect {
        let ratio = aspect ?? (frame.height > 0 ? frame.width / frame.height : 1)
        guard ratio > 0, frame.width > 0, frame.height > 0 else {
            return resizedFrame(frame, for: operation, by: delta, minimumSize: minimumSize)
        }
        let anchor: CGPoint
        let xSign: CGFloat
        let ySign: CGFloat
        switch operation {
        case .resizeTopLeft: anchor = CGPoint(x: frame.maxX, y: frame.maxY); xSign = -1; ySign = -1
        case .resizeTopRight: anchor = CGPoint(x: frame.minX, y: frame.maxY); xSign = 1; ySign = -1
        case .resizeBottomLeft: anchor = CGPoint(x: frame.maxX, y: frame.minY); xSign = -1; ySign = 1
        case .resizeBottomRight: anchor = CGPoint(x: frame.minX, y: frame.minY); xSign = 1; ySign = 1
        case .resizeLeft, .resizeRight:
            // Side handles: the dragged axis drives, the other grows evenly about the center.
            let sign: CGFloat = operation == .resizeRight ? 1 : -1
            let width = max(minimumSize * max(1, ratio), frame.width + sign * delta.x)
            let height = width / ratio
            return CGRect(
                x: operation == .resizeRight ? frame.minX : frame.maxX - width,
                y: frame.midY - height / 2,
                width: width,
                height: height
            )
        case .resizeTop, .resizeBottom:
            let sign: CGFloat = operation == .resizeBottom ? 1 : -1
            let height = max(minimumSize * max(1, 1 / ratio), frame.height + sign * delta.y)
            let width = height * ratio
            return CGRect(
                x: frame.midX - width / 2,
                y: operation == .resizeBottom ? frame.minY : frame.maxY - height,
                width: width,
                height: height
            )
        case .move, .startPoint, .endPoint:
            return frame
        }
        let proposedWidth = frame.width + xSign * delta.x
        let proposedHeight = frame.height + ySign * delta.y
        // Follow whichever axis the pointer moved further, proportionally.
        var width = max(proposedWidth, proposedHeight * ratio)
        width = max(width, minimumSize * max(1, ratio))
        let height = width / ratio
        return CGRect(
            x: xSign > 0 ? anchor.x : anchor.x - width,
            y: ySign > 0 ? anchor.y : anchor.y - height,
            width: width,
            height: height
        )
    }

    /// `rect` shrunk uniformly about `anchor` until it fits inside `bounds`,
    /// so an aspect-locked rectangle keeps its ratio at the canvas edge
    /// (intersecting would cut only one side). `anchor` must be inside `bounds`.
    static func scaledToFit(_ rect: CGRect, about anchor: CGPoint, in bounds: CGRect) -> CGRect {
        var scale: CGFloat = 1
        func limit(_ available: CGFloat, _ needed: CGFloat) {
            guard needed > 0 else { return }
            scale = min(scale, max(0, available) / needed)
        }
        if rect.minX < bounds.minX { limit(anchor.x - bounds.minX, anchor.x - rect.minX) }
        if rect.maxX > bounds.maxX { limit(bounds.maxX - anchor.x, rect.maxX - anchor.x) }
        if rect.minY < bounds.minY { limit(anchor.y - bounds.minY, anchor.y - rect.minY) }
        if rect.maxY > bounds.maxY { limit(bounds.maxY - anchor.y, rect.maxY - anchor.y) }
        guard scale < 1 else { return rect }
        return CGRect(
            x: anchor.x + (rect.minX - anchor.x) * scale,
            y: anchor.y + (rect.minY - anchor.y) * scale,
            width: rect.width * scale,
            height: rect.height * scale
        )
    }

    /// The point a resize keeps fixed: the opposite corner or edge.
    static func resizeAnchor(for operation: AnnotationDragOperation, in frame: CGRect) -> CGPoint {
        switch operation {
        case .resizeTopLeft: CGPoint(x: frame.maxX, y: frame.maxY)
        case .resizeTopRight: CGPoint(x: frame.minX, y: frame.maxY)
        case .resizeBottomLeft: CGPoint(x: frame.maxX, y: frame.minY)
        case .resizeBottomRight: CGPoint(x: frame.minX, y: frame.minY)
        case .resizeLeft: CGPoint(x: frame.maxX, y: frame.midY)
        case .resizeRight: CGPoint(x: frame.minX, y: frame.midY)
        case .resizeTop: CGPoint(x: frame.midX, y: frame.maxY)
        case .resizeBottom: CGPoint(x: frame.midX, y: frame.minY)
        case .move, .startPoint, .endPoint: CGPoint(x: frame.midX, y: frame.midY)
        }
    }

    /// A rectangle with `aspect` (width / height) as large as fits in `frame`, centered on it.
    static func fitted(aspect: CGFloat, in frame: CGRect) -> CGRect {
        guard aspect > 0, frame.width > 0, frame.height > 0 else { return frame }
        var size = CGSize(width: frame.width, height: frame.width / aspect)
        if size.height > frame.height { size = CGSize(width: frame.height * aspect, height: frame.height) }
        return CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// Text resized from a corner: every run's font scales with the width.
    static func scaledText(_ annotation: Annotation, from originalFrame: CGRect, to newFrame: CGRect) -> Annotation {
        guard originalFrame.width > 0 else { return annotation }
        let factor = Double(newFrame.width / originalFrame.width)
        var scaled = annotation
        scaled.frame = CanvasRect(newFrame)
        scaled.style.fontSize = max(1, annotation.style.fontSize * factor)
        if var document = annotation.richText {
            document.runs = document.runs.map { run in
                var scaledRun = run
                scaledRun.style.fontSize = max(1, run.style.fontSize * factor)
                return scaledRun
            }
            scaled.richText = document
        }
        return scaled
    }

    static func rect(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
    }

    static func clamped(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(x: min(max(0, point.x), bounds.maxX), y: min(max(0, point.y), bounds.maxY))
    }

    /// Translate then clamp so pasted/duplicated annotations stay on-canvas.
    static func translatedClamped(_ annotation: Annotation, by delta: CGPoint, in bounds: CGRect) -> Annotation {
        let moved = translated(annotation, by: delta)
        var result = moved
        var frame = moved.frame.cgRect
        // Clamp origin so the frame stays at least partially visible.
        let maxX = max(0, bounds.maxX - min(frame.width, bounds.width))
        let maxY = max(0, bounds.maxY - min(frame.height, bounds.height))
        let clampedOrigin = CGPoint(
            x: min(max(0, frame.minX), maxX),
            y: min(max(0, frame.minY), maxY)
        )
        let actualDelta = CGPoint(x: clampedOrigin.x - moved.frame.cgRect.minX, y: clampedOrigin.y - moved.frame.cgRect.minY)
        if actualDelta.x != 0 || actualDelta.y != 0 {
            frame.origin = clampedOrigin
            result.frame = CanvasRect(frame)
            result.points = movedPoints(moved.points, by: actualDelta)
        }
        return result
    }

    static func ocrFrame(for result: OCRResult, in bounds: CGRect) -> CGRect {
        let normalized = result.normalizedBounds.cgRect
        return CGRect(
            x: normalized.minX * bounds.width,
            y: normalized.minY * bounds.height,
            width: normalized.width * bounds.width,
            height: normalized.height * bounds.height
        )
    }

    static func ocrResult(at point: CGPoint, in results: [OCRResult], bounds: CGRect) -> OCRResult? {
        results.first { ocrFrame(for: $0, in: bounds).insetBy(dx: -2, dy: -2).contains(point) }
    }

    static func defaultCounterFrame(centeredAt center: CGPoint, annotation: Annotation) -> CGRect {
        let font = NSFont.systemFont(ofSize: annotation.style.fontSize, weight: .bold)
        let textSize = String(annotation.counter ?? 1).size(withAttributes: [.font: font])
        let diameter = ceil(max(32, textSize.width + 12, textSize.height + 8))
        return CGRect(
            x: center.x - diameter / 2,
            y: center.y - diameter / 2,
            width: diameter,
            height: diameter
        )
    }

    static func counterFrameEnsuringTextFits(_ annotation: Annotation) -> CGRect {
        let required = defaultCounterFrame(centeredAt: .zero, annotation: annotation).width
        let frame = annotation.frame.cgRect
        guard frame.width < required || frame.height < required else { return frame }
        let width = max(frame.width, required)
        let height = max(frame.height, required)
        return CGRect(
            x: frame.midX - width / 2,
            y: frame.midY - height / 2,
            width: width,
            height: height
        )
    }

    static func distance(from point: CGPoint, toSegmentFrom start: CGPoint, to end: CGPoint) -> CGFloat {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return hypot(point.x - start.x, point.y - start.y) }
        let projection = max(0, min(1, ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared))
        let closest = CGPoint(x: start.x + projection * dx, y: start.y + projection * dy)
        return hypot(point.x - closest.x, point.y - closest.y)
    }

    static func distance(from point: CGPoint, toPolyline points: [CGPoint]) -> CGFloat {
        guard let first = points.first else { return .greatestFiniteMagnitude }
        guard points.count > 1 else { return hypot(point.x - first.x, point.y - first.y) }
        var best = CGFloat.greatestFiniteMagnitude
        for index in 1..<points.count {
            best = min(best, distance(from: point, toSegmentFrom: points[index - 1], to: points[index]))
        }
        return best
    }

    static func distance(from point: CGPoint, toRectBorder rect: CGRect) -> CGFloat {
        if rect.contains(point) {
            return min(point.x - rect.minX, rect.maxX - point.x, point.y - rect.minY, rect.maxY - point.y)
        }
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }

    /// Distance to the ellipse outline, measured along the ray from its center
    /// (exact on the axes, a close approximation elsewhere).
    static func distance(from point: CGPoint, toEllipseIn rect: CGRect) -> CGFloat {
        let rx = rect.width / 2
        let ry = rect.height / 2
        guard rx > 0, ry > 0 else { return distance(from: point, toRectBorder: rect) }
        let dx = point.x - rect.midX
        let dy = point.y - rect.midY
        let t = atan2(dy / ry, dx / rx)
        let onEllipse = CGPoint(x: rect.midX + rx * cos(t), y: rect.midY + ry * sin(t))
        return hypot(point.x - onEllipse.x, point.y - onEllipse.y)
    }

    static func ellipseContains(_ rect: CGRect, _ point: CGPoint) -> Bool {
        let rx = rect.width / 2
        let ry = rect.height / 2
        guard rx > 0, ry > 0 else { return false }
        let x = (point.x - rect.midX) / rx
        let y = (point.y - rect.midY) / ry
        return x * x + y * y <= 1
    }

    static func segment(from start: CGPoint, to end: CGPoint, intersects rect: CGRect) -> Bool {
        let corners = [
            CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)
        ]
        for index in 0..<4 where segmentsIntersect(start, end, corners[index], corners[(index + 1) % 4]) {
            return true
        }
        return false
    }

    private static func segmentsIntersect(_ p1: CGPoint, _ p2: CGPoint, _ q1: CGPoint, _ q2: CGPoint) -> Bool {
        func cross(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> CGFloat {
            (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
        }
        let d1 = cross(q1, q2, p1)
        let d2 = cross(q1, q2, p2)
        let d3 = cross(p1, p2, q1)
        let d4 = cross(p1, p2, q2)
        return ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) && ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0))
    }
}
