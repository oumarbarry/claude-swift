#if canImport(Network)
import Foundation
import Network
import Testing

@testable import Claude

/// A real server on this machine. It sends each reply in pieces, with a pause between them.
private final class LocalServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "server")
    private var received: [String] = []
    private var closed = 0

    init(_ pieces: [String], pause: TimeInterval = 0.2) throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [self] connection in
            connection.stateUpdateHandler = { if case .cancelled = $0 { self.closed += 1 } }
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, _ in
                self.received.append(String(decoding: data ?? Data(), as: UTF8.self))
                for (index, piece) in pieces.enumerated() {
                    self.queue.asyncAfter(deadline: .now() + pause * Double(index)) {
                        let isLast = index == pieces.count - 1
                        connection.send(
                            content: Data(piece.utf8), contentContext: isLast ? .finalMessage : .defaultMessage,
                            completion: .contentProcessed { if isLast || $0 != nil { connection.cancel() } })
                    }
                }
            }
        }
    }

    func start() async throws -> URL {
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            listener.start(queue: queue)
        }
        return URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")!
    }

    var requests: [String] { queue.sync { received } }
    deinit { listener.cancel() }
}

private func client(_ url: URL) -> ClaudeClient {
    var client = ClaudeClient(.apiKey("test-key"))
    client.baseURL = url
    client.maxRetries = 0
    return client
}

@Suite struct TransportTests {
    private let params = MessageCreateParams(model: .claudeOpus5_5, messages: [.user("Hello")], maxTokens: 100)
    private let head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n"

    private func events(_ texts: String...) -> [String] {
        let start: JSONValue = ["type": "message_start", "message": FakeServer.Reply.emptyMessage]
        let block: JSONValue = ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]
        let deltas: [JSONValue] = texts.map {
            ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": .string($0)]]
        }
        return [head + "data: \(start)\n\ndata: \(block)\n\n"] + deltas.map { "data: \($0)\n\n" }
            + ["data: {\"type\":\"message_stop\"}\n\n"]
    }

    @Test func textArrivesWhileItIsWritten() async throws {
        let server = try LocalServer(events("a", "b", "c"))
        let stream = try await client(server.start()).messages.stream(params)
        var times: [Date] = []
        for try await _ in stream.text { times.append(Date()) }
        #expect(times.count == 3)
        #expect(times[2].timeIntervalSince(times[0]) > 0.2, "the text came in one piece")
        #expect(server.requests[0].lowercased().contains("x-api-key: test-key"))
    }

    @Test func theKeyStaysWithItsHost() async throws {
        let other = try LocalServer(["HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n{}"])
        let target = try await other.start()
        let server = try LocalServer(["HTTP/1.1 307 Temporary Redirect\r\nlocation: \(target)/\r\ncontent-length: 0\r\n\r\n"])
        let client = try await client(server.start())
        _ = await #expect(throws: ClaudeError.self) { try await client.models.retrieve("a") }
        #expect(server.requests.count == 1 && other.requests.isEmpty)
    }

    @Test func cancellingEndsTheRequest() async throws {
        let server = try LocalServer(events("a", "b", "c"), pause: 5)
        let client = try await client(server.start())
        let params = params
        let task = Task { try await client.messages.stream(params).finalMessage() }
        try await Task.sleep(nanoseconds: 300_000_000)
        let start = Date()
        task.cancel()
        _ = await #expect(throws: (any Error).self) { try await task.value }
        #expect(Date().timeIntervalSince(start) < 1)
    }
}
#endif
