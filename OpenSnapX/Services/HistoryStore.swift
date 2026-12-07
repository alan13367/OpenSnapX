import CoreGraphics
import Foundation

struct HistoryStatistics: Equatable, Sendable {
    var captureCount: Int
    var totalBytes: Int64

    static let empty = HistoryStatistics(captureCount: 0, totalBytes: 0)
}

struct HistorySummary: Identifiable, Sendable {
    let manifest: CaptureManifest
    var id: UUID { manifest.id }
    var thumbnailKey: String {
        "\(id.uuidString)-\(manifest.revision?.uuidString ?? String(manifest.modifiedAt.timeIntervalSince1970))"
    }
}

protocol HistoryStore: Sendable {
    func create(from result: CaptureResult) async throws -> CaptureSession
    func list() async -> [CaptureSession]
    /// Newest-first recent sessions without paying full thumbnail/sort cost elsewhere.
    func recent(limit: Int) async -> [CaptureSession]
    func load(id: UUID) async throws -> (CaptureSession, ImagePayload)
    func save(_ session: CaptureSession) async throws
    /// - Parameter source: the capture's unedited pixels, when the caller already
    ///   has them in memory. Spares decoding `source.png` to redraw the thumbnail.
    func save(_ session: CaptureSession, source: ImagePayload?) async throws
    func delete(id: UUID) async throws
    func deleteAll() async throws
    func cleanup(retentionDays: Int) async
    func thumbnail(id: UUID) async throws -> ImagePayload
    func statistics() async -> HistoryStatistics
    func summaries() async -> [HistorySummary]
    func summary(id: UUID) async throws -> HistorySummary
}

extension HistoryStore {
    func save(_ session: CaptureSession, source: ImagePayload?) async throws {
        try await save(session)
    }

    func summaries() async -> [HistorySummary] {
        await list().map { HistorySummary(manifest: $0.manifest) }
    }
    func summary(id: UUID) async throws -> HistorySummary {
        guard let session = await list().first(where: { $0.id == id }) else { throw OpenSnapXError.invalidHistoryEntry }
        return HistorySummary(manifest: session.manifest)
    }

    /// Default for test doubles: derive from `list()`. `LocalHistoryStore`
    /// overrides with a direct implementation.
    func recent(limit: Int) async -> [CaptureSession] {
        guard limit > 0 else { return [] }
        return Array(await list().prefix(limit))
    }
}

