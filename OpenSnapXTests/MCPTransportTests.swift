import Darwin
import Foundation
import XCTest
@testable import OpenSnapX

final class MCPTransportTests: XCTestCase {
    func testSlowReaderAppliesBackpressureAndDoesNotBlockAnotherClient() async throws {
        let pair = try socketPair()
        defer { Darwin.close(pair.client) }
        let handler = LargeReplyHandler()
        let connection = MCPUnixConnection(descriptor: pair.server, maximumRequestBytes: 1_024_000,
                                           maximumPendingMessages: 32, toolHandler: handler, onToolActivity: { _ in },
                                           maximumResponseBytes: 4 * 1024 * 1024, writeIdleTimeout: 1)
        let closed = expectation(description: "Stalled client closed")
        closed.assertForOverFulfill = true
        connection.onClose = { closed.fulfill() }
        connection.start()
        defer { connection.close() }
        try send(initializedCalls(count: 12), to: pair.client)
        try await waitUntil { await handler.calls == 1 && connection.outstandingWriteBytes > 0 }
        try await Task.sleep(for: .milliseconds(30))
        let calls = await handler.calls
        XCTAssertEqual(calls, 1, "Processing must wait for delivery, not enqueue unlimited replies")
        XCTAssertLessThanOrEqual(connection.outstandingWriteBytes, 4 * 1024 * 1024 + 1)

        let healthyPair = try socketPair()
        defer { Darwin.close(healthyPair.client) }
        let healthy = MCPUnixConnection(descriptor: healthyPair.server, maximumRequestBytes: 1024,
                                        maximumPendingMessages: 4, toolHandler: handler, onToolActivity: { _ in })
        healthy.start()
        defer { healthy.close() }
        try send("{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"ping\"}\n", to: healthyPair.client)
        let reply = try await readLine(from: healthyPair.client)
        let object = try JSONDecoder().decode(JSONValue.self, from: reply)
        XCTAssertEqual(object.objectValue?["id"], .integer(99))
        await fulfillment(of: [closed], timeout: 3)
        XCTAssertEqual(connection.outstandingWriteBytes, 0)
        connection.close()
    }

    func testOversizedResponseClosesConnectionWithoutQueuingIt() async throws {
        let pair = try socketPair()
        defer { Darwin.close(pair.client) }
        let connection = MCPUnixConnection(descriptor: pair.server, maximumRequestBytes: 1024,
                                           maximumPendingMessages: 8, toolHandler: LargeReplyHandler(), onToolActivity: { _ in },
                                           maximumResponseBytes: 1024)
        let closed = expectation(description: "Oversized response rejected")
        connection.onClose = { closed.fulfill() }
        connection.start()
        try send(initializedCalls(count: 1), to: pair.client)
        await fulfillment(of: [closed], timeout: 3)
        XCTAssertEqual(connection.outstandingWriteBytes, 0)
    }

    private func socketPair() throws -> (server: Int32, client: Int32) {
        var descriptors: [Int32] = [0, 0]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
        return (descriptors[0], descriptors[1])
    }

    private func initializedCalls(count: Int) -> String {
        let initialize = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"Tests\",\"version\":\"1\"}}}\n"
        let notification = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n"
        return initialize + notification + (0..<count).map {
            "{\"jsonrpc\":\"2.0\",\"id\":\($0 + 2),\"method\":\"tools/call\",\"params\":{\"name\":\"large\",\"arguments\":{}}}\n"
        }.joined()
    }

    private func send(_ string: String, to descriptor: Int32) throws {
        let data = Data(string.utf8)
        let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress!, $0.count) }
        guard written == data.count else { throw POSIXError(.EIO) }
    }

    private func readLine(from descriptor: Int32) async throws -> Data {
        var result = Data()
        var bytes = [UInt8](repeating: 0, count: 1024)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            let count = Darwin.recv(descriptor, &bytes, bytes.count, MSG_DONTWAIT)
            if count > 0 {
                result.append(bytes, count: count)
                if let newline = result.firstIndex(of: 0x0A) { return Data(result[..<newline]) }
            } else if count == 0 { throw POSIXError(.ECONNRESET) }
            else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { throw POSIXError(.EIO) }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw POSIXError(.ETIMEDOUT)
    }
}

private actor LargeReplyHandler: MCPToolHandling {
    nonisolated let toolDefinitions = [MCPToolDefinition(name: "large", title: "Large test reply", description: "Transport fixture", inputSchema: .object(["type": .string("object")]), outputSchema: nil)]
    private(set) var calls = 0
    func callTool(name: String, arguments: [String: JSONValue]) async -> MCPToolCallResult {
        calls += 1
        return .success(structuredContent: .object(["ok": .bool(true)]), textContent: String(repeating: "x", count: 2 * 1024 * 1024))
    }
}
