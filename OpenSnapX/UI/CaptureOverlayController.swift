import AppKit
import CoreGraphics

struct OverlaySelection: Sendable {
    let mode: CaptureMode
    let displayID: UInt32
    let screenRect: CanvasRect
    let pixelRect: CanvasRect
    let windowID: UInt32?
}

enum CaptureOverlayGeometry {
    static func panelContentRect(for screenFrame: CGRect) -> CGRect {
        CGRect(origin: .zero, size: screenFrame.size)
    }

    static func visibleSelection(_ selection: CGRect, within bounds: CGRect) -> CGRect? {
        let visible = selection.intersection(bounds)
        guard !visible.isNull,
              !visible.isEmpty,
              visible.minX.isFinite,
              visible.minY.isFinite,
              visible.width.isFinite,
              visible.height.isFinite else { return nil }
        return visible
    }

    static func isValidHintPoint(_ point: CGPoint) -> Bool {
        point.x.isFinite && point.y.isFinite
    }
}

@MainActor
final class CaptureOverlayController {
    private var windows: [NSPanel] = []
    private var views: [CaptureOverlayView] = []
    private var frozenBackgrounds: [ImageLayerView] = []
    private var candidates: [WindowCandidate] = []
    private var activeMode: CaptureMode = .region
    private var continuation: CheckedContinuation<OverlaySelection, Error>?
    private var completed = false