actor LocalHistoryStore: HistoryStore {
    private let fileManager: FileManager
    private let rootURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let renderer: any ImageRenderer
    private let committer: any HistoryPackageCommitting
    private var generations: [UUID: UUID] = [:]

    init(
        fileManager: FileManager = .default,
        rootURL: URL? = nil,
        renderer: any ImageRenderer = CoreGraphicsImageRenderer(),
        committer: any HistoryPackageCommitting = AtomicHistoryPackageCommitter()
    ) {
        self.fileManager = fileManager
        self.renderer = renderer
        self.committer = committer
        if let rootURL {
            self.rootURL = rootURL
        } else {
            let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.rootURL = applicationSupport
                .appendingPathComponent("OpenSnapX", isDirectory: true)
                .appendingPathComponent("History", isDirectory: true)
        }
        encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    func create(from result: CaptureResult) async throws -> CaptureSession {
        try ensureRoot()
        let session = CaptureSession(captureResult: result)
        let temporaryURL = rootURL.appendingPathComponent(".\(result.id.uuidString).tmp", isDirectory: true)
        let finalURL = packageURL(for: result.id)

        guard !fileManager.fileExists(atPath: finalURL.path) else { throw OpenSnapXError.invalidHistoryEntry }
        generations[result.id] = UUID()
        try? fileManager.removeItem(at: temporaryURL)
        try fileManager.createDirectory(at: temporaryURL, withIntermediateDirectories: true)
        do {
            try ImageCodec.write(
                result.image,
                to: temporaryURL.appendingPathComponent("source.png"),
                format: .png,
                dpi: ImageCodec.dpi(forDisplayScale: result.displayScale)
            )
            let thumbnail = try ImageCodec.thumbnail(from: result.image)
            try ImageCodec.write(
                thumbnail,
                to: temporaryURL.appendingPathComponent("thumbnail.jpg"),
                format: .jpeg,
                quality: 0.82
            )
            try writeMetadata(session, into: temporaryURL)
            try fileManager.moveItem(at: temporaryURL, to: finalURL)
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            throw error
        }
        return session
    }

    func list() async -> [CaptureSession] {
        guard (try? ensureRoot()) != nil else { return [] }
        let urls = (try? fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls.compactMap { try? readSession(at: $0) }
            .sorted { $0.manifest.createdAt > $1.manifest.createdAt }
    }

    func summaries() async -> [HistorySummary] {
        guard (try? ensureRoot()) != nil,
              let urls = try? fileManager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        return urls.compactMap { try? HistorySummary(manifest: readManifest(at: $0)) }
            .sorted { $0.manifest.createdAt > $1.manifest.createdAt }
    }

    func summary(id: UUID) async throws -> HistorySummary {
        try HistorySummary(manifest: readManifest(at: packageURL(for: id)))
    }

    /// Diagnostic for tests: how many packages the last `recent(limit:)` decoded.
    private(set) var lastRecentDecodeCount = 0

    /// Slack, in seconds, allowed between a package's filesystem date and its
    /// manifest `createdAt` (timestamp granularity, clock adjustments).
    private static let recentDateSlack: TimeInterval = 5

    /// Newest-first by `manifest.createdAt`, decoding only as many packages as needed.
    ///
    /// Trade-off: the authoritative order is `manifest.createdAt`, which can only
    /// be read by decoding a package. Packages are visited in descending
    /// filesystem creation date instead (one cheap directory enumeration) and
    /// decoding stops once the next candidate cannot beat the `limit`-th newest
    /// manifest date found so far. That stop rule relies on the invariant that a
    /// package directory is created at or after the capture it stores
    /// (`createdAt <= creationDate + slack`), which `create(from:)` guarantees.
    /// If the invariant is broken (system clock set backwards, hand-edited
    /// manifests) a package whose filesystem date is older than its manifest date
    /// could be missed in the menu; `list()` always remains exact. Packages with
    /// no readable filesystem date are always decoded.
    func recent(limit: Int) async -> [CaptureSession] {
        lastRecentDecodeCount = 0
        guard limit > 0, (try? ensureRoot()) != nil else { return [] }
        let urls = (try? fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let candidates = urls.map { url -> (url: URL, date: Date) in
            let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            return (url, values?.creationDate ?? values?.contentModificationDate ?? .distantFuture)
        }.sorted { $0.date > $1.date }

        var found: [CaptureSession] = []
        for candidate in candidates {
            if found.count >= limit {
                let threshold = found[limit - 1].manifest.createdAt
                if candidate.date.addingTimeInterval(Self.recentDateSlack) < threshold { break }
            }
            lastRecentDecodeCount += 1
            guard let session = try? readSession(at: candidate.url) else { continue }
            found.append(session)
            found.sort { $0.manifest.createdAt > $1.manifest.createdAt }
            if found.count > limit { found.removeLast() }
        }
        return found
    }

    func load(id: UUID) async throws -> (CaptureSession, ImagePayload) {
        let url = packageURL(for: id)
        let session = try readSession(at: url)
        // Decoded here rather than by whichever view draws it first on the main thread.
        let image = try ImageCodec.image(at: url.appendingPathComponent("source.png"))
        return (session, ImagePayload(image: ImageCodec.detachedCopy(of: image) ?? image))
    }

    func save(_ session: CaptureSession) async throws {
        try await save(session, source: nil)
    }

    func save(_ session: CaptureSession, source: ImagePayload?) async throws {
        try Task.checkCancellation()
        let url = packageURL(for: session.id)
        let previous = try readSession(at: url)
        let generation = UUID()
        generations[session.id] = generation
        var updated = session
        updated.manifest.modifiedAt = Date()
        updated.manifest.revision = UUID()
        let visualChange = previous.annotations != updated.annotations
            || previous.manifest.resize != updated.manifest.resize
            || previous.manifest.backdrop != updated.manifest.backdrop
            || previous.manifest.displayScale != updated.manifest.displayScale
            || previous.manifest.outputPixelSize != updated.manifest.outputPixelSize
        let thumbnailURL = url.appendingPathComponent("thumbnail.jpg")
        let needsThumbnail = visualChange || !fileManager.fileExists(atPath: thumbnailURL.path)
        let rendered: ImagePayload?
        if needsThumbnail {
            let source = try source ?? ImagePayload(image: ImageCodec.image(at: url.appendingPathComponent("source.png")))
            let renderer = self.renderer
            let snapshot = updated
            rendered = try await CancellableWorker.run(priority: .utility) {
                try renderer.render(source: source, session: snapshot, options: ExportOptions())
            }
        } else {
            rendered = nil
        }
        try Task.checkCancellation()
        guard generations[session.id] == generation else { return }
        // No suspension between checking the generation and publishing the package.
        let staged = rootURL.appendingPathComponent(".\(UUID().uuidString).tmp", isDirectory: true)
        defer { try? fileManager.removeItem(at: staged) }
        try fileManager.copyItem(at: url, to: staged)
        try writeMetadata(updated, into: staged)
        if let rendered { try writeThumbnail(rendered.image, into: staged) }
        try fileManager.setAttributes(
            [.modificationDate: updated.manifest.modifiedAt],
            ofItemAtPath: staged.appendingPathComponent("thumbnail.jpg").path
        )
        try committer.commit(staged: staged, destination: url)
    }

    func delete(id: UUID) async throws {
        generations[id] = nil
        let url = packageURL(for: id)
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    func deleteAll() async throws {
        generations.removeAll()
        try ensureRoot()
        for url in try fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: nil
        ) {
            try fileManager.removeItem(at: url)
        }
    }

    func cleanup(retentionDays: Int) async {
        if retentionDays > 0 {
            let cutoff = Calendar.current.date(byAdding: .day, value: -retentionDays, to: Date()) ?? .distantPast
            let packages = (try? fileManager.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            for package in packages where package.pathExtension == "opensnapx" {
                let expiryDate = (try? readManifest(at: package).createdAt)
                    ?? packageFallbackDate(package)
                if let expiryDate, expiryDate < cutoff {
                    if let id = UUID(uuidString: package.deletingPathExtension().lastPathComponent) { generations[id] = nil }
                    try? fileManager.removeItem(at: package)
                }
            }
        }
        guard let partials = try? fileManager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil) else { return }
        for url in partials where url.lastPathComponent.hasPrefix(".") && url.pathExtension == "tmp" {
            try? fileManager.removeItem(at: url)
        }
    }

    func thumbnail(id: UUID) async throws -> ImagePayload {
        let url = packageURL(for: id)
        let thumbnailURL = url.appendingPathComponent("thumbnail.jpg")
        let manifest = try readManifest(at: url)

        if let values = try? thumbnailURL.resourceValues(forKeys: [.contentModificationDateKey]),
           let thumbnailDate = values.contentModificationDate,
           thumbnailDate >= manifest.modifiedAt,
           let image = try? ImageCodec.image(at: thumbnailURL) {
            return ImagePayload(image: image)
        }

        let session = try readSession(at: url)
        let generation = generations[id] ?? UUID()
        generations[id] = generation
        // Decode edits only when the cached thumbnail actually needs regeneration.
        let source = ImagePayload(image: try ImageCodec.image(at: url.appendingPathComponent("source.png")))
        let renderer = self.renderer
        let rendered = try await CancellableWorker.run(priority: .utility) {
            try renderer.render(source: source, session: session, options: ExportOptions())
        }
        guard generations[id] == generation else { return try await thumbnail(id: id) }
        let thumbnail = try writeThumbnail(rendered.image, into: url)
        return ImagePayload(image: thumbnail)
    }

    func statistics() async -> HistoryStatistics {
        guard (try? ensureRoot()) != nil,
              let urls = try? fileManager.contentsOfDirectory(
                  at: rootURL,
                  includingPropertiesForKeys: [.isDirectoryKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return .empty
        }
        var captureCount = 0
        var totalBytes: Int64 = 0
        for url in urls {
            if url.pathExtension == "opensnapx", (try? readManifest(at: url)) != nil {
                captureCount += 1
            }
            totalBytes += byteCount(at: url)
        }
        return HistoryStatistics(captureCount: captureCount, totalBytes: totalBytes)
    }

    private func packageURL(for id: UUID) -> URL {
        rootURL.appendingPathComponent("\(id.uuidString).opensnapx", isDirectory: true)
    }

    private func ensureRoot() throws {
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }

    private func packageFallbackDate(_ url: URL) -> Date? {
        guard let values = try? url.resourceValues(forKeys: [
            .contentModificationDateKey,
            .creationDateKey
        ]) else {
            return nil
        }
        return values.contentModificationDate ?? values.creationDate
    }

    private func byteCount(at url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .fileAllocatedSizeKey,
            .totalFileAllocatedSizeKey,
            .fileSizeKey
        ]
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey]),
              values.isDirectory == true else {
            return allocatedByteCount(at: url, keys: keys)
        }
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            total += allocatedByteCount(at: fileURL, keys: keys)
        }
        return total
    }

    private func allocatedByteCount(at url: URL, keys: Set<URLResourceKey>) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: keys),
              values.isRegularFile == true else {
            return 0
        }
        return Int64(
            values.totalFileAllocatedSize
                ?? values.fileAllocatedSize
                ?? values.fileSize
                ?? 0
        )
    }

    @discardableResult
    private func writeThumbnail(_ image: CGImage, into directory: URL) throws -> CGImage {
        let thumbnail = try ImageCodec.thumbnail(from: image)
        let data = try ImageCodec.data(from: thumbnail, format: .jpeg, quality: 0.82)
        try data.write(to: directory.appendingPathComponent("thumbnail.jpg"), options: .atomic)
        return thumbnail
    }

    private func writeMetadata(_ session: CaptureSession, into directory: URL) throws {
        try encoder.encode(session.manifest)
            .write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
        try encoder.encode(session.annotations)
            .write(to: directory.appendingPathComponent("annotations.json"), options: .atomic)
        try encoder.encode(session.ocrResults)
            .write(to: directory.appendingPathComponent("ocr.json"), options: .atomic)
    }

    private func readManifest(at directory: URL) throws -> CaptureManifest {
        let manifest = try decoder.decode(
            CaptureManifest.self,
            from: Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        )
        guard manifest.schemaVersion == CaptureManifest.currentSchemaVersion,
              fileManager.fileExists(atPath: directory.appendingPathComponent("source.png").path) else {
            throw OpenSnapXError.invalidHistoryEntry
        }
        return manifest
    }

    private func readSession(at directory: URL) throws -> CaptureSession {
        let manifest = try readManifest(at: directory)
        // Annotations are required by the package format. Missing edits are
        // corruption too, not an editable empty session. Only OCR is optional.
        let annotations = try decoder.decode([Annotation].self, from: Data(contentsOf: directory.appendingPathComponent("annotations.json")))
        let ocr: [OCRResult] = try readOptional([OCRResult].self, at: directory.appendingPathComponent("ocr.json"))
        return CaptureSession(manifest: manifest, annotations: annotations, ocrResults: ocr)
    }

    private func readOptional<Value: Decodable & RangeReplaceableCollection>(_ type: Value.Type, at url: URL) throws -> Value {
        guard fileManager.fileExists(atPath: url.path) else { return Value() }
        return try decoder.decode(type, from: Data(contentsOf: url))
    }
}
