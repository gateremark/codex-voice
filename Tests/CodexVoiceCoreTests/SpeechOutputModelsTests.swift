import XCTest
@testable import CodexVoiceCore

final class SpeechOutputModelsTests: XCTestCase {
    func testOpenAISpeechRequestUsesDocumentedWireKeysWithoutCredential() throws {
        let request = OpenAISpeechRequest(
            input: "Hello from Codex.",
            voice: .marin
        )

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(request))
                as? [String: Any]
        )

        XCTAssertEqual(object["model"] as? String, "gpt-4o-mini-tts")
        XCTAssertEqual(object["input"] as? String, "Hello from Codex.")
        XCTAssertEqual(object["voice"] as? String, "marin")
        XCTAssertEqual(object["response_format"] as? String, "pcm")
        XCTAssertEqual(object["stream_format"] as? String, "audio")
        XCTAssertEqual(object["speed"] as? Double, 1.0)
        XCTAssertNotNil(object["instructions"] as? String)
        XCTAssertNil(object["api_key"])
        XCTAssertNil(object["authorization"])
    }

    func testTextChunkerPrefersSentenceBoundariesAndHonorsLimit() {
        let source = "First sentence. Second sentence is longer. Third sentence."
        let chunks = SpeechTextChunker.chunks(source, maximumCharacters: 32)

        XCTAssertEqual(chunks.joined(separator: " "), source)
        XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty && $0.count <= 32 })
        XCTAssertEqual(chunks.first, "First sentence.")
    }

    func testTextChunkerUsesHardBoundaryForLongUnbrokenInput() {
        let chunks = SpeechTextChunker.chunks(
            String(repeating: "x", count: 9),
            maximumCharacters: 4
        )

        XCTAssertEqual(chunks, ["xxxx", "xxxx", "x"])
    }

    func testEveryDocumentedBuiltInVoiceIsSelectable() {
        XCTAssertEqual(
            Set(OpenAIVoice.allCases.map(\.rawValue)),
            Set([
                "alloy", "ash", "ballad", "coral", "echo", "fable",
                "nova", "onyx", "sage", "shimmer", "verse", "marin",
                "cedar"
            ])
        )
    }
}
