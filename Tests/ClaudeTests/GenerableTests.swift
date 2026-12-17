#if canImport(FoundationModels)
import Claude
import FoundationModels
import Testing

@testable import ClaudeFoundationModels

@available(macOS 26, iOS 26, visionOS 26, *)
@Generable struct Stop {
    @Guide(description: "City") var zebra: String
    @Guide(description: "Days", .range(1...9)) var alpha: Int
}

@available(macOS 26, iOS 26, visionOS 26, *)
@Generable struct Trip {
    var stops: [Stop]
    var name: String
}

@Suite struct GenerableTests {
    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func schemaKeepsTheOrderOfTheProperties() throws {
        let schema = try JSONSchema(generable: Trip.self).json
        #expect(schema["properties"]?.objectValue?.keys == ["stops", "name"])
        let stop = schema["$defs"]?["Stop"]
        #expect(stop?["properties"]?.objectValue?.keys == ["zebra", "alpha"])
        #expect(stop?["properties"]?["alpha"]?["description"] == "Days\n\n{maximum: 9, minimum: 1}")
        #expect(stop?["additionalProperties"] == false)
        #expect(!schema.description.contains("x-order"))
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func repliesBecomeValues() async throws {
        let server = FakeServer(.message([FakeServer.Reply.text(#"{"stops":[{"zebra":"Paris","#, #""alpha":3}],"name":"x"}"#)]))
        let params = MessageCreateParams(model: .claudeOpus5_5, messages: [.user("Plan")], maxTokens: 1000)
        let (trip, _) = try await server.client.messages.create(params, generating: Trip.self)
        #expect(trip.name == "x" && trip.stops[0].zebra == "Paris" && trip.stops[0].alpha == 3)
        #expect(try server.body(0)["output_config"]?["format"]?["type"] == "json_schema")
    }
}
#endif