    /// - Parameter snapshot: when provided, each display's overlay shows its frozen
    ///   frame instead of the live desktop and offers the magnifier loupe. The
    ///   controller keeps no reference to it after the overlay closes.
    func select(
        mode: CaptureMode,
        candidates: [WindowCandidate] = [],
        snapshot: DesktopSnapshot? = nil
    ) async throws -> OverlaySelection {
        cancelExisting()
        completed = false
        activeMode = mode
        self.candidates = candidates
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let screens = NSScreen.screens
                let desktopFrame = screens.reduce(CGRect.null) { $0.union($1.frame) }
                for screen in screens {
                    guard let displayID = DisplayGeometry.displayID(for: screen) else { continue }
                    let panel = OverlayPanel(
                        contentRect: CaptureOverlayGeometry.panelContentRect(for: screen.frame),
                        styleMask: [.borderless],
                        backing: .buffered,
                        defer: false,
                        screen: screen
                    )
                    panel.setFrame(screen.frame, display: false)
                    panel.level = .screenSaver
                    panel.backgroundColor = .clear
                    panel.isOpaque = false
                    panel.hasShadow = false
                    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
                    panel.ignoresMouseEvents = false
                    panel.acceptsMouseMovedEvents = true
                    let frozenFrame = snapshot?.frame(forDisplayID: displayID)
                    let view = CaptureOverlayView(
                        screen: screen,
                        displayID: displayID,
                        mode: mode,
                        candidates: candidates,
                        desktopFrame: desktopFrame,
                        frozenImage: frozenFrame?.image
                    )
                    view.onComplete = { [weak self] result in self?.finish(result) }
                    view.onCancel = { [weak self] in self?.cancel() }
                    view.onWindowHover = { [weak self] candidate in self?.updateHoveredWindow(candidate) }
                    view.onModeToggle = { [weak self] in self?.toggleSelectionMode() }
                    view.onSelectionChanged = { [weak self] selection in
                        self?.updateRegionSelection(selection)
                    }
                    view.onCursorMoved = { [weak self] in self?.updateLoupes() }
                    let host = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
                    host.autoresizesSubviews = true
                    if let frozenFrame {
                        let background = ImageLayerView(
                            image: frozenFrame.image,
                            magnificationFilter: .nearest,
                            frame: host.bounds
                        )
                        background.autoresizingMask = [.width, .height]
                        host.addSubview(background)
                        frozenBackgrounds.append(background)
                    }
                    view.chrome.frame = host.bounds
                    view.chrome.autoresizingMask = [.width, .height]
                    host.addSubview(view.chrome)
                    view.frame = host.bounds
                    view.autoresizingMask = [.width, .height]
                    host.addSubview(view)
                    panel.contentView = host
                    views.append(view)
                    windows.append(panel)
                    panel.orderFrontRegardless()
                }
                NSApp.activate(ignoringOtherApps: true)
                windows.first(where: { $0.frame.contains(NSEvent.mouseLocation) })?.makeKey()
                updateLoupes()
                if activeMode == .window {
                    updateHoveredWindow(WindowSelectionEngine.frontmostCandidate(
                        at: NSEvent.mouseLocation,
                        in: candidates
                    ))
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
    }

    func cancel() {
        guard !completed else { return }
        completed = true
        closeWindows()
        continuation?.resume(throwing: OpenSnapXError.selectionCancelled)
        continuation = nil
    }

    private func finish(_ selection: OverlaySelection) {
        guard !completed else { return }
        completed = true
        closeWindows()
        continuation?.resume(returning: selection)
        continuation = nil
    }

    private func cancelExisting() {
        if continuation != nil { cancel() }
        closeWindows()
    }

    private func updateHoveredWindow(_ candidate: WindowCandidate?) {
        guard activeMode == .window else { return }
        views.forEach { $0.showHoveredWindow(candidate) }
    }

    private func updateLoupes() {
        let point = NSEvent.mouseLocation
        views.forEach { $0.updateLoupe(atScreenPoint: point) }
    }

    private func updateRegionSelection(_ selection: CGRect) {
        guard activeMode != .window else { return }
        views.forEach { $0.showRegionSelection(selection) }
    }

    private func toggleSelectionMode() {
        activeMode = activeMode == .window ? .region : .window
        let hoveredWindow = activeMode == .window
            ? WindowSelectionEngine.frontmostCandidate(at: NSEvent.mouseLocation, in: candidates)
            : nil
        views.forEach { $0.setMode(activeMode, hoveredWindow: hoveredWindow) }
    }

    private func closeWindows() {
        // Frozen frames are tens of MB per display: drop them with the overlay.
        views.forEach { $0.releaseFrozenContent() }
        frozenBackgrounds.forEach { $0.releaseImage() }
        windows.forEach { $0.orderOut(nil); $0.contentView = nil; $0.close() }
        // The window server keeps the frames until it hears they are gone.
        if !windows.isEmpty { CATransaction.flush() }
        windows.removeAll()
        views.removeAll()
        frozenBackgrounds.removeAll()
        candidates.removeAll()
    }
}

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
private final class CaptureOverlayView: NSView {
    var onComplete: ((OverlaySelection) -> Void)?
    var onCancel: (() -> Void)?
    var onWindowHover: ((WindowCandidate?) -> Void)?
    var onModeToggle: (() -> Void)?
    var onSelectionChanged: ((CGRect) -> Void)?
    var onCursorMoved: (() -> Void)?

    private let captureScreen: NSScreen
    private let displayID: UInt32
    private let candidates: [WindowCandidate]
    private let desktopFrame: CGRect
    private var mode: CaptureMode
    private var screenSelection: CGRect = .zero
    private var dragAnchor: CGPoint?
    private var originalSelection: CGRect = .zero
    private var isMoving = false
    private var didMove = false
    private var hoveredWindow: WindowCandidate?
    private var trackingArea: NSTrackingArea?
    /// Pixel source for the loupe; nil when the screen is not frozen.
    private var frozenImage: CGImage?
    private let loupe = CaptureLoupeView()
    /// Sits directly below this view in the overlay window.
    let chrome = CaptureSelectionChromeView(frame: .zero)
    private let primaryHint = CaptureHintView()
    private let secondaryHint = CaptureHintView()

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(
        screen: NSScreen,
        displayID: UInt32,
        mode: CaptureMode,
        candidates: [WindowCandidate],
        desktopFrame: CGRect,
        frozenImage: CGImage? = nil
    ) {
        self.frozenImage = frozenImage
        captureScreen = screen
        self.displayID = displayID
        self.mode = mode
        self.candidates = candidates
        self.desktopFrame = desktopFrame
        super.init(frame: CGRect(origin: .zero, size: screen.frame.size))
        wantsLayer = true
        addSubview(primaryHint)
        addSubview(secondaryHint)
        addSubview(loupe)
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        window?.invalidateCursorRects(for: self)
        updateChrome()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateChrome()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: mode == .window ? .pointingHand : Self.precisionCursor)
    }

