@preconcurrency import Vision
import CoreGraphics
import Darwin
import Foundation

protocol ContextualSensitiveContentClassifying: Sendable {
    func classify(lines: [SensitiveTextLine]) async -> ContextualSensitiveClassification
}

protocol SensitiveContentDetectionService: Sendable {
    func detect(
        in image: ImagePayload,
        canvasSize: CGSize,
        existingAnnotations: [Annotation],
        allowsAppleIntelligence: Bool
    ) async throws -> SensitiveContentDetectionResult
}

struct NoopContextualSensitiveContentClassifier: ContextualSensitiveContentClassifying {
    func classify(lines: [SensitiveTextLine]) async -> ContextualSensitiveClassification {
        ContextualSensitiveClassification()
    }
}

struct VisionSensitiveContentDetectionService: SensitiveContentDetectionService {
    private struct StandardFinding: Sendable {
        var category: SensitiveContentCategory
        var normalizedBounds: CGRect
        var text: String
    }

    private struct VisionScan: Sendable {
        var findings: [StandardFinding]
        var lines: [SensitiveTextLine]
    }

    let contextualClassifier: any ContextualSensitiveContentClassifying

    init(contextualClassifier: any ContextualSensitiveContentClassifying = OptionalAppleIntelligenceClassifier()) {
        self.contextualClassifier = contextualClassifier
    }

    func detect(
        in image: ImagePayload,
        canvasSize: CGSize,
        existingAnnotations: [Annotation],
        allowsAppleIntelligence: Bool
    ) async throws -> SensitiveContentDetectionResult {
        let scan = try await Self.scan(image.image)
        let contextual = allowsAppleIntelligence
            ? await contextualClassifier.classify(lines: scan.lines)
            : ContextualSensitiveClassification()
        let canvasBounds = CGRect(origin: .zero, size: canvasSize)

        var suggestions = scan.findings.map { finding in
            SensitiveContentSuggestion(
                category: finding.category,
                frame: CanvasRect(Self.canvasFrame(
                    from: finding.normalizedBounds,
                    canvasSize: canvasSize
                )),
                maskedLabel: Self.maskedLabel(for: finding.text, category: finding.category),
                confidence: .high,
                source: .standard
            )
        }

        for finding in contextual.findings {
            guard let line = scan.lines.first(where: { $0.id == finding.lineID }),
                  finding.startTokenIndex >= 0,
                  finding.endTokenIndex >= finding.startTokenIndex,
                  finding.endTokenIndex < line.tokens.count else { continue }
            let tokens = line.tokens[finding.startTokenIndex...finding.endTokenIndex]
            guard let normalized = tokens.map(\.normalizedBounds.cgRect).reduce(nil, { partial, rect in
                partial.map { $0.union(rect) } ?? rect
            }) else { continue }
            let text = tokens.map(\.text).joined(separator: " ")
            suggestions.append(SensitiveContentSuggestion(
                category: finding.category,
                frame: CanvasRect(Self.canvasFrame(from: normalized, canvasSize: canvasSize)),
                maskedLabel: Self.maskedLabel(for: text, category: finding.category),
                confidence: .possible,
                source: .appleIntelligence
            ))
        }

        suggestions = Self.normalizedSuggestions(
            suggestions,
            canvasBounds: canvasBounds,
            existingAnnotations: existingAnnotations
        )
        return SensitiveContentDetectionResult(
            suggestions: suggestions,
            usedAppleIntelligence: contextual.usedAppleIntelligence
        )
    }

