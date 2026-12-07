import Darwin
import Foundation
import OSLog

@MainActor
final class UnixSocketMCPServer: MCPServer {
    /// Shared rendezvous location outside the sandbox container. The container
    /// pointer file is unreadable to other processes on systems that gate
    /// cross-container reads (Tahoe returns EPERM even for the file owner),
    /// which made MCP undiscoverable. This path is world-traversable so CLI
    /// clients need no Full Disk Access; the socket itself stays 0600 and the
    /// server still verifies the peer UID on accept.
    static let sharedRendezvousDirectoryName = "io.github.alan13367.OpenSnapX"
    // Canonical path: /tmp is a symlink to /private/tmp and sandbox
    // temporary-exception matching is literal, so requesting /tmp/... does not
    // match and bind(2) fails with EPERM. Clients may use either spelling.
    static let sharedRendezvousParentPath = "/private/tmp"

    /// Fixed per-user socket path computable without reading any file.
    /// Requires the temporary-exception entitlement for the shared directory.
    static func sharedSocketURL(uid: uid_t = getuid()) -> URL {
        URL(
            fileURLWithPath: "\(sharedRendezvousParentPath)/\(sharedRendezvousDirectoryName)/mcp-\(uid).sock",
            isDirectory: false
        )
    }

    /// Creates the shared rendezvous directory (mode 0700) when the sandbox
    /// permits it. Returns nil otherwise so the caller falls back to the
    /// container temp dir (previous behavior).
    static func ensureSharedRendezvousDirectory(
        parentPath: String = sharedRendezvousParentPath,
        directoryName: String = sharedRendezvousDirectoryName,
        fileManager: FileManager = .default
    ) -> URL? {
        let directory = URL(fileURLWithPath: "\(parentPath)/\(directoryName)", isDirectory: true)
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            // Harden pre-existing directories (e.g. created before 0700 was set).
            // Ignored when owned by another user — writability check below catches that.
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            guard fileManager.isWritableFile(atPath: directory.path) else { return nil }
            return directory
        } catch {
            return nil
        }
    }

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "OpenSnapX", category: "MCP")
    private let toolHandler: any MCPToolHandling
    private let fileManager: FileManager
    private let overrideSocketDirectory: URL?
    private let pointerURL: URL

    private var listener: MCPUnixSocketListener?
    private var generation: UUID?

    private(set) var status = MCPServerStatus()
    var onStatusChange: (@MainActor (MCPServerStatus) -> Void)?

    init(
        toolHandler: any MCPToolHandling,
        fileManager: FileManager = .default,
        socketDirectory: URL? = nil,
        pointerURL: URL? = nil
    ) {
        self.toolHandler = toolHandler
        self.fileManager = fileManager
        self.overrideSocketDirectory = socketDirectory
        self.pointerURL = pointerURL ?? Self.defaultPointerURL(fileManager: fileManager)
    }

    func start() {
        guard listener == nil else { return }
        setStatus(MCPServerStatus(phase: .starting))
        let generation = UUID()
        self.generation = generation

        do {
            let socketURL: URL
            if let overrideSocketDirectory {
                // Explicit override (tests): unique name avoids collisions.
                socketURL = overrideSocketDirectory.appendingPathComponent(
                    "opensnapx-mcp-\(generation.uuidString.prefix(12)).sock",
                    isDirectory: false
                )
            } else if let shared = Self.ensureSharedRendezvousDirectory(fileManager: fileManager) {
                // Production: fixed per-user path — clients compute it directly.
                socketURL = shared.appendingPathComponent("mcp-\(getuid()).sock", isDirectory: false)
                logger.info("Local MCP socket at shared path \(socketURL.path, privacy: .public)")
            } else {
                // Sandbox denied the shared directory: container fallback (previous behavior).
                socketURL = fileManager.temporaryDirectory.appendingPathComponent(
                    "mcp-\(getuid()).sock",
                    isDirectory: false
                )
                logger.info("Shared MCP rendezvous unavailable; using container fallback")
            }
            let listener = try MCPUnixSocketListener(socketURL: socketURL, toolHandler: toolHandler)
            listener.onStatusChange = { [weak self] clients, activeRequests in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.setStatus(MCPServerStatus(
                        phase: .listening,
                        connectedClients: clients,
                        activeRequests: activeRequests
                    ))
                }
            }
            listener.onFailure = { [weak self] message in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.fail(message)
                }
            }
            do {
                try listener.start()
            } catch let step as MCPServerTransportError {
                throw step
            } catch {
                throw MCPServerTransportError.step("listen \(socketURL.path)", underlying: error)
            }
            self.listener = listener
            do {
                try publishSocketPath(socketURL.path)
            } catch {
                throw MCPServerTransportError.step("publish \(pointerURL.path)", underlying: error)
            }
            setStatus(MCPServerStatus(phase: .listening))
            logger.info("Local MCP server started")
        } catch {
            fail(error.localizedDescription)
        }
    }

    func stop() {
        generation = nil
        listener?.stop()
        listener = nil
        try? fileManager.removeItem(at: pointerURL)
        setStatus(MCPServerStatus(phase: .stopped))
        logger.info("Local MCP server stopped")
    }

    static func defaultPointerURL(fileManager: FileManager = .default) -> URL {
        let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return applicationSupport
            .appendingPathComponent("OpenSnapX", isDirectory: true)
            .appendingPathComponent("MCP", isDirectory: true)
            .appendingPathComponent("socket-path", isDirectory: false)
    }

    private func publishSocketPath(_ path: String) throws {
        let directory = pointerURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(path.utf8).write(to: pointerURL, options: .atomic)
        guard chmod(pointerURL.path, S_IRUSR | S_IWUSR) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func fail(_ message: String) {
        generation = nil
        listener?.stop()
        listener = nil
        try? fileManager.removeItem(at: pointerURL)
        setStatus(MCPServerStatus(phase: .failed(message)))
        logger.error("Local MCP server failed: \(message, privacy: .public)")
    }

    private func setStatus(_ status: MCPServerStatus) {
        self.status = status
        onStatusChange?(status)
    }
}

