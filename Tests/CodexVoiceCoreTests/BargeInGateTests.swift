import XCTest
@testable import CodexVoiceCore

final class BargeInGateTests: XCTestCase {
    func testCandidateNormalizationIsCasePunctuationAndDiacriticInsensitive() {
        XCTAssertEqual(
            BargeInGate.normalizeCandidate("  HÉY, Codex!  Don't stop. "),
            "hey codex dont stop"
        )
    }

    func testContiguousEchoNeverCommitsEvenAcrossRepeatedObservations() {
        var gate = BargeInGate(
            spokenReference: "I can build, debug, and review code in this workspace.",
            speechEpoch: 7
        )

        XCTAssertEqual(
            gate.observe(transcript: "debug and review code", at: 0),
            .ignoreEcho
        )
        XCTAssertEqual(
            gate.observe(transcript: "debug and review code", at: 0.4),
            .ignoreEcho
        )
    }

    func testStrongNonContiguousOverlapIsRejectedAsEcho() {
        var gate = BargeInGate(
            spokenReference: "Build, debug, test, and review code in this workspace.",
            speechEpoch: 8
        )

        XCTAssertEqual(
            gate.observe(transcript: "review build code debug", at: 1),
            .ignoreEcho
        )
    }

    func testOneNoiseWordNeverCommits() {
        var gate = BargeInGate(spokenReference: "A long answer", speechEpoch: 1)

        XCTAssertEqual(gate.observe(transcript: "um", at: 0), .keepObserving)
        XCTAssertEqual(gate.observe(transcript: "um", at: 1), .keepObserving)
        XCTAssertEqual(gate.observe(transcript: "hello", at: 2), .keepObserving)
        XCTAssertEqual(gate.observe(transcript: "hello", at: 3), .keepObserving)
    }

    func testTwoCompatibleGrowingNonEchoObservationsCommitAfterThreshold() {
        var gate = BargeInGate(
            spokenReference: "Here are all of the available project options.",
            speechEpoch: 12
        )

        XCTAssertEqual(
            gate.observe(transcript: "Actually make", at: 10),
            .keepObserving
        )
        XCTAssertEqual(
            gate.observe(transcript: "Actually make it shorter", at: 10.20),
            .keepObserving
        )
        XCTAssertEqual(
            gate.observe(transcript: "Actually make it shorter please", at: 10.26),
            .commitHumanSpeech("Actually make it shorter please")
        )
    }

    func testIncompatibleObservationRestartsTemporalEvidence() {
        var gate = BargeInGate(spokenReference: "The original response", speechEpoch: 2)

        XCTAssertEqual(
            gate.observe(transcript: "make this shorter", at: 0),
            .keepObserving
        )
        XCTAssertEqual(
            gate.observe(transcript: "use another color", at: 0.5),
            .keepObserving
        )
        XCTAssertEqual(
            gate.observe(transcript: "use another color please", at: 0.6),
            .keepObserving
        )
        XCTAssertEqual(
            gate.observe(transcript: "use another color please now", at: 0.76),
            .commitHumanSpeech("use another color please now")
        )
    }

    func testStrictStopStillRequiresTwoObservationsAndMinimumDuration() {
        var gate = BargeInGate(
            spokenReference: "I am continuing the task.",
            speechEpoch: 42
        )

        XCTAssertEqual(gate.observe(transcript: "STOP!", at: 5), .keepObserving)
        XCTAssertEqual(gate.observe(transcript: "stop", at: 5.20), .keepObserving)
        XCTAssertEqual(
            gate.observe(transcript: "stop", at: 5.25),
            .commitHumanSpeech("stop")
        )
    }

    func testStrictStopSpokenByAssistantIsStillRejectedAsEcho() {
        var gate = BargeInGate(
            spokenReference: "You can say Stop whenever you want.",
            speechEpoch: 5
        )

        XCTAssertEqual(gate.observe(transcript: "Stop", at: 1.0), .ignoreEcho)
        XCTAssertEqual(gate.observe(transcript: "Stop", at: 1.4), .ignoreEcho)
    }

    func testFinalOnlyStrictStopCommitsWhenAssistantDidNotSayIt() {
        var gate = BargeInGate(
            spokenReference: "Here is the longer explanation you requested.",
            speechEpoch: 6
        )

        XCTAssertEqual(
            gate.finalize(
                transcript: "Stop",
                speechEpoch: 6,
                allowingExactLocalCommand: true
            ),
            .commitHumanSpeech("Stop")
        )
    }

    func testFinalOnlyStrictStopIsRejectedWhenAssistantSaidStop() {
        var gate = BargeInGate(
            spokenReference: "You can say Stop whenever you want.",
            speechEpoch: 6
        )

        XCTAssertEqual(
            gate.finalize(
                transcript: "Stop",
                speechEpoch: 6,
                allowingExactLocalCommand: true
            ),
            .ignoreEcho
        )
    }

    func testFinalOrdinaryTextCannotBypassTemporalConfirmation() {
        var gate = BargeInGate(
            spokenReference: "Here is the longer explanation you requested.",
            speechEpoch: 6
        )

        XCTAssertEqual(
            gate.finalize(
                transcript: "Actually make it shorter",
                speechEpoch: 6,
                allowingExactLocalCommand: false
            ),
            .keepObserving
        )
    }

    func testCollapsedTokenSegmentationIsRejectedAsEcho() {
        var gate = BargeInGate(
            spokenReference: "The project codexvoice is ready for testing.",
            speechEpoch: 7
        )

        XCTAssertEqual(
            gate.observe(transcript: "code x voice", at: 1),
            .ignoreEcho
        )
    }

    func testNearTokenSubstitutionIsRejectedAsEcho() {
        var gate = BargeInGate(
            spokenReference: "You are welcome to continue with another task.",
            speechEpoch: 8
        )

        XCTAssertEqual(
            gate.observe(transcript: "your welcome to continue", at: 1),
            .ignoreEcho
        )
    }

    func testShortNarrationDoesNotEnablePassiveMonitoring() {
        XCTAssertFalse(
            BargeInGate.supportsPassiveMonitoring(spokenReference: "You're welcome.")
        )
        XCTAssertTrue(
            BargeInGate.supportsPassiveMonitoring(
                spokenReference: "Here is the detailed answer you requested."
            )
        )
    }

    func testWrongSpeechEpochCannotContributeEvidence() {
        var gate = BargeInGate(spokenReference: "The spoken response", speechEpoch: 9)

        XCTAssertEqual(
            gate.observe(
                transcript: "actually change this",
                speechEpoch: 8,
                at: 0
            ),
            .keepObserving
        )
        XCTAssertEqual(
            gate.observe(
                transcript: "actually change this please",
                speechEpoch: 9,
                at: 1
            ),
            .keepObserving
        )
    }
}