    private static func scan(_ image: CGImage) async throws -> VisionScan {
        try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let textRequest = VNRecognizeTextRequest()
            textRequest.recognitionLevel = .accurate
            textRequest.usesLanguageCorrection = true
            textRequest.automaticallyDetectsLanguage = true
            let faceRequest = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
            try handler.perform([textRequest, faceRequest])
            try Task.checkCancellation()

            var findings: [StandardFinding] = []
            var lines: [SensitiveTextLine] = []
            for (lineID, observation) in (textRequest.results ?? []).enumerated() {
                guard let candidate = observation.topCandidates(1).first else { continue }
                let text = candidate.string
                let tokenBoxes = tokenRanges(in: text).compactMap { range -> (String, CGRect)? in
                    guard let box = try? candidate.boundingBox(for: range)?.boundingBox else { return nil }
                    return (String(text[range]), topLeftNormalized(box))
                }
                let tokens = tokenBoxes.enumerated().map { index, token in
                    return SensitiveTextToken(
                        index: index,
                        text: token.0,
                        normalizedBounds: CanvasRect(token.1)
                    )
                }
                lines.append(SensitiveTextLine(id: lineID, text: text, tokens: tokens))

                for match in standardMatches(in: text) {
                    guard let range = Range(match.range, in: text),
                          let box = try? candidate.boundingBox(for: range)?.boundingBox else { continue }
                    findings.append(StandardFinding(
                        category: match.category,
                        normalizedBounds: topLeftNormalized(box),
                        text: String(text[range])
                    ))
                }
            }

            for face in faceRequest.results ?? [] {
                var bounds = topLeftNormalized(face.boundingBox)
                let padding = max(bounds.width, bounds.height) * 0.08
                bounds = bounds.insetBy(dx: -padding, dy: -padding)
                    .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                findings.append(StandardFinding(category: .face, normalizedBounds: bounds, text: "Face"))
            }
            return VisionScan(findings: findings, lines: lines)
        }.value
    }

    struct TextMatch: Equatable, Sendable {
        var category: SensitiveContentCategory
        var range: NSRange
    }

    static func standardMatches(in text: String) -> [TextMatch] {
        var matches: [TextMatch] = []
        matches += regexMatches(#"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, in: text, category: .email, options: .caseInsensitive)
        matches += regexMatches(#"eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#, in: text, category: .credential)
        matches += regexMatches(#"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|xox[baprs]-[A-Za-z0-9-]{12,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{24,})\b"#, in: text, category: .credential)
        // Require Authorization: for "basic"; allow bare "bearer" (common HTTP style). Never match standalone "basic".
        matches += regexMatches(#"\b(?:authorization\s*[:=]\s*(?:bearer|basic)|bearer)\s+([A-Za-z0-9._~+/=-]{8,})"#, in: text, category: .credential, options: .caseInsensitive, captureGroup: 1)
        matches += regexMatches(#"\b(?:api[_ -]?key|access[_ -]?token|auth[_ -]?token|password|passwd|secret|client[_ -]?secret)\b\s*[:=]\s*[\"']?([^\s\"',;]{4,})"#, in: text, category: .credential, options: .caseInsensitive, captureGroup: 1)

        for candidate in regexMatches(#"(?<!\w)[0-9][0-9 -]{11,22}[0-9](?!\w)"#, in: text, category: .paymentCard) {
            let value = (text as NSString).substring(with: candidate.range)
            let digits = value.filter(\.isNumber)
            if (13...19).contains(digits.count), passesLuhn(digits) { matches.append(candidate) }
        }

        for candidate in regexMatches(#"(?<!\w)(?:\+?\d[\d ()-]{5,}\d)(?!\w)"#, in: text, category: .phoneNumber) {
            let value = (text as NSString).substring(with: candidate.range)
            let count = value.filter(\.isNumber).count
            if (7...15).contains(count), !matches.contains(where: { NSIntersectionRange($0.range, candidate.range).length > 0 }) {
                matches.append(candidate)
            }
        }

        for candidate in regexMatches(#"\b(?:\d{1,3}\.){3}\d{1,3}\b"#, in: text, category: .networkAddress) {
            let value = (text as NSString).substring(with: candidate.range)
            if isIPAddress(value, family: AF_INET) { matches.append(candidate) }
        }
        for candidate in regexMatches(#"(?i)(?<![0-9A-F:])(?:[0-9A-F]{1,4}:){2,7}[0-9A-F]{0,4}(?![0-9A-F:])"#, in: text, category: .networkAddress) {
            let value = (text as NSString).substring(with: candidate.range)
            if isIPAddress(value, family: AF_INET6) { matches.append(candidate) }
        }

        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.address.rawValue) {
            let range = NSRange(location: 0, length: (text as NSString).length)
            matches += detector.matches(in: text, options: [], range: range).map {
                TextMatch(category: .postalAddress, range: $0.range)
            }
        }
        return deduplicated(matches)
    }

    static func passesLuhn(_ digits: String) -> Bool {
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber) else { return false }
        let values = digits.compactMap(\.wholeNumberValue)
        let sum = values.reversed().enumerated().reduce(0) { total, pair in
            let (index, value) = pair
            guard index.isMultiple(of: 2) == false else { return total + value }
            let doubled = value * 2
            return total + (doubled > 9 ? doubled - 9 : doubled)
        }
        return sum.isMultiple(of: 10)
    }

    static func maskedLabel(for text: String, category: SensitiveContentCategory) -> String {
        switch category {
        case .face:
            return "Face"
        case .email:
            let parts = text.split(separator: "@", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return "Email address" }
            return "\(parts[0].prefix(1))•••@\(parts[1])"
        case .phoneNumber, .paymentCard:
            let suffix = text.filter(\.isNumber).suffix(4)
            return suffix.isEmpty ? category.displayName : "•••• \(suffix)"
        case .postalAddress:
            return "Address — \(maskedWords(text))"
        case .networkAddress:
            return "Network address — \(text.prefix(4))•••"
        case .credential:
            return "Secret — \(text.prefix(3))•••"
        case .personName:
            return "Name — \(maskedWords(text))"
        case .accountIdentifier:
            return "Account — \(text.prefix(2))•••"
        }
    }

    static func normalizedSuggestions(
        _ suggestions: [SensitiveContentSuggestion],
        canvasBounds: CGRect,
        existingAnnotations: [Annotation]
    ) -> [SensitiveContentSuggestion] {
        let coveringFrames = existingAnnotations
            .filter { [.redact, .blur, .pixelate].contains($0.kind) }
            .map(\.frame.cgRect)
        var accepted: [SensitiveContentSuggestion] = []
        let sorted = suggestions.sorted {
            if $0.confidence != $1.confidence { return $0.confidence == .high }
            return $0.frame.cgRect.minY < $1.frame.cgRect.minY
        }
        for var suggestion in sorted {
            let frame = suggestion.frame.cgRect.standardized.intersection(canvasBounds)
            guard frame.width >= 2, frame.height >= 2 else { continue }
            suggestion.frame = CanvasRect(frame)
            if coveringFrames.contains(where: { coverage(of: frame, by: $0) >= 0.8 }) { continue }
            if let index = accepted.firstIndex(where: { overlapRatio(frame, $0.frame.cgRect) >= 0.72 }) {
                if accepted[index].confidence == .possible, suggestion.confidence == .high {
                    accepted[index] = suggestion
                }
                continue
            }
            accepted.append(suggestion)
        }
        return accepted
    }

    private static func canvasFrame(from normalized: CGRect, canvasSize: CGSize) -> CGRect {
        let raw = CGRect(
            x: normalized.minX * canvasSize.width,
            y: normalized.minY * canvasSize.height,
            width: normalized.width * canvasSize.width,
            height: normalized.height * canvasSize.height
        )
        let padding = max(2, min(raw.width, raw.height) * 0.08)
        return raw.insetBy(dx: -padding, dy: -padding)
    }

    private static func tokenRanges(in text: String) -> [Range<String.Index>] {
        guard let regex = try? NSRegularExpression(pattern: #"\S+"#) else { return [] }
        let full = NSRange(location: 0, length: (text as NSString).length)
        return regex.matches(in: text, range: full).compactMap { Range($0.range, in: text) }
    }

    private static func regexMatches(
        _ pattern: String,
        in text: String,
        category: SensitiveContentCategory,
        options: NSRegularExpression.Options = [],
        captureGroup: Int = 0
    ) -> [TextMatch] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
        let full = NSRange(location: 0, length: (text as NSString).length)
        return regex.matches(in: text, range: full).compactMap { match in
            guard captureGroup < match.numberOfRanges else { return nil }
            let range = match.range(at: captureGroup)
            return range.location == NSNotFound ? nil : TextMatch(category: category, range: range)
        }
    }

    private static func deduplicated(_ matches: [TextMatch]) -> [TextMatch] {
        matches.reduce(into: []) { result, match in
            guard !result.contains(where: { $0.category == match.category && $0.range == match.range }) else { return }
            result.append(match)
        }
    }

    private static func isIPAddress(_ value: String, family: Int32) -> Bool {
        var storage = in6_addr()
        return value.withCString { inet_pton(family, $0, &storage) == 1 }
    }

    private static func topLeftNormalized(_ bounds: CGRect) -> CGRect {
        CGRect(x: bounds.minX, y: 1 - bounds.maxY, width: bounds.width, height: bounds.height)
    }

    private static func coverage(of frame: CGRect, by covering: CGRect) -> CGFloat {
        guard frame.width > 0, frame.height > 0 else { return 0 }
        let intersection = frame.intersection(covering)
        guard !intersection.isNull else { return 0 }
        return intersection.width * intersection.height / (frame.width * frame.height)
    }

    private static func overlapRatio(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull else { return 0 }
        let intersectionArea = intersection.width * intersection.height
        let smallerArea = min(lhs.width * lhs.height, rhs.width * rhs.height)
        return smallerArea > 0 ? intersectionArea / smallerArea : 0
    }

    private static func maskedWords(_ text: String) -> String {
        text.split(separator: " ").prefix(2).map { word in
            guard let first = word.first else { return "" }
            return "\(first)•••"
        }.joined(separator: " ")
    }
}