private final class MCPUnixSocketListener: @unchecked Sendable {
    static let maximumRequestBytes = 1_024 * 1_024
    static let maximumPendingMessagesPerConnection = 32
    static let maximumConnections = 8

    private let socketURL: URL
    private let toolHandler: any MCPToolHandling
    private let queue = DispatchQueue(label: "io.github.alan13367.OpenSnapX.mcp.listener", qos: .userInitiated)

    private var listenerDescriptor: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var connections: [ObjectIdentifier: MCPUnixConnection] = [:]
    private var activeRequests = 0
    private var stopped = false

    var onStatusChange: (@Sendable (Int, Int) -> Void)?
    var onFailure: (@Sendable (String) -> Void)?

    init(socketURL: URL, toolHandler: any MCPToolHandling) throws {
        self.socketURL = socketURL
        self.toolHandler = toolHandler
        guard socketURL.path.utf8.count < Self.maximumUnixPathBytes else {
            throw MCPServerTransportError.socketPathTooLong
        }
    }

    func start() throws {
        try? FileManager.default.removeItem(at: socketURL)
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw currentPOSIXError() }
        listenerDescriptor = descriptor

        do {
            var address = sockaddr_un()
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            address.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(socketURL.path.utf8)
            withUnsafeMutableBytes(of: &address.sun_path) { destination in
                destination.initializeMemory(as: UInt8.self, repeating: 0)
                destination.copyBytes(from: pathBytes)
            }
            let bindResult = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindResult == 0 else {
                throw MCPServerTransportError.step("bind \(socketURL.path)", underlying: currentPOSIXError())
            }
            guard chmod(socketURL.path, S_IRUSR | S_IWUSR) == 0 else {
                throw MCPServerTransportError.step("chmod \(socketURL.path)", underlying: currentPOSIXError())
            }
            guard Darwin.listen(descriptor, SOMAXCONN) == 0 else {
                throw MCPServerTransportError.step("listen \(socketURL.path)", underlying: currentPOSIXError())
            }
            let flags = fcntl(descriptor, F_GETFL)
            guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw currentPOSIXError()
            }

            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptConnections() }
            source.setCancelHandler { Darwin.close(descriptor) }
            acceptSource = source
            source.resume()
        } catch {
            if acceptSource == nil, descriptor >= 0 { Darwin.close(descriptor) }
            listenerDescriptor = -1
            try? FileManager.default.removeItem(at: socketURL)
            throw error
        }
    }

    func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            acceptSource?.cancel()
            acceptSource = nil
            listenerDescriptor = -1
            let currentConnections = Array(connections.values)
            connections.removeAll()
            currentConnections.forEach { $0.close() }
            activeRequests = 0
            try? FileManager.default.removeItem(at: socketURL)
        }
    }

    private func acceptConnections() {
        guard !stopped else { return }
        while true {
            let descriptor = Darwin.accept(listenerDescriptor, nil, nil)
            if descriptor < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                if errno == EINTR { continue }
                onFailure?(currentPOSIXError().localizedDescription)
                return
            }

            guard connections.count < Self.maximumConnections else {
                Darwin.close(descriptor)
                continue
            }

            var peerUserID: uid_t = 0
            var peerGroupID: gid_t = 0
            guard getpeereid(descriptor, &peerUserID, &peerGroupID) == 0,
                  peerUserID == getuid() else {
                Darwin.close(descriptor)
                continue
            }

            let connectionFlags = fcntl(descriptor, F_GETFL)
            if connectionFlags >= 0 {
                _ = fcntl(descriptor, F_SETFL, connectionFlags & ~O_NONBLOCK)
            }
            let connection = MCPUnixConnection(
                descriptor: descriptor,
                maximumRequestBytes: Self.maximumRequestBytes,
                maximumPendingMessages: Self.maximumPendingMessagesPerConnection,
                toolHandler: toolHandler,
                onToolActivity: { [weak self] active in
                    self?.queue.async { [weak self] in
                        guard let self, !self.stopped else { return }
                        self.activeRequests = max(0, self.activeRequests + (active ? 1 : -1))
                        self.reportStatus()
                    }
                }
            )
            let identifier = ObjectIdentifier(connection)
            connection.onClose = { [weak self, weak connection] in
                self?.queue.async { [weak self, weak connection] in
                    guard let self, let connection else { return }
                    self.connections.removeValue(forKey: ObjectIdentifier(connection))
                    self.reportStatus()
                }
            }
            connections[identifier] = connection
            connection.start()
            reportStatus()
        }
    }

    private func reportStatus() {
        onStatusChange?(connections.count, activeRequests)
    }

    private static var maximumUnixPathBytes: Int {
        var address = sockaddr_un()
        return withUnsafeBytes(of: &address.sun_path) { $0.count }
    }

    private func currentPOSIXError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

