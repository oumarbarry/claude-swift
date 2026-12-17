#if canImport(FoundationModels) && !os(watchOS) && !os(tvOS)
import Claude
import Foundation
import FoundationModels

/// Apple's `@Generable` macro writes the schema, so one Swift type describes the data to Claude, to the
/// compiler, and to the on-device model.
@available(macOS 26, iOS 26, visionOS 26, *)
extension Claude.Tool {
    public init<Input: Generable>(_ name: String, description: String, input: Input.Type) throws {
        self.init(inputSchema: .init(try JSONSchema(generable: input)), name: name, description: description)
    }
}

@available(macOS 26, iOS 26, visionOS 26, *)
extension RunnableTool {
    ///     @Generable struct Place { @Guide(description: "Such as Paris") var city: String }
    ///     let weather = try RunnableTool("get_weather", description: "…", input: Place.self) { … }
    public init<Input: Generable>(
        _ name: String, description: String, input: Input.Type,
        run: @escaping @Sendable (Input) async throws -> String
    ) throws {
        self.init(try Claude.Tool(name, description: description, input: input)) { json in
            .text(try await run(Input(GeneratedContent(json: json.description))))
        }
    }
}

@available(macOS 26, iOS 26, visionOS 26, *)
extension MessagesResource {
    /// Asks for a reply of a certain type. The API makes sure that the reply fits the schema.
    public func create<Value: Generable>(
        _ params: MessageCreateParams, generating type: Value.Type
    ) async throws -> (value: Value, message: Message) {
        var params = params
        var output = params.outputConfig ?? .init()
        output.format = JsonOutputFormat(schema: try JSONSchema(generable: type).json)
        params.outputConfig = output
        let message = try await stream(params).finalMessage()
        // The model may refuse, or reach `maxTokens` before the JSON is complete.
        guard message.stopReason == .endTurn || message.stopReason == .stopSequence else {
            let reason = message.stopReason?.rawValue ?? "unknown"
            throw ClaudeError.decoding(reason: "the reply is not complete (stop reason: \(reason))", requestID: nil)
        }
        return (try Value(GeneratedContent(json: message.text)), message)
    }
}

@available(macOS 26, iOS 26, visionOS 26, *)
extension JSONSchema {
    public init<Value: Generable>(generable type: Value.Type) throws {
        let encoder = JSONEncoder()
        // Foundation shuffles keys otherwise, and each launch would miss the prompt cache.
        encoder.outputFormatting = .sortedKeys
        self.init(Self.adapt(try JSONValue(parsing: encoder.encode(Value.generationSchema))))
    }

    /// Restores the order of the properties from `x-order`, and turns limits that the API cannot enforce,
    /// such as `minimum`, into hints for the model.
    static func adapt(_ schema: JSONValue) -> JSONValue {
        guard case .object(let fields) = schema else { return schema }
        let order = fields["x-order"]?.arrayValue?.compactMap(\.stringValue) ?? []
        var out = JSONObject()
        var hints: [String] = []
        for (key, value) in fields {
            switch key {
            case "x-order": break
            case "properties":
                let names = order + (value.objectValue?.keys.filter { !order.contains($0) } ?? [])
                var sorted = JSONObject()
                for name in names { sorted[name] = value[name].map(adapt) }
                out[key] = .object(sorted)
            case "$defs":
                var adapted = JSONObject()
                for (name, definition) in value.objectValue ?? [:] { adapted[name] = adapt(definition) }
                out[key] = .object(adapted)
            case "items": out[key] = adapt(value)
            case "anyOf", "allOf": out[key] = .array((value.arrayValue ?? []).map(adapt))
            case "minItems" where value == 0 || value == 1: out[key] = value
            case "$ref", "type", "title", "description", "pattern", "enum", "const", "format", "required",
                "additionalProperties":
                out[key] = value
            default: hints.append("\(key): \(value)")
            }
        }
        if !hints.isEmpty {
            let hint = "{\(hints.joined(separator: ", "))}"
            out["description"] = .string(out["description"]?.stringValue.map { "\($0)\n\n\(hint)" } ?? hint)
        }
        return .object(out)
    }
}
#endif
