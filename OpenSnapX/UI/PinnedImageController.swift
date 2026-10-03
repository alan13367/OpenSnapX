import AppKit

enum PinnedImageGeometry {
    static let maximumSize = CGSize(width: 520, height: 420)

    /// Size of the image in points: physical pixels divided by the capture's
    /// display scale, so a Retina capture pins at the size it had on screen.
    static func logicalSize(pixelSize: CGSize, displayScale: Double) -> CGSize {
        let scale = displayScale.isFinite ? max(1, CGFloat(displayScale)) : 1
        return CGSize(width: pixelSize.width / scale, height: pixelSize.height / scale)
    }

    /// Smallest panel that still fits the close button (24 pt + 8 pt inset)
    /// and leaves room to grab and resize the panel.
    static let minimumPanelSize = CGSize(width: 120, height: 80)

    /// The image's logical size, shrunk (never enlarged) to fit the maximum
    /// while keeping its aspect ratio.
    static func fittedImageSize(pixelSize: CGSize, displayScale: Double) -> CGSize {
        let logical = logicalSize(pixelSize: pixelSize, displayScale: displayScale)
        guard logical.width > 0, logical.height > 0 else { return .zero }
        let fit = min(1, maximumSize.width / logical.width, maximumSize.height / logical.height)
        return CGSize(width: logical.width * fit, height: logical.height * fit)
    }

    /// Initial panel size: the fitted image size, padded up to
    /// `minimumPanelSize` so tiny captures keep a usable close button.
    static func initialPanelSize(pixelSize: CGSize, displayScale: Double) -> CGSize {
        let image = fittedImageSize(pixelSize: pixelSize, displayScale: displayScale)
        return CGSize(
            width: max(minimumPanelSize.width, image.width),
            height: max(minimumPanelSize.height, image.height)
        )
    }

    /// True when the panel is larger than the image in either dimension, so the
    /// image is shown centered at its own size instead of stretched.
    static func isLetterboxed(pixelSize: CGSize, displayScale: Double) -> Bool {
        let image = fittedImageSize(pixelSize: pixelSize, displayScale: displayScale)
        return image.width < minimumPanelSize.width || image.height < minimumPanelSize.height
    }
}

@MainActor
final class PinnedImageController: NSObject, NSWindowDelegate {
    private var panels: [NSPanel] = []

    /// - Parameter displayScale: physical pixels per point of the capture
    ///   (`manifest.displayScale`); sizes the panel in points rather than pixels.
    func pin(_ image: CGImage, displayScale: Double = 1) {
        let pixelSize = CGSize(width: image.width, height: image.height)
        let size = PinnedImageGeometry.initialPanelSize(pixelSize: pixelSize, displayScale: displayScale)
        let width = size.width
        let height = size.height
        let panel = PinnedPanel(
            contentRect: CGRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        let isLetterboxed = PinnedImageGeometry.isLetterboxed(pixelSize: pixelSize, displayScale: displayScale)
        // A letterboxed panel is padded around the image, so locking it to the
        // image's aspect ratio would fight the minimum size.
        if !isLetterboxed {
            panel.contentAspectRatio = CGSize(width: image.width, height: image.height)
        }
        panel.contentMinSize = PinnedImageGeometry.minimumPanelSize
        panel.delegate = self
        panel.contentView = PinnedContentView(
            image: image,
            displayScale: displayScale,
            isLetterboxed: isLetterboxed,
            panel: panel
        )
        panel.center()
        panel.orderFrontRegardless()
        panels.append(panel)
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel else { return }
        panels.removeAll { $0 === panel }
    }
}

private final class PinnedPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { close() }
}

@MainActor
private final class PinnedContentView: NSView {
    private let pinnedImage: NSImage
    private weak var panel: NSPanel?

    init(image: CGImage, displayScale: Double, isLetterboxed: Bool, panel: NSPanel) {
        let logicalSize = PinnedImageGeometry.logicalSize(
            pixelSize: CGSize(width: image.width, height: image.height),
            displayScale: displayScale
        )
        // Logical size keeps all pixels (Retina-sharp) and makes Copy/Share
        // carry the right point size.
        pinnedImage = NSImage(cgImage: image, size: logicalSize)
        self.panel = panel
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        if isLetterboxed {
            let background = NSVisualEffectView()
            background.material = .hudWindow
            background.blendingMode = .behindWindow
            background.state = .active
            background.frame = bounds
            background.autoresizingMask = [.width, .height]
            addSubview(background)
        }
        let imageView = NSImageView(image: pinnedImage)
        // Tiny captures stay at their real size inside the padded panel.
        imageView.imageScaling = isLetterboxed ? .scaleProportionallyDown : .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        let close = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close pinned image")!, target: self, action: #selector(closePinned))
        close.isBordered = false
        close.contentTintColor = .white
        close.translatesAutoresizingMaskIntoConstraints = false
        addSubview(close)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor), imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor), imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), close.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            close.widthAnchor.constraint(equalToConstant: 24), close.heightAnchor.constraint(equalToConstant: 24)
        ])

        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: #selector(copyImage), keyEquivalent: "")
        menu.addItem(withTitle: "Share…", action: #selector(shareImage), keyEquivalent: "")
        let opacity = NSMenuItem(title: "Opacity", action: nil, keyEquivalent: "")
        let opacityMenu = NSMenu()
        for value in [100, 75, 50] {
            let item = NSMenuItem(title: "\(value)%", action: #selector(setOpacity(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = value
            opacityMenu.addItem(item)
        }
        opacity.submenu = opacityMenu
        menu.addItem(opacity)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Close", action: #selector(closePinned), keyEquivalent: "")
        for item in menu.items where item.target == nil { item.target = self }
        self.menu = menu
    }

    required init?(coder: NSCoder) { nil }

    @objc private func copyImage() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([pinnedImage])
    }

    @objc private func shareImage() {
        NSSharingServicePicker(items: [pinnedImage]).show(relativeTo: bounds, of: self, preferredEdge: .minY)
    }

    @objc private func setOpacity(_ sender: NSMenuItem) {
        panel?.alphaValue = CGFloat((sender.representedObject as? Int ?? 100)) / 100
    }

    @objc private func closePinned() { panel?.close() }
}
