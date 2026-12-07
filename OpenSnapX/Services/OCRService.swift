@preconcurrency import Vision
import CoreGraphics
import Foundation

protocol OCRService: Sendable {
    func recognize(_ image: ImagePayload) async throws -> [OCRResult]
}

struct VisionOCRService: OCRService {
    func recognize(_ image: ImagePayload) async throws -> [OCRResult] {
        try await CancellableWorker.run {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = true
            let handler = VNImageRequestHandler(cgImage: image.image, orientation: .up)
            try handler.perform([request])
            let results = (request.results ?? []).compactMap { observation -> OCRResult? in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                let topLeftBounds = Self.topLeftNormalizedBounds(fromVisionBounds: observation.boundingBox)
                return OCRResult(
                    text: candidate.string,
                    confidence: candidate.confidence,
                    normalizedBounds: CanvasRect(topLeftBounds)
                )
            }
            return Self.readingOrder(results)
        }
    }

    static func topLeftNormalizedBounds(fromVisionBounds bounds: CGRect) -> CGRect {
        CGRect(
            x: bounds.minX,
            y: 1 - bounds.maxY,
            width: bounds.width,
            height: bounds.height
        )
    }

    static func readingOrder(_ results: [OCRResult]) -> [OCRResult] {
        // Anchor each row to its first (topmost) item. Pairwise fuzzy comparisons
        // are not transitive and therefore cannot be used as a sort comparator.
        let vertical = results.sorted {
            let lhs = $0.normalizedBounds.cgRect
            let rhs = $1.normalizedBounds.cgRect
            if lhs.minY != rhs.minY { return lhs.minY < rhs.minY }
            if lhs.minX != rhs.minX { return lhs.minX < rhs.minX }
            return $0.id.uuidString < $1.id.uuidString
        }
        var rows: [[OCRResult]] = []
        for result in vertical {
            if let anchor = rows.last?.first,
               result.normalizedBounds.cgRect.minY - anchor.normalizedBounds.cgRect.minY <= 0.015 {
                rows[rows.count - 1].append(result)
            } else {
                rows.append([result])
            }
        }
        return rows.flatMap { row in
            row.sorted {
                let lhs = $0.normalizedBounds.cgRect
                let rhs = $1.normalizedBounds.cgRect
                if lhs.minX != rhs.minX { return lhs.minX < rhs.minX }
                if lhs.minY != rhs.minY { return lhs.minY < rhs.minY }
                return $0.id.uuidString < $1.id.uuidString
            }
        }
    }
}
