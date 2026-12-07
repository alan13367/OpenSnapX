import AppKit
import CoreImage

protocol AnnotationEffectPreviewRendering: Sendable {
    func render(source: ImagePayload, kind: AnnotationKind, region: CGRect, strength: AnnotationEffects.Strength) throws -> ImagePayload?
}

final class CoreImageEffectPreviewRenderer: AnnotationEffectPreviewRendering, @unchecked Sendable {
    // CIContext supports concurrent rendering. The filter graphs are per-request.
    private let context = CIContext(options: [.cacheIntermediates: false])
    func render(source: ImagePayload, kind: AnnotationKind, region: CGRect, strength: AnnotationEffects.Strength) throws -> ImagePayload? {
        guard let effect = AnnotationEffects.render(kind: kind, from: source.image, region: region, strength: strength, context: context) else { return nil }
        // Materialize the filtered pixels on the worker, not during AppKit drawing.
        let preview = try ImageCodec.thumbnail(from: effect.image, maximumPixelSize: 2048)
        return ImageCodec.detachedCopy(of: preview).map { ImagePayload(image: $0) }
    }
}

@MainActor
final class AnnotationEffectPreviewStore {
    private struct Key: Hashable {
        let kind: String
        let region: CanvasRect
    }
    private struct Entry {
        let image: CGImage
        let cost: Int
        var access: UInt64
    }

    private let source: ImagePayload
    private let strength: AnnotationEffects.Strength
    private let renderer: any AnnotationEffectPreviewRendering
    private let maximumCost: Int
    private var entries: [Key: Entry] = [:]
    private var pending: [Key: Task<Void, Never>] = [:]
    private var access: UInt64 = 0
    private(set) var cachedBytes = 0
    var pendingRequestCount: Int { pending.count }
    var onChange: (() -> Void)?

    init(image: CGImage, displayScale: Double, maximumCost: Int = 64 * 1024 * 1024,
         renderer: any AnnotationEffectPreviewRendering = CoreImageEffectPreviewRenderer()) {
        source = ImagePayload(image: image)
        strength = AnnotationEffects.strength(displayScale: displayScale)
        self.maximumCost = max(0, maximumCost)
        self.renderer = renderer
    }

    deinit { for task in pending.values { task.cancel() } }

    func retainRequests(_ requests: [(AnnotationKind, CGRect)]) {
        let wanted = Set(requests.map { key(kind: $0.0, region: $0.1) })
        for key in Array(pending.keys) where !wanted.contains(key) {
            pending.removeValue(forKey: key)?.cancel()
        }
    }

    func preview(kind: AnnotationKind, region: CGRect) -> CGImage? {
        let key = key(kind: kind, region: region)
        access &+= 1
        if var entry = entries[key] {
            entry.access = access
            entries[key] = entry
            return entry.image
        }
        guard pending[key] == nil, pending.count < 32,
              !region.isEmpty, !region.isNull else { return nil }
        let source = self.source
        let strength = self.strength
        let renderer = self.renderer
        pending[key] = Task { [weak self] in
            do {
                let image = try await CancellableWorker.run {
                    try renderer.render(source: source, kind: kind, region: key.region.cgRect, strength: strength)
                }
                guard !Task.isCancelled, let self else { return }
                self.pending[key] = nil
                if let image {
                    let cost = image.image.bytesPerRow * image.image.height
                    if cost <= self.maximumCost {
                        while self.cachedBytes + cost > self.maximumCost,
                              let oldest = self.entries.min(by: { $0.value.access < $1.value.access })?.key {
                            self.cachedBytes -= self.entries.removeValue(forKey: oldest)!.cost
                        }
                        self.access &+= 1
                        self.entries[key] = Entry(image: image.image, cost: cost, access: self.access)
                        self.cachedBytes += cost
                        self.onChange?()
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.pending[key] = nil
            }
        }
        return nil
    }

    private func key(kind: AnnotationKind, region: CGRect) -> Key {
        Key(kind: kind.rawValue, region: CanvasRect(region.standardized.integral))
    }
}
