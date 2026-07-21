import XCTest
@testable import CodexVoiceCore

final class JSONValueTests: XCTestCase {
    func testRoundTripPreservesEnvelopeShape() throws {
        let source = #"{"method":"turn/started","params":{"turn":{"id":"turn-1"},"count":2,"ok":true}}"#
        let decoded = try JSONDecoder().decode(JSONValue.self, from: Data(source.utf8))
        let encoded = try JSONEncoder().encode(decoded)
        let roundTripped = try JSONDecoder().decode(JSONValue.self, from: encoded)

        XCTAssertEqual(roundTripped["method"]?.stringValue, "turn/started")
        XCTAssertEqual(roundTripped["params"]?["turn"]?["id"]?.stringValue, "turn-1")
        XCTAssertEqual(roundTripped["params"]?["count"]?.intValue, 2)
        XCTAssertEqual(roundTripped["params"]?["ok"]?.boolValue, true)
    }

    func testTextInputIncludesInstalledSchemaField() {
        let input = JSONValue.textInput("Run tests")

        XCTAssertEqual(input["type"]?.stringValue, "text")
        XCTAssertEqual(input["text"]?.stringValue, "Run tests")
        XCTAssertEqual(input["text_elements"]?.arrayValue, [])
    }
}