    override func mouseMoved(with event: NSEvent) {
        guard mode == .window else {
            onCursorMoved?()
            return
        }
        let hoveredWindow = candidate(at: event.locationInWindow)
        showHoveredWindow(hoveredWindow)
        onWindowHover?(hoveredWindow)
    }

    override func mouseEntered(with event: NSEvent) {
        mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        // The cursor may have moved onto another display's overlay; let the
        // controller decide which loupe is visible.
        onCursorMoved?()
    }

    override func mouseDown(with event: NSEvent) {
        let point = screenPoint(for: event)
        if mode == .window {
            if let selectedWindow = candidate(at: event.locationInWindow) {
                showHoveredWindow(selectedWindow)
                onWindowHover?(selectedWindow)
                complete(windowCandidate: selectedWindow)
            }
            return
        }
        dragAnchor = point
        didMove = false
        if screenSelection.insetBy(dx: -5, dy: -5).contains(point), !screenSelection.isEmpty {
            isMoving = true
            originalSelection = screenSelection
        } else {
            isMoving = false
            screenSelection = CGRect(origin: point, size: .zero)
        }
        publishSelection()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragAnchor else { return }
        let point = selectionPoint(for: event)
        didMove = hypot(point.x - dragAnchor.x, point.y - dragAnchor.y) > 2
        if isMoving {
            let delta = CGPoint(x: point.x - dragAnchor.x, y: point.y - dragAnchor.y)
            screenSelection = constrainedToDesktop(
                originalSelection.offsetBy(dx: delta.x, dy: delta.y)
            )
        } else {
            screenSelection = CGRect(
                x: min(dragAnchor.x, point.x),
                y: min(dragAnchor.y, point.y),
                width: abs(point.x - dragAnchor.x),
                height: abs(point.y - dragAnchor.y)
            )
        }
        publishSelection()
    }

