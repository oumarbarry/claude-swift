import Foundation

/// A tool that runs in this program.
///
///     struct Place: Decodable { let city: String }
///     let weather = RunnableTool(
///         "get_weather", description: "The weather in a city.",
///         input: .object(["city": .string("Such as Paris")])
///     ) { (place: Place) in try await forecast(for: place.city) }
public struct RunnableTool: Sendable {
    /// What the model is told about the tool. Set more here, such as `strict`.
    public var definition: Tool
    let run: @Sendable (JSONValue) async throws -> ToolResultBlockParamContent

    /// The most general form: the tool reads its input as JSON, and may return images.
    public init(_ definition: Tool, run: @escaping @Sendable (JSONValue) async throws -> ToolResultBlockParamContent) {
        (self.definition, self.run) = (definition, run)
    }

    public init<Input: Decodable & Sendable>(
        _ name: String, description: String, input: JSONSchema = .object([:]),
        run: @escaping @Sendable (Input) async throws -> String
    ) {
        self.init(Tool(inputSchema: .init(input), name: name, description: description)) { json in
            .text(try await run(JSONDecoder().decode(Input.self, from: json.data)))
        }
    }
}

/// The part of JSON Schema that tools need.
public struct JSONSchema: Sendable {
    public let json: JSONValue
    public init(_ json: JSONValue) { self.json = json }

    private static func typed(_ type: JSONValue, _ description: String?, _ more: JSONObject = [:]) -> Self {
        var fields: JSONObject = ["type": type]
        if let description { fields["description"] = .string(description) }
        for (key, value) in more { fields[key] = value }
        return Self(.object(fields))
    }

    public static func string(_ description: String? = nil, oneOf values: [String]? = nil) -> Self {
        typed("string", description, values.map { ["enum": .array($0.map(JSONValue.string))] } ?? [:])
    }
    public static func integer(_ description: String? = nil) -> Self { typed("integer", description) }
    public static func number(_ description: String? = nil) -> Self { typed("number", description) }
    public static func boolean(_ description: String? = nil) -> Self { typed("boolean", description) }
    public static func array(of items: Self, _ description: String? = nil) -> Self {
        typed("array", description, ["items": items.json])
    }
    /// The model fills in the properties in this order. All are required, except the ones in `optional`.
    public static func object(
        _ properties: OrderedMap<JSONSchema>, optional: Set<String> = [], _ description: String? = nil
    ) -> Self {
        var schemas = JSONObject()
        for (name, schema) in properties { schemas[name] = schema.json }
        let required = properties.keys.filter { !optional.contains($0) }.map(JSONValue.string)
        return typed(
            "object", description,
            ["properties": .object(schemas), "required": .array(required), "additionalProperties": false])
    }
}

extension ToolInputSchema {
    public init(_ schema: JSONSchema) {
        self.init(properties: schema.json["properties"], required: schema.json["required"]?.arrayValue?.compactMap(\.stringValue))
        for (key, value) in schema.json.objectValue ?? [:] where !["type", "properties", "required"].contains(key) {
            unknownFields[key] = value
        }
    }
}

/// A conversation in which the model calls tools until it has an answer. Each item is one reply.
public struct ToolRunner: AsyncSequence, Sendable {
    public typealias Element = Message
    let messages: MessagesResource
    let params: MessageCreateParams
    let tools: [RunnableTool]
    let maxReplies: Int

    /// Runs to the end, and returns the last reply.
    public func finalMessage() async throws -> Message {
        var last: Message?
        for try await message in self { last = message }
        guard let last else { throw ClaudeError.invalidRequest("maxReplies must be at least 1") }
        return last
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(runner: self, params: params) }

    public struct AsyncIterator: AsyncIteratorProtocol {
        let runner: ToolRunner
        /// The conversation so far, with the results of the tools.
        public private(set) var params: MessageCreateParams
        private var replies = 0
        private var last: Message?

        init(runner: ToolRunner, params: MessageCreateParams) {
            (self.runner, self.params) = (runner, params)
            self.params.tools = (params.tools ?? []) + runner.tools.map { .custom($0.definition) }
        }

        public mutating func next() async throws -> Message? {
            if let last {
                guard replies < runner.maxReplies, try await answer(last) else { return nil }
            }
            guard replies < runner.maxReplies else { return nil }
            let message = try await runner.messages.stream(params).finalMessage()
            replies += 1
            last = message
            return message
        }

        /// Adds what the model waits for. Returns `false` if it waits for nothing.
        private mutating func answer(_ message: Message) async throws -> Bool {
            switch message.stopReason {
            case .pauseTurn?:
                params.messages.append(try MessageParam(message))
            case .toolUse?:
                let results = try await runner.results(of: message.toolUses)
                params.messages.append(try MessageParam(message))
                // All results go into one message. Otherwise the model stops calling tools in parallel.
                params.messages.append(.user(.blocks(results.map(ContentBlockParam.toolResult))))
            default: return false
            }
            return true
        }
    }

    /// Runs the tools at the same time, and keeps the order of the calls.
    private func results(of calls: [ToolUseBlock]) async throws -> [ToolResultBlockParam] {
        try await withThrowingTaskGroup(of: (Int, ToolResultBlockParam).self) { group in
            for (offset, call) in calls.enumerated() { group.addTask { (offset, try await result(of: call)) } }
            var results: [Int: ToolResultBlockParam] = [:]
            for try await (offset, result) in group { results[offset] = result }
            return calls.indices.compactMap { results[$0] }
        }
    }

    private func result(of call: ToolUseBlock) async throws -> ToolResultBlockParam {
        guard let tool = tools.first(where: { $0.definition.name == call.name }) else {
            return .init(toolUseID: call.id, content: .text("There is no tool named \(call.name)."), isError: true)
        }
        do {
            return .init(toolUseID: call.id, content: try await tool.run(call.input))
        } catch let error as CancellationError {
            throw error
        } catch {
            // The model reads the error, and can try something else.
            return .init(toolUseID: call.id, content: .text("Error: \(error)"), isError: true)
        }
    }
}

extension MessagesResource {
    /// Lets the model use tools. The tools run in this program, and calls of one reply run at the same time.
    ///
    /// - Parameter maxReplies: A limit on the cost. If it is reached, the last reply still asks for a tool.
    public func run(_ params: MessageCreateParams, tools: [RunnableTool], maxReplies: Int = 25) -> ToolRunner {
        ToolRunner(messages: self, params: params, tools: tools, maxReplies: maxReplies)
    }
}
