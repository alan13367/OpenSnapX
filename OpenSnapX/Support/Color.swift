import AppKit

extension RGBAColor {
    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var cgColor: CGColor { nsColor.cgColor }

    init(_ color: NSColor) {
        let value = color.usingColorSpace(.sRGB) ?? color
        red = value.redComponent
        green = value.greenComponent
        blue = value.blueComponent
        alpha = value.alphaComponent
    }
}

extension RGBAColor {
    func withAlpha(_ alpha: Double) -> RGBAColor {
        RGBAColor(red: red, green: green, blue: blue, alpha: alpha)
    }

    /// WCAG relative luminance of the sRGB color (alpha ignored).
    var relativeLuminance: Double {
        func channel(_ value: Double) -> Double {
            let clamped = min(max(value, 0), 1)
            return clamped <= 0.03928 ? clamped / 12.92 : pow((clamped + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(red) + 0.7152 * channel(green) + 0.0722 * channel(blue)
    }

    /// True when black reads better than white on top of this color.
    var prefersDarkForeground: Bool { relativeLuminance > 0.42 }

    /// Black or white, whichever contrasts with this color.
    var contrastingColor: RGBAColor { prefersDarkForeground ? .black : .white }

    var hexString: String {
        func byte(_ value: Double) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
    }
}
