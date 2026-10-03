import CoreGraphics
import Foundation

enum SensitiveContentCategory: String, CaseIterable, Sendable {
    case face
    case email
    case phoneNumber
    case postalAddress
    case paymentCard
    case networkAddress
    case credential
    case personName
    case accountIdentifier

    var displayName: String {
        switch self {
        case .face: "Faces"
        case .email: "Email addresses"
        case .phoneNumber: "Phone numbers"
        case .postalAddress: "Postal addresses"
        case .paymentCard: "Payment cards"
        case .networkAddress: "Network addresses"
        case .credential: "Credentials and secrets"
        case .personName: "Names"
        case .accountIdentifier: "Account identifiers"
        }
    }
}

enum SensitiveContentConfidence: String, Sendable {
    case high
    case possible
}

enum SensitiveContentSource: String, Sendable {
    case standard
    case appleIntelligence
}

struct SensitiveContentSuggestion: Identifiable, Hashable, Sendable {
    var id = UUID()
    var category: SensitiveContentCategory
    var frame: CanvasRect
    var maskedLabel: String
    var confidence: SensitiveContentConfidence
    var source: SensitiveContentSource
}

struct SensitiveContentDetectionResult: Sendable {
    var suggestions: [SensitiveContentSuggestion]
    var usedAppleIntelligence: Bool
}

struct SensitiveTextToken: Hashable, Sendable {
    var index: Int
    var text: String
    var normalizedBounds: CanvasRect
}

struct SensitiveTextLine: Hashable, Sendable {
    var id: Int
    var text: String
    var tokens: [SensitiveTextToken]
}

struct ContextualSensitiveFinding: Hashable, Sendable {
    var lineID: Int
    var startTokenIndex: Int
    var endTokenIndex: Int
    var category: SensitiveContentCategory
}

struct ContextualSensitiveClassification: Sendable {
    var findings: [ContextualSensitiveFinding] = []
    var usedAppleIntelligence = false
}

enum RedactionEffect: String, CaseIterable, Sendable {
    case pixelate
    case solid
    case blur

    var displayName: String {
        switch self {
        case .pixelate: "Pixelate"
        case .solid: "Solid — most secure"
        case .blur: "Blur"
        }
    }

    var annotationKind: AnnotationKind {
        switch self {
        case .pixelate: .pixelate
        case .solid: .redact
        case .blur: .blur
        }
    }
}

struct ScreenshotEnhancementSuggestion: Sendable {
    var cropFrame: CanvasRect?
    /// Presentation sized for the proposed crop (or full canvas when no crop).
    var backdrop: BackdropConfiguration
    /// Presentation sized for the full canvas when border trim is disabled.
    var uncroppedBackdrop: BackdropConfiguration

    func backdrop(trimBorders: Bool) -> BackdropConfiguration {
        trimBorders && cropFrame != nil ? backdrop : uncroppedBackdrop
    }
}
