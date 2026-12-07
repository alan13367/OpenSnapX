import AppKit
import UniformTypeIdentifiers

@MainActor
final class ExportService {
    private var copyRequestID = 0
    private let fileManager: FileManager
    private let sharingDirectory: URL

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
        sharingDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("OpenSnapX", isDirectory: true)
            .appendingPathComponent("Share", isDirectory: true)
        try? fileManager.removeItem(at: sharingDirectory)
    }

    func copy(_ image: CGImage, displayScale: Double = 1) async {
        copyRequestID &+= 1
        let requestID = copyRequestID
        let dpi = ImageCodec.dpi(forDisplayScale: displayScale)
        let payload = ImagePayload(image: image)
        let encoded = try? await CancellableWorker.run {
            let png = try ImageCodec.data(from: payload.image, format: .png, dpi: dpi)
            try Task.checkCancellation()
            let tiff = try ImageCodec.tiffData(from: payload.image, dpi: dpi)
            return (png: png, tiff: tiff)
        }
        guard requestID == copyRequestID, !Task.isCancelled else { return }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let encoded {
            // One item, PNG first: lossless and compact for apps that accept it,
            // TIFF for apps that only read the legacy image type.
            let item = NSPasteboardItem()
            item.setData(encoded.png, forType: .png)
            item.setData(encoded.tiff, forType: .tiff)
            pasteboard.writeObjects([item])
        } else {
            pasteboard.writeObjects([NSImage(
                cgImage: image,
                size: logicalSize(of: image, displayScale: displayScale)
            )])
        }
    }

    func copyText(_ text: String) {
        copyRequestID &+= 1
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func save(
        _ image: CGImage,
        suggestedName: String? = nil,
        options: ExportOptions = ExportOptions(),
        displayScale: Double = 1
    ) async throws -> URL? {
        let payload = ImagePayload(image: image)
        return try await save(suggestedName: suggestedName, options: options, displayScale: displayScale) { _ in payload }
    }

    func save(
        suggestedName: String? = nil,
        options: ExportOptions = ExportOptions(),
        displayScale: Double = 1,
        render: @escaping @Sendable (ExportOptions) async throws -> ImagePayload
    ) async throws -> URL? {
        try Task.checkCancellation()
        let options = options.normalized
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.canSelectHiddenExtension = true
        panel.allowsOtherFileTypes = false
        panel.nameFieldStringValue = filename(
            suggestedName ?? defaultFilename(format: options.format),
            for: options.format
        )
        configure(panel, for: options.format)

        let accessory = ExportAccessoryViewController(options: options) { [weak self, weak panel] options in
            guard let self, let panel else { return }
            self.configure(panel, for: options.format)
            panel.nameFieldStringValue = self.filename(panel.nameFieldStringValue, for: options.format)
        }
        accessory.loadViewIfNeeded()
        panel.accessoryView = accessory.view

        let response = await withTaskCancellationHandler {
            await panel.begin()
        } onCancel: {
            Task { @MainActor in panel.cancel(nil) }
        }
        try Task.checkCancellation()
        guard response == .OK, let url = panel.url else { return nil }
        let selectedOptions = accessory.options.normalized
        let dpi = ImageCodec.dpi(forDisplayScale: displayScale)
        let payload = try await render(selectedOptions)
        try Task.checkCancellation()
        try await CancellableWorker.run {
            let data = try ImageCodec.data(
                from: payload.image,
                format: selectedOptions.format,
                quality: selectedOptions.jpegQuality,
                dpi: dpi
            )
            try Task.checkCancellation()
            try data.write(to: url, options: .atomic)
        }
        return url
    }

    func share(
        _ image: CGImage,
        suggestedName: String? = nil,
        options: ExportOptions = ExportOptions(),
        displayScale: Double = 1,
        relativeTo rect: NSRect,
        of view: NSView
    ) async throws {
        let options = options.normalized
        let directory = sharingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(filename(
            suggestedName ?? defaultFilename(format: options.format),
            for: options.format
        ))
        let dpi = ImageCodec.dpi(forDisplayScale: displayScale)
        let payload = ImagePayload(image: image)
        do {
            try await CancellableWorker.run {
                try ImageCodec.write(payload.image, to: url, format: options.format, quality: options.jpegQuality, dpi: dpi)
            }
            try Task.checkCancellation()
        } catch {
            try? fileManager.removeItem(at: directory)
            throw error
        }
        NSSharingServicePicker(items: [url]).show(relativeTo: rect, of: view, preferredEdge: .minY)

        Task {
            try? await Task.sleep(for: .seconds(10 * 60))
            try? fileManager.removeItem(at: directory)
        }
    }

    func defaultFilename(format: ExportFormat = .png, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "OpenSnapX \(formatter.string(from: date)).\(format.filenameExtension)"
    }

    func filename(_ suggestedName: String, for format: ExportFormat) -> String {
        let name = suggestedName.isEmpty ? "OpenSnapX" : suggestedName
        return (name as NSString)
            .deletingPathExtension
            .appending(".\(format.filenameExtension)")
    }

    private func configure(_ panel: NSSavePanel, for format: ExportFormat) {
        panel.allowedContentTypes = [format == .png ? .png : .jpeg]
    }

    private func logicalSize(of image: CGImage, displayScale: Double) -> NSSize {
        let scale = max(1, displayScale)
        return NSSize(
            width: Double(image.width) / scale,
            height: Double(image.height) / scale
        )
    }
}

