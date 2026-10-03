import AppKit
import CoreGraphics
import ImageIO
import XCTest
@testable import OpenSnapX

final class HistoryStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testCreateLoadUpdateAndDelete() async throws {
        let store = LocalHistoryStore(rootURL: root)
        let result = CaptureResult(image: try solidImage(width: 32, height: 24), mode: .region, displayScale: 2)
        var session = try await store.create(from: result)
        session.annotations.append(Annotation(kind: .redact, frame: CanvasRect(CGRect(x: 2, y: 2, width: 8, height: 8))))
        try await store.save(session)
        let (loaded, image) = try await store.load(id: result.id)
        let thumbnail = try await store.thumbnail(id: result.id).image
        XCTAssertEqual(loaded.annotations.count, 1)
        XCTAssertEqual(image.image.width, 32)
        XCTAssertGreaterThan(darkPixelCount(in: thumbnail), 40)
        let beforeDelete = await store.list()
        XCTAssertEqual(beforeDelete.count, 1)
        try await store.delete(id: result.id)
        let afterDelete = await store.list()
        XCTAssertTrue(afterDelete.isEmpty)
    }

    func testResizePersistsWithoutReplacingOriginalSource() async throws {
        let store = LocalHistoryStore(rootURL: root)
        let result = CaptureResult(image: try solidImage(width: 120, height: 80), mode: .region)
        var session = try await store.create(from: result)
        session.manifest.resize = ImageResizeConfiguration(pixelWidth: 60, pixelHeight: 40)

        try await store.save(session)
        let (loaded, source) = try await store.load(id: result.id)
        let thumbnail = try await store.thumbnail(id: result.id).image

        XCTAssertEqual(loaded.manifest.outputPixelSize, CGSize(width: 60, height: 40))
        XCTAssertEqual(source.image.width, 120)
        XCTAssertEqual(source.image.height, 80)
        XCTAssertEqual(thumbnail.width, 60)
        XCTAssertEqual(thumbnail.height, 40)
    }

    func testPNGEncodingStoresRetinaResolutionMetadata() throws {
        let data = try ImageCodec.data(
            from: solidImage(width: 32, height: 24),
            format: .png,
            dpi: ImageCodec.dpi(forDisplayScale: 2)
        )
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        )

        XCTAssertEqual((properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue, 144)
        XCTAssertEqual((properties[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue, 144)
    }

    func testThumbnailPreservesAspectRatioWithinMaximumSize() throws {
        let thumbnail = try ImageCodec.thumbnail(from: solidImage(width: 1_200, height: 800), maximumPixelSize: 480)
        XCTAssertEqual(thumbnail.width, 480)
        XCTAssertEqual(thumbnail.height, 320)
    }

    func testCleanupExpiresOldSessionsAndExpiredCorruptEntries() async throws {
        let store = LocalHistoryStore(rootURL: root)
        let old = CaptureResult(image: try solidImage(width: 8, height: 8), mode: .display, createdAt: Date(timeIntervalSinceNow: -10 * 86_400))
        _ = try await store.create(from: old)
        let corrupt = root.appendingPathComponent("corrupt.opensnapx", isDirectory: true)
        try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: corrupt.appendingPathComponent("manifest.json"))
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -10 * 86_400)],
            ofItemAtPath: corrupt.path
        )
        await store.cleanup(retentionDays: 7)
        let remaining = await store.list()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: corrupt.path))
    }

    func testForeverRetentionStillRemovesAbandonedTemporaryPackages() async throws {
        let store = LocalHistoryStore(rootURL: root)
        let partial = root.appendingPathComponent(".abandoned.tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)

        await store.cleanup(retentionDays: 0)

        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
    }

    func testDisabledRetentionPreservesExistingHistoryUntilExplicitlyCleared() async throws {
        let store = LocalHistoryStore(rootURL: root)
        let result = CaptureResult(image: try solidImage(width: 8, height: 8), mode: .display)
        _ = try await store.create(from: result)

        await store.cleanup(retentionDays: SettingsStore.disabledHistoryRetentionDays)

        let remainingIDs = await store.list().map(\.id)
        XCTAssertEqual(remainingIDs, [result.id])
    }

    func testRecentReturnsNewestFirstWithLimit() async throws {
        let store = LocalHistoryStore(rootURL: root)
        for mode in [CaptureMode.region, .window, .display] as [CaptureMode] {
            _ = try await store.create(from: CaptureResult(
                image: try solidImage(width: 8, height: 8),
                mode: mode,
                createdAt: Date()
            ))
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let recent = await store.recent(limit: 2)
        XCTAssertEqual(recent.count, 2)
        XCTAssertGreaterThanOrEqual(recent[0].manifest.createdAt, recent[1].manifest.createdAt)
        let empty = await store.recent(limit: 0)
        XCTAssertTrue(empty.isEmpty)
    }

    func testRecentDecodesOnlyAsManyPackagesAsNeeded() async throws {
        let store = LocalHistoryStore(rootURL: root)
        let base = Date(timeIntervalSinceNow: -3_600)
        var ids: [UUID] = []   // newest first
        for index in 0..<6 {
            let createdAt = base.addingTimeInterval(TimeInterval(-index * 120))
            let result = CaptureResult(image: try solidImage(width: 8, height: 8), mode: .region, createdAt: createdAt)
            _ = try await store.create(from: result)
            // A real package is created just after the capture it stores.
            try setCreationDate(createdAt.addingTimeInterval(1), of: result.id)
            ids.append(result.id)
        }

        let recent = await store.recent(limit: 2)

        XCTAssertEqual(recent.map(\.id), Array(ids.prefix(2)))
        let decoded = await store.lastRecentDecodeCount
        XCTAssertEqual(decoded, 2, "older packages must not be decoded once the newest two are known")
        let all = await store.list()
        XCTAssertEqual(all.map(\.id), ids, "list() keeps decoding and sorting everything")
    }

    func testRecentStaysCorrectWhenFilesystemDatesDisagreeWithManifestDates() async throws {
        let store = LocalHistoryStore(rootURL: root)
        let base = Date(timeIntervalSinceNow: -3_600)
        // The package with the oldest manifest date has the newest filesystem date,
        // and vice versa: filesystem order is exactly backwards.
        for index in 0..<5 {
            let createdAt = base.addingTimeInterval(TimeInterval(-index * 120))
            let result = CaptureResult(image: try solidImage(width: 8, height: 8), mode: .region, createdAt: createdAt)
            _ = try await store.create(from: result)
            try setCreationDate(base.addingTimeInterval(TimeInterval(index * 120) + 600), of: result.id)
        }

        let expected = await store.list().prefix(3).map(\.id)
        let recent = await store.recent(limit: 3).map(\.id)

        XCTAssertEqual(recent, Array(expected))
    }

    func testRecentSkipsCorruptPackagesAndStillFillsTheLimit() async throws {
        let store = LocalHistoryStore(rootURL: root)
        var ids: [UUID] = []
        for index in 0..<3 {
            let createdAt = Date(timeIntervalSinceNow: TimeInterval(-3_600 - index * 60))
            let result = CaptureResult(image: try solidImage(width: 8, height: 8), mode: .window, createdAt: createdAt)
            _ = try await store.create(from: result)
            try setCreationDate(createdAt.addingTimeInterval(1), of: result.id)
            ids.append(result.id)
        }
        let corrupt = root.appendingPathComponent("corrupt.opensnapx", isDirectory: true)
        try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: corrupt.appendingPathComponent("manifest.json"))

        let recent = await store.recent(limit: 2)

        XCTAssertEqual(recent.map(\.id), Array(ids.prefix(2)))
        let beyond = await store.recent(limit: 10)
        XCTAssertEqual(beyond.map(\.id), ids)
    }

    func testRecentOnAnEmptyStoreIsEmpty() async {
        let store = LocalHistoryStore(rootURL: root)
        let recent = await store.recent(limit: 5)
        XCTAssertTrue(recent.isEmpty)
    }

    func testStatisticsAndDeleteAllIncludeSavedHistory() async throws {
        let store = LocalHistoryStore(rootURL: root)
        _ = try await store.create(from: CaptureResult(
            image: try solidImage(width: 32, height: 24),
            mode: .region
        ))
        _ = try await store.create(from: CaptureResult(
            image: try solidImage(width: 16, height: 12),
            mode: .window
        ))
        let corrupt = root.appendingPathComponent("corrupt.opensnapx", isDirectory: true)
        try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
        try Data("unreadable".utf8).write(to: corrupt.appendingPathComponent("manifest.json"))

        let statistics = await store.statistics()
        XCTAssertEqual(statistics.captureCount, 2)
        XCTAssertGreaterThan(statistics.totalBytes, 0)

        try await store.deleteAll()

        let emptyStatistics = await store.statistics()
        let remaining = await store.list()
        let rootContents = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(emptyStatistics, .empty)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertTrue(rootContents.isEmpty)
    }
}

extension HistoryStoreTests {
    fileprivate func setCreationDate(_ date: Date, of id: UUID) throws {
        let package = root.appendingPathComponent("\(id.uuidString).opensnapx", isDirectory: true)
        try FileManager.default.setAttributes([.creationDate: date], ofItemAtPath: package.path)
    }
}

private func darkPixelCount(in image: CGImage) -> Int {
    let bitmap = NSBitmapImageRep(cgImage: image)
    var count = 0
    for y in 0..<image.height {
        for x in 0..<image.width {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            if color.redComponent < 0.2, color.greenComponent < 0.2, color.blueComponent < 0.2 {
                count += 1
            }
        }
    }
    return count
}

func solidImage(
    width: Int,
    height: Int,
    color: CGColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1),
    colorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
) throws -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(color)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}