    override func mouseUp(with event: NSEvent) {
        // Cleared first: publishing the selection updates the hints right away.
        dragAnchor = nil
        let isValidSelection = screenSelection.width >= 2 && screenSelection.height >= 2
        let shouldCaptureNewSelection = !isMoving && isValidSelection
        let shouldCaptureExistingSelection = isMoving && !didMove && isValidSelection
        isMoving = false
        if shouldCaptureNewSelection || shouldCaptureExistingSelection {
            completeSelection()
            return
        }
        publishSelection()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53:
            onCancel?()
        case 36, 76:
            if mode == .window, let hoveredWindow {
                complete(windowCandidate: hoveredWindow)
            } else {
                completeSelection()
            }
        case 49:
            onModeToggle?()
        case 123, 124, 125, 126:
            nudgeSelection(keyCode: event.keyCode, amount: event.modifierFlags.contains(.shift) ? 10 : 1)
        default:
            super.keyDown(with: event)
        }
    }

    /// Moves the dimming, outline and hints to match the current selection.
    private func updateChrome() {
        guard let window else { return }
        let selection = screenSelection.isEmpty ? nil : window.convertFromScreen(screenSelection)
        let generalHintPoint = CGPoint(x: bounds.midX, y: bounds.maxY - 44)
        if mode == .window {
            chrome.update(.window(selection))
            secondaryHint.isHidden = true
            primaryHint.show(
                selection == nil
                    ? "Move over a window • Space selects an area • Esc cancels"
                    : "Click to capture • Space selects an area • Esc cancels",
                centeredAt: generalHintPoint
            )
            return
        }

        chrome.update(.region(selection))
        primaryHint.isHidden = true
        secondaryHint.isHidden = true
        guard containsMouse else { return }
        guard let selection else {
            primaryHint.show(
                "Drag across any display • Space selects a window • Esc cancels",
                centeredAt: generalHintPoint
            )
            return
        }
        guard let visible = CaptureOverlayGeometry.visibleSelection(
            convert(selection, from: nil),
            within: bounds
        ) else { return }
        let hintX = min(max(visible.midX, 80), bounds.maxX - 80)
        primaryHint.show(selectionDimensionsText, centeredAt: CGPoint(x: hintX, y: max(24, visible.minY - 24)))
        secondaryHint.show(
            dragAnchor != nil ? "Release to capture • Esc cancels" : "Arrow keys adjust • ↩ captures • Esc cancels",
            centeredAt: CGPoint(x: hintX, y: min(bounds.maxY - 24, visible.maxY + 30))
        )
    }

    /// Selection size in physical pixels, at the highest scale among the displays it spans.
    private var selectionDimensionsText: String {
        let scale = NSScreen.screens
            .filter { $0.frame.intersects(screenSelection) }
            .map(\.backingScaleFactor)
            .max() ?? captureScreen.backingScaleFactor
        return "\(Int((screenSelection.width * scale).rounded())) × \(Int((screenSelection.height * scale).rounded()))"
    }

    private static let precisionCursor: NSCursor = {
        let center = CGPoint(x: 12, y: 12)
        let image = NSImage(size: CGSize(width: 24, height: 24), flipped: false) { _ in
            let crosshair = NSBezierPath()
            crosshair.move(to: CGPoint(x: 1.5, y: center.y))
            crosshair.line(to: CGPoint(x: 9, y: center.y))
            crosshair.move(to: CGPoint(x: 15, y: center.y))
            crosshair.line(to: CGPoint(x: 22.5, y: center.y))
            crosshair.move(to: CGPoint(x: center.x, y: 1.5))
            crosshair.line(to: CGPoint(x: center.x, y: 9))
            crosshair.move(to: CGPoint(x: center.x, y: 15))
            crosshair.line(to: CGPoint(x: center.x, y: 22.5))
            crosshair.lineCapStyle = .round

            NSColor.black.withAlphaComponent(0.82).setStroke()
            crosshair.lineWidth = 3
            crosshair.stroke()
            NSColor.white.withAlphaComponent(0.96).setStroke()
            crosshair.lineWidth = 1
            crosshair.stroke()

            NSColor.black.withAlphaComponent(0.88).setFill()
            NSBezierPath(ovalIn: CGRect(x: 10.5, y: 10.5, width: 3, height: 3)).fill()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: CGRect(x: 11.5, y: 11.5, width: 1, height: 1)).fill()
            return true
        }
        image.isTemplate = false
        return NSCursor(image: image, hotSpot: center)
    }()

    private func nudgeSelection(keyCode: UInt16, amount: CGFloat) {
        guard !screenSelection.isEmpty else { return }
        switch keyCode {
        case 123: screenSelection.origin.x -= amount
        case 124: screenSelection.origin.x += amount
        case 125: screenSelection.origin.y -= amount
        case 126: screenSelection.origin.y += amount
        default: break
        }
        screenSelection = constrainedToDesktop(screenSelection)
        publishSelection()
    }

    private func completeSelection() {
        guard screenSelection.width >= 2, screenSelection.height >= 2 else { return }
        let pixelRect = DisplayGeometry.pixelRect(from: screenSelection, on: captureScreen)
        onComplete?(OverlaySelection(
            mode: mode,
            displayID: displayID,
            screenRect: CanvasRect(screenSelection),
            pixelRect: CanvasRect(pixelRect),
            windowID: nil
        ))
    }

    private func complete(windowCandidate: WindowCandidate) {
        let pixelRect = DisplayGeometry.pixelRect(from: windowCandidate.frame, on: captureScreen)
        onComplete?(OverlaySelection(
            mode: .window,
            displayID: displayID,
            screenRect: CanvasRect(windowCandidate.frame),
            pixelRect: CanvasRect(pixelRect),
            windowID: windowCandidate.id
        ))
    }

    func showHoveredWindow(_ candidate: WindowCandidate?) {
        guard mode == .window else { return }
        // Most pointer moves stay inside the same window.
        if let hoveredWindow, hoveredWindow.id == candidate?.id, screenSelection == candidate?.frame { return }
        hoveredWindow = candidate
        screenSelection = candidate?.frame ?? .zero
        updateChrome()
    }

    func showRegionSelection(_ selection: CGRect) {
        guard mode != .window else { return }
        screenSelection = selection
        updateChrome()
        updateLoupe(atScreenPoint: NSEvent.mouseLocation)
    }

    /// Positions and refreshes the magnifier for a cursor at `screenPoint` (global
    /// AppKit coordinates). Hidden unless the screen is frozen, the cursor is on
    /// this display and we are selecting an area (not snapping to a window).
    func updateLoupe(atScreenPoint screenPoint: CGPoint) {
        guard mode != .window,
              let frozenImage,
              let window,
              NSMouseInRect(screenPoint, captureScreen.frame, false) else {
            loupe.isHidden = true
            return
        }
        let windowPoint = window.convertFromScreen(CGRect(origin: screenPoint, size: .zero)).origin
        let local = convert(windowPoint, from: nil)
        guard bounds.contains(local) else {
            loupe.isHidden = true
            return
        }
        let center = LoupeGeometry.centerPixel(
            for: local,
            viewSize: bounds.size,
            imagePixelSize: CGSize(width: frozenImage.width, height: frozenImage.height)
        )
        var lines = ["\(Int(center.x)), \(Int(center.y)) px"]
        if !screenSelection.isEmpty {
            lines.append("Selection \(selectionDimensionsText)")
        }
        loupe.configure(image: frozenImage, centerPixel: center, captionLines: lines)
        loupe.frame = LoupeGeometry.frame(near: local, size: LoupeGeometry.viewSize, in: bounds)
        loupe.isHidden = false
    }

    func releaseFrozenContent() {
        frozenImage = nil
        loupe.releaseImage()
    }

    func setMode(_ mode: CaptureMode, hoveredWindow: WindowCandidate?) {
        self.mode = mode
        screenSelection = .zero
        dragAnchor = nil
        isMoving = false
        self.hoveredWindow = nil
        if mode == .window {
            showHoveredWindow(hoveredWindow)
        }
        updateLoupe(atScreenPoint: NSEvent.mouseLocation)
        window?.invalidateCursorRects(for: self)
        updateChrome()
    }

    private func candidate(at windowPoint: CGPoint) -> WindowCandidate? {
        guard let window else { return nil }
        let screenPoint = window.convertPoint(toScreen: windowPoint)
        return WindowSelectionEngine.frontmostCandidate(at: screenPoint, in: candidates)
    }

    private func clampedLocalPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(0, point.x), bounds.maxX), y: min(max(0, point.y), bounds.maxY))
    }

    private func screenPoint(for event: NSEvent) -> CGPoint {
        window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    }

    private func selectionPoint(for event: NSEvent) -> CGPoint {
        guard mode != .region, mode != .text, let window else {
            return screenPoint(for: event)
        }
        let localPoint = clampedLocalPoint(convert(event.locationInWindow, from: nil))
        let windowPoint = convert(localPoint, to: nil)
        return window.convertPoint(toScreen: windowPoint)
    }

    private func constrainedToDesktop(_ rect: CGRect) -> CGRect {
        var result = rect
        if result.width <= desktopFrame.width {
            result.origin.x = min(max(result.origin.x, desktopFrame.minX), desktopFrame.maxX - result.width)
        }
        if result.height <= desktopFrame.height {
            result.origin.y = min(max(result.origin.y, desktopFrame.minY), desktopFrame.maxY - result.height)
        }
        return result
    }

    /// The controller shows the selection on every display, including this one.
    private func publishSelection() {
        onSelectionChanged?(screenSelection)
    }

    private var containsMouse: Bool {
        captureScreen.frame.contains(NSEvent.mouseLocation)
    }
}
