import Foundation

@testable import Claude

/// Answers requests from a list, and keeps what was sent.
final class FakeServer: HTTPTransport, @unchecked Sendable {
    struct Reply {
        var status = 200
        var headers: [String: String] = [:]
        var chunks: [Data] = []
        var error: URLError?
    }
    private let lock = NSLock()
    private var replies: [Reply]
    private var sent: [URLRequest] = []

    init(_ replies: Reply...) { self.replies = replies }

    var requests: [URLRequest] { lock.withLock { sent } }
    func body(_ index: Int) throws -> JSONValue { try JSONValue(parsing: requests[index].httpBody ?? Data()) }

    func send(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        let reply = lock.withLock {
            sent.append(request)
            return replies.removeFirst()
        }
        if let error = reply.error { throw error }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!
        return (
            response,
            AsyncThrowingStream { continuation in
                for chunk in reply.chunks { continuation.yield(chunk) }
                continuation.finish()
            }
        )
    }

    var client: ClaudeClient {
        var client = ClaudeClient(.apiKey("test-key"))
        client.transport = self
        return client
    }
}

extension FakeServer.Reply {
    static func json(_ json: JSONValue, status: Int = 200, headers: [String: String] = [:]) -> Self {
        .init(status: status, headers: headers, chunks: [json.data])
    }

    /// Server-sent events, cut into pieces of `size` bytes to test every boundary.
    static func events(_ events: [JSONValue], size: Int = 7) -> Self {
        let text = events.map { "event: \($0["type"]!.stringValue!)\ndata: \($0)\n\n" }.joined()
        let bytes = Array(text.utf8)
        return .init(chunks: stride(from: 0, to: bytes.count, by: size).map { Data(bytes[$0..<min($0 + size, bytes.count)]) })
    }

    static func message(_ blocks: [(start: JSONValue, deltas: [JSONValue])], stop: JSONValue = "end_turn") -> Self {
        var all: [JSONValue] = [
            ["type": "message_start", "message": emptyMessage], ["type": "ping"],
        ]
        for (index, block) in blocks.enumerated() {
            let index = JSONValue.number(.init(index))
            all.append(["type": "content_block_start", "index": index, "content_block": block.start])
            for delta in block.deltas { all.append(["type": "content_block_delta", "index": index, "delta": delta]) }
            all.append(["type": "content_block_stop", "index": index])
        }
        all.append([
            "type": "message_delta", "delta": ["stop_reason": stop, "stop_sequence": nil], "usage": ["output_tokens": 42],
        ])
        all.append(["type": "message_stop"])
        return .events(all)
    }

    static let emptyMessage: JSONValue = [
        "id": "msg_test", "type": "message", "role": "assistant", "model": "claude-opus-5-5", "content": [],
        "stop_reason": nil, "stop_sequence": nil, "usage": ["input_tokens": 10, "output_tokens": 1],
    ]

    static func text(_ pieces: String...) -> (start: JSONValue, deltas: [JSONValue]) {
        (["type": "text", "text": ""], pieces.map { ["type": "text_delta", "text": .string($0)] })
    }

    static func call(_ id: String, _ name: String, _ input: String...) -> (start: JSONValue, deltas: [JSONValue]) {
        (
            ["type": "tool_use", "id": .string(id), "name": .string(name), "input": [:]],
            input.map { ["type": "input_json_delta", "partial_json": .string($0)] }
        )
    }
}
