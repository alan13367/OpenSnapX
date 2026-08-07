import AppKit

@MainActor
final class BackdropControlsView: NSStackView {
    var onChange: ((BackdropConfiguration) -> Void)?

    private var baseConfiguration: BackdropConfiguration
    private let enabled = NSButton(checkboxWithTitle: "Add backdrop when copying or saving", target: nil, action: nil)
    private let padding = NSSlider(value: 48, minValue: 0, maxValue: 180, target: nil, action: nil)
    private let radius = NSSlider(value: 16, minValue: 0, maxValue: 64, target: nil, action: nil)
    private let shadowSlider = NSSlider(value: 18, minValue: 0, maxValue: 60, target: nil, action: nil)
    private let gradient = NSButton(checkboxWithTitle: "Use gradient", target: nil, action: nil)
    private let startColor = NSColorWell()
    private let endColor = NSColorWell()
    private let aspect = NSPopUpButton()

    var configuration: BackdropConfiguration {
        var result = baseConfiguration
        result.isEnabled = enabled.state == .on
        result.padding = padding.doubleValue
        result.cornerRadius = radius.doubleValue
        result.shadowRadius = shadowSlider.doubleValue
        result.useGradient = gradient.state == .on
        result.startColor = RGBAColor(startColor.color)
        result.endColor = RGBAColor(endColor.color)
        result.aspect = BackdropAspect.allCases[max(0, aspect.indexOfSelectedItem)]
        return result
    }

    init(configuration: BackdropConfiguration) {
        baseConfiguration = configuration
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 12
        configure(configuration)
    }

    required init?(coder: NSCoder) { nil }

    func setConfiguration(_ configuration: BackdropConfiguration) {
        baseConfiguration = configuration
        enabled.state = configuration.isEnabled ? .on : .off
        padding.doubleValue = configuration.padding
        radius.doubleValue = configuration.cornerRadius
        shadowSlider.doubleValue = configuration.shadowRadius
        gradient.state = configuration.useGradient ? .on : .off
        startColor.color = configuration.startColor.nsColor
        endColor.color = configuration.endColor.nsColor
        aspect.selectItem(at: BackdropAspect.allCases.firstIndex(of: configuration.aspect) ?? 0)
        updateEnabledState()
    }

    private func configure(_ configuration: BackdropConfiguration) {
        aspect.addItems(withTitles: ["Automatic", "Square (1:1)", "Standard (4:3)", "Widescreen (16:9)"])
        for control in [enabled, gradient] {
            control.target = self
            control.action = #selector(changed)
        }
        for control in [padding, radius, shadowSlider] {
            control.target = self
            control.action = #selector(changed)
        }
        for (colorWell, label) in [(startColor, "Backdrop start color"), (endColor, "Backdrop end color")] {
            colorWell.target = self
            colorWell.action = #selector(changed)
            colorWell.colorWellStyle = .minimal
            colorWell.setAccessibilityLabel(label)
        }
        aspect.target = self
        aspect.action = #selector(changed)

        let colors = NSStackView(views: [startColor, endColor])
        colors.orientation = .horizontal
        colors.spacing = 12
        addArrangedSubview(enabled)
        addArrangedSubview(labeled("Padding", padding))
        addArrangedSubview(labeled("Corner radius", radius))
        addArrangedSubview(labeled("Shadow", shadowSlider))
        addArrangedSubview(gradient)
        addArrangedSubview(labeled("Colors", colors))
        addArrangedSubview(labeled("Canvas", aspect))
        setConfiguration(configuration)
    }

    private func labeled(_ text: String, _ control: NSView) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        let label = NSTextField(labelWithString: text)
        label.widthAnchor.constraint(equalToConstant: 112).isActive = true
        row.addArrangedSubview(label)
        row.addArrangedSubview(control)
        control.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        return row
    }

    private func updateEnabledState() {
        let isEnabled = enabled.state == .on
        for control in [padding, radius, shadowSlider, gradient, startColor, endColor, aspect] {
            control.isEnabled = isEnabled
        }
        endColor.isEnabled = isEnabled && gradient.state == .on
    }

    @objc private func changed() {
        updateEnabledState()
        onChange?(configuration)
    }
}
