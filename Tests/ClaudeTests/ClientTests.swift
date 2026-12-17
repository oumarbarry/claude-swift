import ClaudeAgents
import Foundation
import Testing

@testable import Claude

private let hello = MessageCreateParams(model: .claudeOpus5_5, messages: [.user("Hello")], maxTokens: 100)

@Suite struct ClientTests {
    @Test func sendsWhatTheAPIExpects() async throws {
        var reply = FakeServer.Reply.emptyMessage.objectValue!
        reply["content"] = [["type": "text", "text": "Hi!"]]
        let server = FakeServer(.json(.object(reply)))
        var params = hello
        params.system = "Be brief."
        params.thinking = .adaptive(.init())
        params.workspaceID = "wrkspc_1"
        let message = try await server.client.messages.create(params)
        #expect(message.text == "Hi!")

        let request = server.requests[0]
        #expect(request.httpMethod == "POST" && request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "test-key")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
        #expect(request.value(forHTTPHeaderField: "anthropic-workspace-id") == "wrkspc_1")
        #expect(try server.body(0) == [
            "model": "claude-opus-5-5", "max_tokens": 100, "messages": [["role": "user", "content": "Hello"]],
            "system": "Be brief.", "thinking": ["type": "adaptive"],
        ])
    }

    @Test func retriesThenReportsTheError() async throws {
        let overloaded: JSONValue = ["type": "error", "error": ["type": "overloaded_error", "message": "Busy"]]
        let fast = ["retry-after-ms": "1", "request-id": "req_1"]
        let server = FakeServer(
            .json(overloaded, status: 529, headers: fast), .init(error: URLError(.networkConnectionLost)),
            .json(overloaded, status: 529, headers: fast))
        let error = await #expect(throws: ClaudeError.self) { try await server.client.messages.create(hello) }
        guard case .api(let api)? = error else { throw JSONMismatch("expected an API error, found \(String(describing: error))") }
        #expect(api.kind == .overloaded && api.status == 529 && api.requestID == "req_1" && api.message == "Busy")
        #expect(server.requests.count == 3)
    }

    @Test func doesNotRepeatWhatMayHaveWorked() async throws {
        let server = FakeServer(.json([:], status: 500), .json([:], status: 500))
        _ = await #expect(throws: ClaudeError.self) {
            try await server.client.beta.agents.create(.init(name: "a", model: "claude-opus-5-5"))
        }
        #expect(server.requests.count == 1)
    }

    @Test func badRequestsAreNotRetried() async throws {
        let server = FakeServer(.json(["error": ["type": "invalid_request_error", "message": "No"]], status: 400))
        _ = await #expect(throws: ClaudeError.self) { try await server.client.messages.create(hello) }
        #expect(server.requests.count == 1)
    }

    @Test func pagesFollowEachOther() async throws {
        func model(_ id: JSONValue) -> JSONValue {
            [
                "id": id, "type": "model", "display_name": id, "created_at": "2026-01-01T00:00:00Z", "max_tokens": 1,
                "max_input_tokens": 1, "capabilities": nil,
            ]
        }
        let server = FakeServer(
            .json(["data": [model("a"), model("b")], "has_more": true, "first_id": "a", "last_id": "b"]),
            .json(["data": [model("c")], "has_more": false, "first_id": "c", "last_id": "c"]))
        var ids: [String] = []
        for try await model in try await server.client.models.list(.init(limit: 2)).all { ids.append(model.id) }
        #expect(ids == ["a", "b", "c"])
        #expect(server.requests.map { $0.url!.query } == ["limit=2", "limit=2&after_id=b"])
    }

    @Test func pathsCannotEscape() async throws {
        let server = FakeServer(.json([:]))
        for id in ["", "..", ".", "..;x"] {
            _ = await #expect(throws: ClaudeError.self) { try await server.client.models.retrieve(id) }
        }
        _ = try? await server.client.models.retrieve("a/../b?c")
        #expect(server.requests.map { $0.url!.absoluteString } == ["https://api.anthropic.com/v1/models/a%2F..%2Fb%3Fc"])
    }

    @Test func betasAddUp() async throws {
        let server = FakeServer(.json([:]))
        var client = server.client
        client.headers["anthropic-beta"] = "mine"
        _ = try? await client.beta.agents.retrieve(.init(agentID: "agent_1", betas: ["other"]))
        #expect(server.requests[0].value(forHTTPHeaderField: "anthropic-beta") == "other,managed-agents-2026-04-01,mine")
        #expect(server.requests[0].url?.query == "beta=true")
    }

    @Test func uploadsAreMultipart() async throws {
        let server = FakeServer(.json([:]))
        _ = try? await server.client.files.upload(
            .init(file: Upload(Data("hi".utf8), filename: "a\"\r\nb.txt", contentType: "text/plain")))
        let body = String(decoding: server.requests[0].httpBody!, as: UTF8.self)
        #expect(body.contains("name=\"file\"; filename=\"a%22%0D%0Ab.txt\"\r\nContent-Type: text/plain\r\n\r\nhi\r\n"))
        #expect(server.requests[0].value(forHTTPHeaderField: "content-type")!.hasPrefix("multipart/form-data; boundary="))
    }

    @Test func longRepliesNeedAStream() async throws {
        let server = FakeServer()
        var params = hello
        params.maxTokens = 64_000
        _ = await #expect(throws: ClaudeError.self) { try await server.client.messages.create(params) }
        #expect(server.requests.isEmpty)
    }

    @Test func environmentNeedsACredential() {
        #expect(throws: ClaudeError.self) { try ClaudeClient(environment: ["ANTHROPIC_API_KEY": ""]) }
        #expect(throws: Never.self) { try ClaudeClient(environment: ["ANTHROPIC_AUTH_TOKEN": "t"]) }
    }
}

