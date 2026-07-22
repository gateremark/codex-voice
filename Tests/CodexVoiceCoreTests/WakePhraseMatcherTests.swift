import XCTest
@testable import CodexVoiceCore

final class WakePhraseMatcherTests: XCTestCase {
    func testCanonicalWakePhraseWithCommand() {
        XCTAssertEqual(
            WakePhraseMatcher.match("Hey Codex, build a landing page"),
            WakePhraseMatch(command: "build a landing page")
        )
    }

    func testWakePhraseOnlyStartsAnEmptyCommandWindow() {
        XCTAssertEqual(
            WakePhraseMatcher.match("  HEY, CODEX!  "),
            WakePhraseMatch(command: nil)
        )
    }

    func testAppleCodeXVariantIsAccepted() {
        XCTAssertEqual(
            WakePhraseMatcher.match("Hey code X what meetings do I have?"),
            WakePhraseMatch(command: "what meetings do I have?")
        )
    }

    func testNarrowPhoneticVariantsAreAccepted() {
        XCTAssertEqual(
            WakePhraseMatcher.match("Hey codecs what is on my calendar?"),
            WakePhraseMatch(command: "what is on my calendar?")
        )
        XCTAssertEqual(
            WakePhraseMatcher.match("Hay cortex, open the project"),
            WakePhraseMatch(command: "open the project")
        )
        XCTAssertEqual(
            WakePhraseMatcher.match("Hey could X stop"),
            WakePhraseMatch(command: "stop")
        )
    }

    func testCommandPunctuationIsPreserved() {
        XCTAssertEqual(
            WakePhraseMatcher.match("Hey Codex, inspect .env.example and run --version."),
            WakePhraseMatch(command: "inspect .env.example and run --version.")
        )
    }

    func testWakePhraseCanFollowAccumulatedRoomSpeech() {
        XCTAssertEqual(
            WakePhraseMatcher.match("Background words then hey Codex build this"),
            WakePhraseMatch(command: "build this")
        )
    }

    func testSimilarPhrasesDoNotWake() {
        XCTAssertNil(WakePhraseMatcher.match("Hey Cody, build this"))
        XCTAssertNil(WakePhraseMatcher.match("Hey code, build this"))
        XCTAssertNil(WakePhraseMatcher.match("Codex, build this"))
    }
}
