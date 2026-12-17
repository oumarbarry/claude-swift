import Foundation

/// A reply of the model while it is being written.
///
///     let stream = try await client.messages.stream(params)
///     for try await text in stream.text { print(text, terminator: "") }
///     let message = try await stream.finalMessage()
///
/// Read the events, the text, or only the final message. The message is complete after any of these.
public final class MessageStream<Event: JSONConvertible, Message: JSONConvertible>: AsyncSequence, @unchecked Sendable {
    public typealias Element = Event

    private let events: EventStream<Event>
    private let lock = NSLock()
    private var accumulator = MessageAccumulator()
    private var iterator: EventStream<Event>.AsyncIterator?

    init(_ events: EventStream<Event>) {
        self.events = events
        iterator = events.makeAsyncIterator()
    }

    public var requestID: String? { events.requestID }

    /// What has arrived so far, for example to redraw a view. `nil` before the first event.
    public var snapshot: Message? {
        lock.withLock { accumulator.message }.flatMap { try? Message(json: $0) }
    }

    /// Reads the rest of the reply and returns all of it.
    public func finalMessage() async throws -> Message {
        for try await _ in self {}
        let (json, isComplete) = lock.withLock { (accumulator.message, accumulator.isComplete) }
        guard let json, isComplete else {
            throw ClaudeError.decoding(reason: "the stream ended before the message did", requestID: requestID)
        }
        do { return try Message(json: json) } catch {
            throw ClaudeError.decoding(reason: String(describing: error), requestID: requestID)
        }
    }

    public struct AsyncIterator: AsyncIteratorProtocol {
        let stream: MessageStream
        public mutating func next() async throws -> Event? { try await stream.next() }
    }
    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(stream: self) }

    /// Loops over one stream continue where the previous one stopped, so they share the iterator.
    private func next() async throws -> Event? {
        guard var iterator = lock.withLock({ () -> EventStream<Event>.AsyncIterator? in
            defer { self.iterator = nil }
            return self.iterator
        }) else {
            // Either the stream is over, or another task is reading it.
            if lock.withLock({ accumulator.isComplete || isOver }) { return nil }
            throw ClaudeError.invalidRequest("two tasks cannot read one MessageStream at the same time")
        }
        do {
            let event = try await iterator.next()
            lock.withLock {
                if let event { accumulator.add(event.toJSON()) } else { isOver = true }
                self.iterator = event == nil ? nil : iterator
            }
            return event
        } catch {
            lock.withLock { isOver = true }
            throw error
        }
    }
    private var isOver = false

    /// Only the new pieces of text.
    public var text: TextPieces { TextPieces(stream: self) }

    public struct TextPieces: AsyncSequence, Sendable {
        public typealias Element = String
        let stream: MessageStream
        public struct AsyncIterator: AsyncIteratorProtocol {
            let stream: MessageStream
            public mutating func next() async throws -> String? {
                while let event = try await stream.next() {
                    let json = event.toJSON()
                    if json["type"] == "content_block_delta", json["delta"]?["type"] == "text_delta",
                        let text = json["delta"]?["text"]?.stringValue
                    {
                        return text
                    }
                }
                return nil
            }
        }
        public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(stream: stream) }
    }
}

/// Puts a message together from its events. It works on JSON, so one version serves the stable and the
/// beta types, and fields that the types lack survive.
struct MessageAccumulator {
    fileprivate struct Block {
        var json: JSONObject
        /// Text that grows, by the field it belongs to.
        var pieces: [String: String] = [:]
        var input = ""
        var citations: [JSONValue] = []
    }

    private var base: JSONObject?
    private var blocks: [Block] = []
    private(set) var isComplete = false

    mutating func add(_ event: JSONValue) {
        switch event["type"]?.stringValue {
        case "message_start":
            self = Self()
            base = event["message"]?.objectValue
        case "content_block_start":
            guard let block = event["content_block"]?.objectValue else { return }
            blocks.append(Block(json: block))
            // Another model goes on with the reply.
            if block["type"] == "fallback", let model = block["to"]?["model"] { base?["model"] = model }
        case "content_block_delta":
            guard let index = event["index"]?.intValue, blocks.indices.contains(index), let delta = event["delta"]
            else { return }
            switch delta["type"]?.stringValue {
            case "text_delta": blocks[index].append(delta, "text")
            case "thinking_delta": blocks[index].append(delta, "thinking")
            case "signature_delta": blocks[index].append(delta, "signature")
            case "input_json_delta": blocks[index].input += delta["partial_json"]?.stringValue ?? ""
            case "citations_delta": if let citation = delta["citation"] { blocks[index].citations.append(citation) }
            case "compaction_delta":
                for (key, value) in delta.objectValue ?? [:] where key != "type" { blocks[index].json[key] = value }
            default: break
            }
        case "message_delta":
            var usage = base?["usage"]?.objectValue ?? [:]
            Self.merge(event["usage"], into: &usage)
            base?["usage"] = .object(usage)
            guard base != nil else { return }
            Self.merge(event["delta"], into: &base!)
            for (key, value) in event.objectValue ?? [:] where !["type", "usage", "delta"].contains(key) && !value.isNull {
                base![key] = value
            }
        case "message_stop":
            isComplete = true
        default: break
        }
    }

    private static func merge(_ from: JSONValue?, into fields: inout JSONObject) {
        for (key, value) in from?.objectValue ?? [:] where !value.isNull || key.hasPrefix("stop_") { fields[key] = value }
    }

    var message: JSONValue? {
        guard var message = base else { return nil }
        message["content"] = .array(blocks.map(\.finished))
        return .object(message)
    }
}

fileprivate extension MessageAccumulator.Block {
    mutating func append(_ delta: JSONValue, _ field: String) {
        pieces[field, default: json[field]?.stringValue ?? ""] += delta[field]?.stringValue ?? ""
    }

    var finished: JSONValue {
        var json = json
        for (field, text) in pieces { json[field] = .string(text) }
        if !citations.isEmpty { json["citations"] = .array((json["citations"]?.arrayValue ?? []) + citations) }
        if !input.isEmpty {
            // Cut off by `max_tokens`, or written wrongly. The other SDKs mark it the same way.
            let parsed = try? JSONValue(parsing: input)
            json["input"] = parsed?.objectValue != nil ? parsed : ["INVALID_JSON": .string(input)]
        }
        return .object(json)
    }
}

extension MessagesResource {
    /// Sends the same request as ``create(_:)``, and returns the reply while it is being written.
    public func stream(_ params: MessageCreateParams) async throws -> MessageStream<MessageStreamEvent, Message> {
        MessageStream(try await createStream(params))
    }
}

extension BetaMessagesResource {
    /// Sends the same request as ``create(_:)``, and returns the reply while it is being written.
    public func stream(
        _ params: BetaMessageCreateParams
    ) async throws -> MessageStream<BetaMessageStreamEvent, BetaMessage> {
        MessageStream(try await createStream(params))
    }
}