@MainActor
final class ExportAccessoryViewController: NSViewController {
    private let format = NSPopUpButton()
    private let quality = NSSlider(value: 95, minValue: 10, maxValue: 100, target: nil, action: nil)
    private let qualityLabel = NSTextField(labelWithString: "95%")
    private var controlsStack: NSStackView!
    private var qualityRow: NSStackView!
    private let onChange: (ExportOptions) -> Void

    private(set) var options: ExportOptions {
        didSet { updateControls(updatingLayout: oldValue.format != options.format) }
    }

    init(options: ExportOptions, onChange: @escaping (ExportOptions) -> Void) {
        self.options = options.normalized
        self.onChange = onChange
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        format.addItems(withTitles: ExportFormat.allCases.map(\.displayName))
        format.target = self
        format.action = #selector(formatChanged)
        format.setAccessibilityLabel("Save format")

        quality.target = self
        quality.action = #selector(qualityChanged)
        quality.isContinuous = true
        quality.setAccessibilityLabel("JPEG quality")
        qualityLabel.alignment = .right
        qualityLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        qualityLabel.widthAnchor.constraint(equalToConstant: 42).isActive = true

        let formatLabel = NSTextField(labelWithString: "Format:")
        let qualityCaption = NSTextField(labelWithString: "JPEG quality:")
        for label in [formatLabel, qualityCaption] {
            label.alignment = .right
            label.widthAnchor.constraint(equalToConstant: 88).isActive = true
        }
        let qualityControls = NSStackView(views: [quality, qualityLabel])
        qualityControls.orientation = .horizontal
        qualityControls.spacing = 8
        quality.widthAnchor.constraint(equalToConstant: 170).isActive = true

        let formatRow = NSStackView(views: [formatLabel, format])
        formatRow.orientation = .horizontal
        formatRow.alignment = .centerY
        formatRow.spacing = 8
        qualityRow = NSStackView(views: [qualityCaption, qualityControls])
        qualityRow.orientation = .horizontal
        qualityRow.alignment = .centerY
        qualityRow.spacing = 8
        controlsStack = NSStackView(views: [formatRow, qualityRow])
        controlsStack.orientation = .vertical
        controlsStack.alignment = .leading
        controlsStack.spacing = 8
        controlsStack.setContentHuggingPriority(.required, for: .vertical)
        controlsStack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView(frame: CGRect(x: 0, y: 0, width: 330, height: 70))
        container.addSubview(controlsStack)
        NSLayoutConstraint.activate([
            controlsStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            controlsStack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12),
            controlsStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            controlsStack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -8)
        ])
        view = container
        updateControls()
    }

    @objc private func formatChanged() {
        options.format = ExportFormat.allCases[format.indexOfSelectedItem]
        onChange(options)
    }

    @objc private func qualityChanged() {
        options.jpegQuality = quality.doubleValue / 100
        onChange(options)
    }

    private func updateControls(updatingLayout: Bool = true) {
        guard isViewLoaded else { return }

        format.selectItem(at: ExportFormat.allCases.firstIndex(of: options.format) ?? 0)
        quality.doubleValue = options.jpegQuality * 100
        qualityLabel.stringValue = "\(Int((options.jpegQuality * 100).rounded()))%"
        guard updatingLayout else { return }
        let showsQuality = options.format == .jpeg
        qualityRow.isHidden = !showsQuality

        let height = accessoryHeight(showingQuality: showsQuality)
        guard abs(view.frame.height - height) > 0.5 else { return }
        // NSSavePanel observes accessory frame changes, including remote accessory hosts.
        view.setFrameSize(NSSize(width: view.frame.width, height: height))
    }

    private func accessoryHeight(showingQuality: Bool) -> CGFloat {
        view.layoutSubtreeIfNeeded()
        let fitted = ceil(controlsStack.fittingSize.height)
        if fitted > 1 {
            return fitted + 16
        }
        return showingQuality ? 70 : 36
    }
}
