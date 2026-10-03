import CoreGraphics

/// Where the floating style bar goes. All rectangles are in the same
/// bottom-left-origin space (the window's content view).
enum StyleBarPlacement {
    /// - Parameters:
    ///   - anchor: the selection's bounds; nil docks the bar at the top of
    ///     the visible canvas (a drawing tool with nothing selected).
    ///   - container: the visible canvas area the bar must stay inside.
    /// - Returns: the bar's frame. It sits above the anchor, flips below
    ///   when there is no room, and is pinned inside the top edge when the
    ///   anchor fills the view.
    static func frame(
        barSize: CGSize,
        anchor: CGRect?,
        container: CGRect,
        gap: CGFloat = 10,
        margin: CGFloat = 8
    ) -> CGRect {
        let minX = container.minX + margin
        let maxX = container.maxX - margin - barSize.width
        let topY = container.maxY - margin - barSize.height
        guard let anchor, !anchor.isNull, !anchor.isInfinite else {
            return CGRect(
                origin: CGPoint(x: clampX(container.midX - barSize.width / 2, minX: minX, maxX: maxX), y: topY),
                size: barSize
            )
        }
        let x = clampX(anchor.midX - barSize.width / 2, minX: minX, maxX: maxX)
        let above = anchor.maxY + gap
        if above <= topY {
            return CGRect(origin: CGPoint(x: x, y: max(above, container.minY + margin)), size: barSize)
        }
        let below = anchor.minY - gap - barSize.height
        if below >= container.minY + margin {
            return CGRect(origin: CGPoint(x: x, y: min(below, topY)), size: barSize)
        }
        return CGRect(origin: CGPoint(x: x, y: topY), size: barSize)
    }

    private static func clampX(_ x: CGFloat, minX: CGFloat, maxX: CGFloat) -> CGFloat {
        // When the bar is wider than the view, keep its leading edge visible.
        guard maxX >= minX else { return minX }
        return min(max(x, minX), maxX)
    }
}