/// All descriptor I/O and final closure belong to `queue`. At most two responses
/// are generated/delivered globally, each bounded to 192 MiB of serialized output.
final class MCPUnixConnection: @unchecked Sendable {
    static let maximumResponseBytes = 192 * 1024 * 1024
    private static let responseCapacity = AsyncWorkLimiter(limit: 2)

    private let descriptor: Int32
    private let maximumRequestBytes: Int
    private let maximumPendingMessages: Int
    private let maximumResponseBytes: Int
    private let writeIdleTimeout: TimeInterval
    private let queue: DispatchQueue
    private let session: MCPClientSession
    private let stateLock = NSLock()
    private var closed = false
    private var queuedWriteBytes = 0
    var outstandingWriteBytes: Int { stateLock.withLock { queuedWriteBytes } }

    private var source: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var writeTimer: DispatchSourceTimer?
    private var response: Data?
    private var responseOffset = 0
    private var writeContinuation: CheckedContinuation<Void, Error>?
    private var buffer = Data()
    private var pendingMessages: [Data] = []
    private var processingTask: Task<Void, Never>?
    private var processingGeneration: UInt64 = 0
    var onClose: (@Sendable () -> Void)?

    init(descriptor: Int32, maximumRequestBytes: Int, maximumPendingMessages: Int,
         toolHandler: any MCPToolHandling, onToolActivity: @escaping @Sendable (Bool) -> Void,
         maximumResponseBytes: Int = MCPUnixConnection.maximumResponseBytes,
         writeIdleTimeout: TimeInterval = 30) {
        self.descriptor = descriptor
        self.maximumRequestBytes = maximumRequestBytes
        self.maximumPendingMessages = maximumPendingMessages
        self.maximumResponseBytes = maximumResponseBytes
        self.writeIdleTimeout = writeIdleTimeout
        queue = DispatchQueue(label: "io.github.alan13367.OpenSnapX.mcp.connection.\(descriptor)")
        session = MCPClientSession(toolHandler: toolHandler, onToolActivity: onToolActivity)
        var noSigPipe: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    }

