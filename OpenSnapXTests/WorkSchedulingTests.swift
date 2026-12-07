import Foundation
import XCTest
@testable import OpenSnapX

final class WorkSchedulingTests: XCTestCase {
    func testCancelledWaiterNeverExecutesOrConsumesASlot() async throws {
        let limiter = AsyncWorkLimiter(limit: 1)
        let gate = SchedulingGate()
        let first = Task { try await limiter.run { await gate.hold(); return 1 } }
        try await waitUntil { await gate.isHolding }
        let cancelled = Task { try await limiter.run { await gate.recordExecution(); return 2 } }
        try await waitUntil { await limiter.queuedRequestCount == 1 }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled work executed")
        } catch is CancellationError { }
        let executed = await gate.executed
        XCTAssertFalse(executed)
        await gate.release()
        let firstValue = try await first.value
        XCTAssertEqual(firstValue, 1)
        let next = try await limiter.run { 3 }
        XCTAssertEqual(next, 3)
    }

    func testWorkerObservesCancellationDuringOperation() async throws {
        let gate = BlockingWorkerGate()
        let task = Task { try await CancellableWorker.run { gate.run() } }
        try await waitUntil { gate.hasStarted() }
        task.cancel()
        gate.release.signal()
        do {
            _ = try await task.value
            XCTFail("Cancelled worker returned a value")
        } catch is CancellationError { }
    }
}

func waitUntil(_ condition: @escaping @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !(await condition()) {
        guard ContinuousClock.now < deadline else {
            XCTFail("Timed out waiting for test state")
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private actor SchedulingGate {
    private(set) var isHolding = false
    private(set) var executed = false
    private var continuation: CheckedContinuation<Void, Never>?
    func hold() async {
        isHolding = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
    func recordExecution() { executed = true }
}

private final class BlockingWorkerGate: @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var started = false
    func hasStarted() -> Bool { lock.withLock { started } }
    func run() -> Int {
        lock.withLock { started = true }
        _ = release.wait(timeout: .now() + 5)
        return 1
    }
}