@Suite struct StreamTests {
    @Test(arguments: [1, 2, 3, 1000]) func anyChunkSizeGivesTheSameEvents(size: Int) async throws {
        let server = FakeServer(.events([["type": "ping"], ["type": "message_stop", "x": "é🦀"]], size: size))
        var events: [MessageStreamEvent] = []
        for try await event in try await server.client.messages.createStream(hello) { events.append(event) }
        #expect(events.count == 1 && events[0].toJSON()["x"] == "é🦀")
        #expect(try server.body(0)["stream"] == true)
    }

    @Test func textAndFinalMessage() async throws {
        let thinking: (JSONValue, [JSONValue]) = (
            ["type": "thinking", "thinking": "", "signature": ""],
            [["type": "thinking_delta", "thinking": "Hm."], ["type": "signature_delta", "signature": "abc"]]
        )
        let server = FakeServer(.message([thinking, FakeServer.Reply.text("Hel", "lo"), FakeServer.Reply.call("t", "f", "{\"b\":1,", "\"a\":2}")]))
        let stream = try await server.client.messages.stream(hello)
        var text = ""
        for try await piece in stream.text { text += piece }
        #expect(text == "Hello")
        let message = try await stream.finalMessage()
        #expect(message.text == "Hello" && message.stopReason == .endTurn)
        #expect(message.usage.outputTokens == 42 && message.usage.inputTokens == 10)
        #expect(message.content[0].toJSON() == ["type": "thinking", "thinking": "Hm.", "signature": "abc"])
        #expect(message.toolUses[0].input.description == #"{"b":1,"a":2}"#)
    }

    @Test func aLoopCanStopEarlyAndGoOn() async throws {
        let server = FakeServer(.message([FakeServer.Reply.text("a", "b", "c")]))
        let stream = try await server.client.messages.stream(hello)
        for try await _ in stream.text { break }
        #expect(stream.snapshot?.text == "a")
        #expect(try await stream.finalMessage().text == "abc")
    }

    @Test func aCutStreamIsNotAMessage() async throws {
        let server = FakeServer(.events([["type": "message_start", "message": FakeServer.Reply.emptyMessage]]))
        let stream = try await server.client.messages.stream(hello)
        _ = await #expect(throws: ClaudeError.self) { try await stream.finalMessage() }
    }

    @Test func errorsInsideAStream() async throws {
        let server = FakeServer(.events([["type": "error", "error": ["type": "overloaded_error", "message": "Busy"]]]))
        let stream = try await server.client.messages.stream(hello)
        let error = await #expect(throws: ClaudeError.self) { try await stream.finalMessage() }
        guard case .api(let api)? = error else { throw JSONMismatch("expected an API error") }
        #expect(api.kind == .overloaded && api.status == nil)
    }

    @Test func eventFormat() {
        var splitter = LineSplitter()
        var parser = EventParser()
        let text = "\u{FEFF}: note\r\nevent: a\r\ndata: 1\r\ndata:2\r\r\ndata: x\n\nevent: empty\n\n"
        let events = splitter.add(Data(text.utf8)).compactMap { parser.add($0) }
        #expect(events == [.init(name: "a", data: "1\n2"), .init(name: "", data: "x")])
    }
}

@Suite struct ToolTests {
    struct Place: Decodable, Sendable { let city: String }
    struct Storm: Error {}

    let weather = RunnableTool(
        "weather", description: "The weather", input: .object(["city": .string("A city"), "a": .integer()], optional: ["a"])
    ) { (place: Place) in
        if place.city == "Nowhere" { throw Storm() }
        // The first call ends last, so the order of the results is tested.
        if place.city == "Paris" { try await Task.sleep(nanoseconds: 20_000_000) }
        return "Sunny in \(place.city)"
    }

    @Test func runsUntilThereIsAnAnswer() async throws {
        typealias R = FakeServer.Reply
        let server = FakeServer(
            .message(
                [
                    R.call("1", "weather", #"{"city":"Paris"}"#), R.call("2", "weather", #"{"city":"Nowhere"}"#),
                    R.call("3", "missing"), R.call("4", "weather", #"{"ci"#),
                ], stop: "tool_use"),
            .message([R.text("Nice.")]))
        let answer = try await server.client.messages.run(hello, tools: [weather]).finalMessage()
        #expect(answer.text == "Nice.")

        let first = try server.body(0)["tools"]?[0]
        #expect(first?["input_schema"]?.description
            == #"{"type":"object","properties":{"city":{"type":"string","description":"A city"},"a":{"type":"integer"}},"required":["city"],"additionalProperties":false}"#)
        let messages = try server.body(1)["messages"]!.arrayValue!
        #expect(messages.map { $0["role"] } == ["user", "assistant", "user"])
        let results = messages[2]["content"]!.arrayValue!
        #expect(results.map { $0["tool_use_id"] } == ["1", "2", "3", "4"])
        #expect(results.map { $0["is_error"] } == [nil, true, true, true])
        #expect(results[0]["content"] == "Sunny in Paris")
    }

    @Test func stopsAtTheLimit() async throws {
        let call = FakeServer.Reply.message([FakeServer.Reply.call("1", "weather", #"{"city":"Paris"}"#)], stop: "tool_use")
        let server = FakeServer(call, call)
        let last = try await server.client.messages.run(hello, tools: [weather], maxReplies: 2).finalMessage()
        #expect(last.stopReason == .toolUse && server.requests.count == 2)
    }
}