    func start() {
        // MSG_DONTWAIT alone does not prevent blocking AF_UNIX sends on macOS.
        // A blocked writer would also prevent this queue from delivering its timeout.
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            stateLock.withLock { closed = true }
            Darwin.close(descriptor)
            onClose?()
            onClose = nil
            return
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailableBytes() }
        source.setCancelHandler { [descriptor] in Darwin.close(descriptor) }
        self.source = source
        source.resume()
    }

    func close() {
        let shouldClose = stateLock.withLock {
            if closed { return false }
            closed = true
            return true
        }
        if shouldClose { queue.async { [self] in finishClosing() } }
    }

    private func finishClosing() {
        _ = Darwin.shutdown(descriptor, SHUT_RDWR)
        writeSource?.cancel()
        writeSource = nil
        writeTimer?.cancel()
        writeTimer = nil
        response = nil
        stateLock.withLock { queuedWriteBytes = 0 }
        writeContinuation?.resume(throwing: CancellationError())
        writeContinuation = nil
        processingGeneration &+= 1
        processingTask?.cancel()
        processingTask = nil
        pendingMessages.removeAll()
        buffer.removeAll(keepingCapacity: false)
        // This queue has quiesced every writer before the read source closes the FD.
        source?.cancel()
        source = nil
        onClose?()
        onClose = nil
    }

    private var isClosed: Bool { stateLock.withLock { closed } }

    private func readAvailableBytes() {
        guard !isClosed else { return }
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        while !isClosed {
            let count = Darwin.recv(descriptor, &bytes, bytes.count, MSG_DONTWAIT)
            if count > 0 {
                buffer.append(bytes, count: count)
                guard processCompleteLines(), buffer.count <= maximumRequestBytes else { close(); return }
            } else if count == 0 { close(); return }
            else if errno == EINTR { continue }
            else if errno == EAGAIN || errno == EWOULDBLOCK { return }
            else { close(); return }
        }
    }

    private func processCompleteLines() -> Bool {
        while let newline = buffer.firstIndex(of: 0x0A) {
            var line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            if line.last == 0x0D { line.removeLast() }
            guard !line.isEmpty else { continue }
            guard line.count <= maximumRequestBytes,
                  pendingMessages.count + (processingTask == nil ? 0 : 1) < maximumPendingMessages else { return false }
            pendingMessages.append(line)
            startNextMessageIfNeeded()
        }
        return true
    }

    private func startNextMessageIfNeeded() {
        guard processingTask == nil, !pendingMessages.isEmpty, !isClosed else { return }
        let line = pendingMessages.removeFirst()
        processingGeneration &+= 1
        let generation = processingGeneration
        processingTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Self.responseCapacity.run {
                    try Task.checkCancellation()
                    if let response = await self.session.handle(line) {
                        try Task.checkCancellation()
                        try await self.send(response)
                    }
                }
            } catch { self.close() }
            self.queue.async { [weak self] in
                guard let self, self.processingGeneration == generation, self.processingTask != nil else { return }
                self.processingTask = nil
                self.startNextMessageIfNeeded()
            }
        }
    }

    private func send(_ data: Data) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    guard !isClosed, data.count <= maximumResponseBytes else {
                        continuation.resume(throwing: CancellationError())
                        close()
                        return
                    }
                    response = data
                    responseOffset = 0
                    writeContinuation = continuation
                    stateLock.withLock { queuedWriteBytes = data.count + 1 }
                    flushResponse()
                }
            }
        } onCancel: { self.close() }
    }

    private func flushResponse() {
        guard let response, !isClosed else { return }
        let initialOffset = responseOffset
        while !isClosed {
            let count: Int
            if responseOffset < response.count {
                count = response.withUnsafeBytes {
                    Darwin.send(descriptor, $0.baseAddress!.advanced(by: responseOffset), response.count - responseOffset, MSG_DONTWAIT)
                }
            } else {
                var newline: UInt8 = 0x0A
                count = Darwin.send(descriptor, &newline, 1, MSG_DONTWAIT)
                if count == 1 { finishResponse(); return }
            }
            if count > 0 { responseOffset += count }
            else if count < 0, errno == EINTR { continue }
            else if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                awaitWritable(madeProgress: responseOffset > initialOffset)
                return
            } else { close(); return }
        }
    }

    private func awaitWritable(madeProgress: Bool) {
        let startsTimer = writeTimer == nil
        if writeSource == nil {
            let source = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
            source.setEventHandler { [weak self] in self?.flushResponse() }
            writeSource = source
            source.resume()
        }
        if writeTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.close() }
            writeTimer = timer
            timer.resume()
        }
        if startsTimer || madeProgress { writeTimer?.schedule(deadline: .now() + writeIdleTimeout) }
    }

    private func finishResponse() {
        writeSource?.cancel()
        writeSource = nil
        writeTimer?.cancel()
        writeTimer = nil
        response = nil
        stateLock.withLock { queuedWriteBytes = 0 }
        writeContinuation?.resume()
        writeContinuation = nil
    }
}

private enum MCPServerTransportError: LocalizedError {
    case socketPathTooLong
    case step(String, underlying: Error)

    var errorDescription: String? {
        switch self {
        case .socketPathTooLong:
            "The local MCP socket path is too long for macOS."
        case let .step(step, underlying: underlying):
            "MCP \(step) failed: \((underlying as NSError).localizedDescription)"
        }
    }
}
