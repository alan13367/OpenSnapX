import AppKit
import CoreText

/// The single place that turns a stored font family name into a real font.
///
/// Both the editor preview (`RichTextBridge`) and the exporter
/// (`CoreGraphicsImageRenderer`) call this, so what you see is what you export.
/// `CTFontCreateWithName("SF Pro")` silently resolves to Helvetica because the
/// system UI font is not addressable by that name, so system-family names and
/// any family that cannot be resolved map to the system UI font instead.
///
/// Documents saved with `fontFamily: "SF Pro"` (the historical default) stay
/// decodable and render in the system font.
enum RichTextFontResolver {
    private static let systemFamilyNames: Set<String> = [
        "sf pro", "sf pro text", "sf pro display", "sf ui", "sf",
        "system", "system font", "san francisco", "sf compact"
    ]

    /// True for names that mean "the system UI font": the historical "SF Pro"
    /// default, spellings of the system family, and private families such as
    /// `.AppleSystemUIFont` (which `NSFont.familyName` reports for the system font).
    static func isSystemFamily(_ family: String) -> Bool {
        let trimmed = family.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.hasPrefix(".") { return true }
        return systemFamilyNames.contains(trimmed.lowercased())
    }

    static func systemFont(ofSize size: Double, bold: Bool = false, italic: Bool = false) -> NSFont {
        let pointSize = max(1, CGFloat(size))
        let base = NSFont.systemFont(ofSize: pointSize, weight: bold ? .bold : .regular)
        guard italic else { return base }
        let descriptor = base.fontDescriptor.withSymbolicTraits(
            base.fontDescriptor.symbolicTraits.union(.italic)
        )
        return NSFont(descriptor: descriptor, size: pointSize) ?? base
    }

    static func font(for style: RichTextStyle) -> NSFont {
        font(family: style.fontFamily, size: style.fontSize, bold: style.isBold, italic: style.isItalic)
    }

    static func font(family: String, size: Double, bold: Bool, italic: Bool) -> NSFont {
        guard !isSystemFamily(family) else {
            return systemFont(ofSize: size, bold: bold, italic: italic)
        }
        let pointSize = max(1, CGFloat(size))
        var traits: NSFontDescriptor.SymbolicTraits = []
        if bold { traits.insert(.bold) }
        if italic { traits.insert(.italic) }
        let descriptor = NSFontDescriptor(fontAttributes: [.family: family])
            .withSymbolicTraits(traits)
        // `NSFont(descriptor:)` quietly substitutes Helvetica for unknown
        // families; accept the result only when the requested family really exists.
        if let font = NSFont(descriptor: descriptor, size: pointSize),
           font.familyName?.caseInsensitiveCompare(family) == .orderedSame {
            return font
        }
        return systemFont(ofSize: size, bold: bold, italic: italic)
    }

    static func ctFont(for style: RichTextStyle) -> CTFont {
        font(for: style) as CTFont
    }
}
