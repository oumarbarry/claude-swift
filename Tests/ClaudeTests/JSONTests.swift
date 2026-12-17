import Foundation
import Testing

@testable import Claude

@Suite struct JSONTests {
    @Test(arguments: [
        #"{"z":1,"a":{"y":[1.0,2,-3e5,null,true],"b":""},"m":0.1}"#,
        #"{"text":"é \"quoted\" \\ \n\t\u0001 🦀"}"#,
        #"[12345678901234567890,1.10]"#,
        "{}", "[]", "null",
    ]) func textSurvivesUnchanged(text: String) throws {
        #expect(try JSONValue(parsing: text).description == text)
    }

    @Test func readsEscapes() throws {
        #expect(try JSONValue(parsing: #""é🦀\/\ud800x""#) == "é🦀/\u{FFFD}x")
    }

    @Test(arguments: ["", "{", "[1,]", "{\"a\":}", "01", "1.", "nul", "\"a", "1 2", "{\"a\" 1}", "\"\u{01}\"", "-", #""\x""#])
    func rejectsBrokenText(text: String) {
        #expect(throws: JSONSyntaxError.self) { try JSONValue(parsing: text) }
    }

    @Test func deepNestingIsAnErrorAndNotACrash() {
        #expect(throws: JSONSyntaxError.self) { try JSONValue(parsing: String(repeating: "[", count: 100_000)) }
    }

    @Test func mapsKeepTheirOrderAcrossTheIndexThreshold() {
        var map = OrderedMap<Int>()
        for number in 0..<40 { map["key\(number)"] = number }
        map["key3"] = nil
        map["key20"] = -1
        #expect(map.count == 39)
        #expect(map["key39"] == 39 && map["key20"] == -1 && map["key3"] == nil)
        #expect(map.keys.first == "key0" && map.keys.last == "key39")
    }

    @Test func objectsAreEqualInAnyOrder() {
        let one: JSONValue = ["a": 1, "b": [2]]
        let two: JSONValue = ["b": [2], "a": 1]
        #expect(one == two && one.hashValue == two.hashValue && one != ["a": 1])
    }
}

@Suite struct TypeTests {
    @Test func unknownFieldsNullsAndVariantsSurvive() throws {
        let text =
            #"{"type":"message","id":"m","content":[{"type":"text","text":"hi","new":{"b":1,"a":2}},{"type":"hologram","x":1}],"model":"claude-next","role":"assistant","container":null,"stop_reason":"bored","stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":2}}"#
        let message = try Message(json: JSONValue(parsing: text))
        #expect(message.stopReason == "bored" && message.model == "claude-next")
        guard case .unknown(let hologram) = message.content[1] else { throw JSONMismatch("expected an unknown block") }
        #expect(hologram["x"] == 1)
        let before = try JSONValue(parsing: text)
        for (key, value) in before.objectValue! { #expect(message.toJSON()[key] == value || key == "usage" || key == "content", "\(key)") }

        // What goes back to the API keeps the exact bytes of fields that nobody knows here.
        let sent = try MessageParam(message).toJSON().description
        #expect(sent.contains(#""new":{"b":1,"a":2}"#) && sent.contains(#"{"type":"hologram","x":1}"#))
    }

    @Test func errorsNameThePath() throws {
        let error = #expect(throws: JSONMismatch.self) {

            _ = try [TextBlock](json: [["type": "text", "text": "a", "citations": nil], ["type": "text", "text": 5]])
        }
        #expect(error?.description == "1.text: expected a string, found a number")
    }

    @Test func nilLeavesOutAndNullClears() {
        var block = TextBlockParam(text: "a")
        #expect(block.toJSON().description == #"{"type":"text","text":"a"}"#)
        block.cacheControl = .null
        #expect(block.toJSON()["cache_control"] == .null)
        block.cacheControl = .ephemeral(.init())
        #expect(block.toJSON()["cache_control"]?["type"] == "ephemeral")
    }

    @Test func foundationCodersWork() throws {
        let param = MessageParam.user("hello")
        let data = try JSONEncoder().encode([param])
        #expect(try JSONDecoder().decode([MessageParam].self, from: data) == [param])
    }

    @Test func descriptionsHideSecrets() {
        #expect(JSONValue.object(["secret": "hunter2", "name": "x"]).redacted == ["secret": "[redacted]", "name": "x"])
    }

    @Test func timestampsKeepTheirText() throws {
        let time = try Timestamp(json: "2026-12-17T09:30:00.123456Z")
        #expect(time.toJSON() == "2026-12-17T09:30:00.123456Z")
        #expect(abs(time.date!.timeIntervalSince1970 - 1_797_499_800.123) < 0.01)
        #expect(Timestamp(stringLiteral: "2026-12-17T09:30:00Z").date != nil)
    }
}
