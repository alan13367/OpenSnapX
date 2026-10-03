import Foundation

/// Decides whether an annotation change starts a new undo step or continues
/// the previous one (a slider drag, held arrow keys, the color panel).
struct UndoCoalescer {
    static let window: TimeInterval = 1.5

    private var last: (key: String, date: Date)?

    /// - Returns: true when the change needs its own undo registration.
    mutating func registersNewStep(
        for change: AnnotationChange,
        at now: Date,
        canUndo: Bool,
        canRedo: Bool,
        undoActionName: String
    ) -> Bool {
        defer { last = change.coalescingKey.map { ($0, now) } }
        // Anything on the redo stack means the user undid something since the
        // gesture: a new registration is needed so that stale redo is cleared.
        guard let key = change.coalescingKey,
              let last,
              last.key == key,
              now.timeIntervalSince(last.date) < Self.window,
              canUndo,
              !canRedo,
              undoActionName == change.actionName else { return true }
        return false
    }

    /// Undo, redo, a selection change or an unrelated change ends any gesture in progress.
    mutating func reset() {
        last = nil
    }
}
