import Foundation

/// Bounds expensive image/analysis jobs and forwards cancellation to their workers.
enum CancellableWorker {
    private static let limiter = AsyncWorkLimiter(limit: 2)

    static func run<Value: Sendable>(
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try await limiter.run {
            let worker = Task.detached(priority: priority) {
                try Task.checkCancellation()
                let value = try operation()
                try Task.checkCancellation()
                return value
            }
            return try await withTaskCancellationHandler {
                let value = try await worker.value
                try Task.checkCancellation()
                return value
            } onCancel: {
                worker.cancel()
            }
        }
    }
}

actor AsyncWorkLimiter {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let limit: Int
    private var activeRequests = 0
    private var waiters: [Waiter] = []
    var queuedRequestCount: Int { waiters.count }

    init(limit: Int) { self.limit = max(1, limit) }

    func run<Value: Sendable>(_ operation: @Sendable () async throws -> Value) async throws -> Value {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if activeRequests < limit {
            activeRequests += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append(Waiter(id: id, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func release() {
        if waiters.isEmpty {
            activeRequests -= 1
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }
}
