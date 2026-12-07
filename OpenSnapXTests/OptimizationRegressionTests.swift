import AppKit
import XCTest
@testable import OpenSnapX

@MainActor
final class OptimizationRegressionTests: XCTestCase {
    func testEffectPreviewRequestsCoalesceAndRespectByteBudget() async throws {
        let image = try solidImage(width: 16, height: 8)
        let renderer = CountingEffectRenderer()
        let first = CGRect(x: 0, y: 0, width: 4, height: 4)
        let sample = try XCTUnwrap(ImageCodec.detachedCrop(of: image, to: first))
        let budget = sample.bytesPerRow * sample.height
        let store = AnnotationEffectPreviewStore(image: image, displayScale: 2, maximumCost: budget, renderer: renderer)
        for _ in 0..<10 { XCTAssertNil(store.preview(kind: .blur, region: first)) }
        try await waitUntil { await store.pendingRequestCount == 0 }
        XCTAssertEqual(renderer.renderCount(), 1)
        XCTAssertNotNil(store.preview(kind: .blur, region: first))
        let second = CGRect(x: 4, y: 0, width: 4, height: 4)
        XCTAssertNil(store.preview(kind: .pixelate, region: second))
        try await waitUntil { await store.pendingRequestCount == 0 }
        XCTAssertLessThanOrEqual(store.cachedBytes, budget)
        XCTAssertNotNil(store.preview(kind: .pixelate, region: second))
        XCTAssertNil(store.preview(kind: .blur, region: first), "Least recently used region should have been evicted")
        store.retainRequests([])
    }

    func testRealFiveKCaptureCachesBothEffectsWithoutFullImagePreviews() async throws {
        let store = AnnotationEffectPreviewStore(image: try solidImage(width: 5120, height: 2880), displayScale: 2)
        let region = CGRect(x: 1000, y: 1000, width: 512, height: 128)
        var completions = 0
        store.onChange = { completions += 1 }
        XCTAssertNil(store.preview(kind: .blur, region: region))
        XCTAssertNil(store.preview(kind: .pixelate, region: region))
        try await waitUntil { await store.pendingRequestCount == 0 }
        for _ in 0..<3 {
            XCTAssertNotNil(store.preview(kind: .blur, region: region))
            XCTAssertNotNil(store.preview(kind: .pixelate, region: region))
        }
        XCTAssertEqual(completions, 2)
        XCTAssertEqual(store.pendingRequestCount, 0)
        XCTAssertLessThanOrEqual(store.cachedBytes, 1024 * 1024)
    }

    func testObsoletePreviewDoesNotPublishAfterCancellation() async throws {
        let renderer = CountingEffectRenderer(blocks: true)
        defer { renderer.release.signal() }
        let store = AnnotationEffectPreviewStore(image: try solidImage(width: 8, height: 8), displayScale: 1, renderer: renderer)
        var callbacks = 0
        store.onChange = { callbacks += 1 }
        XCTAssertNil(store.preview(kind: .blur, region: CGRect(x: 0, y: 0, width: 4, height: 4)))
        try await waitUntil { renderer.renderCount() == 1 }
        store.retainRequests([])
        renderer.release.signal()
        try await waitUntil { renderer.hasFinished() }
        await Task.yield()
        XCTAssertEqual(store.cachedBytes, 0)
        XCTAssertEqual(callbacks, 0)
    }

    func testRenderRejectsOversizedBackdropBeforeResizing() throws {
        let image = try solidImage(width: 8, height: 8)
        var session = CaptureSession(captureResult: CaptureResult(image: image, mode: .region))
        session.manifest.resize = ImageResizeConfiguration(pixelWidth: 200_000, pixelHeight: 500)
        session.manifest.backdrop.isEnabled = true
        session.manifest.backdrop.aspect = .square
        XCTAssertThrowsError(try CoreGraphicsImageRenderer().render(source: ImagePayload(image: image), session: session, options: ExportOptions()))
        XCTAssertThrowsError(try ImageRenderGeometry.validate(CGSize(width: CGFloat.infinity, height: 1)))
        XCTAssertThrowsError(try ImageRenderGeometry.validate(CGSize(width: 0, height: 1)))
    }

    func testHistoryRefreshPreservesSelectionByCaptureIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let controller = HistoryWindowController(historyStore: LocalHistoryStore(rootURL: root))
        let image = try solidImage(width: 8, height: 8)
        let first = HistorySummary(manifest: CaptureSession(captureResult: CaptureResult(image: image, mode: .region)).manifest)
        let second = HistorySummary(manifest: CaptureSession(captureResult: CaptureResult(image: image, mode: .region)).manifest)
        XCTAssertFalse(controller.update(session: first, thumbnail: image))
        controller.update([first, second])
        let collection = try XCTUnwrap(findCollection(in: controller.window!.contentView!))
        collection.selectionIndexPaths = [IndexPath(item: 0, section: 0)]
        controller.update([second, first])
        XCTAssertEqual(collection.selectionIndexPaths, [IndexPath(item: 1, section: 0)])
        controller.update([first])
        XCTAssertEqual(collection.selectionIndexPaths, [IndexPath(item: 0, section: 0)])
        controller.update([])
        XCTAssertTrue(collection.selectionIndexPaths.isEmpty)
    }

    private func findCollection(in view: NSView) -> NSCollectionView? {
        if let collection = view as? NSCollectionView { return collection }
        return view.subviews.lazy.compactMap { self.findCollection(in: $0) }.first
    }
}

private final class CountingEffectRenderer: AnnotationEffectPreviewRendering, @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    private let blocks: Bool
    private let lock = NSLock()
    private var count = 0
    private var finished = false
    init(blocks: Bool = false) { self.blocks = blocks }
    func renderCount() -> Int { lock.withLock { count } }
    func hasFinished() -> Bool { lock.withLock { finished } }
    func render(source: ImagePayload, kind: AnnotationKind, region: CGRect, strength: AnnotationEffects.Strength) throws -> ImagePayload? {
        lock.withLock { count += 1 }
        if blocks { _ = release.wait(timeout: .now() + 5) }
        defer { lock.withLock { finished = true } }
        return ImageCodec.detachedCrop(of: source.image, to: region).map { ImagePayload(image: $0) }
    }
}
